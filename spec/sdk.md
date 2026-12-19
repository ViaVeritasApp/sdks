# How an SDK behaves

Every language's SDK is one package: a **core** (one app's connection: key, device id, storage, events) and each
ViaVeritas feature on top of it (`experiments` first; later ones join beside it, on the same core and in the same
package). An app installs one package and imports from one place.

## Core

- **Init** with the app's key; optionally the base URL, the device id, the user id, attributes, storage, and extra headers
  (`x-app-package`, `x-ios-bundle-id`). An invalid key (not `vvpk_`/`vvsk_` + `live`/`test`) fails at once.
- **Device id**: the app's own when given; else a random UUID v4 made once and kept in storage (`vv:device_id`), the same
  for every key on the device.
- **Storage** namespaced by the key's first 14 characters (`vv:<head>:<name>`), so two apps or two environments on one
  device never share state. Storage failing never fails the SDK: memory takes over.
- **Attributes**: what describes the device to rules; the SDK fills what it knows (`platform`, `language`, and on native
  platforms `os_version` and `app_version`), the app's own override them. Setting the user or attributes notifies the
  features, which read their values again.
- **Events**: queued per route, each stamped with the device id, user id and time unless it carries its own, and
  checked against what the API takes (`http.md`) before it is queued: one without a `device_id` of 1 to 255 characters,
  that can't be written as JSON, or over 32 KB is dropped (logged); a `user_id` over 255 is left out. Sent in batches of
  at most 500 events and 1 MB, every 10 s, when 50 wait, and when the app goes to the background (with keepalive on the
  web); kept in storage (at most 1000 events and 1 MB per route, none older than 7 days) so a closed app sends them on
  its next start. A full route drops the new event, never one already waiting. Kept in storage at most every 250 ms.
- **A batch's answer**: the network or the server failing (0, 408, 429, 5xx) waits 1 s doubling to 60 s, or the
  `Retry-After` (at most an hour). A batch refused as malformed (400, 413) is split in halves and sent again at once,
  until the one event refused alone is dropped, so one bad event never costs the others. A batch the server fails three
  times running (5xx) is split the same way, and the one event a split leaves is dropped only once other events got
  through since the split began (the edge is up); otherwise, and always for an event that was alone in its route, it
  waits like the rest. Any other refusal (401, 403…) drops the batch.
- **Close** sends what waits and stops the timers.
- Nothing throws into the app after init: failures are logged (errors only, unless the app passes a logger).

## Experiments with a client key (`Experiments`)

- On start: the values kept from the last run (if they were the same device's and the same user's) are served at once,
  then
  `POST evaluate` with the device's context. `ready()` resolves after that read, or after a timeout (3 s) with what is
  kept.
- Read again: on an interval (5 min), when the app comes back to the foreground and they are over a minute old, when the
  user or attributes change, and on `refresh()`. A failed read keeps the values held. A read whose answer comes after
  the user or attributes changed is thrown away and made again, so one context's values never reach another. A change
  of user drops the values held at once (the getters give the fallback) until the new user's are read.
- **Typed getters with a fallback**: `getBoolean`, `getString`, `getNumber`, `getJson`, and a generic `get` typed by its
  fallback. A missing value, `null`, or a value of another type gives the fallback. The server's value wins otherwise,
  defaults included.
- **Exposures**: reading a value whose reason is `experiment` queues one `exposure` event per feature, experiment and
  variant for the process's life. Reading it again doesn't; reading `evaluation(key)` or `all()` never does.
- `track(name, {amount, properties})` and `identify(userId)` queue their events; `identify` also sets the user.
- `onChange(listener)` is told the keys whose values changed.
- A server key is refused.

## Experiments with a server key (`LocalExperiments`)

- Downloads `GET config` on start and on an interval (30 s) with `If-None-Match`; a `304` or a failure keeps the
  ruleset held.
- Evaluates locally with the engine (`engine.md`) for a context the caller gives (`device_id` required). The
  `device_id` must be an id the app's server issued or authenticated, never one a request makes up: each new one counts
  toward the organization's monthly devices. A context whose `device_id` isn't text of 1 to 255 characters is evaluated,
  but nothing is counted or sent for it.
- The same typed getters, each taking the context. Reading a value counts the device: **one `identify` event per device
  a UTC day** (how a server's devices count toward the month), and an experiment's value queues its exposure once per
  device, feature, experiment and variant.
- `track(context, name, options)` for a device's events.
- A client key is refused: a server key never ships in an app.

## Naming across languages

| | JS/TS | Kotlin | Swift | Dart | Go |
|---|---|---|---|---|---|
| Package | `@viaveritasapp/sdk` | `app.viaveritas:sdk` | `ViaVeritasSDK` | `viaveritas_sdk` | `github.com/ViaVeritasApp/sdks/go` |
| Import | `from '@viaveritasapp/sdk'` | `app.viaveritas.core.*`, `app.viaveritas.experiments.*` | `import ViaVeritasSDK` | `package:viaveritas_sdk/viaveritas_sdk.dart` | `github.com/ViaVeritasApp/sdks/go/viaveritas` |
| Core | `ViaVeritas` | `ViaVeritas` | `ViaVeritas` | `ViaVeritas` | `Client` (`viaveritas.New`) |
| Client key | `Experiments` | `Experiments` | `Experiments` | `Experiments` | `Experiments` (`NewExperiments`) |
| Server key | `LocalExperiments` | `LocalExperiments` | `LocalExperiments` | `LocalExperiments` | `LocalExperiments` (`NewLocalExperiments`) |
| Getters | `getBoolean`, `getString`, `getNumber`, `getJson`, `get` | `getBoolean`, `getString`, `getDouble`, `getInt`, `getJson` | `bool`, `string`, `number`, `json` (`default:`) | `getBool`, `getString`, `getDouble`, `getInt`, `getJson` | `GetBool`, `GetString`, `GetFloat`, `GetInt`, `GetJSON` (the device first with a server key) |
| Values | JSON values | `JsonElement` (kotlinx.serialization) | `JSONValue` | JSON values (`Object?`) | `any` as `encoding/json` decodes it (`float64` numbers) |
| Waiting | `ready()` (Promise) | `ready()` (suspend) | `ready()` (async) | `ready()` (Future) | `Ready(ctx)` (blocks) |
| Platform pieces | `asyncStorage`, `appStateLifecycle` (React Native), browser by itself | a `KeyValueStorage` and a `Lifecycle` (Android: see `kotlin/README.md`) | `UserDefaults` and UIKit by themselves | a `KeyValueStorage` and a `Lifecycle` (Flutter: see the core's README) | `MemoryStorage` by itself, `FileStorage` for a tool; a `Lifecycle` only if the app has one |

Numbers are compared and turned into text as JavaScript does (`jsString`, `jsNumber` in each core): `5` is `"5"`,
`" 17 "` is 17, `"0x10"` is 16, `""` is 0. A port that formats or parses numbers its own way buckets differently.
