// swift-tools-version: 6.0
import PackageDescription

// SwiftUI screens and their view models. iOS only; test with xcodebuild on a
// simulator (see the root README).
let package = Package(
    name: "TorrensUI",
    platforms: [.iOS(.v18)],
    products: [
        .library(name: "TorrensUI", targets: ["TorrensUI"])
    ],
    dependencies: [
        .package(path: "../TorrensKit")
    ],
    targets: [
        .target(name: "TorrensUI", dependencies: [.product(name: "TorrensCore", package: "TorrensKit")]),
        .testTarget(name: "TorrensUITests", dependencies: ["TorrensUI", .product(name: "TorrensCore", package: "TorrensKit")]),
    ]
)
