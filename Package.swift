// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "PeerCam",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "PeerCam", targets: ["PeerCam"])],
    targets: [
        .target(name: "PeerCamCrypto", path: "Sources/PeerCamCrypto", publicHeadersPath: "include",
                cSettings: [.headerSearchPath("../../Vendor/BoringSSL/include")],
                linkerSettings: [.unsafeFlags(["-L", "Vendor/BoringSSL/lib"]), .linkedLibrary("crypto"), .linkedLibrary("c++")]),
        .target(name: "PeerCamCore", dependencies: ["PeerCamCrypto"]),
        .executableTarget(name: "PeerCam", dependencies: ["PeerCamCore"]),
        .testTarget(name: "PeerCamCoreTests", dependencies: ["PeerCamCore"]),
        .testTarget(name: "PeerCamRecoveryTests", dependencies: ["PeerCam", "PeerCamCore"])
    ]
)
