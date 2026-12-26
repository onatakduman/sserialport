#if os(macOS)
/// Line settings of a wired port. The default is 115200 baud, 8N1, without flow control.
public struct SerialSettings: Hashable, Sendable {
    public enum DataBits: Int, CaseIterable, Sendable {
        case five = 5
        case six = 6
        case seven = 7
        case eight = 8
    }

    public enum Parity: CaseIterable, Sendable {
        case none
        case odd
        case even
    }

    public enum StopBits: Int, CaseIterable, Sendable {
        case one = 1
        case two = 2
    }

    public enum FlowControl: CaseIterable, Sendable {
        case none
        /// Hardware flow control over the RTS and CTS lines.
        case rtsCts
        /// Software flow control. The bytes 0x11 and 0x13 cannot be used as data.
        case xonXoff
    }

    /// Bits per second. Any positive value may be asked for. Whether the port accepts it depends on the
    /// adapter and its driver.
    public var baudRate: Int
    public var dataBits: DataBits
    public var parity: Parity
    public var stopBits: StopBits
    public var flowControl: FlowControl

    /// State of the DTR line after opening. `nil` keeps what macOS does, which is to switch it on.
    /// Many Arduino and ESP32 boards restart when this line changes.
    public var dtr: Bool?
    /// State of the RTS line after opening. `nil` keeps what macOS does.
    public var rts: Bool?

    public init(
        baudRate: Int = 115_200,
        dataBits: DataBits = .eight,
        parity: Parity = .none,
        stopBits: StopBits = .one,
        flowControl: FlowControl = .none,
        dtr: Bool? = nil,
        rts: Bool? = nil
    ) {
        self.baudRate = baudRate
        self.dataBits = dataBits
        self.parity = parity
        self.stopBits = stopBits
        self.flowControl = flowControl
        self.dtr = dtr
        self.rts = rts
    }
}
#endif
