// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AirPodsMicPin",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "AirPodsMicPin", targets: ["AirPodsMicPin"]),
    ],
    targets: [
        // Pure decision logic: no CoreAudio, no AppKit. Unit-tested.
        .target(name: "MicPinCore"),
        // CoreAudio + AppKit glue: the menu-bar app.
        .executableTarget(
            name: "AirPodsMicPin",
            dependencies: ["MicPinCore"],
            linkerSettings: [
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("AppKit"),
                .linkedFramework("ServiceManagement"),
            ]
        ),
        .testTarget(name: "MicPinCoreTests", dependencies: ["MicPinCore"]),
    ]
)
