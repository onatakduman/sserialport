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
    /// The loop may take its time with a packet. If more than ``SerialConnection/defaultReceiveBufferLimit`` bytes arrive
    /// meanwhile, it ends with ``SerialError/receiveBufferFull(limit:)`` after the packets before that.
    ///
    /// - Parameter maximumLength: The longest packet to accept. A longer one ends the loop with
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
    private let unreadLimit: Int

    init(
        base: Base, gap: Duration, maximumLength: Int,
        unreadLimit: Int = SerialConnection.defaultReceiveBufferLimit
    ) {
        precondition(gap > .zero, "idleGap must be positive")
        precondition(maximumLength > 0, "maximumLength must be positive")
        self.base = base
        self.gap = gap
        self.maximumLength = maximumLength
        self.unreadLimit = unreadLimit
    }

    public func makeAsyncIterator() -> Iterator {
        Iterator(source: Source(base: base, unreadLimit: unreadLimit), gap: gap, maximumLength: maximumLength)
    }

    public struct Iterator: AsyncIteratorProtocol {
        private let source: Source
        private let gap: Duration
        private let maximumLength: Int
        private var packet = Data()
        private var lastArrival = ContinuousClock.now
        private var end: Result<Void, any Error>?

        fileprivate init(source: Source, gap: Duration, maximumLength: Int) {
            self.source = source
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
                guard packet.count <= maximumLength else {
                    packet = Data()
                    end = .success(())
                    throw SerialError.packetTooLong(limit: maximumLength)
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
    fileprivate final class Source: Sendable {
        let mailbox: TimedMailbox
        private let task: Task<Void, Never>

        init(base: Base, unreadLimit: Int) {
            mailbox = TimedMailbox(limit: unreadLimit)
            task = Task { [mailbox] in
                do {
                    for try await chunk in base where !chunk.isEmpty {
                        try mailbox.put(chunk)
                    }
                    mailbox.finish(.success(()))
                } catch {
                    mailbox.finish(.failure(error))
                }
            }
        }

        deinit {
            task.cancel()
        }
    }
}

/// A queue of chunks and their arrival times, whose reader can stop waiting at a deadline.
final class TimedMailbox: Sendable {
    enum Item: Sendable {
        case chunk(Data, ContinuousClock.Instant)
        case idle
        case end(Result<Void, any Error>)
    }

    fileprivate struct State {
        var items = Queue<Item>()
        var unreadBytes = 0
        var waiter: OneShot<Item>?
    }

    private let limit: Int
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    init(limit: Int) {
        self.limit = limit
    }

    /// Throws if too many bytes are unread already.
    func put(_ data: Data) throws {
        try state.withLockUnchecked { state in
            let item = Item.chunk(data, .now)
            if state.handToWaiter(item) { return }
            guard state.unreadBytes + data.count <= limit else { throw SerialError.receiveBufferFull(limit: limit) }
            state.unreadBytes += data.count
            state.items.append(item)
        }
    }

    func finish(_ result: Result<Void, any Error>) {
        state.withLockUnchecked { state in
            if !state.handToWaiter(.end(result)) { state.items.append(.end(result)) }
        }
    }

    /// The next item, or `.idle` if none has arrived by the deadline.
    func next(deadline: ContinuousClock.Instant?) async throws -> Item {
        try Task.checkCancellation()
        let waiter = OneShot<Item>()
        let ready = state.withLockUnchecked { state -> Item? in
            if let item = state.items.popFirst() {
                if case .chunk(let data, _) = item { state.unreadBytes -= data.count }
                return item
            }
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

extension TimedMailbox.State {
    /// A waiter that was cancelled or reached its deadline does not take the item.
    fileprivate mutating func handToWaiter(_ item: TimedMailbox.Item) -> Bool {
        defer { waiter = nil }
        return waiter?.resolve(.success(item)) ?? false
    }
}
