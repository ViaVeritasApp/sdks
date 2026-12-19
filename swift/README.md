# ViaVeritas for Swift

`ViaVeritasSDK`, the one product of the Swift package at the repository's root, the core and every feature in one module
(iOS 15, macOS 12, tvOS 15, watchOS 8). No dependencies: Foundation and URLSession.

In Xcode: File › Add Package Dependencies…, paste `https://github.com/ViaVeritasApp/sdks`, choose "Up to Next Major
Version", and add the `ViaVeritasSDK` library to the app's target. In a `Package.swift`:

```swift
.package(url: "https://github.com/ViaVeritasApp/sdks", from: "0.2.0"),
// a target's dependencies:
.product(name: "ViaVeritasSDK", package: "sdks"),
```

The repository's tags are the releases: there is no registry to publish to, and nothing to sign in to.

Pre-releases are tags too: `exact: "0.2.0-rc.7"` (talking to `edge-staging.`), `exact: "0.2.0-dev.42"` (`edge-dev.`).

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

`device_id` must be an id your server issued or authenticated, never one a request makes up: every new one counts
toward the organization's monthly devices. A context without a `device_id` of 1 to 255 characters still gets its
value, but nothing is counted or sent for it, and its tracked events are dropped.

## Events

Events are checked against what the API takes before they are queued: one without a `device_id` of 1 to 255
characters, that can't be written as JSON, or over 32 KB is dropped (logged), a `user_id` over 255 characters is left
out, and a tracked event keeps only the properties the API takes (the first 50 by name, each a name of 1 to 64
characters and text up to 1024 characters, a finite number, yes or no, or `.null`). Lengths count UTF-16 code units,
as the API does. They are sent in batches of at most 500 events and 1 MB, and kept in storage (at most 1000 events and
1 MB per route); a full route drops the new event, never one already waiting. A batch the API refuses as malformed is
split until the one event refused alone is dropped, so one bad event never costs the others.

```sh
swift test    # from the repository's root; the shared test vectors included
```
