// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Jync",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(name: "Multiplexer", targets: ["Multiplexer"])
    ],
    targets: [
        .target(
            name: "Multiplexer",
            path: "Multiplexer"
        )
    ]
)
