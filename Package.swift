// swift-tools-version: 5.9
// At the repository's root because Swift Package Manager reads only the root; the sources are under swift/.
// Released by the repository's tags (vX.Y.Z), in lockstep with every other language (see RELEASING.md).
import PackageDescription

let package = Package(
    name: "ViaVeritas",
    platforms: [.iOS(.v15), .macOS(.v12), .tvOS(.v15), .watchOS(.v8)],
    products: [
        .library(name: "ViaVeritasCore", targets: ["ViaVeritasCore"]),
        .library(name: "ViaVeritasExperiments", targets: ["ViaVeritasExperiments"]),
    ],
    targets: [
        .target(name: "ViaVeritasCore", path: "swift/Sources/ViaVeritasCore"),
        .target(name: "ViaVeritasExperiments", dependencies: ["ViaVeritasCore"], path: "swift/Sources/ViaVeritasExperiments"),
        .testTarget(name: "ViaVeritasCoreTests", dependencies: ["ViaVeritasCore"], path: "swift/Tests/ViaVeritasCoreTests"),
        .testTarget(name: "ViaVeritasExperimentsTests", dependencies: ["ViaVeritasExperiments"], path: "swift/Tests/ViaVeritasExperimentsTests"),
    ]
)
