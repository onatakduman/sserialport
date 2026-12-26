@preconcurrency import CoreBluetooth
import Foundation

/// Connects a ``BluetoothTransport`` to Core Bluetooth. Its properties are used on `queue` only.
///
/// Tests cannot reach this class. Keep decisions out of it.
final class CoreBluetoothLink: NSObject, BluetoothLink, @unchecked Sendable {
    private let deviceID: UUID
    private let serviceID: CBUUID
    private let writeID: CBUUID
    private let notifyID: CBUUID
    private let queue = DispatchQueue(label: "SSerialPort.CoreBluetoothLink", qos: .userInitiated)

    private var events: (@Sendable (BluetoothLinkEvent) -> Void)?
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var service: CBService?
    private var writeCharacteristic: CBCharacteristic?
    private var notifyCharacteristic: CBCharacteristic?
    private var hasWritten = false
    private var disconnectWaiters: [CheckedContinuation<Void, Never>] = []

    init(deviceID: UUID, profile: BluetoothSerialProfile) {
        self.deviceID = deviceID
        serviceID = CBUUID(string: profile.service)
        writeID = CBUUID(string: profile.writeCharacteristic)
        notifyID = CBUUID(string: profile.notifyCharacteristic)
    }

    func start(events: @escaping @Sendable (BluetoothLinkEvent) -> Void) {
        queue.async { [self] in
            self.events = events
            central = CBCentralManager(
                delegate: self, queue: queue, options: [CBCentralManagerOptionShowPowerAlertKey: false])
        }
    }

    func connect() {
        queue.async { [self] in
            guard let central else { return }
            guard let peripheral = central.retrievePeripherals(withIdentifiers: [deviceID]).first else {
                events?(.deviceUnknown)
                return
            }
            self.peripheral = peripheral
            peripheral.delegate = self
            central.connect(peripheral)
        }
    }

    func discoverService() {
        queue.async { [self] in peripheral?.discoverServices([serviceID]) }
    }

    func discoverCharacteristics() {
        queue.async { [self] in
            guard let peripheral, let service else { return }
            peripheral.discoverCharacteristics([writeID, notifyID], for: service)
        }
    }

    func subscribe() {
        queue.async { [self] in
            guard let peripheral, let notifyCharacteristic else { return }
            peripheral.setNotifyValue(true, for: notifyCharacteristic)
        }
    }

    func maximumWriteLength() -> Int {
        // For writes with response Core Bluetooth reports up to 512 bytes and splits them into prepared writes,
        // which many modules do not support. The other number is what fits into one packet.
        queue.sync { peripheral?.maximumWriteValueLength(for: .withoutResponse) ?? 20 }
    }

    func writeWithResponse(_ data: Data) {
        queue.async { [self] in
            guard let peripheral, let writeCharacteristic else { return }
            peripheral.writeValue(data, for: writeCharacteristic, type: .withResponse)
        }
    }

    func writeWithoutResponse(_ data: Data) -> Bool {
        queue.sync {
            guard let peripheral, let writeCharacteristic else { return false }
            // The flag turns true "after the current writes have been flushed", as CBPeripheral.h puts it. Before the
            // first write it can be false with nothing to flush, and the callback to wait for would never come.
            guard peripheral.canSendWriteWithoutResponse || !hasWritten else { return false }
            hasWritten = true
            peripheral.writeValue(data, for: writeCharacteristic, type: .withoutResponse)
            return true
        }
    }

    func disconnect() async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                events = nil
                guard let central, let peripheral, central.state == .poweredOn, peripheral.state != .disconnected else {
                    finishDisconnecting()
                    continuation.resume()
                    return
                }
                disconnectWaiters.append(continuation)
                if peripheral.state != .disconnecting { central.cancelPeripheralConnection(peripheral) }
                // Core Bluetooth does not promise a callback for a connection that was never made.
                queue.asyncAfter(deadline: .now() + 2) { self.finishDisconnecting() }
            }
        }
    }

    private func finishDisconnecting() {
        peripheral?.delegate = nil
        central?.delegate = nil
        peripheral = nil
        central = nil
        let waiters = disconnectWaiters
        disconnectWaiters = []
        for waiter in waiters { waiter.resume() }
    }
}

