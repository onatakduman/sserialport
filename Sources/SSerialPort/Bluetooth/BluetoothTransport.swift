import Foundation
import os

extension SerialConnection {
    /// A connection to a Bluetooth LE device with a serial service.
    ///
    /// Apps need an `NSBluetoothAlwaysUsageDescription` in their Info.plist, or the system ends them on first use.
    /// Classic Bluetooth modules such as the HC-05 do not work, see the README.
    ///
    /// - Parameters:
    ///   - device: A device from a ``BluetoothSerialScanner``.
    ///   - profile: The service that carries the data, usually `device.profile`.
    ///   - timeout: How long ``open()`` waits for the device.
    public static func bluetooth(
        _ device: BluetoothSerialDevice, profile: BluetoothSerialProfile, timeout: Duration = .seconds(15)
    ) -> SerialConnection {
        bluetooth(deviceID: device.id, profile: profile, timeout: timeout)
    }

    /// A connection to a device that was found earlier, by its ``BluetoothSerialDevice/id``.
    ///
    /// Identifiers can be stored, but are only valid on the iPhone, iPad or Mac that found the device.
    public static func bluetooth(
        deviceID: UUID, profile: BluetoothSerialProfile, timeout: Duration = .seconds(15)
    ) -> SerialConnection {
        SerialConnection(transport: BluetoothTransport(deviceID: deviceID, profile: profile, timeout: timeout) {
            CoreBluetoothLink(deviceID: deviceID, profile: profile)
        })
    }
}

final class BluetoothTransport: SerialTransport {
    private let deviceID: UUID
    private let profile: BluetoothSerialProfile
    private let timeout: Duration
    private let makeLink: @Sendable () -> any BluetoothLink
    private let session = OSAllocatedUnfairLock<BluetoothSession?>(initialState: nil)

    init(
        deviceID: UUID, profile: BluetoothSerialProfile, timeout: Duration,
        makeLink: @escaping @Sendable () -> any BluetoothLink
    ) {
        self.deviceID = deviceID
        self.profile = profile
        self.timeout = timeout
        self.makeLink = makeLink
    }

