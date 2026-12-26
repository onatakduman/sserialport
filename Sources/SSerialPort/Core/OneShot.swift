import os

/// A value that is set once and awaited by at most one task. The first result wins.
///
/// Cancelling the waiting task counts as a result, so whoever comes later learns from the return value of
/// ``resolve(_:)`` that nobody took theirs.
final class OneShot<Value: Sendable>: Sendable {
    private enum State {
        case pending
        case waiting(CheckedContinuation<Value, any Error>)
        case resolved(Result<Value, any Error>)
    }

    private let state = OSAllocatedUnfairLock<State>(uncheckedState: .pending)

    var isResolved: Bool {
        state.withLock { if case .resolved = $0 { true } else { false } }
    }

    @discardableResult
    func resolve(_ result: Result<Value, any Error>) -> Bool {
        let (accepted, continuation) = state.withLockUnchecked { state -> (Bool, CheckedContinuation<Value, any Error>?) in
            switch state {
            case .pending:
                state = .resolved(result)
                return (true, nil)
            case .waiting(let continuation):
                state = .resolved(result)
                return (true, continuation)
            case .resolved:
                return (false, nil)
            }
        }
        continuation?.resume(with: result)
        return accepted
    }

    func value() async throws -> Value {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let ready = state.withLockUnchecked { state -> Result<Value, any Error>? in
                    if case .resolved(let result) = state { return result }
                    state = .waiting(continuation)
                    return nil
                }
                if let ready { continuation.resume(with: ready) }
            }
        } onCancel: {
            resolve(.failure(CancellationError()))
        }
    }

    /// Waits for the value, but not longer than `timeout`.
    func value(timeout: Duration, orThrow error: @escaping @Sendable () -> SerialError) async throws -> Value {
        let timer = Task {
            try await Task.sleep(for: timeout)
            resolve(.failure(error()))
        }
        defer { timer.cancel() }
        return try await value()
    }
}

extension OneShot where Value == Void {
    @discardableResult
    func succeed() -> Bool { resolve(.success(())) }
}

/// Runs one asynchronous operation at a time, in the order of arrival.
final class AsyncGate: Sendable {
    private struct State {
        var isBusy = false
        var waiting: [OneShot<Void>] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func run<Result>(_ operation: () async throws -> Result) async throws -> Result {
        let turn = state.withLock { state -> OneShot<Void>? in
            guard state.isBusy else {
                state.isBusy = true
                return nil
            }
            let turn = OneShot<Void>()
            state.waiting.append(turn)
            return turn
        }
        try await turn?.value()
        defer { passOn() }
        return try await operation()
    }

    private func passOn() {
        state.withLock { state in
            while !state.waiting.isEmpty {
                // A cancelled waiter refuses its turn, which then goes to the next one.
                if state.waiting.removeFirst().succeed() { return }
            }
            state.isBusy = false
        }
    }
}
