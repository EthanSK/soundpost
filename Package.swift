// swift-tools-version: 6.2
import PackageDescription
let package = Package(
    name: "Soundpost", platforms: [.macOS(.v15)],
    products: [
        .library(name: "SoundpostClient", targets: ["SoundpostClient"]),
        .executable(name: "Soundpost", targets: ["Soundpost"]),
        .executable(name: "soundpostctl", targets: ["soundpostctl"])
    ],
    targets: [
        .target(name: "SoundpostClient"),
        .target(name: "SoundpostKit", dependencies: ["SoundpostClient"], linkerSettings: [.linkedLibrary("bsm")]),
        .executableTarget(name: "Soundpost", dependencies: ["SoundpostKit", "SoundpostClient"]),
        .executableTarget(name: "soundpostctl", dependencies: ["SoundpostClient"]),
        .testTarget(name: "SoundpostWindowTests", dependencies: ["Soundpost", "SoundpostKit"]),
        .testTarget(name: "SoundpostTests", dependencies: ["SoundpostKit", "SoundpostClient"])
    ], swiftLanguageModes: [.v5])
