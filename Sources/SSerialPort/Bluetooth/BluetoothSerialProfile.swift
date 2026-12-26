import Foundation

/// The Bluetooth LE service and characteristics that carry the serial data of a device.
///
/// Bluetooth LE has no standard serial port, so each maker picked its own.
public struct BluetoothSerialProfile: Hashable, Sendable {
    /// UUIDs in their full 128-bit form.
    public let service: String
    /// The characteristic that the app writes to.
    public let writeCharacteristic: String
    /// The characteristic whose notifications bring the data of the device. May be the same as the one for writing.
    public let notifyCharacteristic: String

    /// The Nordic UART Service, used by Nordic chips and by most ESP32, micro:bit and Adafruit examples.
    public static let nordicUART = BluetoothSerialProfile(
        validService: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E",
        write: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E",
        notify: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E")

    /// HM-10 modules and their many copies, with service FFE0 and characteristic FFE1 for both directions.
    public static let hm10 = BluetoothSerialProfile(
        validService: "0000FFE0-0000-1000-8000-00805F9B34FB",
        write: "0000FFE1-0000-1000-8000-00805F9B34FB",
        notify: "0000FFE1-0000-1000-8000-00805F9B34FB")

    /// A profile for other devices.
    ///
    /// UUIDs may be written in the short form, such as `FFE0`, or in the full one. Throws
    /// ``SerialError/invalidUUID(_:)`` if a text is neither.
    public init(service: String, writeCharacteristic: String, notifyCharacteristic: String) throws {
        self.init(
            validService: try Self.fullUUID(service),
            write: try Self.fullUUID(writeCharacteristic),
            notify: try Self.fullUUID(notifyCharacteristic))
    }

    private init(validService service: String, write: String, notify: String) {
        self.service = service
        writeCharacteristic = write
        notifyCharacteristic = notify
    }

    /// Core Bluetooth raises an Objective-C exception for malformed UUIDs, so they are checked here.
    static func fullUUID(_ text: String) throws -> String {
        let isHex = text.allSatisfy { $0.isASCII && $0.isHexDigit }
        switch text.count {
        case 4 where isHex:
            return "0000\(text.uppercased())-0000-1000-8000-00805F9B34FB"
        case 8 where isHex:
            return "\(text.uppercased())-0000-1000-8000-00805F9B34FB"
        default:
            guard let uuid = UUID(uuidString: text) else { throw SerialError.invalidUUID(text) }
            return uuid.uuidString
        }
    }
}
