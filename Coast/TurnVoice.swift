import AVFoundation
import Observation

/// What a spoken prompt needs from the system. `SystemSpeech` is the real one; tests use a fake.
@MainActor
protocol SpeechOutput: AnyObject {
    /// How much the system wants spoken now: nothing on a call, short text with another navigator.
    var style: TurnVoice.Style { get }
    /// Told true when a call or Siri takes the audio, false when it gives it back.
    var onInterruption: ((Bool) -> Void)? { get set }
    /// `started` hears false when the audio session couldn't start, for example during a call. A prompt replaced
    /// or stopped before it starts hears nothing.
    func speak(_ text: String, started: @escaping @MainActor (Bool) -> Void)
    func stop()
}

/// Spoken turns, on by default. One prompt at a time; a newer one replaces a waiting one. An interruption
/// such as a phone call stops the prompt and pauses the voice; a missed prompt is never replayed.
@MainActor @Observable
final class TurnVoice {
    enum Style: Equatable, Sendable { case none, short, normal }

    private(set) var on: Bool
    /// A call or another app has the audio. Turns still show and tap; they just aren't spoken.
    private(set) var paused = false
    /// When an interruption began. Its end clears it, but Apple says that end may never be delivered, so the hold also
    /// lapses after `holdLimit`, at a new trip, on return to Coast and on unmute. Then each prompt simply tries the
    /// audio: during a call activation fails and the voice stays paused, without replaying the prompt.
    @ObservationIgnored private var heldSince: Date?
    @ObservationIgnored private let output: any SpeechOutput
    @ObservationIgnored private let defaults: UserDefaults
    /// The trip's clock, so tests can let a hold lapse.
    @ObservationIgnored var clock: () -> Date = { .now }
    static let key = "trip.voice"
    /// Longer than Siri or an alarm, shorter than a ride: a lost end costs at most a minute of turns.
    static let holdLimit: TimeInterval = 60

    init(output: any SpeechOutput, defaults: UserDefaults = .standard) {
        self.output = output
        self.defaults = defaults
        on = defaults.object(forKey: Self.key) as? Bool ?? true
        output.onInterruption = { [weak self] began in
            if began { self?.interrupted() } else { self?.resumed() }
        }
    }

    func set(on: Bool) {
        self.on = on
        defaults.set(on, forKey: Self.key)
        if on { reset() } else { output.stop() }
    }

    /// A new trip or a return to Coast: forget a hold whose end never came. The next prompt tries the audio.
    func reset() {
        heldSince = nil
        paused = false
    }

    /// `short` is said when the system asks for brevity, as when another app is navigating too.
    func say(_ text: String, short: String? = nil) {
        if let heldSince, clock().timeIntervalSince(heldSince) >= Self.holdLimit { self.heldSince = nil }
        guard on, heldSince == nil else { return }
        let line: String
        switch output.style {
        case .none: return
        case .short: line = short ?? text
        case .normal: line = text
        }
        output.stop()
        output.speak(line) { [weak self] started in self?.paused = !started }
    }

    func stop() { output.stop() }

    private func interrupted() {
        output.stop()
        heldSince = clock()
        paused = true
    }

    /// The call ended. The next turn is spoken; the one missed meanwhile is not.
    private func resumed() {
        heldSince = nil
        paused = false
    }
}

/// Apple's voice-prompt setup: playback, ducking other audio and pausing spoken audio, active only while
/// a prompt plays. With the audio background mode, prompts are spoken with the phone locked.
@MainActor
final class SystemSpeech: NSObject, SpeechOutput, @preconcurrency AVSpeechSynthesizerDelegate {
    /// Replaced after a media-services reset, when the old one no longer plays or reports.
    private var synthesizer = AVSpeechSynthesizer()
    private let session = AVAudioSession.sharedInstance()
    private var observers: [NSObjectProtocol] = []
    private(set) var active = false
    /// The prompt playing now. Only its end releases the audio: a replaced prompt's cancel arrives late.
    private(set) var current: AVSpeechUtterance?
    /// The prompt waiting for the audio to start. Nil once stopped.
    private var wanted: Int?
    private var requests = 0
    var onInterruption: ((Bool) -> Void)?
    /// Starting and stopping the session block until the audio system answers (AVAudioSession.h), so both run
    /// here, off the main thread, in the order asked.
    private let audio = DispatchQueue(label: "coast.turn-voice")
    private let activate: @Sendable () -> Bool
    private let deactivate: @Sendable () -> Void

    init(activate: @escaping @Sendable () -> Bool = SystemSpeech.activateSession,
         deactivate: @escaping @Sendable () -> Void = SystemSpeech.deactivateSession) {
        self.activate = activate
        self.deactivate = deactivate
        super.init()
        synthesizer.delegate = self
        synthesizer.usesApplicationAudioSession = true
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] note in
            let began = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.began.rawValue
            MainActor.assumeIsolated { self?.onInterruption?(began) }
        })
        // Apple: after a reset, objects made before it are invalid. Start over with a new synthesizer; the next prompt
        // sets the category and activates the session again.
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.servicesReset() }
        })
        // Headphones out: stop rather than carry on through the speaker.
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: .main) { [weak self] note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init)
            if reason == .oldDeviceUnavailable { MainActor.assumeIsolated { self?.stop() } }
        })
    }

    var style: TurnVoice.Style {
        switch session.promptStyle {
        case .none: .none
        case .short: .short
        default: .normal
        }
    }

    nonisolated static func activateSession() -> Bool {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .voicePrompt, options: [.duckOthers, .interruptSpokenAudioAndMixWithOthers])
            try session.setActive(true)
            return true
        } catch { return false }
    }

    nonisolated static func deactivateSession() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func speak(_ text: String, started: @escaping @MainActor (Bool) -> Void) {
        requests += 1
        let mine = requests
        wanted = mine
        // The audio now belongs to this prompt. The one it replaces may still report its cancel.
        current = nil
        audio.async { [activate] in
            let ok = activate()
            DispatchQueue.main.async { MainActor.assumeIsolated { [weak self] in self?.activated(ok, mine, text, started) } }
        }
    }

    private func activated(_ ok: Bool, _ request: Int, _ text: String, _ started: @MainActor (Bool) -> Void) {
        if ok { active = true }
        guard wanted == request else {
            // Stopped with nothing newer waiting: hand the audio back. A newer prompt uses it instead.
            if wanted == nil, !synthesizer.isSpeaking { release() }
            return
        }
        wanted = nil
        if ok {
            let utterance = AVSpeechUtterance(string: text)
            current = utterance
            synthesizer.speak(utterance)
        } else if !synthesizer.isSpeaking {
            // A session an earlier prompt left active goes back to the other audio.
            release()
        }
        started(ok)
    }

    func stop() {
        wanted = nil
        if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) } else { release() }
    }

    private func servicesReset() {
        synthesizer.delegate = nil
        synthesizer = AVSpeechSynthesizer()
        synthesizer.delegate = self
        synthesizer.usesApplicationAudioSession = true
        active = false
        current = nil
        wanted = nil
    }

    /// Other audio comes back to full volume once the prompt is done.
    private func release() {
        guard active else { return }
        active = false
        audio.async { [deactivate] in deactivate() }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        if utterance === current { release() }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        if utterance === current { release() }
    }
}
