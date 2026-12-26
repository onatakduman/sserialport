import Foundation
import os

extension AsyncSequence where Self: Sendable, Element == Data {
    /// Splits the data at pauses: a packet ends when no byte arrives for `idleGap`. Use it for protocols without
    /// delimiter or length, such as Modbus RTU.
    ///
    /// Pauses are measured when the data reaches the app, not on the wire. USB adapters, Bluetooth and networks
    /// deliver bytes in bursts, so choose a gap well above the one in the protocol, 20 ms or more for USB adapters.
    ///
    /// The last packet is delivered when the sequence ends, also when it ends with an error.
    ///
    /// - Parameter maximumLength: If this many bytes arrive without a pause, the loop throws
    ///   ``SerialError/packetTooLong(limit:)``.
    public func packets(
        idleGap: Duration,
        maximumLength: Int = SerialConnection.defaultMaximumPacketLength
    ) -> IdleGapSequence<Self> {
        IdleGapSequence(base: self, gap: idleGap, maximumLength: maximumLength)
    }
}

/// Packets separated by pauses. See `packets(idleGap:maximumLength:)`.
public struct IdleGapSequence<Base: AsyncSequence & Sendable>: AsyncSequence, Sendable where Base.Element == Data {
    public typealias Element = Data

    private let base: Base
    private let gap: Duration
    private let maximumLength: Int

    init(base: Base, gap: Duration, maximumLength: Int) {
        precondition(gap > .zero, "idleGap must be positive")
        precondition(maximumLength > 0, "maximumLength must be positive")
        self.base = base
        self.gap = gap
        self.maximumLength = maximumLength
    }

    public func makeAsyncIterator() -> Iterator {
        Iterator(base: base, gap: gap, maximumLength: maximumLength)
    }

    public struct Iterator: AsyncIteratorProtocol {
        private let source: Source
        private let gap: Duration
        private let maximumLength: Int
        private var packet = Data()
        private var lastArrival = ContinuousClock.now
        private var end: Result<Void, any Error>?

        fileprivate init(base: Base, gap: Duration, maximumLength: Int) {
            source = Source(base: base)
            self.gap = gap
            self.maximumLength = maximumLength
        }

        public mutating func next() async throws -> Data? {
            while true {
                if let end {
                    self.end = .success(())
                    try end.get()
                    return nil
                }
                let deadline = packet.isEmpty ? nil : lastArrival + gap
                switch try await source.mailbox.next(deadline: deadline) {
                case .chunk(let data, let arrival):
                    let isNewPacket = !packet.isEmpty && arrival - lastArrival >= gap
                    lastArrival = arrival
                    if isNewPacket {
                        defer { packet = data }
                        return packet
                    }
                    packet.append(data)
                    if packet.count > maximumLength {
                        end = .success(())
                        throw SerialError.packetTooLong(limit: maximumLength)
                    }
                case .idle:
                    return takePacket()
                case .end(let result):
                    end = result
                    if !packet.isEmpty { return takePacket() }
                }
            }
        }

        private mutating func takePacket() -> Data {
            defer { packet = Data() }
            return packet
        }
    }

    /// Reads the base sequence on its own task, so that each chunk gets its arrival time even when the consumer is slow.
    private final class Source: Sendable {
        let mailbox = TimedMailbox()
        private let task: Task<Void, Never>

        init(base: Base) {
            task = Task { [mailbox] in
                do {
                    for try await chunk in base where !chunk.isEmpty {
                        mailbox.put(.chunk(chunk, .now))
                    }
                    mailbox.put(.end(.success(())))
                } catch {
                    mailbox.put(.end(.failure(error)))
                }
            }
        }

        deinit {
            task.cancel()
        }
    }
}

/// A queue whose reader can stop waiting at a deadline.
final class TimedMailbox: Sendable {
    enum Item: Sendable {
        case chunk(Data, ContinuousClock.Instant)
        case idle
        case end(Result<Void, any Error>)
    }

    private struct State {
        var items: [Item] = []
        var waiter: OneShot<Item>?
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    func put(_ item: Item) {
        state.withLockUnchecked { state in
            let waiter = state.waiter
            state.waiter = nil
            if let waiter, waiter.resolve(.success(item)) { return }
            state.items.append(item)
        }
    }

    /// The next item, or `.idle` if none has arrived by the deadline.
    func next(deadline: ContinuousClock.Instant?) async throws -> Item {
        try Task.checkCancellation()
        let waiter = OneShot<Item>()
        let ready = state.withLockUnchecked { state -> Item? in
            guard state.items.isEmpty else { return state.items.removeFirst() }
            state.waiter = waiter
            return nil
        }
        if let ready { return ready }
        guard let deadline else { return try await waiter.value() }
        let timer = Task {
            try await Task.sleep(until: deadline, clock: .continuous)
            waiter.resolve(.success(.idle))
        }
        defer { timer.cancel() }
        return try await waiter.value()
    }
}
