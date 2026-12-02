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
        .library(name: "WindowManager", targets: ["WindowManager"]),
        .library(name: "NotificationBridge", targets: ["NotificationBridge"]),
        .library(name: "CameraExtension", targets: ["CameraExtension"]),
        .library(name: "RemoteInputInjector", targets: ["RemoteInputInjector"])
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
        ),
        .target(
            name: "NotificationBridge",
            dependencies: ["Multiplexer"],
            path: "NotificationBridge"
        ),
        .target(
            name: "CameraExtension",
            dependencies: ["Multiplexer", "StreamDecoder"],
            path: "CameraExtension"
        ),
        .target(
            name: "RemoteInputInjector",
            dependencies: ["Multiplexer"],
            path: "RemoteInputInjector"
        )
    ]
)
