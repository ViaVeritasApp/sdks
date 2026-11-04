// swift-tools-version: 5.9
// At the repository's root because Swift Package Manager reads only the root; the sources are under swift/.
// Released by the repository's tags (vX.Y.Z), in lockstep with every other language (see RELEASING.md).
import PackageDescription

let package = Package(
    name: "ViaVeritas",
    platforms: [.iOS(.v15), .macOS(.v12), .tvOS(.v15), .watchOS(.v8)],
    products: [
        .library(name: "ViaVeritasSDK", targets: ["ViaVeritasSDK"]),
    ],
    targets: [
        // One module: the core (Core/) and every feature on it (Experiments/), so an app imports ViaVeritasSDK alone.
        .target(name: "ViaVeritasSDK", path: "swift/Sources/ViaVeritasSDK"),
        .testTarget(name: "ViaVeritasSDKTests", dependencies: ["ViaVeritasSDK"], path: "swift/Tests/ViaVeritasSDKTests"),
    ]
)
