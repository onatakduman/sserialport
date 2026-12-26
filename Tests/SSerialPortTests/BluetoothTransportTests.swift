import Foundation
import os
import Testing
@testable import SSerialPort

/// Plays the radio and the device. By default everything works and the device answers at once.
final class FakeBluetoothLink: BluetoothLink {
    struct State {
        var events: (@Sendable (BluetoothLinkEvent) -> Void)?
        var radio: BluetoothLinkEvent? = .radioReady
        var connect: BluetoothLinkEvent? = .connected
        var service: BluetoothLinkEvent? = .service(isFound: true)
        var characteristics: BluetoothLinkEvent? = .characteristics(write: [.withoutResponse], notifySupported: true)
        var subscribe: BluetoothLinkEvent? = .subscribed(error: nil)
        var maximumWriteLength = 20
        var answersWrites = true
        /// How many writes without response fit until the radio is busy.
        var freeSlots = Int.max
        var written: [Data] = []
        var disconnectCount = 0
    }

    let state = OSAllocatedUnfairLock(uncheckedState: State())

    func set(_ change: @Sendable (inout State) -> Void) { state.withLockUnchecked { change(&$0) } }
    var written: [Data] { state.withLockUnchecked { $0.written } }

    func send(_ event: BluetoothLinkEvent?) {
        guard let event else { return }
        state.withLockUnchecked { $0.events }?(event)
    }

    func start(events: @escaping @Sendable (BluetoothLinkEvent) -> Void) {
        state.withLockUnchecked { $0.events = events }
        send(state.withLockUnchecked { $0.radio })
    }
    func connect() { send(state.withLockUnchecked { $0.connect }) }
    func discoverService() { send(state.withLockUnchecked { $0.service }) }
    func discoverCharacteristics() { send(state.withLockUnchecked { $0.characteristics }) }
    func subscribe() { send(state.withLockUnchecked { $0.subscribe }) }
    func maximumWriteLength() -> Int { state.withLockUnchecked { $0.maximumWriteLength } }

    func writeWithResponse(_ data: Data) {
        let answers = state.withLockUnchecked { state in
            state.written.append(data)
            return state.answersWrites
        }
        if answers { send(.writeCompleted(error: nil)) }
    }

    func writeWithoutResponse(_ data: Data) -> Bool {
        state.withLockUnchecked { state in
            guard state.freeSlots > 0 else { return false }
            state.freeSlots -= 1
            state.written.append(data)
            return true
        }
    }

    func disconnect() async {
        state.withLockUnchecked { state in
            state.disconnectCount += 1
            state.events = nil
        }
    }
}

@Suite("Bluetooth, over a simulated radio", .timeLimit(.minutes(1)))
struct BluetoothTransportTests {
    let link = FakeBluetoothLink()
    let deviceID = UUID()

    func makeConnection(timeout: Duration = .seconds(30)) -> SerialConnection {
        SerialConnection(transport: BluetoothTransport(
            deviceID: deviceID, profile: .nordicUART, timeout: timeout, makeLink: { [link] in link }))
    }

    @Test func dataInBothDirections() async throws {
        let connection = makeConnection()
        try await connection.open()
        try await connection.write("AT\r\n".data)
        #expect(link.written == ["AT\r\n".data])
        link.send(.received("OK\r".data))
        link.send(.received("\n".data))
        var lines = connection.incoming.packets(delimitedBy: "\r\n".data).makeAsyncIterator()
        #expect(try await lines.next() == "OK".data)
        await connection.close()
        #expect(link.state.withLockUnchecked { $0.disconnectCount } == 1)
    }

    @Test(arguments: [20, 182, 244, 512], [
        BluetoothLinkEvent.WriteSupport.withResponse, .withoutResponse, [.withResponse, .withoutResponse],
    ])
    func writesAreSplitToTheNegotiatedSize(size: Int, support: BluetoothLinkEvent.WriteSupport) async throws {
        link.set {
            $0.maximumWriteLength = size
            $0.characteristics = .characteristics(write: support, notifySupported: true)
        }
        let connection = makeConnection()
        try await connection.open()
        let data = pattern(1000)
        try await connection.write(data)
        #expect(link.written.dropLast().allSatisfy { $0.count == size })
        #expect(link.written.count == (1000 + size - 1) / size)
        #expect(Data(link.written.joined()) == data)
    }

