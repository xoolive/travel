// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Travel",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/facebook/zstd", from: "1.5.6")
    ],
    targets: [
        // The Rust libraries (UniFFI) in one static library, built by
        // scripts/build-ffi.sh from ffi/: datalink's decoding, voracious'
        // VOR receiver, uplink1030's 1030 MHz receiver. One Swift module per
        // binding.
        .binaryTarget(name: "TravelFFI", path: "Vendor/TravelFFI/TravelFFI.xcframework"),
        .target(
            name: "Datalink",
            dependencies: ["TravelFFI"],
            path: "Vendor/Datalink",
            sources: ["Datalink.swift"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "VoraciousFFI",
            dependencies: ["TravelFFI"],
            path: "Vendor/VoraciousFFI",
            sources: ["VoraciousFFI.swift"],
            swiftSettings: [.swiftLanguageMode(.v5)],
            // The SDR drivers (USB) and the Morse monitor (sound output).
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
            ]
        ),
        .target(
            name: "Uplink1030",
            dependencies: ["TravelFFI"],
            path: "Vendor/Uplink1030",
            sources: ["Uplink1030.swift"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "Travel",
            dependencies: [.product(name: "libzstd", package: "zstd"), "Datalink", "Uplink1030", "VoraciousFFI"],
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
