import Foundation
import os
import Testing
@testable import SSerialPort

@Suite("Connection", .timeLimit(.minutes(1)))
struct SerialConnectionTests {
    let transport = FakeTransport()

    @Test func useBeforeOpenThrows() async throws {
        let connection = SerialConnection(transport: transport)
        #expect(connection.state == .closed)
        await #expect(throws: SerialError.notOpen) { try await connection.write(Data([1])) }
        await #expect(throws: SerialError.notOpen) { try await connection.setDTR(true) }
        await #expect(throws: SerialError.notOpen) { _ = try await connection.incoming.collect() }
    }

    @Test func openTwiceThrows() async throws {
        let connection = SerialConnection(transport: transport)
        try await connection.open()
        #expect(connection.state == .open)
        await #expect(throws: SerialError.alreadyOpen) { try await connection.open() }
        #expect(connection.state == .open)
    }

    @Test func failedOpenCanBeRepeated() async throws {
        let connection = SerialConnection(transport: transport)
        transport.state.withLockUnchecked { $0.openError = .busy("port") }
        await #expect(throws: SerialError.busy("port")) { try await connection.open() }
        #expect(connection.state == .closed)
        transport.state.withLockUnchecked { $0.openError = nil }
        try await connection.open()
        #expect(connection.state == .open)
    }

    @Test func dataBeforeTheLoopIsKept() async throws {
        let connection = SerialConnection(transport: transport)
        try await connection.open()
        transport.send(.received("early ".data))
        transport.send(.received("bird".data))
        #expect(try await connection.incoming.bytes(count: 10) == "early bird".data)
    }

    @Test func dataBetweenTwoLoopsIsKept() async throws {
        let connection = SerialConnection(transport: transport)
        try await connection.open()
        for text in ["1", "2", "3"] { transport.send(.received(text.data)) }
        #expect(try await connection.incoming.bytes(count: 1) == "1".data)
        transport.send(.received("4".data))
        #expect(try await connection.incoming.bytes(count: 3) == "234".data)
    }

    @Test func everyReaderGetsAllData() async throws {
        let connection = SerialConnection(transport: transport)
        try await connection.open()
        let first = connection.incoming.makeAsyncIterator()
        let second = connection.incoming.makeAsyncIterator()
        transport.send(.received("both".data))
        for var iterator in [first, second] {
            #expect(try await iterator.next() == "both".data)
        }
    }

    @Test func closeEndsReadersAfterTheirData() async throws {
        let connection = SerialConnection(transport: transport)
        try await connection.open()
        transport.send(.received("last".data))
        await connection.close()
        #expect(connection.state == .closed)
        #expect(try await connection.incoming.collect() == ["last".data])
        await #expect(throws: SerialError.notOpen) { try await connection.write(Data([1])) }
        await connection.close()
        #expect(transport.closeCount == 1)
    }

    @Test func closeWakesAWaitingReader() async throws {
        let connection = SerialConnection(transport: transport)
        try await connection.open()
        let reader = Task { try await connection.incoming.collect() }
        try await Task.sleep(for: .milliseconds(50))
        await connection.close()
        #expect(try await reader.value.isEmpty)
    }

    @Test func lostConnectionReachesReaderAndWriter() async throws {
        let connection = SerialConnection(transport: transport)
        try await connection.open()
        let lost = SerialError.disconnected("cable pulled")
        transport.send(.received("last".data))
        transport.send(.disconnected(lost))
        #expect(connection.state == .closed)

        var iterator = connection.incoming.makeAsyncIterator()
        #expect(try await iterator.next() == "last".data)
        await #expect(throws: lost) { _ = try await iterator.next() }
        #expect(try await iterator.next() == nil)
        await #expect(throws: lost) { try await connection.write(Data([1])) }
        await expectEventually { transport.closeCount == 1 }
    }

    @Test func reopenAfterLossStartsFresh() async throws {
        let connection = SerialConnection(transport: transport)
        try await connection.open()
        transport.send(.received("old".data))
        transport.send(.disconnected(.disconnected("test")))
        try await connection.open()
        transport.send(.received("new".data))
        #expect(try await connection.incoming.bytes(count: 3) == "new".data)
        try await connection.write("x".data)
        #expect(transport.openCount == 2)
        #expect(transport.closeCount == 1)
    }

    @Test func closeDuringOpen() async throws {
        let connection = SerialConnection(transport: transport)
        transport.state.withLockUnchecked { $0.openHold = OneShot() }
        let opening = Task { try await connection.open() }
        await expectEventually { transport.openCount == 1 }
        #expect(connection.state == .opening)
        await connection.close()
        await #expect(throws: SerialError.closedWhileOpening) { try await opening.value }
        #expect(connection.state == .closed)

        transport.state.withLockUnchecked { $0.openHold = nil }
        try await connection.open()
        #expect(connection.state == .open)
    }

    /// Notices calls that overlap, and gives them many chances to.
    private final class StrictTransport: SerialTransport {
        struct State {
            var isBusy = false
            var isOpen = false
            var overlaps = 0
        }

        let state = OSAllocatedUnfairLock(initialState: State())

        private func alone(_ operation: () async throws -> Bool) async rethrows {
            state.withLock { state in
                if state.isBusy { state.overlaps += 1 }
                state.isBusy = true
            }
            defer { state.withLock { $0.isBusy = false } }
            let isOpen = try await operation()
            state.withLock { $0.isOpen = isOpen }
        }

