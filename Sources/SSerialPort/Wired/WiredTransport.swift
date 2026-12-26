#if os(macOS)
import Darwin
import Foundation
import IOKit
import os

extension SerialConnection {
    /// A connection to a wired port of this Mac, usually a USB serial adapter.
    ///
    /// Sandboxed apps need the `com.apple.security.device.serial` entitlement.
    ///
    /// - Parameter path: A path from ``SerialPortFinder/ports()``, such as `/dev/cu.usbserial-10`.
    public static func wired(path: String, settings: SerialSettings = SerialSettings()) -> SerialConnection {
        SerialConnection(transport: WiredTransport(path: path, settings: settings))
    }
}

/// Reaches a serial port through its device file.
final class WiredTransport: SerialTransport {
    private let path: String
    private let settings: SerialSettings
    private let openFile: @Sendable (String, SerialSettings) throws -> Int32
    /// Opens one at a time, so that an attempt that was given up cannot get in the way of the next one.
    private let openQueue = DispatchQueue(label: "SSerialPort.WiredTransport.open", qos: .userInitiated)
    private let session = OSAllocatedUnfairLock<WiredSession?>(initialState: nil)

    /// - Parameter openFile: Returns the descriptor of the configured port. Tests replace it.
    init(
        path: String, settings: SerialSettings,
        openFile: @escaping @Sendable (String, SerialSettings) throws -> Int32 = {
            try SerialPortFile.open(path: $0, settings: $1)
        }
    ) {
        self.path = path
        self.settings = settings
        self.openFile = openFile
    }

    func open(events: @escaping @Sendable (SerialTransportEvent) -> Void) async throws {
        let opening = OneShot<Int32>()
        // Opening a port can block for as long as its driver likes, and nothing can interrupt it. A cancelled caller
        // does not wait for it, so the descriptor may come when nobody wants it any more.
        openQueue.async { [path, settings, openFile] in
            guard !opening.isResolved else { return }
            let result = Result { try openFile(path, settings) }
            if !opening.resolve(result), case .success(let descriptor) = result { Darwin.close(descriptor) }
        }
        let opened = WiredSession(path: path, descriptor: try await opening.value(), events: events)
        session.withLock { $0 = opened }
        opened.start()
    }

    func write(_ data: Data) async throws {
        try await openSession().write(data)
    }

    func close() async {
        let session = session.withLock { session in
            defer { session = nil }
            return session
        }
        await session?.close()
    }

    func setControlLines(dtr: Bool?, rts: Bool?) async throws {
        try openSession().setControlLines(dtr: dtr, rts: rts)
    }

    private func openSession() throws -> WiredSession {
        guard let session = session.withLock({ $0 }) else { throw SerialError.notOpen }
        return session
    }
}

/// Opens and configures device files. Every method leaves its reason in the error.
enum SerialPortFile {
    /// `IOSSIOSPEED` from `IOKit/serial/ioss.h`, a macro that Swift does not import.
    private static let setSpeedRequest: UInt = 0x8008_5402

    /// The speeds that `termios.h` defines. All others are set through IOKit.
    private static let standardSpeeds: Set<Int> = [
        50, 75, 110, 134, 150, 200, 300, 600, 1200, 1800, 2400, 4800, 7200, 9600, 14_400, 19_200, 28_800, 38_400,
        57_600, 76_800, 115_200, 230_400,
    ]

    static func open(path: String, settings: SerialSettings) throws -> Int32 {
        guard settings.baudRate > 0 else {
            throw SerialError.unsupportedSetting("\(settings.baudRate) baud")
        }
        let descriptor = Darwin.open(path, O_RDWR | O_NOCTTY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw openError(errno, path: path) }
        do {
            guard isatty(descriptor) == 1 else {
                throw SerialError.unsupported("\(path) is not a serial port")
            }
            guard ioctl(descriptor, TIOCEXCL) == 0 else {
                throw SerialError.system(operation: "Locking \(path)", code: errno)
            }
            try apply(settings, to: descriptor, path: path)
            if settings.dtr != nil || settings.rts != nil {
                let code = setControlLines(dtr: settings.dtr, rts: settings.rts, of: descriptor)
                guard code == 0 else { throw controlLineError(code) }
            }
            return descriptor
        } catch {
            Darwin.close(descriptor)
            throw error
        }
    }

