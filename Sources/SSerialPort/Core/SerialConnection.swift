import Foundation
import os

/// A two-way byte connection to a serial device, the same for wired ports, Bluetooth LE and TCP.
///
/// ```swift
/// let connection = SerialConnection.tcp(host: "192.168.1.50", port: 4000)
/// try await connection.open()
/// try await connection.write(Data("AT\r\n".utf8))
/// for try await line in connection.incoming.packets(delimitedBy: Data("\r\n".utf8)) {
///     print(String(decoding: line, as: UTF8.self))
/// }
/// await connection.close()
/// ```
///
/// All methods may be called from any task. A closed or lost connection can be opened again.
public final class SerialConnection: Sendable {
    /// Whether the connection can be used.
    public enum State: Equatable, Sendable {
        /// Not opened yet, closed, or lost.
        case closed
        case opening
        case open
    }

    /// Unread data allowed per reader unless the initializer says otherwise: 8 MiB.
    public static let defaultReceiveBufferLimit = 8 * 1024 * 1024

    /// The longest packet the `packets` functions accept unless told otherwise: 1 MiB.
    public static let defaultMaximumPacketLength = 1024 * 1024

    private enum Phase {
        case closed
        case opening
        case open
        case lost(SerialError)
    }

    private struct Storage {
        var phase = Phase.closed
        /// Counts the calls of `open`, to tell the current one from those that are over.
        var attempt = 0
        var hub: IncomingHub?
        /// Runs `open` of the transport for the current attempt.
        var opening: Task<Void, any Error>?
        /// Closes the transport after the last attempt that ended. The next one starts when it is done.
        var cleanup: Task<Void, Never>?
    }

    private let transport: any SerialTransport
    private let receiveBufferLimit: Int
    private let storage = OSAllocatedUnfairLock(uncheckedState: Storage())

    /// Creates a connection over your own transport.
    ///
    /// For the built-in ones use ``wired(path:settings:)``, ``bluetooth(_:profile:timeout:)`` or
    /// ``tcp(host:port:timeout:)``.
    ///
    /// - Parameter receiveBufferLimit: How many bytes may wait to be read. A reader that falls further behind
    ///   ends with ``SerialError/receiveBufferFull(limit:)``. While nobody reads, the oldest data is dropped.
    public init(
        transport: any SerialTransport,
        receiveBufferLimit: Int = SerialConnection.defaultReceiveBufferLimit
    ) {
        precondition(receiveBufferLimit > 0, "receiveBufferLimit must be positive")
        self.transport = transport
        self.receiveBufferLimit = receiveBufferLimit
    }

    deinit {
        let isInUse = storage.withLockUnchecked { storage in
            switch storage.phase {
            case .opening, .open: true
            case .closed, .lost: false
            }
        }
        if isInUse {
            Task { [transport] in await transport.close() }
        }
    }

    public var state: State {
        storage.withLockUnchecked { storage in
            switch storage.phase {
            case .closed, .lost: .closed
            case .opening: .opening
            case .open: .open
            }
        }
    }

    /// Connects to the device. Returns when data can be sent and received.
    public func open() async throws {
        let hub = IncomingHub(limit: receiveBufferLimit)
        let (attempt, opening) = try storage.withLockUnchecked { storage in
            switch storage.phase {
            case .opening, .open: throw SerialError.alreadyOpen
            case .closed, .lost: break
            }
            storage.phase = .opening
            storage.attempt += 1
            storage.hub = hub
            let opening = openTransport(attempt: storage.attempt, hub: hub, after: storage.cleanup)
            storage.opening = opening
            return (storage.attempt, opening)
        }

        let result = await withTaskCancellationHandler { await opening.result } onCancel: { opening.cancel() }

        // A caller that was cancelled as well gets the error for that.
        let closed: any Error = Task.isCancelled ? CancellationError() : SerialError.closedWhileOpening
        let (failure, cleanup) = storage.withLockUnchecked { storage -> ((any Error)?, Task<Void, Never>?) in
            guard storage.attempt == attempt else { return (closed, nil) }
            switch (storage.phase, result) {
            case (.opening, .success):
                storage.phase = .open
                return (nil, nil)
            case (.opening, .failure(let error)):
                storage.phase = .closed
                return (error, nil)
            case (.lost, .failure(let error)):
                return (error, nil)
            case (.lost(let error), .success):
                return (error, storage.cleanup)
            case (.closed, _), (.open, _):
                return (closed, storage.cleanup)
            }
        }
        guard let failure else { return }
        hub.finish(failure)
        await cleanup?.value
        throw failure
    }

