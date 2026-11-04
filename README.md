# ViaVeritas SDKs

The SDKs an organization's apps use to talk to ViaVeritas: feature flags, remote config and A/B tests first, and every
later ViaVeritas feature an app uses as another package on the same core. One key, one device id and one queue of events
per app, whatever it installs.

| Language | Packages | Install |
|---|---|---|
| JavaScript / TypeScript (web, Node, React, React Native) | [`@viaveritas/core`](js/packages/core), [`@viaveritas/experiments`](js/packages/experiments), [`@viaveritas/react`](js/packages/react) | `npm install @viaveritas/experiments` |
| Kotlin (Android, JVM) | `app.viaveritas:core`, `app.viaveritas:experiments` ([kotlin/](kotlin)) | `implementation("app.viaveritas:experiments:<version>")` |
| Swift (iOS, macOS, tvOS, watchOS) | `ViaVeritasCore`, `ViaVeritasExperiments` ([swift/](swift)) | Swift Package Manager: `https://github.com/ViaVeritasApp/sdks` |
| Dart (Flutter, servers) | [`viaveritas_core`](flutter/packages/viaveritas_core), [`viaveritas_experiments`](flutter/packages/viaveritas_experiments) | `dart pub add viaveritas_experiments` |

## Quick start (JS)

```sh
npm install @viaveritas/experiments
```

```ts
import {ViaVeritas} from '@viaveritas/core';
import {Experiments} from '@viaveritas/experiments';

const client = new ViaVeritas({key: 'vvpk_live_…', attributes: {app_version: '2.3.0'}});
const flags = new Experiments(client);
await flags.ready();

if (flags.getBoolean('new-checkout', false)) showNewCheckout();
flags.track('purchase', {amount: 24.9});
```

Keys come from the app's Keys tab in the ViaVeritas portal (Integrations › Apps). A **client key** (`vvpk_…`) goes in apps
and pages: the API answers only that device's values. A **server key** (`vvsk_…`) stays on servers: it downloads the rules
and evaluates locally (`LocalExperiments`). Each package's README has the rest.

## Layout

```
spec/                 what every SDK does: HTTP, the engine, behaviour; test-vectors/ every SDK and the API run
js/                   npm workspaces: packages/core, packages/experiments, packages/react
kotlin/               Gradle: core, experiments (app.viaveritas:*)
swift/                Sources/ViaVeritasCore, Sources/ViaVeritasExperiments; Package.swift is at the root
flutter/              a pub workspace: packages/viaveritas_core, packages/viaveritas_experiments (pure Dart)
Package.swift         at the root, since Swift Package Manager reads only the root
scripts/release.mjs   the version a branch releases, stamped into every language
.github/workflows/    ci.yml (build and test every SDK), release-tag.yml (cut a release), release-*.yml (publish)
VERSION               the next release, x.y.z, shared by every language
RELEASING.md          branches, versions, accounts, and how a release is cut
```

## Branches

`dev`, `staging` and `main` match ViaVeritas's environments. A push to `dev` releases `x.y.z-dev.N` (talking to
`api-dev.`), to `staging` `x.y.z-rc.N` (`api-staging.`), and running "Release tag" on `main` the release (`api.`), in every
language at once. See [RELEASING.md](RELEASING.md).

## Developing

```sh
cd js && npm install && npm run build && npm test            # JS
cd kotlin && ./gradlew test                                  # Kotlin (JDK 17)
swift test                                                   # Swift, from the root
cd flutter && dart pub get && (cd packages/viaveritas_core && dart test) && (cd packages/viaveritas_experiments && dart test)
```

Every language's tests run the shared test vectors.

Licensed under the [MIT License](LICENSE).
