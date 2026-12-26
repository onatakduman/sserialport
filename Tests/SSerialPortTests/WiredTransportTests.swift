#if os(macOS)
import Darwin
import Foundation
import os
import Testing
@testable import SSerialPort

/// A pseudo terminal pair. The library opens `path` like a serial port, the test plays the device at the other end.
final class PseudoTerminal: @unchecked Sendable {
    let path: String
    private var device: Int32
    /// Kept open so that the settings survive until the test has looked at them.
    private let port: Int32

    /// `openpty` and `ptsname` use static memory, and tests run in parallel.
    private static let lock = NSLock()

    init() throws {
        var device: Int32 = -1
        var port: Int32 = -1
        let (result, path) = Self.lock.withLock { () -> (Int32, String?) in
            let result = openpty(&device, &port, nil, nil, nil)
            return (result, result == 0 ? String(cString: ptsname(device)) : nil)
        }
        self.path = try #require(path, "openpty returned \(result)")
        self.device = device
        self.port = port
    }

    deinit {
        unplug()
        close(port)
    }

    func send(_ data: Data) {
        data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = write(device, bytes.baseAddress! + offset, bytes.count - offset)
                guard count > 0 else { return }
                offset += count
            }
        }
    }

    /// Blocks until `count` bytes have arrived.
    func receive(_ count: Int) -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count < count {
            let received = read(device, &buffer, min(buffer.count, count - data.count))
            guard received > 0 else { break }
            data.append(contentsOf: buffer[..<received])
        }
        return data
    }

    /// As when the cable is pulled.
    func unplug() {
        if device >= 0 { close(device) }
        device = -1
    }

    /// How often this process has the port open, without the one time by the test itself.
    var openDescriptors: Int {
        var port = stat()
        stat(path, &port)
        let count = (0..<1024).count { descriptor in
            var file = stat()
            return fstat(Int32(descriptor), &file) == 0 && file.st_rdev == port.st_rdev && file.st_mode == port.st_mode
        }
        return count - 1
    }

    var settings: termios {
        var settings = termios()
        tcgetattr(port, &settings)
        return settings
    }
}

@Suite("Wired, over a pseudo terminal", .timeLimit(.minutes(1)))
struct WiredTransportTests {
    /// Opens pseudo terminals, the first time only after `finish` was called, like a driver that takes its time.
    private final class SlowDriver: Sendable {
        let hasStarted = OSAllocatedUnfairLock(initialState: false)
        let descriptors = OSAllocatedUnfairLock<[Int32]>(initialState: [])
        private let mayFinish = DispatchSemaphore(value: 0)

        func makeConnection(path: String) -> SerialConnection {
            SerialConnection(transport: WiredTransport(path: path, settings: SerialSettings()) { path, settings in
                if self.hasStarted.withLock({ hasStarted in defer { hasStarted = true }; return !hasStarted }) {
                    // The limit lets a broken library fail the test instead of blocking it.
                    _ = self.mayFinish.wait(timeout: .now() + 10)
                }
                let descriptor = try SerialPortFile.open(path: path, settings: settings)
                self.descriptors.withLock { $0.append(descriptor) }
                return descriptor
            })
        }

        func finish() { mayFinish.signal() }
    }

    @Test(arguments: [true, false])
    func givingUpWhileTheDriverBlocks(byClosing: Bool) async throws {
        let terminal = try PseudoTerminal()
        let driver = SlowDriver()
        let connection = driver.makeConnection(path: terminal.path)
        let opening = Task { try await connection.open() }
        await expectEventually { driver.hasStarted.withLock { $0 } }

        // Both return although the driver still blocks.
        if byClosing {
            await connection.close()
            await #expect(throws: SerialError.closedWhileOpening) { try await opening.value }
        } else {
            opening.cancel()
            await #expect(throws: CancellationError.self) { try await opening.value }
        }
        #expect(connection.state == .closed)
        #expect(driver.descriptors.withLock { $0.isEmpty })

        // The next attempt waits for the driver, and the late descriptor is not left open.
        let next = Task { try await connection.open() }
        try await Task.sleep(for: .milliseconds(50))
        #expect(connection.state == .opening)
        driver.finish()
        try await next.value
        #expect(driver.descriptors.withLock { $0.count } == 2)
        #expect(terminal.openDescriptors == 1)
        terminal.send("ok".data)
        #expect(try await connection.incoming.bytes(count: 2) == "ok".data)
        await connection.close()
        #expect(terminal.openDescriptors == 0)
    }

