import CryptoKit
import Foundation
import OSLog

/// The timetable server's list of current parts. Unknown keys are ignored.
struct TimetableManifest: Decodable, Sendable {
    struct Part: Decodable, Sendable {
        let part: String
        let format: Int
        let path: String
        let sha256: String
        let bytes: Int
        let rawBytes: Int
        let compression: String
        let validFrom: Int32
        let validThrough: Int32
        let plannedThrough: Int32?
    }
    let schema: Int
    let generation: String
    let parts: [Part]
}

/// Which part files are in use, saved as `active.json` beside them.
struct TimetableActive: Codable, Equatable, Sendable {
    var subway: String?
    var bus: String?
    var previous: [String: String]?
    /// When the last complete check finished, seconds since 1970.
    var checked: Double?
    var etag: String?
    /// The last check that failed, and how many have failed in a row since the last complete one.
    var attempted: Double?
    var failures: Int?

    subscript(part: TransitPart) -> String? {
        get { part == .subway ? subway : bus }
        set { if part == .subway { subway = newValue } else { bus = newValue } }
    }
}

/// Keeps the timetable parts on the phone: the bundled baseline, and newer generations from the timetable server
/// (`CoastTimetableURL`). Each part is verified, inflated, validated and written before it is activated, and the
/// previous generation is kept, so a bad download never leaves Plan without a timetable. A failed check logs and backs off.
/// The expiry warning shows when schedules need updating. Runs off the main actor.
actor TimetableStore {
    static let shared = TimetableStore()

    /// What the store touches outside itself, so tests can swap each piece.
    struct Environment: Sendable {
        var directory: URL
        var bundled: @Sendable () -> [TransitPart: URL]
        var session: @Sendable (URLSessionConfiguration) -> URLSession
        var write: @Sendable (Data, URL) throws -> Void

        static let live = Environment(
            directory: URL.applicationSupportDirectory.appending(path: "Timetable", directoryHint: .isDirectory),
            bundled: {
                var urls: [TransitPart: URL] = [:]
                for part in TransitPart.allCases {
                    urls[part] = Bundle.main.url(forResource: part.rawValue, withExtension: "ctt.z", subdirectory: "Timetable")
                        ?? Bundle.main.url(forResource: part.rawValue, withExtension: "ctt.z")
                }
                return urls
            },
            session: { URLSession(configuration: $0) },
            write: { data, url in try data.write(to: url, options: .completeFileProtectionUntilFirstUserAuthentication) })
    }

    /// The timetable server, from `CoastTimetableURL` in project.yml or the `timetableURL` default.
    /// Nil leaves the bundled parts in use.
    static var configured: URL? {
        let text = UserDefaults.standard.string(forKey: "timetableURL") ?? Bundle.main.object(forInfoDictionaryKey: "CoastTimetableURL") as? String
        guard let text, let url = URL(string: text), url.scheme == "https" || url.host() == "localhost" else { return nil }
        return url
    }

    // Limits from the design.
    static let manifestLimit = 64 << 10
    static let partLimit = 16 << 20
    static let slack = 1024
    static let due: TimeInterval = 24 * 3600
    static let dueSoon: TimeInterval = 12 * 3600
    /// After a failed check: 30 minutes, doubling with each failure in a row, at most 12 hours.
    static let retry: TimeInterval = 30 * 60
    static let retryLimit: TimeInterval = 12 * 3600

    private let environment: Environment
    private var cache: [String: Timetable] = [:]
    private var bundledSHA: [TransitPart: String] = [:]
    private var cleaned = false
    private var inFlight: Task<Bool, Never>?
    private let log = Logger(subsystem: "Coast", category: "Timetable")

    init(environment: Environment = .live) { self.environment = environment }

    /// Goes up each time any store activates a newer part, so cached end dates know to be read again.
    nonisolated static var activations: Int { activationLock.withLock { activationCount } }
    nonisolated static func noteActivation() { activationLock.withLock { activationCount += 1 } }
    private static let activationLock = NSLock()
    nonisolated(unsafe) private static var activationCount = 0

    private var directory: URL { environment.directory }
    private var activeURL: URL { directory.appending(path: "active.json") }
    private func file(_ sha: String) -> URL { directory.appending(path: "\(sha).ctt") }

    // MARK: Loading

    /// For each part, the newest valid file covering `date`: active, then previous, then bundled.
    func timetables(at date: Date) -> [Timetable] {
        let state = readActive()
        if !cleaned, activeIsReadable {
            cleaned = true
            removeOldFiles(keeping: state)
        }
        let day = ServiceDay(containing: date)
        return TransitPart.allCases.compactMap { part in candidates(part, state).first { $0.covers(day) } }
    }

    /// The last day each part covers, from whichever valid copy lasts longest. For the S7 warning.
    func ends() -> [TransitPart: ServiceDay] {
        let state = readActive()
        var result: [TransitPart: ServiceDay] = [:]
        for part in TransitPart.allCases {
            result[part] = candidates(part, state).map(\.validThrough).max()
        }
        return result
    }

    private func candidates(_ part: TransitPart, _ state: TimetableActive) -> [Timetable] {
        var list = [state[part], state.previous?[part.rawValue]].compactMap { $0 }.compactMap { mapped($0, part: part) }
        if let bundled = bundled(part) { list.append(bundled) }
        return list
    }

    /// A downloaded part, mapped from disk. Nil when its file is gone or no longer valid.
    private func mapped(_ sha: String, part: TransitPart) -> Timetable? {
        if let known = cache[sha] { return known }
        guard FileManager.default.fileExists(atPath: file(sha).path) else { return nil }
        do {
            let timetable = try Timetable(mapping: file(sha), generation: String(sha.prefix(12)))
            guard timetable.part == part else { return nil }
            cache[sha] = timetable
            return timetable
        } catch {
            log.error("Timetable \(sha.prefix(12), privacy: .public) refused: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// The bundled baseline. Inflated once into the store and mapped after that.
    private func bundled(_ part: TransitPart) -> Timetable? {
        if let sha = bundledSHA[part], let known = cache[sha] { return known }
        guard let url = environment.bundled()[part], let compressed = try? Data(contentsOf: url) else { return nil }
        let sha = bundledSHA[part] ?? Self.hex(SHA256.hash(data: compressed))
        bundledSHA[part] = sha
        if let found = mapped(sha, part: part) { return found }
        do {
            let raw = try Timetable.inflate(compressed)
            let timetable = try Timetable(data: raw, generation: String(sha.prefix(12)))
            guard timetable.part == part else { return nil }
            try? save(raw, as: sha)
            cache[sha] = timetable
            return timetable
        } catch {
            log.error("Bundled \(part.rawValue, privacy: .public) timetable refused: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// Deletes part files from older generations. Runs once, before anything from them is mapped.
    private func removeOldFiles(keeping state: TimetableActive) {
        var keep = Set([state.subway, state.bus].compactMap { $0 } + (state.previous?.values.map { $0 } ?? []))
        for part in TransitPart.allCases {
            if let url = environment.bundled()[part], let data = try? Data(contentsOf: url) {
                let sha = Self.hex(SHA256.hash(data: data))
                bundledSHA[part] = sha
                keep.insert(sha)
            }
        }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasSuffix(".ctt") || name.hasSuffix(".tmp") {
            let sha = name.replacingOccurrences(of: ".ctt.tmp", with: "").replacingOccurrences(of: ".ctt", with: "")
            if name.hasSuffix(".tmp") || !keep.contains(sha) { try? FileManager.default.removeItem(at: directory.appending(path: name)) }
        }
    }

    // MARK: Refresh

    /// Fetches newer parts when they're due. True when a new part was activated. Concurrent calls share one check.
    func refreshIfDue(base: URL, at now: Date) async -> Bool {
        if let inFlight { return await inFlight.value }
        let task = Task { await self.refresh(base: base, at: now) }
        inFlight = task
        let result = await task.value
        inFlight = nil
        return result
    }

    /// Whether a check is due: daily, or twice a day when planned changes or a part run out soon, and never
    /// sooner than the backoff after a failed check.
    func isDue(at now: Date) -> Bool {
        let state = readActive()
        // A stamp in the future (the clock ran ahead) counts as stale, so checks never stop.
        if let failures = state.failures, failures > 0, let attempted = state.attempted, attempted <= now.timeIntervalSince1970 {
            let wait = min(Self.retry * pow(2, Double(min(failures, 16) - 1)), Self.retryLimit)
            if now.timeIntervalSince1970 - attempted < wait { return false }
        }
        let elapsed = now.timeIntervalSince1970 - (state.checked ?? 0)
        if elapsed >= Self.due || elapsed < 0 { return true }
        return elapsed >= Self.dueSoon && endsSoon(at: now, plannedDays: 2, validDays: 7)
    }

    private func endsSoon(at now: Date, plannedDays: Int, validDays: Int) -> Bool {
        let today = ServiceDay(containing: now), parts = timetables(at: now)
        guard parts.count == TransitPart.allCases.count else { return true }
        return parts.contains { part in
            part.validThrough < today.adding(validDays) || (part.plannedThrough.map { $0 < today.adding(plannedDays) } ?? false)
        }
    }

    private func refresh(base server: URL, at now: Date) async -> Bool {
        // Before the first unlock the state can't be read: change nothing until it can.
        guard activeIsReadable, isDue(at: now) else { return false }
        var state = readActive()
        /// Counts a failed check, so the next waits out the backoff.
        func failed() -> Bool {
            state.attempted = now.timeIntervalSince1970
            state.failures = (state.failures ?? 0) + 1
            try? saveActive(state)
            return false
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 120
        configuration.waitsForConnectivity = false
        // Low Data Mode is respected unless a part is about to run out.
        configuration.allowsConstrainedNetworkAccess = endsSoon(at: now, plannedDays: 0, validDays: 3)
        let session = environment.session(configuration)
        defer { session.finishTasksAndInvalidate() }

        let base = server.appending(path: "v1/timetable")
        var request = URLRequest(url: base.appending(path: "manifest.json"))
        // A 304 would hide a part whose file has gone, so ask for the whole manifest then.
        let intact = TransitPart.allCases.allSatisfy { part in state[part].map { mapped($0, part: part) != nil } ?? true }
        if let etag = state.etag, intact { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        guard let (body, response) = await fetch(session, request, limit: Self.manifestLimit) else { return failed() }
        if response.statusCode == 304 {
            state.checked = now.timeIntervalSince1970
            (state.attempted, state.failures) = (nil, nil)
            try? saveActive(state)
            return false
        }
        guard response.statusCode == 200, let manifest = try? JSONDecoder().decode(TimetableManifest.self, from: body),
              manifest.schema == 1 else {
            log.error("Timetable manifest refused")
            return failed()
        }

        let today = ServiceDay(containing: now)
        var complete = true, activated: [TransitPart: String] = [:]
        for entry in manifest.parts {
            guard let part = TransitPart(rawValue: entry.part) else { continue }
            let sha = entry.sha256.lowercased()
            guard state[part] != sha || mapped(sha, part: part) == nil else { continue }
            guard await install(entry, part: part, sha: sha, base: base, session: session, today: today) else {
                complete = false
                continue
            }
            activated[part] = sha
        }
        guard !activated.isEmpty || complete else { return failed() }
        for (part, sha) in activated {
            if let old = state[part], old != sha {
                var previous = state.previous ?? [:]
                previous[part.rawValue] = old
                state.previous = previous
            }
            state[part] = sha
        }
        if complete {
            state.checked = now.timeIntervalSince1970
            state.etag = response.value(forHTTPHeaderField: "ETag")
            (state.attempted, state.failures) = (nil, nil)
        } else {
            state.attempted = now.timeIntervalSince1970
            state.failures = (state.failures ?? 0) + 1
        }
        do { try saveActive(state) } catch {
            log.error("Timetable activation not saved, code \((error as NSError).code)")
            return false
        }
        if !activated.isEmpty { Self.noteActivation() }
        return !activated.isEmpty
    }

    /// Downloads, verifies, inflates, validates and writes one part. False leaves everything as it was.
    private func install(_ entry: TimetableManifest.Part, part: TransitPart, sha: String, base: URL, session: URLSession,
                         today: ServiceDay) async -> Bool {
        guard entry.format == 1, entry.compression == "deflate-raw", sha.count == 64, sha.allSatisfy(\.isHexDigit),
              entry.path == "parts/\(sha).ctt.z", entry.bytes > 0, entry.bytes <= Self.partLimit,
              entry.rawBytes > 0, entry.rawBytes <= Timetable.inflateLimit else {
            log.error("Timetable \(part.rawValue, privacy: .public) entry refused")
            return false
        }
        if let known = mapped(sha, part: part) { return known.covers(today) }
        guard let (data, response) = await fetch(session, URLRequest(url: base.appending(path: entry.path)),
                                                  limit: min(entry.bytes + Self.slack, Self.partLimit)),
              response.statusCode == 200, data.count == entry.bytes, Self.hex(SHA256.hash(data: data)) == sha else {
            log.error("Timetable \(part.rawValue, privacy: .public) download refused")
            return false
        }
        do {
            let raw = try Timetable.inflate(data, expected: entry.rawBytes)
            let timetable = try Timetable(data: raw, generation: String(sha.prefix(12)))
            guard timetable.part == part, timetable.covers(today) else { throw TimetableError("part doesn't cover today") }
            try save(raw, as: sha)
            cache[sha] = try Timetable(mapping: file(sha), generation: String(sha.prefix(12)))
            return true
        } catch {
            log.error("Timetable \(part.rawValue, privacy: .public) refused: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    /// The body, read as it arrives and abandoned past `limit` bytes.
    private func fetch(_ session: URLSession, _ request: URLRequest, limit: Int) async -> (Data, HTTPURLResponse)? {
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { return nil }
            if let length = http.value(forHTTPHeaderField: "Content-Length").flatMap(Int.init), length > limit { return nil }
            var data = Data()
            for try await byte in bytes {
                data.append(byte)
                if data.count > limit { return nil }
            }
            return (data, http)
        } catch {
            log.error("Timetable request failed, code \((error as NSError).code)")
            return nil
        }
    }

    // MARK: Files

    private func prepare() throws {
        var url = directory
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    /// Writes `<sha>.ctt.tmp`, then moves it into place.
    private func save(_ raw: Data, as sha: String) throws {
        try prepare()
        let temporary = directory.appending(path: "\(sha).ctt.tmp")
        try environment.write(raw, temporary)
        if FileManager.default.fileExists(atPath: file(sha).path) { try FileManager.default.removeItem(at: file(sha)) }
        try FileManager.default.moveItem(at: temporary, to: file(sha))
    }

    /// False when `active.json` exists but can't be read, as before the first unlock. A file that reads but doesn't
    /// decode is treated as empty and rewritten by the next check.
    private var activeIsReadable: Bool {
        !FileManager.default.fileExists(atPath: activeURL.path) || (try? Data(contentsOf: activeURL)) != nil
    }

    private func readActive() -> TimetableActive {
        (try? JSONDecoder().decode(TimetableActive.self, from: Data(contentsOf: activeURL))) ?? TimetableActive()
    }

    /// Replaces `active.json` in one step, so a crash leaves the old or the new file, never half of one.
    private func saveActive(_ state: TimetableActive) throws {
        try prepare()
        let temporary = directory.appending(path: "active.json.tmp")
        try environment.write(try JSONEncoder().encode(state), temporary)
        if FileManager.default.fileExists(atPath: activeURL.path) {
            _ = try FileManager.default.replaceItemAt(activeURL, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: activeURL)
        }
    }

    static func hex(_ digest: SHA256.Digest) -> String { digest.map { String(format: "%02x", $0) }.joined() }
}
