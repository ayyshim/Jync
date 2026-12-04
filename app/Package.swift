// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Jync",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "JyncApp", targets: ["JyncApp"]),
        .executable(name: "JyncCameraExtensionHost", targets: ["JyncCameraExtensionHost"]),
        .library(name: "Multiplexer", targets: ["Multiplexer"]),
        .library(name: "ADBManager", targets: ["ADBManager"]),
        .library(name: "StreamDecoder", targets: ["StreamDecoder"]),
        .library(name: "WindowManager", targets: ["WindowManager"]),
        .library(name: "NotificationBridge", targets: ["NotificationBridge"]),
        .library(name: "CameraExtension", targets: ["CameraExtension"]),
        .library(name: "RemoteInputInjector", targets: ["RemoteInputInjector"]),
        .library(name: "MacDisplayHost", targets: ["MacDisplayHost"])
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
        ),
        .target(
            name: "MacDisplayHost",
            dependencies: ["Multiplexer"],
            path: "MacDisplayHost"
        ),
        .executableTarget(
            name: "JyncApp",
            dependencies: [
                "Multiplexer",
                "ADBManager",
                "StreamDecoder",
                "WindowManager",
                "NotificationBridge",
                "CameraExtension",
                "RemoteInputInjector",
                "MacDisplayHost"
            ],
            path: "JyncApp"
        ),
        .executableTarget(
            name: "JyncCameraExtensionHost",
            dependencies: ["CameraExtension"],
            path: "Extensions/JyncCameraExtension",
            exclude: ["Info.plist", "JyncCameraExtension.entitlements"]
        ),
        .testTarget(
            name: "JyncTests",
            dependencies: [
                "Multiplexer",
                "ADBManager",
                "StreamDecoder",
                "RemoteInputInjector"
            ],
            path: "Tests/JyncTests"
        )
    ]
)