    @Test func dataInBothDirections() async throws {
        let terminal = try PseudoTerminal()
        let connection = SerialConnection.wired(path: terminal.path)
        try await connection.open()

        try await connection.write("AT\r\n".data)
        #expect(terminal.receive(4) == "AT\r\n".data)

        terminal.send("OK\r\nREADY\r\n".data)
        var lines = connection.incoming.packets(delimitedBy: "\r\n".data).makeAsyncIterator()
        #expect(try await lines.next() == "OK".data)
        #expect(try await lines.next() == "READY".data)
        await connection.close()
    }

    /// A terminal in its normal mode would change or swallow many of these.
    @Test func allByteValuesPassUnchanged() async throws {
        let terminal = try PseudoTerminal()
        let connection = SerialConnection.wired(path: terminal.path)
        try await connection.open()
        let all = Data(0...255)
        try await connection.write(all)
        #expect(terminal.receive(256) == all)
        terminal.send(all)
        #expect(try await connection.incoming.bytes(count: 256) == all)
        await connection.close()
    }

    @Test func writesLargerThanTheSystemBuffer() async throws {
        let terminal = try PseudoTerminal()
        let connection = SerialConnection.wired(path: terminal.path)
        try await connection.open()
        let data = pattern(200_000)
        async let received = Task.detached { terminal.receive(data.count) }.value
        try await connection.write(data)
        #expect(await received == data)
        await connection.close()
    }

    @Test func writesFromSeveralTasksDoNotMix() async throws {
        let terminal = try PseudoTerminal()
        let connection = SerialConnection.wired(path: terminal.path)
        try await connection.open()
        let size = 5000
        async let received = Task.detached { terminal.receive(4 * size) }.value
        try await withThrowingTaskGroup(of: Void.self) { group in
            for letter in "abcd".utf8 {
                group.addTask { try await connection.write(Data(repeating: letter, count: size)) }
            }
            try await group.waitForAll()
        }
        let blocks = await received
        for start in stride(from: 0, to: 4 * size, by: size) {
            #expect(Set(blocks[start..<start + size]).count == 1)
        }
        await connection.close()
    }

    @Test(arguments: SerialSettings.DataBits.allCases, SerialSettings.Parity.allCases)
    func frameFormat(dataBits: SerialSettings.DataBits, parity: SerialSettings.Parity) async throws {
        for stopBits in SerialSettings.StopBits.allCases {
            let terminal = try PseudoTerminal()
            let connection = SerialConnection.wired(
                path: terminal.path,
                settings: SerialSettings(baudRate: 19_200, dataBits: dataBits, parity: parity, stopBits: stopBits))
            try await connection.open()

            let settings = terminal.settings
            let flags = Int32(truncatingIfNeeded: settings.c_cflag)
            #expect(flags & CSIZE == [5: CS5, 6: CS6, 7: CS7, 8: CS8][dataBits.rawValue])
            #expect((flags & PARENB != 0) == (parity != .none))
            #expect((flags & PARODD != 0) == (parity == .odd))
            #expect((flags & CSTOPB != 0) == (stopBits == .two))
            #expect(settings.c_ispeed == 19_200)
            #expect(settings.c_ospeed == 19_200)
            await connection.close()
        }
    }

    @Test(arguments: SerialSettings.FlowControl.allCases)
    func flowControl(_ flowControl: SerialSettings.FlowControl) async throws {
        let terminal = try PseudoTerminal()
        let connection = SerialConnection.wired(
            path: terminal.path, settings: SerialSettings(flowControl: flowControl))
        try await connection.open()
        let settings = terminal.settings
        #expect((settings.c_cflag & tcflag_t(CRTSCTS) != 0) == (flowControl == .rtsCts))
        #expect((settings.c_iflag & tcflag_t(IXON | IXOFF) != 0) == (flowControl == .xonXoff))
        #expect(settings.c_ospeed == 115_200)
        await connection.close()
    }

    @Test func unplugEndsReaderAndWriter() async throws {
        let terminal = try PseudoTerminal()
        let connection = SerialConnection.wired(path: terminal.path)
        try await connection.open()
        let expected = SerialError.disconnected("\(terminal.path) was removed or closed by the other side")

        terminal.send("last".data)
        var iterator = connection.incoming.makeAsyncIterator()
        #expect(try await iterator.next() == "last".data)
        terminal.unplug()
        await #expect(throws: expected) { _ = try await iterator.next() }
        #expect(connection.state == .closed)
        await #expect(throws: expected) { try await connection.write("x".data) }
        await connection.close()
    }

