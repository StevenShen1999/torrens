// swift-tools-version: 6.0
import PackageDescription

// Everything that does not need UIKit/SwiftUI lives here, so it builds and
// tests on the Mac with a plain `swift test`.
let package = Package(
    name: "TorrensKit",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "TorrensCore", targets: ["TorrensCore"]),
        .library(name: "TorrensTimetable", targets: ["TorrensTimetable"]),
        .library(name: "TorrensUpdate", targets: ["TorrensUpdate"]),
        .library(name: "TorrensLive", targets: ["TorrensLive"]),
        .library(name: "TorrensFixtures", targets: ["TorrensFixtures"]),
    ],
    targets: [
        .target(name: "TorrensCore"),
        .target(name: "TorrensTimetable", dependencies: ["TorrensCore"]),
        .target(name: "TorrensUpdate", dependencies: ["TorrensCore"]),
        .target(name: "TorrensLive", dependencies: ["TorrensCore"]),
        .target(name: "TorrensFixtures", path: "Tests/Fixtures", exclude: ["README.md"], resources: [.copy("Resources")]),
        .testTarget(name: "TorrensCoreTests", dependencies: ["TorrensCore", "TorrensFixtures"]),
        .testTarget(name: "TorrensTimetableTests", dependencies: ["TorrensTimetable", "TorrensFixtures"]),
        .testTarget(name: "TorrensUpdateTests", dependencies: ["TorrensUpdate", "TorrensFixtures"]),
        .testTarget(name: "TorrensLiveTests", dependencies: ["TorrensLive"]),
    ]
)
