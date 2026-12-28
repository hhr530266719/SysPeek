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
        // DDC/CI transport for external-display volume control on Apple Silicon.
        // Based on m1ddc (MIT); see Sources/CDDC/LICENSE-m1ddc.
        .target(
            name: "CDDC",
            path: "Sources/CDDC",
            publicHeadersPath: "include",
            cSettings: [
                // m1ddc's vendored sources are manual-retain/release ObjC (non-ARC).
                .unsafeFlags(["-fno-objc-arc"]),
            ],
            linkerSettings: [
                .linkedFramework("CoreDisplay"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("IOKit"),
                .linkedFramework("ApplicationServices"),
            ]
        ),
        .executableTarget(name: "SysPeekCLI", dependencies: ["SysPeekCore"]),
        .executableTarget(name: "SysPeekApp", dependencies: ["SysPeekCore", "CDDC"]),
        .testTarget(name: "SysPeekCoreTests", dependencies: ["SysPeekCore"]),
    ]
)
