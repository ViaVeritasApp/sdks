# ViaVeritas SDKs

The SDKs an organization's apps use to talk to ViaVeritas: feature flags, remote config and A/B tests first, and every
later ViaVeritas feature an app uses in the same package, on the same core. One package per language, one key, one device
id and one queue of events per app.

| Language | Package | Install | Import |
|---|---|---|---|
| JavaScript / TypeScript (web, Node, React, React Native) | [`@viaveritasapp/sdk`](js/packages/sdk), and [`@viaveritasapp/react`](js/packages/react) for React's hooks | `npm install @viaveritasapp/sdk` | `import {…} from '@viaveritasapp/sdk'` |
| Kotlin (Android, JVM) | `app.viaveritas:sdk` ([kotlin/](kotlin)) | From the GitHub release (see its README) | `app.viaveritas.core.*`, `app.viaveritas.experiments.*` |
| Swift (iOS, macOS, tvOS, watchOS) | `ViaVeritasSDK` ([swift/](swift)) | Swift Package Manager: `https://github.com/ViaVeritasApp/sdks` | `import ViaVeritasSDK` |
| Dart (Flutter, servers) | [`viaveritas_sdk`](flutter/packages/viaveritas_sdk) | `dart pub add viaveritas_sdk` | `import 'package:viaveritas_sdk/viaveritas_sdk.dart';` |
| Go (servers, tools) | `github.com/ViaVeritasApp/sdks/go` ([go/](go)) | `go get github.com/ViaVeritasApp/sdks/go@latest` | `import "github.com/ViaVeritasApp/sdks/go/viaveritas"` |

Every [GitHub release](https://github.com/ViaVeritasApp/sdks/releases) also carries the JS SDK as one minified file
(`viaveritas.min.js`, for a `<script>` tag) and the Kotlin jar (with a Maven repository zip), and each language's README
says how to install without its registry: a `<script>` tag, the release's files for Gradle, the repository itself for
Swift Package Manager, pub and Go.

## Quick start (JS)

```sh
npm install @viaveritasapp/sdk
```

```ts
import {Experiments, ViaVeritas} from '@viaveritasapp/sdk';

const client = new ViaVeritas({key: 'vvpk_live_…', attributes: {app_version: '2.3.0'}});
const flags = new Experiments(client);
await flags.ready();

if (flags.getBoolean('new-checkout', false)) showNewCheckout();
flags.track('purchase', {amount: 24.9});
```

Keys come from the app's Keys tab in the ViaVeritas portal (Experiments › Apps). A **client key** (`vvpk_…`) goes in apps
and pages: the edge answers only that device's values. A **server key** (`vvsk_…`) stays on servers: it downloads the rules
and evaluates locally (`LocalExperiments`). Each language's README has the rest.

## Layout

```
spec/                 what every SDK does: HTTP, the engine, behaviour; test-vectors/ every SDK and the API run
js/                   npm workspaces: packages/sdk (src/core, src/experiments), packages/react
kotlin/               Gradle: sdk (app.viaveritas:sdk; packages app.viaveritas.core, app.viaveritas.experiments)
swift/                Sources/ViaVeritasSDK (Core/, Experiments/), Tests/ViaVeritasSDKTests; Package.swift is at the root
flutter/              a pub workspace: packages/viaveritas_sdk (lib/src/core, lib/src/experiments; pure Dart)
go/                   a Go module: viaveritas (one package; tagged go/vX beside vX)
Package.swift         at the root, since Swift Package Manager reads only the root
scripts/release.mjs   the version a branch releases, stamped into every language
.github/workflows/    ci.yml (build and test every SDK), release-tag.yml (cut a release), release-*.yml (publish, attach files)
VERSION               the next release, x.y.z, shared by every language
RELEASING.md          branches, versions, accounts, and how a release is cut
```

## Branches

`dev`, `staging` and `main` match ViaVeritas's environments. A push to `dev` releases `x.y.z-dev.N` (talking to
`edge-dev.`), to `staging` `x.y.z-rc.N` (`edge-staging.`), and a tag `vx.y.z` pushed on `main` the release (`edge.`), in every
language at once. See [RELEASING.md](RELEASING.md).

## Developing

```sh
cd js && npm install && npm run build && npm test            # JS
cd kotlin && ./gradlew test                                  # Kotlin (JDK 17)
swift test                                                   # Swift, from the root
cd flutter && dart pub get && (cd packages/viaveritas_sdk && dart test)
cd go && go test -race ./...                                # Go
```

Every language's tests run the shared test vectors.

Licensed under the [MIT License](LICENSE).
