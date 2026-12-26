import Foundation
import os
import Testing
@testable import SSerialPort

extension AsyncSequence where Element == Data {
    /// Reads until `count` bytes have arrived.
    func bytes(count: Int) async throws -> Data {
        var data = Data()
        guard count > 0 else { return data }
        for try await chunk in self {
            data.append(chunk)
            if data.count >= count { break }
        }
        return data
    }

    func collect() async throws -> [Data] {
        var chunks: [Data] = []
        for try await chunk in self { chunks.append(chunk) }
        return chunks
    }
}

extension String {
    var data: Data { Data(utf8) }
}

/// Different bytes at every position, so that lost or swapped data shows.
func pattern(_ count: Int, seed: Int = 0) -> Data {
    Data((0..<count).map { UInt8(truncatingIfNeeded: ($0 + seed) &* 31 &+ ($0 >> 8)) })
}

/// Waits until a condition holds, and records a failure after five seconds.
func expectEventually(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
    for _ in 0..<1000 {
        if condition() { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("the condition did not become true", sourceLocation: sourceLocation)
}

/// Chunks that were there from the start, then a normal end or an error.
func chunks(_ chunks: [Data], error: SerialError? = nil) -> AsyncThrowingStream<Data, any Error> {
    AsyncThrowingStream { continuation in
        for chunk in chunks { continuation.yield(chunk) }
        continuation.finish(throwing: error)
    }
}

/// A transport under the control of the test.
final class FakeTransport: SerialTransport {
    struct State {
        var events: (@Sendable (SerialTransportEvent) -> Void)?
        var written: [Data] = []
        var openCount = 0
        var closeCount = 0
        var openError: SerialError?
        /// If set, `open` waits for this or for `close`.
        var openHold: OneShot<Void>?
    }

    let state = OSAllocatedUnfairLock(uncheckedState: State())
    var openCount: Int { state.withLockUnchecked { $0.openCount } }
    var closeCount: Int { state.withLockUnchecked { $0.closeCount } }

    func open(events: @escaping @Sendable (SerialTransportEvent) -> Void) async throws {
        let (hold, error) = state.withLockUnchecked { state in
            state.openCount += 1
            state.events = events
            return (state.openHold, state.openError)
        }
        try await hold?.value()
        if let error { throw error }
    }

    func write(_ data: Data) async throws {
        state.withLockUnchecked { $0.written.append(data) }
    }

    func close() async {
        state.withLockUnchecked { state in
            state.closeCount += 1
            state.events = nil
            return state.openHold
        }?.resolve(.failure(SerialError.notOpen))
    }

    func send(_ event: SerialTransportEvent) {
        state.withLockUnchecked { $0.events }?(event)
    }
}
