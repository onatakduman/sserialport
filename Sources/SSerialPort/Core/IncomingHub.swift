import Foundation
import os

/// Hands received data to everyone who reads ``SerialConnection/incoming``, for one opening of a connection.
///
/// Data that arrives while nobody reads is kept for the next reader, up to `limit` bytes, oldest dropped first.
final class IncomingHub: Sendable {
    fileprivate struct Listener {
        var unread = ChunkQueue()
        var waiter: OneShot<Data?>?
        var hasOverflowed = false
    }

    private struct State {
        var unclaimed = ChunkQueue()
        var listeners: [Int: Listener] = [:]
        var nextID = 0
        var end: Result<Data?, any Error>?
    }

    private let limit: Int
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    init(limit: Int) {
        self.limit = limit
    }

    func receive(_ data: Data) {
        guard !data.isEmpty else { return }
        state.withLockUnchecked { state in
            guard state.end == nil else { return }
            if state.listeners.isEmpty {
                state.unclaimed.append(data)
                state.unclaimed.dropOldest(downTo: limit)
                return
            }
            for id in Array(state.listeners.keys) {
                state.listeners[id]?.deliver(data, limit: limit)
            }
        }
    }

    /// Ends all readers after the data they have not read yet. `nil` means a normal end.
    func finish(_ error: (any Error)?) {
        state.withLockUnchecked { state in
            guard state.end == nil else { return }
            let end: Result<Data?, any Error> = if let error { .failure(error) } else { .success(nil) }
            state.end = end
            for id in Array(state.listeners.keys) {
                state.listeners[id]?.waiter?.resolve(end)
                state.listeners[id]?.waiter = nil
            }
        }
    }

    func addListener() -> Int {
        state.withLockUnchecked { state in
            let id = state.nextID
            state.nextID += 1
            state.listeners[id] = Listener(unread: state.unclaimed)
            state.unclaimed = ChunkQueue()
            return id
        }
    }

    func removeListener(_ id: Int) {
        state.withLockUnchecked { state in
            guard let listener = state.listeners.removeValue(forKey: id), state.listeners.isEmpty else { return }
            state.unclaimed = listener.unread
        }
    }

    func next(for id: Int) async throws -> Data? {
        try Task.checkCancellation()
        let waiter = OneShot<Data?>()
        let ready = state.withLockUnchecked { state -> Result<Data?, any Error>? in
            guard var listener = state.listeners[id] else { return .success(nil) }
            defer { state.listeners[id] = listener }
            if listener.hasOverflowed { return .failure(SerialError.receiveBufferFull(limit: limit)) }
            if let chunk = listener.unread.popFirst() { return .success(chunk) }
            if let end = state.end { return end }
            listener.waiter = waiter
            return nil
        }
        if let ready { return try ready.get() }
        return try await waiter.value()
    }
}

extension IncomingHub.Listener {
    fileprivate mutating func deliver(_ data: Data, limit: Int) {
        guard !hasOverflowed else { return }
        let waiter = self.waiter
        self.waiter = nil
        // A cancelled waiter does not take the data, so it stays for the next call.
        if let waiter, waiter.resolve(.success(data)) { return }
        unread.append(data)
        if unread.byteCount > limit {
            unread = ChunkQueue()
            hasOverflowed = true
        }
    }
}

/// A first-in, first-out queue of data chunks that knows its size in bytes.
struct ChunkQueue: Sendable {
    private var chunks = Queue<Data>()
    private(set) var byteCount = 0

    mutating func append(_ data: Data) {
        chunks.append(data)
        byteCount += data.count
    }

    mutating func popFirst() -> Data? {
        guard let chunk = chunks.popFirst() else { return nil }
        byteCount -= chunk.count
        return chunk
    }

    mutating func dropOldest(downTo limit: Int) {
        while byteCount > limit, popFirst() != nil {}
    }
}

/// A first-in, first-out queue that does not move all elements each time one is taken out.
struct Queue<Element> {
    private var elements: [Element?] = []
    private var head = 0

    mutating func append(_ element: Element) {
        elements.append(element)
    }

    mutating func popFirst() -> Element? {
        guard head < elements.count else { return nil }
        let element = elements[head]
        elements[head] = nil
        head += 1
        if head == elements.count {
            elements.removeAll(keepingCapacity: true)
            head = 0
        } else if head >= 64, head * 2 >= elements.count {
            elements.removeFirst(head)
            head = 0
        }
        return element
    }
}

extension Queue: Sendable where Element: Sendable {}
