// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DrishCamera",
    platforms: [.iOS(.v17)],
    products: [
        .library(name: "DrishCamera", targets: ["DrishCamera"]),
    ],
    targets: [
        .target(name: "DrishCamera"),
        // Pure logic only (crop maths, recording clock, format choice): `swift test`
        // runs these on a Mac, where the UIKit files compile to nothing.
        .testTarget(name: "DrishCameraTests", dependencies: ["DrishCamera"]),
    ]
)
