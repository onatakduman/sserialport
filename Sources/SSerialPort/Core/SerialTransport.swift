import Foundation

/// The part of a connection that knows how to reach the device.
///
/// The library brings transports for wired ports, Bluetooth LE and TCP. Implement this protocol to add
/// your own and pass it to ``SerialConnection/init(transport:receiveBufferLimit:)``.
///
/// ``SerialConnection`` calls these methods in a fixed order, so a transport does not have to guard
/// against a second `open` or a `write` before `open`:
/// - `open` is never called while an earlier `open` or `close` is still running, with one exception:
///   `close` may be called during `open` and must make that `open` throw soon.
/// - `write` may be called from several tasks at once. The bytes of one call must stay together.
public protocol SerialTransport: Sendable {
    /// Connects to the device and starts to report events.
    ///
    /// A transport that throws here must have released everything it acquired.
    ///
    /// - Parameter events: Call it in the order in which things happen. Nothing may follow `.disconnected`.
    func open(events: @escaping @Sendable (SerialTransportEvent) -> Void) async throws

    /// Sends all bytes, or throws.
    func write(_ data: Data) async throws

    /// Releases the device. Does nothing if the transport is not open.
    func close() async

    /// Sets the DTR and RTS lines. `nil` leaves a line as it is.
    func setControlLines(dtr: Bool?, rts: Bool?) async throws
}

extension SerialTransport {
    public func setControlLines(dtr: Bool?, rts: Bool?) async throws {
        throw SerialError.unsupported("this connection has no DTR and RTS lines")
    }
}

/// What a ``SerialTransport`` reports while it is open.
public enum SerialTransportEvent: Sendable {
    /// Bytes arrived.
    case received(Data)
    /// The connection was lost. This is the last event, and it is not sent after `close()`.
    case disconnected(SerialError)
}
