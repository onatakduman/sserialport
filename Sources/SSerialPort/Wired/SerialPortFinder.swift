#if os(macOS)
import Foundation
import IOKit
import IOKit.serial

/// A wired serial port of this Mac.
public struct SerialPortInfo: Hashable, Identifiable, Sendable {
    /// The path to open, such as `/dev/cu.usbserial-10`.
    public let path: String
    /// The path without `/dev/cu.`, such as `usbserial-10`.
    public let name: String
    /// The USB device behind the port, or `nil` if it is not a USB port.
    public let usb: USBDevice?

    public var id: String { path }

    public struct USBDevice: Hashable, Sendable {
        public let vendorID: Int
        public let productID: Int
        public let productName: String?
        public let manufacturer: String?
        public let serialNumber: String?
    }
}

/// Lists the wired serial ports of this Mac.
public enum SerialPortFinder {
    /// The ports that exist right now, sorted by name. The list includes ports built into macOS, such as
    /// `Bluetooth-Incoming-Port`.
    public static func ports() throws -> [SerialPortInfo] {
        var ports: [SerialPortInfo] = []
        try forEachService { service in
            guard let path = property(kIOCalloutDeviceKey, of: service) as? String else { return true }
            let name = path.hasPrefix("/dev/cu.") ? String(path.dropFirst("/dev/cu.".count)) : path
            ports.append(SerialPortInfo(path: path, name: name, usb: usbDevice(of: service)))
            return true
        }
        return ports.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// The registry entry of a port, or `nil` if the path is none, as with pseudo terminals. The caller releases it.
    static func service(forPath path: String) -> io_service_t? {
        var match: io_service_t?
        try? forEachService { service in
            guard [kIOCalloutDeviceKey, kIODialinDeviceKey].contains(where: { property($0, of: service) as? String == path })
            else { return true }
            IOObjectRetain(service)
            match = service
            return false
        }
        return match
    }

    private static func forEachService(_ body: (io_service_t) -> Bool) throws {
        var iterator: io_iterator_t = 0
        let result = IOServiceGetMatchingServices(
            kIOMainPortDefault, IOServiceMatching(kIOSerialBSDServiceValue), &iterator)
        guard result == KERN_SUCCESS else {
            throw SerialError.system(operation: "Listing the serial ports", code: result)
        }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard body(service) else { return }
        }
    }

    private static func property(_ key: String, of service: io_service_t) -> Any? {
        IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    private static func usbDevice(of service: io_service_t) -> SerialPortInfo.USBDevice? {
        // The USB device is a few levels above the port in the registry.
        func search(_ key: String) -> Any? {
            IORegistryEntrySearchCFProperty(
                service, kIOServicePlane, key as CFString, kCFAllocatorDefault,
                IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents))
        }
        guard let vendorID = search("idVendor") as? Int, let productID = search("idProduct") as? Int else { return nil }
        return SerialPortInfo.USBDevice(
            vendorID: vendorID,
            productID: productID,
            productName: search("USB Product Name") as? String,
            manufacturer: search("USB Vendor Name") as? String,
            serialNumber: search("USB Serial Number") as? String)
    }
}
#endif
