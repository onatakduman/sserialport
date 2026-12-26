// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "SSerialPort",
    platforms: [
        .iOS(.v16),
        .macOS(.v13),
    ],
    products: [
        .library(name: "SSerialPort", targets: ["SSerialPort"]),
    ],
    targets: [
        .target(name: "SSerialPort"),
        .testTarget(name: "SSerialPortTests", dependencies: ["SSerialPort"]),
    ]
)
