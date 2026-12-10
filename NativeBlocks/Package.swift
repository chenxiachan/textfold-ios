// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "TextFoldNativeBlocks",
    platforms: [.iOS(.v17), .macOS(.v13)],
    products: [.library(name: "TextFoldNativeBlocks", targets: ["TextFoldNativeBlocks"])],
    targets: [
        .target(name: "TextFoldNativeBlocks"),
        .testTarget(
            name: "TextFoldNativeBlocksTests",
            dependencies: ["TextFoldNativeBlocks"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
