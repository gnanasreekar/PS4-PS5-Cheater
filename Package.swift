// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PS4Cheater",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "PS4Cheater", targets: ["PS4Cheater"])
    ],
    targets: [
        .executableTarget(
            name: "PS4Cheater",
            path: "Sources/PS4Cheater"
        )
    ]
)
