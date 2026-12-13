// swift-tools-version:5.9
import PackageDescription

// The Zig core ships as a static-library XCFramework. Build it first:
//   scripts/make-xcframework.sh      -> dist/CZmd.xcframework
// SwiftPM doesn't rebuild it: rerun the script after changing src/ or include/.
// For distribution, replace `path:` with `url:` + `checksum:` of a release zip.
let package = Package(
    name: "Zmd",
    platforms: [.macOS(.v13), .iOS(.v16)],
    products: [
        .library(name: "Zmd", targets: ["Zmd"]),
    ],
    targets: [
        .binaryTarget(name: "CZmd", path: "dist/CZmd.xcframework"),
        .target(name: "Zmd", dependencies: ["CZmd"]),
        .executableTarget(name: "zmd-demo", dependencies: ["Zmd"], path: "Examples/zmd-demo"),
        .testTarget(name: "ZmdTests", dependencies: ["Zmd"]),
    ]
)