    /// A task of its own, so that ``close()`` can cancel it.
    private func openTransport(
        attempt: Int, hub: IncomingHub, after cleanup: Task<Void, Never>?
    ) -> Task<Void, any Error> {
        let events: @Sendable (SerialTransportEvent) -> Void = { [weak self] event in
            switch event {
            case .received(let data):
                hub.receive(data)
            case .disconnected(let error):
                hub.finish(error)
                self?.connectionLost(attempt: attempt, error: error)
            }
        }
        return Task { [transport] in
            await cleanup?.value
            try Task.checkCancellation()
            try await transport.open(events: events)
        }
    }

    /// Closes the transport as soon as its `open` is over, if that succeeded.
    private func closeTransport(_ storage: inout Storage) {
        storage.cleanup = Task { [transport, opening = storage.opening] in
            guard case .success = await opening?.result else { return }
            await transport.close()
        }
    }

    private func connectionLost(attempt: Int, error: SerialError) {
        storage.withLockUnchecked { storage in
            guard storage.attempt == attempt else { return }
            switch storage.phase {
            case .opening, .open:
                storage.phase = .lost(error)
                closeTransport(&storage)
            case .closed, .lost:
                break
            }
        }
    }

    /// Disconnects and releases the device. Readers of ``incoming`` end normally after the data they have
    /// not read yet. Closing twice does nothing, and closing while the connection opens makes
    /// ``open()`` throw ``SerialError/closedWhileOpening``.
    public func close() async {
        let (cleanup, hub) = storage.withLockUnchecked { storage -> (Task<Void, Never>?, IncomingHub?) in
            switch storage.phase {
            case .closed:
                return (storage.cleanup, nil)
            case .lost:
                storage.phase = .closed
                return (storage.cleanup, nil)
            case .opening, .open:
                storage.phase = .closed
                storage.opening?.cancel()
                closeTransport(&storage)
                return (storage.cleanup, storage.hub)
            }
        }
        hub?.finish(nil)
        await cleanup?.value
    }

    /// Sends bytes to the device.
    ///
    /// The call returns when the system has taken all bytes over, which may be before the device has them.
    /// Several writes at once do not mix: the bytes of one call stay together. If the call throws or is
    /// cancelled, some of the bytes may already be on their way.
    public func write(_ data: Data) async throws {
        try requireOpen()
        guard !data.isEmpty else { return }
        try await transport.write(data)
    }

    /// Switches the DTR line. Works on wired ports only.
    public func setDTR(_ isOn: Bool) async throws {
        try requireOpen()
        try await transport.setControlLines(dtr: isOn, rts: nil)
    }

    /// Switches the RTS line. Works on wired ports only.
    public func setRTS(_ isOn: Bool) async throws {
        try requireOpen()
        try await transport.setControlLines(dtr: nil, rts: isOn)
    }

    private func requireOpen() throws {
        try storage.withLockUnchecked { storage in
            switch storage.phase {
            case .open: return
            case .lost(let error): throw error
            case .closed, .opening: throw SerialError.notOpen
            }
        }
    }

    /// The bytes that arrive, in chunks as the system delivers them. Chunk borders mean nothing: use
    /// the `packets` functions to get whole messages.
    ///
    /// Call ``open()`` first; before that the loop throws ``SerialError/notOpen``. The loop ends normally after
    /// ``close()`` and throws ``SerialError/disconnected(_:)`` when the device is gone.
    ///
    /// Data that arrives while nobody reads waits for the next reader, so nothing is lost between `open()`
    /// and the start of the loop. With several loops at once, each one gets everything that arrives after it started.
    public var incoming: IncomingData {
        IncomingData(connection: self)
    }

    fileprivate var currentHub: IncomingHub? {
        storage.withLockUnchecked { $0.hub }
    }
}

/// The bytes received by a ``SerialConnection``. See ``SerialConnection/incoming``.
public struct IncomingData: AsyncSequence, Sendable {
    public typealias Element = Data

    fileprivate let connection: SerialConnection

    public func makeAsyncIterator() -> Iterator {
        Iterator(listener: connection.currentHub.map { Listener(hub: $0, connection: connection) })
    }

    public struct Iterator: AsyncIteratorProtocol {
        fileprivate let listener: Listener?
        private var isFinished = false

        fileprivate init(listener: Listener?) {
            self.listener = listener
        }

        public mutating func next() async throws -> Data? {
            guard !isFinished else { return nil }
            guard let listener else {
                isFinished = true
                throw SerialError.notOpen
            }
            do {
                let chunk = try await listener.hub.next(for: listener.id)
                isFinished = chunk == nil
                return chunk
            } catch {
                isFinished = !(error is CancellationError)
                throw error
            }
        }
    }

    /// Keeps a place in the hub until the loop ends, and keeps the connection alive that long.
    fileprivate final class Listener: Sendable {
        let hub: IncomingHub
        let id: Int
        private let connection: SerialConnection

        init(hub: IncomingHub, connection: SerialConnection) {
            self.hub = hub
            self.connection = connection
            id = hub.addListener()
        }

        deinit {
            hub.removeListener(id)
        }
    }
}
