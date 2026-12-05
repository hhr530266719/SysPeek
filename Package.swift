// swift-tools-version: 5.9
import PackageDescription

// The manifest stays at tools-version 5.9 on purpose.
//
// With 6.0 the targets carried `swiftSettings: [.swiftLanguageMode(.v5)]`. That
// is the same language mode as 5.9 gives by default, but it broke universal
// builds: `swift build --arch arm64 --arch x86_64` delegates to xcodebuild, and
// Xcode 16's toolchain reports "SWIFT_VERSION '' is unsupported" for targets
// whose language mode comes from that setting. Dropping back to 5.9 keeps Swift
// 5 semantics and makes the two-architecture build work on older toolchains too.
let package = Package(
    name: "SysPeek",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "SysPeekCore", targets: ["SysPeekCore"]),
        .executable(name: "syspeek", targets: ["SysPeekCLI"]),
        .executable(name: "SysPeekApp", targets: ["SysPeekApp"]),
    ],
    targets: [
        .target(name: "SysPeekCore"),
        .executableTarget(name: "SysPeekCLI", dependencies: ["SysPeekCore"]),
        .executableTarget(name: "SysPeekApp", dependencies: ["SysPeekCore"]),
        .testTarget(name: "SysPeekCoreTests", dependencies: ["SysPeekCore"]),
    ]
)