    @Test func busyRadioPausesTheWrite() async throws {
        link.set { $0.freeSlots = 2 }
        let connection = makeConnection()
        try await connection.open()
        let data = pattern(100)
        let writer = Task { try await connection.write(data) }
        await expectEventually { link.written.count == 2 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(link.written.count == 2)
        link.set { $0.freeSlots = 3 }
        link.send(.readyToWrite)
        try await writer.value
        #expect(Data(link.written.joined()) == data)
    }

    @Test func oneWriteWaitsForTheAnswerToTheLast() async throws {
        link.set {
            $0.characteristics = .characteristics(write: .withResponse, notifySupported: true)
            $0.answersWrites = false
        }
        let connection = makeConnection()
        try await connection.open()
        let writer = Task { try await connection.write(pattern(40)) }
        await expectEventually { link.written.count == 1 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(link.written.count == 1)
        link.send(.writeCompleted(error: nil))
        await expectEventually { link.written.count == 2 }
        link.send(.writeCompleted(error: "rejected"))
        await #expect(throws: SerialError.writeFailed("rejected")) { try await writer.value }
        #expect(connection.state == .open)
    }

    @Test func lateAnswerToACancelledWriteIsNotTakenForTheNext() async throws {
        link.set {
            $0.characteristics = .characteristics(write: .withResponse, notifySupported: true)
            $0.answersWrites = false
        }
        let connection = makeConnection()
        try await connection.open()
        let first = Task { try await connection.write("1".data) }
        await expectEventually { link.written.count == 1 }
        first.cancel()
        await #expect(throws: CancellationError.self) { try await first.value }

        let second = Task { try await connection.write("2".data) }
        await expectEventually { link.written.count == 2 }
        link.send(.writeCompleted(error: nil))
        link.send(.writeCompleted(error: "belongs to the second"))
        await #expect(throws: SerialError.writeFailed("belongs to the second")) { try await second.value }
    }

    @Test func writesFromSeveralTasksDoNotMix() async throws {
        link.set { $0.characteristics = .characteristics(write: .withResponse, notifySupported: true) }
        let connection = makeConnection()
        try await connection.open()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for letter in "abcdefgh".utf8 {
                group.addTask { try await connection.write(Data(repeating: letter, count: 200)) }
            }
            try await group.waitForAll()
        }
        let bytes = Data(link.written.joined())
        #expect(bytes.count == 1600)
        for start in stride(from: 0, to: 1600, by: 200) {
            #expect(Set(bytes[start..<start + 200]).count == 1)
        }
    }

    @Test func openFailuresNameTheirReason() async throws {
        let cases: [(change: @Sendable (inout FakeBluetoothLink.State) -> Void, error: SerialError)] = [
            ({ $0.radio = .radioUnavailable(.poweredOff) }, .bluetoothUnavailable(.poweredOff)),
            ({ $0.radio = .radioUnavailable(.unauthorized) }, .bluetoothUnavailable(.unauthorized)),
            ({ $0.connect = .deviceUnknown }, .notFound("Bluetooth device \(deviceID)")),
            ({ $0.connect = .connectFailed("no") }, .connectionFailed("no")),
            ({ $0.service = .service(isFound: false) },
             .incompatibleDevice("it has no service 6E400001-B5A3-F393-E0A9-E50E24DCCA9E")),
            ({ $0.service = .disconnected("out of range") }, .connectionFailed("out of range")),
            ({ $0.characteristics = .characteristics(write: nil, notifySupported: true) },
             .incompatibleDevice("it has no characteristic 6E400002-B5A3-F393-E0A9-E50E24DCCA9E")),
            ({ $0.characteristics = .characteristics(write: .withResponse, notifySupported: nil) },
             .incompatibleDevice("it has no characteristic 6E400003-B5A3-F393-E0A9-E50E24DCCA9E")),
            ({ $0.characteristics = .characteristics(write: [], notifySupported: true) },
             .incompatibleDevice("characteristic 6E400002-B5A3-F393-E0A9-E50E24DCCA9E cannot be written")),
            ({ $0.characteristics = .characteristics(write: .withResponse, notifySupported: false) },
             .incompatibleDevice("characteristic 6E400003-B5A3-F393-E0A9-E50E24DCCA9E sends no notifications")),
            ({ $0.subscribe = .subscribed(error: "refused") }, .connectionFailed("subscribing to notifications failed, refused")),
        ]
        for (change, error) in cases {
            let link = FakeBluetoothLink()
            link.set(change)
            let connection = SerialConnection(transport: BluetoothTransport(
                deviceID: deviceID, profile: .nordicUART, timeout: .seconds(30), makeLink: { link }))
            await #expect(throws: error) { try await connection.open() }
            #expect(connection.state == .closed)
            #expect(link.state.withLockUnchecked { $0.disconnectCount } == 1)
        }
    }

    @Test func timeoutNamesTheStep() async throws {
        link.set { $0.connect = nil }
        let connection = makeConnection(timeout: .milliseconds(100))
        await #expect(throws: SerialError.timedOut("connecting")) { try await connection.open() }
        #expect(link.state.withLockUnchecked { $0.disconnectCount } == 1)
    }

    @Test func radioThatIsNotReadyYet() async throws {
        link.set { $0.radio = .radioReset }
        let connection = makeConnection()
        let opening = Task { try await connection.open() }
        await expectEventually { link.state.withLockUnchecked { $0.events != nil } }
        link.send(.radioReady)
        try await opening.value
        #expect(connection.state == .open)
    }

    @Test func deviceOutOfRange() async throws {
        link.set { $0.freeSlots = 0 }
        let connection = makeConnection()
        try await connection.open()
        let writer = Task { try await connection.write("stuck".data) }
        try await Task.sleep(for: .milliseconds(50))
        link.send(.received("last".data))
        link.send(.disconnected("timeout"))

        let lost = SerialError.disconnected("timeout")
        await #expect(throws: lost) { try await writer.value }
        var iterator = connection.incoming.makeAsyncIterator()
        #expect(try await iterator.next() == "last".data)
        await #expect(throws: lost) { _ = try await iterator.next() }
    }

    @Test func bluetoothSwitchedOffWhileOpen() async throws {
        let connection = makeConnection()
        try await connection.open()
        link.send(.radioUnavailable(.poweredOff))
        await #expect(throws: SerialError.bluetoothUnavailable(.poweredOff)) {
            _ = try await connection.incoming.collect()
        }
    }

