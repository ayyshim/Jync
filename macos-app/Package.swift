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
        .library(name: "StreamDecoder", targets: ["StreamDecoder"])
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
        )
    ]
)
