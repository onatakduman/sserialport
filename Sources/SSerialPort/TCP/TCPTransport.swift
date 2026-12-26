import Foundation
import Network
import os

extension SerialConnection {
    /// A connection to a serial device behind a network bridge, such as ser2net or an ESP32 or ESP8266 in
    /// transparent mode.
    ///
    /// The bridge has to pass raw bytes. Telnet and RFC 2217 are not supported, so baud rate and control lines
    /// are set on the bridge.
    ///
    /// On iOS and iPadOS, and on macOS 15 or later, the first connection to a local device asks the user for
    /// access to the local network. Put an `NSLocalNetworkUsageDescription` into the Info.plist of your app.
    ///
    /// - Parameters:
    ///   - host: A name or an IP address.
    ///   - timeout: How long ``open()`` waits for the bridge.
    public static func tcp(host: String, port: UInt16, timeout: Duration = .seconds(10)) -> SerialConnection {
        SerialConnection(transport: TCPTransport(host: host, port: port, timeout: timeout))
    }
}

final class TCPTransport: SerialTransport {
    private let host: String
    private let port: UInt16
    private let timeout: Duration
    private let session = OSAllocatedUnfairLock<TCPSession?>(initialState: nil)

    init(host: String, port: UInt16, timeout: Duration) {
        self.host = host
        self.port = port
        self.timeout = timeout
    }

    func open(events: @escaping @Sendable (SerialTransportEvent) -> Void) async throws {
        let opened = TCPSession(host: host, port: port, events: events)
        session.withLock { $0 = opened }
        do {
            try await opened.open(timeout: timeout)
        } catch {
            await opened.close()
            throw error
        }
    }

    func write(_ data: Data) async throws {
        guard let session = session.withLock({ $0 }) else { throw SerialError.notOpen }
        try await session.write(data)
    }

    func close() async {
        let session = session.withLock { session in
            defer { session = nil }
            return session
        }
        await session?.close()
    }
}

/// One opening of a TCP connection. All callbacks of the connection arrive on `queue`.
private final class TCPSession: Sendable {
    private struct State {
        var isEnding = false
        var lostReason: SerialError?
        var connectProblem: String?
        var isReleased = false
        var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    }

    private let name: String
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "SSerialPort.TCPSession", qos: .userInitiated)
    private let events: @Sendable (SerialTransportEvent) -> Void
    private let opened = OneShot<Void>()
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    init(host: String, port: UInt16, events: @escaping @Sendable (SerialTransportEvent) -> Void) {
        name = "\(host):\(port)"
        self.events = events
        let options = NWProtocolTCP.Options()
        // Serial data is often a few bytes at a time. Send them at once.
        options.noDelay = true
        // Without keepalive, a bridge that lost power looks like one that has nothing to say.
        options.enableKeepalive = true
        options.keepaliveIdle = 10
        options.keepaliveInterval = 5
        options.keepaliveCount = 3
        connection = NWConnection(
            host: NWEndpoint.Host(host), port: NWEndpoint.Port(integerLiteral: port),
            using: NWParameters(tls: nil, tcp: options))
    }

    func open(timeout: Duration) async throws {
        connection.stateUpdateHandler = { [weak self] in self?.connectionChanged(to: $0) }
        connection.start(queue: queue)
        try await opened.value(timeout: timeout) { [name, state] in
            let problem = state.withLockUnchecked { $0.connectProblem }
            return .timedOut("no answer from \(name)" + (problem.map { " (\($0))" } ?? ""))
        }
    }

    private func connectionChanged(to newState: NWConnection.State) {
        switch newState {
        case .ready:
            if opened.succeed() { receive() }
        case .waiting(let error):
            // The system retries by itself, for example while the user is asked for access to the local network.
            // Only a refusal is final.
            state.withLockUnchecked { $0.connectProblem = error.localizedDescription }
            if case .posix(.ECONNREFUSED) = error { fail(error.localizedDescription) }
        case .failed(let error):
            fail(error.localizedDescription)
        case .cancelled:
            released()
        case .setup, .preparing:
            break
        @unknown default:
            break
        }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, !state.withLockUnchecked({ $0.isEnding }) else { return }
            if let data, !data.isEmpty { events(.received(data)) }
            if let error {
                fail(error.localizedDescription)
            } else if isComplete {
                fail("the other side closed the connection")
            } else {
                receive()
            }
        }
    }

    func write(_ data: Data) async throws {
        let done = OneShot<Void>()
        connection.send(content: data, completion: .contentProcessed { [state] error in
            guard let error else {
                done.succeed()
                return
            }
            let (isEnding, reason) = state.withLockUnchecked { ($0.isEnding, $0.lostReason) }
            done.resolve(.failure(reason ?? (isEnding ? .notOpen : .disconnected(error.localizedDescription))))
        })
        try await done.value()
    }

    private func fail(_ detail: String) {
        if opened.resolve(.failure(SerialError.connectionFailed("\(name): \(detail)"))) { return }
        let reason = SerialError.disconnected("\(name): \(detail)")
        guard beginEnding(reason: reason) else { return }
        events(.disconnected(reason))
        connection.cancel()
    }

    func close() async {
        opened.resolve(.failure(SerialError.closedWhileOpening))
        if beginEnding(reason: nil) { connection.cancel() }
        await withCheckedContinuation { continuation in
            let isReleased = state.withLockUnchecked { state in
                if !state.isReleased { state.releaseWaiters.append(continuation) }
                return state.isReleased
            }
            if isReleased { continuation.resume() }
        }
    }

    private func beginEnding(reason: SerialError?) -> Bool {
        state.withLockUnchecked { state in
            guard !state.isEnding else { return false }
            state.isEnding = true
            state.lostReason = reason
            return true
        }
    }

    private func released() {
        let waiters = state.withLockUnchecked { state in
            state.isReleased = true
            defer { state.releaseWaiters = [] }
            return state.releaseWaiters
        }
        for waiter in waiters { waiter.resume() }
    }
}