    @Test func closeEndsABlockedWrite() async throws {
        link.set { $0.freeSlots = 0 }
        let connection = makeConnection()
        try await connection.open()
        let writer = Task { try await connection.write("stuck".data) }
        try await Task.sleep(for: .milliseconds(50))
        await connection.close()
        await #expect(throws: SerialError.notOpen) { try await writer.value }
    }
}

@Suite("Bluetooth profiles and scanning", .timeLimit(.minutes(1)))
struct BluetoothScannerTests {
    final class FakeScanRadio: BluetoothScanRadio {
        let events: [BluetoothScanEvent]
        let started = OSAllocatedUnfairLock(initialState: [[String]?]())
        let stopCount = OSAllocatedUnfairLock(initialState: 0)

        init(events: [BluetoothScanEvent]) { self.events = events }

        func start(services: [String]?, events: @escaping @Sendable (BluetoothScanEvent) -> Void) {
            started.withLock { $0.append(services) }
            for event in self.events { events(event) }
        }
        func stop() { stopCount.withLock { $0 += 1 } }
    }

    func advertisement(_ name: String, services: [String]) -> BluetoothScanEvent {
        .found(BluetoothAdvertisement(id: UUID(), name: name, signalStrength: -50, services: services))
    }

    @Test func shortUUIDsAreExpanded() throws {
        let profile = try BluetoothSerialProfile(service: "ffe0", writeCharacteristic: "FFE1", notifyCharacteristic: "0000ffe1")
        #expect(profile == .hm10)
    }

    @Test(arguments: ["", "FFE", "FFEG", "６Ｅ４０", "6E400001-B5A3-F393-E0A9", "6E400001B5A3F393E0A9E50E24DCCA9E"])
    func malformedUUIDsAreRefused(text: String) {
        #expect(throws: SerialError.invalidUUID(text)) {
            try BluetoothSerialProfile(service: text, writeCharacteristic: "FFE1", notifyCharacteristic: "FFE1")
        }
    }

    @Test func devicesCarryTheirProfile() async throws {
        let radio = FakeScanRadio(events: [
            advertisement("Nordic", services: [BluetoothSerialProfile.nordicUART.service]),
            advertisement("HM-10", services: ["0000180A-0000-1000-8000-00805F9B34FB", BluetoothSerialProfile.hm10.service]),
            advertisement("Lamp", services: []),
        ])
        let scanner = BluetoothSerialScanner(profiles: [.nordicUART, .hm10], makeRadio: { radio })
        var devices: [BluetoothSerialDevice] = []
        for try await device in scanner.devices(includingOthers: true) {
            devices.append(device)
            if devices.count == 3 { break }
        }
        #expect(devices.map(\.name) == ["Nordic", "HM-10", "Lamp"])
        #expect(devices.map(\.profile) == [.nordicUART, .hm10, nil])
        #expect(radio.started.withLock { $0 } == [nil])
        await expectEventually { radio.stopCount.withLock { $0 } == 1 }
    }

    @Test func scansForTheProfilesOnly() async throws {
        let radio = FakeScanRadio(events: [.unavailable(.unauthorized)])
        let scanner = BluetoothSerialScanner(profiles: [.hm10], makeRadio: { radio })
        await #expect(throws: SerialError.bluetoothUnavailable(.unauthorized)) {
            for try await _ in scanner.devices() {}
        }
        #expect(radio.started.withLock { $0 } == [["0000FFE0-0000-1000-8000-00805F9B34FB"]])
    }
}
