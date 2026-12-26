import Foundation

/// A Bluetooth LE device found by a ``BluetoothSerialScanner``.
public struct BluetoothSerialDevice: Hashable, Identifiable, Sendable {
    /// Identifies the device on this iPhone, iPad or Mac. Other devices see it under a different one.
    public let id: UUID
    public let name: String?
    /// Signal strength in dBm when it was found. Closer to 0 is stronger.
    public let signalStrength: Int
    /// The profile whose service the device advertises. `nil` if it advertises none of those searched for.
    public let profile: BluetoothSerialProfile?
}

/// Finds Bluetooth LE devices nearby.
///
/// ```swift
/// for try await device in BluetoothSerialScanner().devices() {
///     print(device.name ?? "Unnamed", device.id)
/// }
/// ```
///
/// Apps need an `NSBluetoothAlwaysUsageDescription` in their Info.plist, or the system ends them on first use.
/// Sandboxed Mac apps also need the `com.apple.security.device.bluetooth` entitlement.
public struct BluetoothSerialScanner: Sendable {
    private let profiles: [BluetoothSerialProfile]
    private let makeRadio: @Sendable () -> any BluetoothScanRadio

    /// - Parameter profiles: The profiles to look for. The first match wins if a device advertises several.
    public init(profiles: [BluetoothSerialProfile] = [.nordicUART, .hm10]) {
        self.init(profiles: profiles, makeRadio: { CoreBluetoothScanRadio() })
    }

    init(profiles: [BluetoothSerialProfile], makeRadio: @escaping @Sendable () -> any BluetoothScanRadio) {
        self.profiles = profiles
        self.makeRadio = makeRadio
    }

    /// Scans until the loop ends or its task is cancelled. The same device can come more than once, with a newer
    /// name or signal strength, so tell devices apart by `id`.
    ///
    /// Throws ``SerialError/bluetoothUnavailable(_:)`` if Bluetooth is off or not allowed.
    ///
    /// - Parameter includingOthers: Also report devices that advertise none of the profiles. Some modules
    ///   do not advertise their serial service and are only found this way.
    public func devices(includingOthers: Bool = false) -> AsyncThrowingStream<BluetoothSerialDevice, any Error> {
        AsyncThrowingStream { continuation in
            let radio = makeRadio()
            continuation.onTermination = { _ in radio.stop() }
            radio.start(services: includingOthers ? nil : profiles.map(\.service)) { [profiles] event in
                switch event {
                case .found(let advertisement):
                    continuation.yield(BluetoothSerialDevice(
                        id: advertisement.id,
                        name: advertisement.name,
                        signalStrength: advertisement.signalStrength,
                        profile: profiles.first { advertisement.services.contains($0.service) }))
                case .unavailable(let problem):
                    continuation.finish(throwing: SerialError.bluetoothUnavailable(problem))
                }
            }
        }
    }
}