    func open(events: @escaping @Sendable (SerialTransportEvent) -> Void) async throws {
        let opened = BluetoothSession(deviceID: deviceID, profile: profile, link: makeLink(), events: events)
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

/// One opening of a Bluetooth connection: finds the characteristics step by step, then moves data.
private final class BluetoothSession: Sendable {
    private enum Phase: String {
        case waitingForRadio = "waiting for Bluetooth"
        case connecting = "connecting"
        case findingService = "looking for the service"
        case findingCharacteristics = "looking for the characteristics"
        case subscribing = "subscribing to notifications"
        case open = "open"
        case ended = "closed"
    }

    private struct State {
        var phase = Phase.waitingForRadio
        var lostReason: SerialError?
        var writesWithResponse = false
        /// Waits for the answer to the last write with response.
        var answer: OneShot<Void>?
        /// Answers still to come for writes whose caller was cancelled.
        var answersToSkip = 0
        /// Waits for the radio to take more writes without response.
        var readiness: OneShot<Void>?
    }

    private let deviceID: UUID
    private let profile: BluetoothSerialProfile
    private let link: any BluetoothLink
    private let events: @Sendable (SerialTransportEvent) -> Void
    private let opened = OneShot<Void>()
    private let writeGate = AsyncGate()
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    init(
        deviceID: UUID, profile: BluetoothSerialProfile, link: any BluetoothLink,
        events: @escaping @Sendable (SerialTransportEvent) -> Void
    ) {
        self.deviceID = deviceID
        self.profile = profile
        self.link = link
        self.events = events
    }

    // MARK: Opening

    func open(timeout: Duration) async throws {
        link.start { [weak self] in self?.handle($0) }
        try await opened.value(timeout: timeout) { [state] in
            .timedOut(state.withLockUnchecked { $0.phase.rawValue })
        }
    }

    private func handle(_ event: BluetoothLinkEvent) {
        let phase = state.withLockUnchecked { $0.phase }
        switch (phase, event) {
        case (.ended, _):
            break

        case (_, .radioUnavailable(let problem)):
            lose(.bluetoothUnavailable(problem))
        case (.waitingForRadio, .radioReset):
            break
        case (_, .radioReset):
            lose(.disconnected("Bluetooth was restarted"))
        case (_, .disconnected(let detail)):
            lose(phase == .open ? .disconnected(detail) : .connectionFailed(detail))

        case (.waitingForRadio, .radioReady):
            if advance(from: phase, to: .connecting) { link.connect() }
        case (.connecting, .deviceUnknown):
            lose(.notFound("Bluetooth device \(deviceID)"))
        case (.connecting, .connectFailed(let detail)):
            lose(.connectionFailed(detail))
        case (.connecting, .connected):
            if advance(from: phase, to: .findingService) { link.discoverService() }

        case (.findingService, .service(isFound: true)):
            if advance(from: phase, to: .findingCharacteristics) { link.discoverCharacteristics() }
        case (.findingService, .service(isFound: false)):
            lose(.incompatibleDevice("it has no service \(profile.service)"))

        case (.findingCharacteristics, .characteristics(let write, let notifySupported)):
            guard let write else {
                return lose(.incompatibleDevice("it has no characteristic \(profile.writeCharacteristic)"))
            }
            guard let notifySupported else {
                return lose(.incompatibleDevice("it has no characteristic \(profile.notifyCharacteristic)"))
            }
            guard !write.isEmpty else {
                return lose(.incompatibleDevice("characteristic \(profile.writeCharacteristic) cannot be written"))
            }
            guard notifySupported else {
                return lose(.incompatibleDevice("characteristic \(profile.notifyCharacteristic) sends no notifications"))
            }
            state.withLockUnchecked { $0.writesWithResponse = !write.contains(.withoutResponse) }
            if advance(from: phase, to: .subscribing) { link.subscribe() }

        case (.subscribing, .subscribed(let error)):
            if let error { return lose(.incompatibleDevice("subscribing failed, \(error)")) }
            if advance(from: phase, to: .open) { opened.succeed() }

        // The first bytes can overtake the answer to the subscription.
        case (.subscribing, .received(let data)), (.open, .received(let data)):
            events(.received(data))

        case (_, .writeCompleted(let error)):
            let answer = state.withLockUnchecked { state -> OneShot<Void>? in
                if state.answersToSkip > 0 {
                    state.answersToSkip -= 1
                    return nil
                }
                defer { state.answer = nil }
                return state.answer
            }
            answer?.resolve(error.map { .failure(SerialError.writeFailed($0)) } ?? .success(()))
        case (_, .readyToWrite):
            state.withLockUnchecked { state in
                defer { state.readiness = nil }
                return state.readiness
            }?.succeed()

        default:
            // An answer to a step that is over.
            break
        }
    }

    private func advance(from old: Phase, to new: Phase) -> Bool {
        state.withLockUnchecked { state in
            guard state.phase == old else { return false }
            state.phase = new
            return true
        }
    }

    // MARK: Writing

    func write(_ data: Data) async throws {
        try await writeGate.run {
            let withResponse = state.withLockUnchecked { $0.writesWithResponse }
            var rest = data[...]
            while !rest.isEmpty {
                try Task.checkCancellation()
                let part = Data(rest.prefix(max(1, link.maximumWriteLength())))
                if withResponse {
                    try await writeWithResponse(part)
                } else {
                    try await writeWithoutResponse(part)
                }
                rest = rest.dropFirst(part.count)
            }
        }
    }

    private func writeWithResponse(_ part: Data) async throws {
        let answer = OneShot<Void>()
        try state.withLockUnchecked { state in
            try requireOpen(state)
            state.answer = answer
        }
        link.writeWithResponse(part)
        do {
            try await answer.value()
        } catch {
            // The device still answers a write whose caller was cancelled. Do not take that for the next answer.
            state.withLockUnchecked { state in
                guard state.answer === answer else { return }
                state.answer = nil
                state.answersToSkip += 1
            }
            throw error
        }
    }

    private func writeWithoutResponse(_ part: Data) async throws {
        while true {
            // Start to wait before trying, so that the radio cannot become ready unnoticed in between.
            let readiness = OneShot<Void>()
            try state.withLockUnchecked { state in
                try requireOpen(state)
                state.readiness = readiness
            }
            if link.writeWithoutResponse(part) { return }
            try await readiness.value()
        }
    }

    private func requireOpen(_ state: State) throws {
        guard state.phase == .open else { throw state.lostReason ?? SerialError.notOpen }
    }

    // MARK: Ending

    /// Ends a session that broke. The transport then calls ``close()``.
    private func lose(_ reason: SerialError) {
        guard end(reason: reason) else { return }
        if !opened.resolve(.failure(reason)) { events(.disconnected(reason)) }
    }

    func close() async {
        if end(reason: nil) { opened.resolve(.failure(SerialError.closedWhileOpening)) }
        await link.disconnect()
    }

    private func end(reason: SerialError?) -> Bool {
        let waiting = state.withLockUnchecked { state -> [OneShot<Void>]? in
            guard state.phase != .ended else { return nil }
            state.phase = .ended
            state.lostReason = reason
            defer {
                state.answer = nil
                state.readiness = nil
            }
            return [state.answer, state.readiness].compactMap { $0 }
        }
        guard let waiting else { return false }
        for waiter in waiting { waiter.resolve(.failure(reason ?? .notOpen)) }
        return true
    }
}
