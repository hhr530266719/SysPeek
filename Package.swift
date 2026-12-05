// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SysPeek",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "SysPeekCore", targets: ["SysPeekCore"]),
        .executable(name: "syspeek", targets: ["SysPeekCLI"]),
        .executable(name: "SysPeekApp", targets: ["SysPeekApp"]),
    ],
    targets: [
        .target(
            name: "SysPeekCore",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "SysPeekCLI",
            dependencies: ["SysPeekCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "SysPeekApp",
            dependencies: ["SysPeekCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "SysPeekCoreTests",
            dependencies: ["SysPeekCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
