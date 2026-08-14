// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "AquaVoiceNativePoC",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "AquaVoiceNativePoC", targets: ["AquaVoiceNativePoC"])
    ],
    targets: [
        .executableTarget(
            name: "AquaVoiceNativePoC",
            path: "Sources/AquaVoiceNativePoC"
        )
    ]
)
