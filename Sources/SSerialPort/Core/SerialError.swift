import Foundation

/// Everything that can go wrong with a ``SerialConnection``.
///
/// Cancelling the task that waits for a call throws `CancellationError` instead.
///
/// Later versions may add cases, so give a `switch` over this type a `default`.
public enum SerialError: Error, Equatable, Sendable {
    /// The connection has not been opened, or it was closed.
    case notOpen
    /// ``SerialConnection/open()`` was called on a connection that is open or opening.
    case alreadyOpen
    /// The connection was closed while it was still opening.
    case closedWhileOpening
    /// There is no port or device with this path or identifier.
    case notFound(String)
    /// The system does not let this app use the port or device.
    case permissionDenied(String)
    /// Another app has the port open.
    case busy(String)
    /// The port does not accept one of the requested settings.
    case unsupportedSetting(String)
    /// This kind of connection cannot do what was asked, for example DTR over TCP.
    case unsupported(String)
    /// The other side is gone: cable pulled, device out of range, or socket closed.
    case disconnected(String)
    /// The device refused the data.
    case writeFailed(String)
    /// The connection could not be made.
    case connectionFailed(String)
    /// The connection was not ready in time.
    case timedOut(String)
    /// Bluetooth cannot be used right now.
    case bluetoothUnavailable(BluetoothProblem)
    /// The Bluetooth device does not offer the expected UART service or characteristics.
    case incompatibleDevice(String)
    /// This text is not a Bluetooth UUID.
    case invalidUUID(String)
    /// More bytes than allowed arrived without completing a packet.
    case packetTooLong(limit: Int)
    /// The reader fell too far behind and unread data passed the limit, in bytes.
    case receiveBufferFull(limit: Int)
    /// A system call failed. `code` is the `errno` or `IOReturn` value.
    case system(operation: String, code: Int32)

    /// Why Bluetooth cannot be used.
    public enum BluetoothProblem: Equatable, Sendable {
        case poweredOff
        case unauthorized
        case unsupported
    }
}

extension SerialError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notOpen:
            "The connection is not open."
        case .alreadyOpen:
            "The connection is already open."
        case .closedWhileOpening:
            "The connection was closed while it was opening."
        case .notFound(let name):
            "\(name) was not found."
        case .permissionDenied(let detail):
            "Permission denied: \(detail)"
        case .busy(let name):
            "\(name) is in use by another app."
        case .unsupportedSetting(let detail):
            "The port does not support this setting: \(detail)."
        case .unsupported(let detail):
            "Not supported: \(detail)."
        case .disconnected(let detail):
            "Disconnected: \(detail)."
        case .writeFailed(let detail):
            "The device did not accept the data: \(detail)."
        case .connectionFailed(let detail):
            "Could not connect: \(detail)."
        case .timedOut(let detail):
            "Timed out: \(detail)."
        case .bluetoothUnavailable(.poweredOff):
            "Bluetooth is turned off."
        case .bluetoothUnavailable(.unauthorized):
            "This app is not allowed to use Bluetooth."
        case .bluetoothUnavailable(.unsupported):
            "This device does not support Bluetooth LE."
        case .incompatibleDevice(let detail):
            "The device is not a matching Bluetooth UART: \(detail)."
        case .invalidUUID(let text):
            "\"\(text)\" is not a Bluetooth UUID."
        case .packetTooLong(let limit):
            "More than \(limit) bytes arrived without completing a packet."
        case .receiveBufferFull(let limit):
            "More than \(limit) bytes arrived without being read."
        case .system(let operation, let code):
            "\(operation) failed with code \(code)."
        }
    }
}