    private static func openError(_ code: Int32, path: String) -> SerialError {
        switch code {
        case ENOENT, ENXIO, ENODEV:
            .notFound(path)
        case EBUSY:
            .busy(path)
        case EACCES, EPERM:
            .permissionDenied("macOS does not let this app open \(path).")
        default:
            .system(operation: "Opening \(path)", code: code)
        }
    }

    private static func apply(_ settings: SerialSettings, to descriptor: Int32, path: String) throws {
        var attributes = termios()
        guard tcgetattr(descriptor, &attributes) == 0 else {
            throw SerialError.system(operation: "Reading the settings of \(path)", code: errno)
        }
        cfmakeraw(&attributes)

        // CLOCAL ignores the carrier line, which most adapters do not have.
        attributes.c_cflag |= tcflag_t(CLOCAL | CREAD)
        attributes.c_cflag &= ~tcflag_t(CSIZE | PARENB | PARODD | CSTOPB | CRTSCTS)
        attributes.c_iflag &= ~tcflag_t(IXON | IXOFF | IXANY | INPCK)
        switch settings.dataBits {
        case .five: attributes.c_cflag |= tcflag_t(CS5)
        case .six: attributes.c_cflag |= tcflag_t(CS6)
        case .seven: attributes.c_cflag |= tcflag_t(CS7)
        case .eight: attributes.c_cflag |= tcflag_t(CS8)
        }
        switch settings.parity {
        case .none: break
        case .odd: attributes.c_cflag |= tcflag_t(PARENB | PARODD)
        case .even: attributes.c_cflag |= tcflag_t(PARENB)
        }
        if settings.stopBits == .two { attributes.c_cflag |= tcflag_t(CSTOPB) }
        switch settings.flowControl {
        case .none: break
        case .rtsCts: attributes.c_cflag |= tcflag_t(CRTSCTS)
        case .xonXoff: attributes.c_iflag |= tcflag_t(IXON | IXOFF)
        }
        // With VMIN 1 an empty port reports EAGAIN, so that 0 bytes always means the port is gone.
        withUnsafeMutableBytes(of: &attributes.c_cc) { characters in
            characters[Int(VMIN)] = 1
            characters[Int(VTIME)] = 0
        }

        let isStandardSpeed = standardSpeeds.contains(settings.baudRate)
        cfsetspeed(&attributes, isStandardSpeed ? speed_t(settings.baudRate) : speed_t(B9600))
        guard tcsetattr(descriptor, TCSANOW, &attributes) == 0 else {
            if errno == EINVAL { throw SerialError.unsupportedSetting(describe(settings)) }
            throw SerialError.system(operation: "Configuring \(path)", code: errno)
        }
        try checkFrameFormat(attributes, settings: settings, descriptor: descriptor, path: path)

        // Has to come after tcsetattr, which would set the speed back.
        if !isStandardSpeed {
            var speed = speed_t(settings.baudRate)
            guard ioctl(descriptor, setSpeedRequest, &speed) == 0 else {
                throw SerialError.unsupportedSetting("\(settings.baudRate) baud")
            }
        }
        tcflush(descriptor, TCIFLUSH)
    }

    /// `tcsetattr` succeeds if it could make any of the changes, so the result has to be read back.
    private static func checkFrameFormat(
        _ wanted: termios, settings: SerialSettings, descriptor: Int32, path: String
    ) throws {
        var actual = termios()
        guard tcgetattr(descriptor, &actual) == 0 else {
            throw SerialError.system(operation: "Reading the settings of \(path)", code: errno)
        }
        let mask = tcflag_t(CSIZE | PARENB | PARODD | CSTOPB)
        guard actual.c_cflag & mask == wanted.c_cflag & mask else {
            throw SerialError.unsupportedSetting(describe(settings))
        }
    }

    private static func describe(_ settings: SerialSettings) -> String {
        let parity = switch settings.parity {
        case .none: "N"
        case .odd: "O"
        case .even: "E"
        }
        return "\(settings.baudRate) baud, \(settings.dataBits.rawValue)\(parity)\(settings.stopBits.rawValue)"
    }

