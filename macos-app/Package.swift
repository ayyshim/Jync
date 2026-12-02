// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Jync",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(name: "Multiplexer", targets: ["Multiplexer"]),
        .library(name: "ADBManager", targets: ["ADBManager"]),
        .library(name: "StreamDecoder", targets: ["StreamDecoder"]),
        .library(name: "WindowManager", targets: ["WindowManager"])
    ],
    targets: [
        .target(
            name: "Multiplexer",
            path: "Multiplexer"
        ),
        .target(
            name: "ADBManager",
            dependencies: ["Multiplexer"],
            path: "ADBManager"
        ),
        .target(
            name: "StreamDecoder",
            dependencies: ["Multiplexer"],
            path: "StreamDecoder"
        ),
        .target(
            name: "WindowManager",
            dependencies: ["Multiplexer", "StreamDecoder"],
            path: "WindowManager"
        )
    ]
)
