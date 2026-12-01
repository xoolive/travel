// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Travel",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/facebook/zstd", from: "1.5.6")
    ],
    targets: [
        // datalink's decoding (Rust, UniFFI), built by scripts/build-datalink.sh.
        .binaryTarget(name: "DatalinkFFI", path: "Vendor/Datalink/DatalinkFFI.xcframework"),
        .target(
            name: "Datalink",
            dependencies: ["DatalinkFFI"],
            path: "Vendor/Datalink",
            exclude: ["DatalinkFFI.xcframework"],
            sources: ["Datalink.swift"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "Travel",
            dependencies: [.product(name: "libzstd", package: "zstd"), "Datalink"],
            path: "Sources/Travel",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "TravelTests",
            dependencies: ["Travel"],
            path: "Tests/TravelTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