        func open(events: @escaping @Sendable (SerialTransportEvent) -> Void) async throws {
            try await alone {
                for _ in 0..<Int.random(in: 0...3) {
                    try Task.checkCancellation()
                    await Task.yield()
                }
                return true
            }
        }

        func close() async {
            await alone {
                await Task.yield()
                return false
            }
        }

        func write(_ data: Data) async throws {}
    }

    @Test func closeReleasesTheDeviceAtAnyMomentOfOpening() async throws {
        let transport = StrictTransport()
        let connection = SerialConnection(transport: transport)
        var stillOpen = 0
        for _ in 0..<2000 {
            let opening = Task { try await connection.open() }
            while connection.state == .closed { await Task.yield() }
            for _ in 0..<Int.random(in: 0...4) { await Task.yield() }
            await connection.close()
            if transport.state.withLock({ $0.isOpen }) { stillOpen += 1 }
            _ = await opening.result
        }
        #expect(stillOpen == 0)
        #expect(transport.state.withLock { $0.overlaps } == 0)
        #expect(connection.state == .closed)
    }

    @Test func lossDuringOpenKeepsTheReason() async throws {
        let connection = SerialConnection(transport: transport)
        transport.state.withLockUnchecked { $0.openHold = OneShot() }
        let opening = Task { try await connection.open() }
        await expectEventually { transport.openCount == 1 }
        transport.send(.disconnected(.disconnected("cable")))
        transport.state.withLockUnchecked { $0.openHold }?.resolve(.failure(SerialError.connectionFailed("cable")))
        await #expect(throws: SerialError.connectionFailed("cable")) { try await opening.value }
        #expect(connection.state == .closed)
    }

    @Test func cancelledOpen() async throws {
        let connection = SerialConnection(transport: transport)
        transport.state.withLockUnchecked { $0.openHold = OneShot() }
        let opening = Task { try await connection.open() }
        await expectEventually { transport.openCount == 1 }
        opening.cancel()
        await #expect(throws: CancellationError.self) { try await opening.value }
        #expect(connection.state == .closed)
    }

    @Test func cancelledOpenStaysCancelledWhenClosed() async throws {
        let connection = SerialConnection(transport: transport)
        for round in 1...100 {
            transport.state.withLockUnchecked { $0.openHold = OneShot() }
            let opening = Task { try await connection.open() }
            await expectEventually { transport.openCount == round }
            opening.cancel()
            await connection.close()
            await #expect(throws: CancellationError.self) { try await opening.value }
        }
    }

    @Test func cancelledReaderLosesNothing() async throws {
        let connection = SerialConnection(transport: transport)
        try await connection.open()
        let reader = Task { try await connection.incoming.collect() }
        try await Task.sleep(for: .milliseconds(50))
        reader.cancel()
        await #expect(throws: CancellationError.self) { try await reader.value }
        transport.send(.received("still here".data))
        #expect(try await connection.incoming.bytes(count: 10) == "still here".data)
    }

    @Test func slowReaderFailsAloneAndClearly() async throws {
        let connection = SerialConnection(transport: transport, receiveBufferLimit: 100)
        try await connection.open()
        var slow = connection.incoming.makeAsyncIterator()
        var quick = connection.incoming.makeAsyncIterator()
        for index in 0..<4 {
            transport.send(.received(pattern(40, seed: index)))
            #expect(try await quick.next() == pattern(40, seed: index))
        }
        await #expect(throws: SerialError.receiveBufferFull(limit: 100)) { _ = try await slow.next() }
    }

    @Test func withoutReaderOnlyTheNewestDataStays() async throws {
        let connection = SerialConnection(transport: transport, receiveBufferLimit: 100)
        try await connection.open()
        for index in 0..<5 { transport.send(.received(pattern(40, seed: index))) }
        #expect(connection.state == .open)
        #expect(try await connection.incoming.bytes(count: 80) == pattern(40, seed: 3) + pattern(40, seed: 4))
    }

    @Test func controlLinesAreUnsupportedByDefault() async throws {
        let connection = SerialConnection(transport: transport)
        try await connection.open()
        await #expect(throws: SerialError.unsupported("this connection has no DTR and RTS lines")) {
            try await connection.setRTS(true)
        }
    }

    @Test func forgottenConnectionIsClosed() async throws {
        do {
            let connection = SerialConnection(transport: transport)
            try await connection.open()
        }
        await expectEventually { transport.closeCount == 1 }
    }

    @Test func gateServesInOrderAndSkipsCancelled() async throws {
        let gate = AsyncGate()
        let order = OSAllocatedUnfairLock(initialState: [Int]())
        let hold = OneShot<Void>()
        let first = Task { try await gate.run { try await hold.value() } }
        try await Task.sleep(for: .milliseconds(30))
        var tasks: [Task<Void, any Error>] = []
        for index in 0..<4 {
            tasks.append(Task { try await gate.run { order.withLock { $0.append(index) } } })
            try await Task.sleep(for: .milliseconds(30))
        }
        tasks[1].cancel()
        await #expect(throws: CancellationError.self) { try await tasks[1].value }
        hold.succeed()
        try await first.value
        for index in [0, 2, 3] { try await tasks[index].value }
        #expect(order.withLock { $0 } == [0, 2, 3])
    }

    @Test func everyErrorHasAText() {
        let errors: [SerialError] = [
            .notOpen, .alreadyOpen, .busy("x"), .bluetoothUnavailable(.poweredOff), .system(operation: "x", code: 1),
        ]
        for error in errors { #expect((error as any Error).localizedDescription == error.errorDescription) }
    }
}
