# SSerialPort

[![Build and test](https://github.com/onatakduman/sserialport/actions/workflows/build-and-test.yml/badge.svg)](https://github.com/onatakduman/sserialport/actions/workflows/build-and-test.yml)

Serial communication for Apple apps with one Swift concurrency API: wired ports on the Mac, Bluetooth LE serial
modules, and serial devices behind a TCP bridge.

```swift
import SSerialPort

let connection = SerialConnection.wired(path: "/dev/cu.usbserial-10", settings: SerialSettings(baudRate: 9600))
try await connection.open()
try await connection.write(Data("AT\r\n".utf8))

for try await line in connection.incoming.packets(delimitedBy: Data("\r\n".utf8)) {
    print(String(decoding: line, as: UTF8.self))
}
```

SSerialPort is the Apple counterpart of the Kotlin library
[kserialport](https://github.com/onatakduman/android-k-serialport). It has no dependencies.

> **Status:** first version, not released yet. It has not been tried with real serial hardware so far.
> See [What was tested](#what-was-tested).

## What works on which device

| Connection | iPhone | iPad | Mac |
|---|---|---|---|
| USB serial adapter or board (FTDI, CP210x, CH340, Arduino, ...) | No | No | Yes, if macOS shows it as `/dev/cu.*` |
| Bluetooth LE module (Nordic UART, HM-10, your own UUIDs) | Yes | Yes | Yes |
| TCP bridge (ser2net, ESP32 or ESP8266 in transparent mode) | Yes | Yes | Yes |
| Classic Bluetooth module (HC-05, HC-06) | No | No | Only if macOS shows it as `/dev/cu.*` |

"Yes" means that the system allows it and the library supports it, not that it was tried on that device.
Mac Catalyst apps get Bluetooth LE and TCP, but no wired ports.

### Why there is no USB on iPhone and iPad

The systems do not allow it. On an iPhone, no library can change that.

- **iPhone:** iOS has no public API for USB serial adapters. Drivers need DriverKit, which exists for the Mac and
  for iPads with an M-series chip ([documentation](https://developer.apple.com/documentation/driverkit)). Apple's
  support confirmed that it is [only available on iPads](https://developer.apple.com/forums/thread/775578), not on
  iPhones.
- **iPad:** An M-series iPad can run a USB driver, but your app has to bring its own, with an entitlement that
  Apple grants on request. Apple's ready-made framework for serial drivers,
  [USBSerialDriverKit](https://developer.apple.com/documentation/usbserialdriverkit), is for macOS only, and an app
  [cannot open serial ports on iPadOS](https://developer.apple.com/forums/thread/803273). This package contains no
  such driver.
- **Certified cables:** Accessories from Apple's MFi program work through the ExternalAccessory framework, with a
  protocol of their manufacturer. This package does not cover them.

HC-05 and HC-06 modules use the serial profile of classic Bluetooth, which iOS and iPadOS open to MFi accessories only.
Take a Bluetooth LE module instead. If you need a cable on an iPhone or iPad, put a small network bridge next to the device and use TCP.

## Requirements

- iOS 16, iPadOS 16 or macOS 13
- Swift 6.0 or later

## Installation

There is no tagged release yet, so depend on the branch:

```swift
.package(url: "https://github.com/onatakduman/sserialport", branch: "main")
```

Then add `"SSerialPort"` to the dependencies of your target.

### Permissions

| Connection | Info.plist | Sandboxed Mac apps also need |
|---|---|---|
| Wired | nothing | `com.apple.security.device.serial` |
| Bluetooth LE | `NSBluetoothAlwaysUsageDescription` | `com.apple.security.device.bluetooth` |
| TCP | `NSLocalNetworkUsageDescription` | `com.apple.security.network.client` |

Without the Bluetooth text the system ends your app on first use. The local network text is for iOS, iPadOS and
macOS 15 or later.

## Usage

### Wired ports (macOS)

```swift
for port in try SerialPortFinder.ports() {
    print(port.path, port.usb?.productName ?? "not a USB device")
}

let connection = SerialConnection.wired(
    path: "/dev/cu.usbserial-10",
    settings: SerialSettings(baudRate: 250_000, dataBits: .seven, parity: .even, stopBits: .two, flowControl: .rtsCts)
)
try await connection.open()
try await connection.setDTR(false)
try await connection.setRTS(true)
```

Any baud rate can be asked for. If the driver refuses it, `open()` throws `SerialError.unsupportedSetting`.

macOS switches DTR on when a port opens, which restarts many Arduino and ESP32 boards. `SerialSettings(dtr: false)`
switches it off right after opening, but the short pulse before that may still restart the board.

### Bluetooth LE

```swift
for try await device in BluetoothSerialScanner().devices() {
    guard let profile = device.profile else { continue }
    let connection = SerialConnection.bluetooth(device, profile: profile)
    try await connection.open()
    try await connection.write(Data("hello".utf8))
    break
}
```

`.nordicUART` and `.hm10` (service FFE0, characteristic FFE1) are built in. For other modules pass their UUIDs:

```swift
let profile = try BluetoothSerialProfile(
    service: "49535343-FE7D-4AE5-8FA9-9FAFD205E455",
    writeCharacteristic: "49535343-8841-43F4-A8D4-ECBE34729BB3",
    notifyCharacteristic: "49535343-1E4D-4BD9-BA61-23C647249616"
)
let scanner = BluetoothSerialScanner(profiles: [profile])
```

Long writes are split into the size that both sides agreed on. The baud rate is a setting of the module.

### TCP

```swift
let connection = SerialConnection.tcp(host: "192.168.1.50", port: 4000)
try await connection.open()
```

The bridge has to pass raw bytes. Telnet and RFC 2217 are not supported, so set the baud rate on the bridge.

### Reading packets

`connection.incoming` delivers bytes in chunks of any size. To get whole messages, choose how they are separated:

```swift
let lines = connection.incoming.packets(delimitedBy: Data("\n".utf8))
let records = connection.incoming.packets(ofLength: 16)
let frames = connection.incoming.packets(idleGap: .milliseconds(20))
```

The idle gap is measured when bytes reach the app. USB, Bluetooth and networks deliver them in bursts, so choose it
well above the gap in your protocol. For anything else, write a `PacketFramer`. This one reads a length byte and
then that many bytes:

```swift
struct LengthPrefixFramer: PacketFramer {
    func nextPacket(from buffer: inout Data) -> Data? {
        guard let length = buffer.first, buffer.count > Int(length) else { return nil }
        let packet = buffer.dropFirst().prefix(Int(length))
        buffer.removeFirst(1 + Int(length))
        return packet
    }
}

let messages = connection.incoming.packets(using: LengthPrefixFramer())
```

To ask and wait for the answer, keep one iterator. A new loop would lose bytes that the old one has already taken:

```swift
var replies = connection.incoming.packets(delimitedBy: Data("\r\n".utf8)).makeAsyncIterator()
try await connection.write(Data("VERSION\r\n".utf8))
let version = try await replies.next()
try await connection.write(Data("STATUS\r\n".utf8))
let status = try await replies.next()
```

Several loops can read the same connection at once. Each one gets all data that arrives after it started.

### Errors and closing

Every call throws `SerialError`, or `CancellationError` if its task was cancelled. When a cable is pulled, a module goes
out of range or a bridge closes the socket, reading loops and writes throw `SerialError.disconnected`. After `close()`,
loops end without an error.

```swift
do {
    for try await data in connection.incoming {
        print(data.count, "bytes")
    }
} catch SerialError.disconnected(let reason) {
    print("Lost:", reason)
    try await connection.open()
}
await connection.close()
```

A write returns when the system has taken the bytes, which can be before they are on the wire. It waits as long as
the other side holds its flow control line. Cancel the task to give up.

### Your own transport

Implement `SerialTransport` and pass it to `SerialConnection(transport:)`. This is also a simple way to test an app
without a device.

## Not included

- The start/end marker, length prefix and preamble framings of kserialport. Use a `PacketFramer`.
- Reading CTS, DSR, DCD and RI, and sending a break
- Mark and space parity, and 1.5 stop bits
- Telnet and RFC 2217 over TCP
- Classic Bluetooth, MFi accessories and iPad USB drivers

## What was tested

Checked on one Mac with macOS 27.2, Xcode 27.3 (Swift 6.4) and an iPhone simulator with iOS 27.3:

- The package builds for macOS (Apple silicon and Intel), iOS and Mac Catalyst.
- The wired transport works over a pseudo terminal: both directions, large writes, frame settings, closing, reopening
  and the other side going away.
- TCP works against a local server.
- The Bluetooth logic works against a simulated radio: discovery steps, splitting of writes, cancelled and refused
  writes, lost connections.

GitHub Actions builds the package and runs the same tests on macOS 15 and macOS 26, each with an iPhone simulator.
The badge at the top shows the latest result.

**Not tried so far:**

- Any real hardware: USB adapters, Bluetooth modules, network bridges
- What a pseudo terminal cannot show: non-standard baud rates taking effect, DTR and RTS, a port that another
  app has open, and the removal message from IOKit
- The thin layer that calls Core Bluetooth, and scanning with a real radio
- Physical iPhones and iPads
- Sandboxed apps
- Systems older than these, and Swift compilers older than 6.1

If you try one of these, please open an issue and say how it went.

## Tests

`swift test` needs no hardware. The wired tests run on macOS only.

## License

[Apache License 2.0](LICENSE)
