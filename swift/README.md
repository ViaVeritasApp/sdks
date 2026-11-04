# ViaVeritas for Swift

`ViaVeritasSDK`, the one product of the Swift package at the repository's root, the core and every feature in one module
(iOS 15, macOS 12, tvOS 15, watchOS 8). No dependencies: Foundation and URLSession.

In Xcode: File › Add Package Dependencies…, paste `https://github.com/ViaVeritasApp/sdks`, choose "Up to Next Major
Version", and add the `ViaVeritasSDK` library to the app's target. In a `Package.swift`:

```swift
.package(url: "https://github.com/ViaVeritasApp/sdks", from: "0.1.0"),
// a target's dependencies:
.product(name: "ViaVeritasSDK", package: "sdks"),
```

The repository's tags are the releases: there is no registry to publish to, and nothing to sign in to.

Pre-releases are tags too: `exact: "0.1.0-rc.7"` (talking to `api-staging.`), `exact: "0.1.0-dev.42"` (`api-dev.`).

## In an app (client key)

```swift
import ViaVeritasSDK

let client = try ViaVeritas(key: "vvpk_live_…")
let flags = try Experiments(client: client)
await flags.ready()                                    // the first read, or 3 s with the values kept

flags.bool("new-checkout", default: false)            // the fallback when missing or of another type
flags.string("button-label", default: "Buy")
flags.number("free-shipping-from", default: 50)
flags.onChange { keys in render() }
flags.track("purchase", amount: 24.9)
flags.identify("u-42")
```

The SDK finds the platform, OS version, app version, language and the bundle id (`x-ios-bundle-id`, what the key may be
restricted to) by itself, keeps its state in `UserDefaults`, and sends events when the app goes to the background.

## On a server (server key)

```swift
let flags = try LocalExperiments(client: try ViaVeritas(key: serverKey))
await flags.ready()
if flags.bool("new-checkout", default: false, context: ["device_id": .string(deviceId), "country": "GR"]) { … }
```

```sh
swift test    # from the repository's root; the shared test vectors included
```
