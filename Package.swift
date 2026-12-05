// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Sweep",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "Sweep",
            path: "Sources/Sweep",
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedFramework("IOKit"),
                .linkedFramework("CoreServices"),
                .linkedFramework("ServiceManagement"),
            ]
        ),
        // `swift test`: engine checks via swift-testing, which ships with the Swift 6 toolchain (no Xcode needed).
        .testTarget(
            name: "SweepTests",
            dependencies: ["Sweep"],
            path: "Tests/SweepTests"
        ),
    ]
)