    /// Returns 0 or the `errno` value.
    static func setControlLines(dtr: Bool?, rts: Bool?, of descriptor: Int32) -> Int32 {
        var on: Int32 = 0
        var off: Int32 = 0
        if let dtr { if dtr { on |= TIOCM_DTR } else { off |= TIOCM_DTR } }
        if let rts { if rts { on |= TIOCM_RTS } else { off |= TIOCM_RTS } }
        if on != 0, ioctl(descriptor, TIOCMBIS, &on) != 0 { return errno }
        if off != 0, ioctl(descriptor, TIOCMBIC, &off) != 0 { return errno }
        return 0
    }

    static func controlLineError(_ code: Int32) -> SerialError {
        switch code {
        case ENOTTY, EINVAL, ENOTSUP:
            .unsupported("this port has no DTR and RTS lines")
        default:
            .system(operation: "Switching DTR or RTS", code: code)
        }
    }
}

/// One opening of a port. Owns the file descriptor from `init` until it is released.
///
/// Reading, the end of the session and all events happen on `readQueue`. Writing and closing the descriptor
/// happen on `writeQueue`, so the descriptor never closes under a write.
private final class WiredSession: @unchecked Sendable {
    private struct State {
        var isEnding = false
        var lostReason: SerialError?
        var isReleased = false
        var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    }

    private let path: String
    private let descriptor: Int32
    private let events: @Sendable (SerialTransportEvent) -> Void
    private let readQueue = DispatchQueue(label: "SSerialPort.WiredSession.read", qos: .userInitiated)
    private let writeQueue = DispatchQueue(label: "SSerialPort.WiredSession.write", qos: .userInitiated)
    private let readSource: any DispatchSourceRead
    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    /// Used on `readQueue` only.
    private var readBuffer = [UInt8](repeating: 0, count: 16 * 1024)
    /// Used on `readQueue` only.
    private var removalWatcher: PortRemovalWatcher?

