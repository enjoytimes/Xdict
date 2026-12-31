// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Dict",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "Dict",
            path: "Sources/Dict",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "DictTests",
            dependencies: ["Dict"],
            path: "Tests/DictTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
