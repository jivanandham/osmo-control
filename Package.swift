// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "OsmoControl",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "OsmoKit", targets: ["OsmoKit"]),
        .executable(name: "OsmoControl", targets: ["OsmoControl"]),
        .executable(name: "osmoctl", targets: ["osmoctl"]),
    ],
    targets: [
        // Protocol (DUML framing, checksums, gimbal commands) + CoreBluetooth transport.
        .target(name: "OsmoKit"),
        // SwiftUI desktop app.
        .executableTarget(name: "OsmoControl", dependencies: ["OsmoKit"]),
        // Command-line tool for scripting.
        .executableTarget(name: "osmoctl", dependencies: ["OsmoKit"]),
        .testTarget(name: "OsmoKitTests", dependencies: ["OsmoKit"]),
    ]
)
