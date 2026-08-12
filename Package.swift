// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "HeatWatch",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "HeatWatch", targets: ["HeatWatch"])
    ],
    targets: [
        .executableTarget(
            name: "HeatWatch",
            path: "Sources/HeatWatch"
        )
    ]
)
