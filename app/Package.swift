// swift-tools-version:5.10
import PackageDescription

// Two front ends share one engine:
//   zcode-migrate   the command-line tool (the reference implementation of SPEC.md)
//   ZCodeTransfer   the Mac app for non-technical users
let package = Package(
    name: "zcode-migrate",
    platforms: [
        // ZCode itself requires macOS 13 and, in the build distributed so far, Apple Silicon.
        .macOS(.v13)
    ],
    targets: [
        .target(
            name: "ZCodeMigrateCore",
            path: "Sources/ZCodeMigrateCore"
        ),
        .executableTarget(
            name: "zcode-migrate",
            dependencies: ["ZCodeMigrateCore"],
            path: "Sources/zcode-migrate"
        ),
        // The screens and the flow behind them, kept apart from the app bundle so that both can
        // be exercised without a window.
        .target(
            name: "ZCodeTransferUI",
            dependencies: ["ZCodeMigrateCore"],
            path: "Sources/ZCodeTransferUI"
        ),
        .executableTarget(
            name: "ZCodeTransfer",
            dependencies: ["ZCodeTransferUI"],
            path: "Sources/ZCodeTransfer"
        ),
        // Renders every screen, light and dark, to images: the way to review the app's looks
        // without clicking through it. Run with Scripts/snapshots.sh.
        .executableTarget(
            name: "Snapshots",
            dependencies: ["ZCodeTransferUI"],
            path: "Sources/Snapshots"
        ),
        // The seeded "two Macs" that the tests of the engine and of the app run against.
        .target(
            name: "TestWorld",
            dependencies: ["ZCodeMigrateCore"],
            path: "Sources/TestWorld"
        ),
        .testTarget(
            name: "ZCodeMigrateCoreTests",
            dependencies: ["ZCodeMigrateCore", "TestWorld"],
            path: "Tests/ZCodeMigrateCoreTests"
        ),
        .testTarget(
            name: "ZCodeTransferUITests",
            dependencies: ["ZCodeTransferUI", "ZCodeMigrateCore", "TestWorld"],
            path: "Tests/ZCodeTransferUITests"
        )
    ]
)