    @Test func unplugEndsABlockedWrite() async throws {
        let terminal = try PseudoTerminal()
        let connection = SerialConnection.wired(path: terminal.path)
        try await connection.open()
        let writer = Task { try await connection.write(pattern(100_000)) }
        try await Task.sleep(for: .milliseconds(100))
        terminal.unplug()
        await #expect(throws: SerialError.self) { try await writer.value }
    }

    @Test func closeEndsABlockedWrite() async throws {
        let terminal = try PseudoTerminal()
        let connection = SerialConnection.wired(path: terminal.path)
        try await connection.open()
        let writer = Task { try await connection.write(pattern(100_000)) }
        try await Task.sleep(for: .milliseconds(100))
        let start = ContinuousClock.now
        await connection.close()
        #expect(ContinuousClock.now - start < .seconds(5))
        await #expect(throws: SerialError.notOpen) { try await writer.value }
    }

    @Test func cancelledWriteLeavesTheConnectionUsable() async throws {
        let terminal = try PseudoTerminal()
        let connection = SerialConnection.wired(path: terminal.path)
        try await connection.open()
        let writer = Task { try await connection.write(Data(repeating: 1, count: 100_000)) }
        try await Task.sleep(for: .milliseconds(100))
        writer.cancel()
        await #expect(throws: CancellationError.self) { try await writer.value }

        let mark = Data(repeating: 2, count: 10)
        let next = Task { try await connection.write(mark) }
        var received = Data()
        while received.suffix(10) != mark { received += terminal.receive(1) }
        try await next.value
        #expect(received.count < 100_000)
        await connection.close()
    }

    @Test func bytesWrittenBeforeCloseArrive() async throws {
        let terminal = try PseudoTerminal()
        let connection = SerialConnection.wired(path: terminal.path)
        try await connection.open()
        try await connection.write("bye".data)
        async let received = Task.detached { terminal.receive(3) }.value
        await connection.close()
        #expect(await received == "bye".data)
    }

    @Test func reopen() async throws {
        let terminal = try PseudoTerminal()
        let connection = SerialConnection.wired(path: terminal.path)
        for round in ["one", "two", "three"] {
            try await connection.open()
            terminal.send(round.data)
            #expect(try await connection.incoming.bytes(count: round.count) == round.data)
            await connection.close()
        }
    }

    @Test func closingReleasesTheDescriptor() async throws {
        let terminal = try PseudoTerminal()
        #expect(terminal.openDescriptors == 0)
        let connection = SerialConnection.wired(path: terminal.path)
        try await connection.open()
        #expect(terminal.openDescriptors == 1)
        await connection.close()
        #expect(terminal.openDescriptors == 0)
    }

    @Test func openErrorsNameTheirReason() async throws {
        await #expect(throws: SerialError.notFound("/dev/cu.no-such-port")) {
            try await SerialConnection.wired(path: "/dev/cu.no-such-port").open()
        }
        await #expect(throws: SerialError.unsupported("/dev/null is not a serial port")) {
            try await SerialConnection.wired(path: "/dev/null").open()
        }
        let terminal = try PseudoTerminal()
        await #expect(throws: SerialError.unsupportedSetting("0 baud")) {
            try await SerialConnection.wired(path: terminal.path, settings: SerialSettings(baudRate: 0)).open()
        }
    }

    /// Pseudo terminals have no lines and no real speed. The library has to say so instead of ignoring the request.
    @Test func whatAPseudoTerminalCannotDoIsReported() async throws {
        let terminal = try PseudoTerminal()
        let connection = SerialConnection.wired(path: terminal.path)
        try await connection.open()
        let noLines = SerialError.unsupported("this port has no DTR and RTS lines")
        await #expect(throws: noLines) { try await connection.setDTR(true) }
        await #expect(throws: noLines) { try await connection.setRTS(false) }
        await connection.close()

        await #expect(throws: noLines) {
            try await SerialConnection.wired(path: terminal.path, settings: SerialSettings(dtr: false)).open()
        }
        await #expect(throws: SerialError.unsupportedSetting("250000 baud")) {
            try await SerialConnection.wired(path: terminal.path, settings: SerialSettings(baudRate: 250_000)).open()
        }
    }

    @Test func portListIsReadable() throws {
        let ports = try SerialPortFinder.ports()
        #expect(Set(ports.map(\.id)).count == ports.count)
        for port in ports {
            #expect(port.path == "/dev/cu.\(port.name)")
            #expect(FileManager.default.fileExists(atPath: port.path))
        }
    }
}
#endif