extension CoreBluetoothLink: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch RadioState(central) {
        case .ready: events?(.radioReady)
        case .unavailable(let problem): events?(.radioUnavailable(problem))
        case .resetting: events?(.radioReset)
        case .undecided: break
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        events?(.connected)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: (any Error)?) {
        events?(.connectFailed(error?.localizedDescription ?? "the device did not accept the connection"))
        if !disconnectWaiters.isEmpty { finishDisconnecting() }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: (any Error)?) {
        events?(.disconnected(error?.localizedDescription ?? "the device ended the connection"))
        if !disconnectWaiters.isEmpty { finishDisconnecting() }
    }
}

extension CoreBluetoothLink: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: (any Error)?) {
        if let error {
            events?(.disconnected(error.localizedDescription))
            return
        }
        service = peripheral.services?.first { $0.uuid == serviceID }
        events?(.service(isFound: service != nil))
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: (any Error)?) {
        if let error {
            events?(.disconnected(error.localizedDescription))
            return
        }
        writeCharacteristic = service.characteristics?.first { $0.uuid == writeID }
        notifyCharacteristic = service.characteristics?.first { $0.uuid == notifyID }
        let write = writeCharacteristic.map { characteristic in
            var support: BluetoothLinkEvent.WriteSupport = []
            if characteristic.properties.contains(.write) { support.insert(.withResponse) }
            if characteristic.properties.contains(.writeWithoutResponse) { support.insert(.withoutResponse) }
            return support
        }
        let notifySupported = notifyCharacteristic.map { !$0.properties.isDisjoint(with: [.notify, .indicate]) }
        events?(.characteristics(write: write, notifySupported: notifySupported))
    }

    func peripheral(
        _ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: (any Error)?
    ) {
        events?(.subscribed(error: error?.localizedDescription))
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: (any Error)?) {
        guard characteristic.uuid == notifyID else { return }
        if let error {
            // Bytes are missing. Going on would hide that.
            events?(.disconnected(error.localizedDescription))
        } else if let value = characteristic.value {
            events?(.received(value))
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: (any Error)?) {
        events?(.writeCompleted(error: error?.localizedDescription))
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        events?(.readyToWrite)
    }

    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        guard invalidatedServices.contains(where: { $0.uuid == serviceID }) else { return }
        events?(.disconnected("the device removed its serial service"))
    }
}

/// Finds devices with Core Bluetooth. Its properties are used on `queue` only.
final class CoreBluetoothScanRadio: NSObject, BluetoothScanRadio, @unchecked Sendable {
    private let queue = DispatchQueue(label: "SSerialPort.CoreBluetoothScanRadio", qos: .userInitiated)
    private var events: (@Sendable (BluetoothScanEvent) -> Void)?
    private var services: [CBUUID]?
    private var central: CBCentralManager?

    func start(services: [String]?, events: @escaping @Sendable (BluetoothScanEvent) -> Void) {
        queue.async { [self] in
            self.events = events
            self.services = services?.map { CBUUID(string: $0) }
            central = CBCentralManager(
                delegate: self, queue: queue, options: [CBCentralManagerOptionShowPowerAlertKey: false])
        }
    }

    func stop() {
        queue.async { [self] in
            events = nil
            if central?.state == .poweredOn { central?.stopScan() }
            central?.delegate = nil
            central = nil
        }
    }
}

extension CoreBluetoothScanRadio: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch RadioState(central) {
        case .ready: central.scanForPeripherals(withServices: services)
        case .unavailable(let problem): events?(.unavailable(problem))
        case .resetting, .undecided: break
        }
    }

    func centralManager(
        _ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber
    ) {
        let advertised = [CBAdvertisementDataServiceUUIDsKey, CBAdvertisementDataOverflowServiceUUIDsKey]
            .flatMap { advertisementData[$0] as? [CBUUID] ?? [] }
        events?(.found(BluetoothAdvertisement(
            id: peripheral.identifier,
            name: advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name,
            signalStrength: rssi.intValue,
            services: advertised.compactMap { try? BluetoothSerialProfile.fullUUID($0.uuidString) })))
    }
}

private enum RadioState {
    case ready
    case unavailable(SerialError.BluetoothProblem)
    case resetting
    /// Wait for the next update.
    case undecided

    init(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn: self = .ready
        case .poweredOff: self = .unavailable(.poweredOff)
        case .unsupported: self = .unavailable(.unsupported)
        // While the user has not answered yet, the permission is not refused.
        case .unauthorized: self = CBCentralManager.authorization == .notDetermined ? .undecided : .unavailable(.unauthorized)
        case .resetting: self = .resetting
        case .unknown: self = .undecided
        @unknown default: self = .undecided
        }
    }
}
