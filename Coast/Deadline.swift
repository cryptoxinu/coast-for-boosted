import Foundation
import os

extension Spot {
    func meters(toPath path: [Spot]) -> Double {
        guard path.count > 1 else { return path.first.map(meters) ?? .infinity }
        return zip(path, path.dropFirst()).map { meters(toSegment: $0, $1) }.min() ?? .infinity
    }
}

/// Waits for work or a deadline, whichever comes first. A task group would wait for its child, and MapKit's async
/// calls don't react to cancellation, so this stops waiting instead: the work is cancelled and a late answer dropped.
enum Deadline {
    static func race<Value: Sendable>(_ limit: Duration, else timeout: any Error,
                                      _ work: @escaping @Sendable () async throws -> Value) async throws -> Value {
        let first = FirstAnswer<Result<Value, any Error>>()
        let job = Task {
            do { first.offer(.success(try await work())) } catch { first.offer(.failure(error)) }
        }
        let timer = Task {
            try? await Task.sleep(for: limit)
            first.offer(.failure(timeout))
        }
        let outcome = await withTaskCancellationHandler { await first.wait() } onCancel: { first.offer(.failure(CancellationError())) }
        job.cancel()
        timer.cancel()
        return try (outcome ?? .failure(timeout)).get()
    }
}

/// Hands the first answer offered to the one waiter. Later offers are ignored.
final class FirstAnswer<Value: Sendable>: Sendable {
    private struct State: Sendable {
        var waiter: CheckedContinuation<Value?, Never>?
        var answer: Value?
        var done = false
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    func offer(_ value: Value?) {
        let waiter = state.withLock { state -> CheckedContinuation<Value?, Never>? in
            guard !state.done else { return nil }
            state.done = true
            state.answer = value
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume(returning: value)
    }

    func wait() async -> Value? {
        await withCheckedContinuation { continuation in
            let ready = state.withLock { state -> (done: Bool, answer: Value?) in
                if state.done { return (true, state.answer) }
                state.waiter = continuation
                return (false, nil)
            }
            if ready.done { continuation.resume(returning: ready.answer) }
        }
    }
}
