import Foundation
import Network
import os
import Testing
@testable import SSerialPort

/// A bridge on this machine that the test controls.
final class LocalBridge: Sendable {
    let port: UInt16
    private let listener: NWListener
    private let queue = DispatchQueue(label: "LocalBridge")
    private let clients: AsyncStream<NWConnection>

    init() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let (clients, newClient) = AsyncStream<NWConnection>.makeStream()
        self.clients = clients
        let queue = queue
        listener.newConnectionHandler = { client in
            client.start(queue: queue)
            newClient.yield(client)
        }
        let ready = OneShot<Void>()
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: ready.succeed()
            case .failed(let error): ready.resolve(.failure(error))
            default: break
            }
        }
        listener.start(queue: queue)
        try await ready.value()
        port = try #require(listener.port?.rawValue)
    }

    deinit { listener.cancel() }

    func client() async throws -> NWConnection {
        var iterator = clients.makeAsyncIterator()
        return try #require(await iterator.next())
    }
}

/// A port of this machine that refuses connections.
///
/// A cancelled `NWListener` may accept for a moment longer, and a port that is bound without listening does not
/// answer at all. So this takes a free port and closes it before it returns.
func closedPort() throws -> UInt16 {
    let descriptor = socket(AF_INET, SOCK_STREAM, 0)
    try #require(descriptor >= 0)
    defer { close(descriptor) }
    var address = sockaddr_in()
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    address.sin_len = UInt8(length)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    let isBound = withUnsafeMutablePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0
        }
    }
    try #require(isBound)
    return UInt16(bigEndian: address.sin_port)
}

extension NWConnection {
    func sendAll(_ data: Data) async throws {
        let done = OneShot<Void>()
        send(content: data, completion: .contentProcessed { error in
            done.resolve(error.map { .failure($0) } ?? .success(()))
        })
        try await done.value()
    }

    func receiveAll(_ count: Int) async throws -> Data {
        let done = OneShot<Data>()
        receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
            done.resolve(error.map { .failure($0) } ?? .success(data ?? Data()))
        }
        return try await done.value()
    }
}

@Suite("TCP, over a local listener", .timeLimit(.minutes(1)))
struct TCPTransportTests {
    @Test func dataInBothDirections() async throws {
        let bridge = try await LocalBridge()
        let connection = SerialConnection.tcp(host: "127.0.0.1", port: bridge.port)
        try await connection.open()
        let client = try await bridge.client()

        try await connection.write("AT\r\n".data)
        #expect(try await client.receiveAll(4) == "AT\r\n".data)
        try await client.sendAll("OK\r\n".data)
        var lines = connection.incoming.packets(delimitedBy: "\r\n".data).makeAsyncIterator()
        #expect(try await lines.next() == "OK".data)
        await connection.close()
    }

    @Test func largeTransfers() async throws {
        let bridge = try await LocalBridge()
        let connection = SerialConnection.tcp(host: "127.0.0.1", port: bridge.port)
        try await connection.open()
        let client = try await bridge.client()
        let data = pattern(1_000_000)
        async let received = client.receiveAll(data.count)
        try await connection.write(data)
        #expect(try await received == data)
        async let sent: Void = client.sendAll(data)
        #expect(try await connection.incoming.bytes(count: data.count) == data)
        try await sent
        await connection.close()
    }

    @Test func bytesWrittenBeforeCloseArrive() async throws {
        let bridge = try await LocalBridge()
        let connection = SerialConnection.tcp(host: "127.0.0.1", port: bridge.port)
        try await connection.open()
        let client = try await bridge.client()
        let data = pattern(100_000)
        try await connection.write(data)
        await connection.close()
        #expect(try await client.receiveAll(data.count) == data)
    }

    @Test func closedByTheOtherSide() async throws {
        let bridge = try await LocalBridge()
        let connection = SerialConnection.tcp(host: "127.0.0.1", port: bridge.port)
        try await connection.open()
        let client = try await bridge.client()
        try await client.sendAll("last".data)
        client.cancel()

        let lost = SerialError.disconnected("127.0.0.1:\(bridge.port): the other side closed the connection")
        var iterator = connection.incoming.makeAsyncIterator()
        #expect(try await iterator.next() == "last".data)
        await #expect(throws: lost) { _ = try await iterator.next() }
        await #expect(throws: lost) { try await connection.write("x".data) }
        #expect(connection.state == .closed)

        try await connection.open()
        try await connection.write("again".data)
        #expect(try await bridge.client().receiveAll(5) == "again".data)
        await connection.close()
    }

    @Test func refusedConnectionFailsAtOnce() async throws {
        let connection = SerialConnection.tcp(host: "127.0.0.1", port: try closedPort())
        let start = ContinuousClock.now
        let error = await #expect(throws: SerialError.self) { try await connection.open() }
        guard case .connectionFailed = error else {
            Issue.record("unexpected error \(String(describing: error))")
            return
        }
        #expect(ContinuousClock.now - start < .seconds(5))
        #expect(connection.state == .closed)
    }

    /// 192.0.2.1 is reserved for documentation, so nobody answers there.
    @Test func silentHostTimesOut() async throws {
        let connection = SerialConnection.tcp(host: "192.0.2.1", port: 4000, timeout: .milliseconds(300))
        let error = await #expect(throws: SerialError.self) { try await connection.open() }
        guard case .timedOut(let detail) = error else {
            Issue.record("unexpected error \(String(describing: error))")
            return
        }
        #expect(detail.contains("192.0.2.1:4000"))
    }

    @Test func closeDuringOpen() async throws {
        let connection = SerialConnection.tcp(host: "192.0.2.1", port: 4000)
        let opening = Task { try await connection.open() }
        try await Task.sleep(for: .milliseconds(100))
        await connection.close()
        await #expect(throws: SerialError.closedWhileOpening) { try await opening.value }
    }

    @Test func controlLinesAreUnsupported() async throws {
        let bridge = try await LocalBridge()
        let connection = SerialConnection.tcp(host: "127.0.0.1", port: bridge.port)
        try await connection.open()
        await #expect(throws: SerialError.unsupported("this connection has no DTR and RTS lines")) {
            try await connection.setDTR(true)
        }
        await connection.close()
    }
}
