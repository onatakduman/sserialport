import Foundation

/// The few things a ``BluetoothTransport`` needs from the Bluetooth radio for one device.
///
/// Core Bluetooth objects cannot be created in tests, so everything that can go wrong is decided on this
/// side of the protocol, and the Core Bluetooth side only passes calls on.
protocol BluetoothLink: AnyObject, Sendable {
    /// Turns the radio on. Events come one at a time and in order, starting with the state of the radio.
    func start(events: @escaping @Sendable (BluetoothLinkEvent) -> Void)
    func connect()
    func discoverService()
    func discoverCharacteristics()
    func subscribe()
    /// How many bytes fit into one write on this connection.
    func maximumWriteLength() -> Int
    func writeWithResponse(_ data: Data)
    /// Returns `false` without sending if the radio is busy. `readyToWrite` follows when it is not any more.
    func writeWithoutResponse(_ data: Data) -> Bool
    /// Returns when the device is disconnected. No events follow.
    func disconnect() async
}

enum BluetoothLinkEvent: Equatable, Sendable {
    case radioReady
    case radioUnavailable(SerialError.BluetoothProblem)
    case radioReset
    case deviceUnknown
    case connected
    case connectFailed(String)
    case service(isFound: Bool)
    /// `nil` stands for a characteristic that the device does not have.
    case characteristics(write: WriteSupport?, notifySupported: Bool?)
    case subscribed(error: String?)
    case received(Data)
    case writeCompleted(error: String?)
    case readyToWrite
    /// The connection ended, or something failed that makes it useless.
    case disconnected(String)

    struct WriteSupport: OptionSet, Sendable {
        let rawValue: Int
        static let withResponse = WriteSupport(rawValue: 1)
        static let withoutResponse = WriteSupport(rawValue: 2)
    }
}

/// The part of the radio that finds devices.
protocol BluetoothScanRadio: AnyObject, Sendable {
    /// - Parameter services: Full UUIDs to look for, or `nil` for all devices.
    func start(services: [String]?, events: @escaping @Sendable (BluetoothScanEvent) -> Void)
    func stop()
}

enum BluetoothScanEvent: Sendable {
    case found(BluetoothAdvertisement)
    case unavailable(SerialError.BluetoothProblem)
}

struct BluetoothAdvertisement: Sendable {
    let id: UUID
    let name: String?
    let signalStrength: Int
    /// Full UUIDs.
    let services: [String]
}
