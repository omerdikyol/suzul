// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Suzul",
    platforms: [.macOS("26.0")],
    targets: [
        .executableTarget(
            name: "Suzul",
            path: "Sources/Suzul",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