    init(path: String, descriptor: Int32, events: @escaping @Sendable (SerialTransportEvent) -> Void) {
        self.path = path
        self.descriptor = descriptor
        self.events = events
        readSource = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: readQueue)
    }

    /// The handlers keep the session alive until it has ended.
    func start() {
        readSource.setEventHandler { self.readAvailable() }
        readSource.setCancelHandler {
            self.removalWatcher = nil
            self.writeQueue.async { self.release() }
        }
        readQueue.async { self.watchForRemoval() }
        readSource.activate()
    }

    /// IOKit is a second way to learn that the adapter is gone, in case the reader does not wake up.
    private func watchForRemoval() {
        guard !state.withLockUnchecked({ $0.isEnding }) else { return }
        removalWatcher = PortRemovalWatcher(path: path, queue: readQueue) { [weak self, path] in
            self?.end(reason: .disconnected("\(path) was removed or closed by the other side"))
        }
    }

    // MARK: Reading

    private func readAvailable() {
        guard !state.withLockUnchecked({ $0.isEnding }) else { return }
        let count = read(descriptor, &readBuffer, readBuffer.count)
        if count > 0 {
            events(.received(Data(readBuffer[..<count])))
        } else if count == 0 {
            end(reason: .disconnected("\(path) was removed or closed by the other side"))
        } else if errno != EAGAIN, errno != EINTR {
            end(reason: lostError(errno))
        }
    }

    // MARK: Writing

    func write(_ data: Data) async throws {
        let done = OneShot<Void>()
        writeQueue.async { self.writeBlocking(data, done: done) }
        try await done.value()
    }

    /// Writes until everything is sent, the session ends, or the caller stops waiting for `done`.
    private func writeBlocking(_ data: Data, done: OneShot<Void>) {
        let result = data.withUnsafeBytes { bytes -> Result<Void, any Error> in
            var offset = 0
            while offset < bytes.count {
                let (isEnding, reason) = state.withLockUnchecked { ($0.isEnding, $0.lostReason) }
                if isEnding { return .failure(reason ?? SerialError.notOpen) }
                if done.isResolved { return .failure(CancellationError()) }

                let count = Darwin.write(descriptor, bytes.baseAddress! + offset, bytes.count - offset)
                if count > 0 {
                    offset += count
                } else if errno == EAGAIN {
                    // Wake up now and then to notice a close or a cancelled caller.
                    var request = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
                    poll(&request, 1, 50)
                } else if errno != EINTR {
                    let error = lostError(errno)
                    readQueue.async { self.end(reason: error) }
                    return .failure(error)
                }
            }
            return .success(())
        }
        done.resolve(result)
    }

    // MARK: Control lines

    func setControlLines(dtr: Bool?, rts: Bool?) throws {
        let code = try state.withLockUnchecked { state -> Int32 in
            guard !state.isEnding else { throw state.lostReason ?? SerialError.notOpen }
            return SerialPortFile.setControlLines(dtr: dtr, rts: rts, of: descriptor)
        }
        if code != 0 { throw SerialPortFile.controlLineError(code) }
    }

    // MARK: Ending

    func close() async {
        readQueue.async { self.end(reason: nil) }
        await withCheckedContinuation { continuation in
            let isReleased = state.withLockUnchecked { state in
                if !state.isReleased { state.releaseWaiters.append(continuation) }
                return state.isReleased
            }
            if isReleased { continuation.resume() }
        }
    }

    /// Runs on `readQueue`. Only the first call has an effect.
    private func end(reason: SerialError?) {
        let isFirst = state.withLockUnchecked { state in
            guard !state.isEnding else { return false }
            state.isEnding = true
            state.lostReason = reason
            return true
        }
        guard isFirst else { return }
        if let reason { events(.disconnected(reason)) }
        readSource.cancel()
    }

    /// Runs on `writeQueue`, after the last read and the last write.
    private func release() {
        sendRemainingOutput()
        Darwin.close(descriptor)
        let waiters = state.withLockUnchecked { state in
            state.isReleased = true
            defer { state.releaseWaiters = [] }
            return state.releaseWaiters
        }
        for waiter in waiters { waiter.resume() }
    }

    /// Gives written bytes up to a second to leave. Without this limit, `close` can hang for as long as the
    /// other side holds its flow control line.
    private func sendRemainingOutput() {
        let isLost = state.withLockUnchecked { $0.lostReason != nil }
        let deadline = ContinuousClock.now + .seconds(1)
        var waiting: Int32 = 0
        while !isLost, ioctl(descriptor, TIOCOUTQ, &waiting) == 0, waiting > 0 {
            if ContinuousClock.now >= deadline { break }
            usleep(2000)
        }
        if isLost || waiting > 0 { tcflush(descriptor, TCOFLUSH) }
    }

    private func lostError(_ code: Int32) -> SerialError {
        switch code {
        case ENXIO, EIO, ENODEV, EBADF:
            .disconnected("\(path) was removed or closed by the other side")
        default:
            .disconnected("\(path) failed with \(String(cString: strerror(code)))")
        }
    }
}

/// Calls back once when the device behind a port disappears. Create and release it on `queue`.
private final class PortRemovalWatcher {
    /// `kIOMessageServiceIsTerminated` from `IOKit/IOMessage.h`, a macro that Swift does not import.
    private static let serviceIsTerminated: UInt32 = 0xE000_0010

    private final class Callback {
        let run: () -> Void
        init(run: @escaping () -> Void) { self.run = run }
    }

    private let port: IONotificationPortRef
    private var notification: io_object_t = 0
    private let callback: Callback

    /// Returns `nil` for ports that IOKit does not know, such as pseudo terminals.
    init?(path: String, queue: DispatchQueue, onRemoval: @escaping () -> Void) {
        guard let service = SerialPortFinder.service(forPath: path) else { return nil }
        defer { IOObjectRelease(service) }
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return nil }
        self.port = port
        callback = Callback(run: onRemoval)
        IONotificationPortSetDispatchQueue(port, queue)
        let result = IOServiceAddInterestNotification(
            port, service, kIOGeneralInterest,
            { context, _, message, _ in
                guard message == PortRemovalWatcher.serviceIsTerminated, let context else { return }
                Unmanaged<Callback>.fromOpaque(context).takeUnretainedValue().run()
            },
            Unmanaged.passUnretained(callback).toOpaque(), &notification)
        guard result == KERN_SUCCESS else { return nil }
    }

    deinit {
        if notification != 0 { IOObjectRelease(notification) }
        IONotificationPortDestroy(port)
    }
}
#endif
