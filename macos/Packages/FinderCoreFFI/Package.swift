// swift-tools-version: 6.2

import PackageDescription

// `swift test` links the debug dylib that `cargo build -p finder-core` writes to the repository's
// target/debug. The path is absolute and set only on the test target, so the app (which links and
// embeds target/release through its own Xcode settings) never gets a developer-machine rpath.
let cargoDebugDir = Context.packageDirectory + "/../../../target/debug"

let package = Package(
    name: "FinderCoreFFI",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .library(name: "FinderCoreFFI", targets: ["FinderCoreFFI"]),
    ],
    targets: [
        .target(
            name: "FinderCoreShims",
            path: "Sources/FinderCoreShims",
            publicHeadersPath: "include"
        ),
        .target(
            name: "FinderCoreFFI",
            dependencies: ["FinderCoreShims"],
            path: "Sources/FinderCoreFFI",
            linkerSettings: [
                .linkedLibrary("finder_core")
            ]
        ),
        .testTarget(
            name: "FinderCoreFFITests",
            dependencies: ["FinderCoreFFI"],
            path: "Tests/FinderCoreFFITests",
            linkerSettings: [
                .unsafeFlags([
                    "-L", cargoDebugDir,
                    "-Xlinker", "-rpath", "-Xlinker", cargoDebugDir
                ])
            ]
        ),
    ]
)
