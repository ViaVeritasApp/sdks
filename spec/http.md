# HTTP

The edge (experiments-edge) answers these routes, on hosts apart from the API's. Base URL by environment:
`https://edge-dev.viaveritas.app`, `https://edge-staging.viaveritas.app`, `https://edge.viaveritas.app`. A build's default
is its channel's (see `RELEASING.md`); an app may pass its own.

## Keys

Every request sends the app's key as `Authorization: Bearer <key>`. A key reads what it is:

| Prefix | Kind | Where it lives |
|---|---|---|
| `vvpk_live_…`, `vvpk_test_…` | client | inside an app or a page: public |
| `vvsk_live_…`, `vvsk_test_…` | server | on a server only: secret |

A key names one of the app's own environments, whose rules it reads. Its middle part says only that environment's kind:
`live` production, `test` development (a staging environment is of kind development).

A client key may be restricted, by the organization, to where it is used. These keep casual reuse out and prove nothing:

- Android package names: the SDK sends `x-app-package: <package name>`.
- iOS bundle ids: the SDK sends `x-ios-bundle-id: <bundle id>`.
- Web origins: the browser sends `Origin` (or `Referer`) itself.

Every request also sends `x-viaveritas-sdk: <language>/<version>` (`js/0.1.0`, `kotlin/0.1.0`).

## `POST experiments/v1/evaluate` (any key)

The values of every feature for one device, evaluated by the edge. A client key's way: the rules never reach the device.

```json
{"context": {"device_id": "3f0c…", "user_id": "u-42", "platform": "android", "app_version": "2.3.0", "plan": "pro"}}
```

`context` holds at most 100 attributes, each name 1–64 characters, each value text (≤ 1024), a number, yes or no, or
null. `device_id` (1–255) is required. For a client key, the edge fills `platform` from the key and `country` from the
caller's address when the context leaves them out.

`200`:

```json
{"version": "9b1e…", "features": {
  "new-checkout": {"value": true, "reason": "rollout", "rule_id": "…"},
  "button-label": {"value": "Buy now", "reason": "experiment", "rule_id": "…", "experiment_id": "…", "variant": "treatment"},
  "limit": {"value": 5, "reason": "default"}
}}
```

`reason` is one of `unknown`, `override`, `disabled`, `prerequisite`, `force`, `rollout`, `experiment`, `default`,
`quota` (see `engine.md`). Past the organization's monthly allowance of devices, a device first seen this month gets every
feature's default with `quota`; a test device is served regardless.

## `GET experiments/v1/config` (server keys only)

The whole compiled ruleset of the key's app and environment, for evaluating locally (`engine.md`'s `TRuleset`).

- Send `If-None-Match: "<version>"` with the version held: `304` with no body while it is unchanged.
- `200`: `{"version": "…", "ruleset": {…}}`, with `ETag: "<version>"`.
- A client key gets `403`.

## `POST experiments/v1/events` (any key)

```json
{"events": [
  {"type": "exposure", "device_id": "…", "feature": "button-label", "value": "Buy now", "rule_id": "…", "experiment_id": "…", "variant": "treatment", "timestamp": "2026-11-03T10:15:00.000Z"},
  {"type": "track", "device_id": "…", "name": "purchase", "amount": 24.9, "properties": {"sku": "A-1"}},
  {"type": "identify", "device_id": "…", "user_id": "u-42"}
]}
```

1 to 500 events, a body of at most 1 MB (`413` past it), each event at most 32 KB as JSON. **Only these fields are
accepted** (any other refuses the whole batch):

| Field | | |
|---|---|---|
| `type` | required | `exposure`, `track` or `identify` |
| `device_id` | required | 1–255 |
| `user_id` | | ≤ 255 |
| `timestamp` | | ISO 8601 with an offset; when it happened. Missing, older than 7 days or more than a minute ahead: when it arrived |
| `feature`, `value`, `rule_id`, `experiment_id`, `variant` | exposure | `feature` required; the rest as the evaluation gave them |
| `name`, `amount`, `properties` | track | `name` required (1–128); `amount` a finite number (what Sum and Average metrics add up); `properties` ≤ 50, names 1–64, values text (≤ 1024), number, yes or no, null |
| `platform` (≤ 32), `app_version` (≤ 64), `os_version` (≤ 64), `language` (≤ 16), `country` (2 letters) | | the device's description |

`202`: `{"accepted": <n>}`. Every device named counts toward the month's active devices: this is how a server key's
devices are counted (an `identify` per device a day, see `sdk.md`).

## Errors

A refusal's body is `{"status_code", "message", "message_code", "timestamp", "request"}`.

| Status | `message_code` | Meaning | The SDK |
|---|---|---|---|
| 400 | (validation) | The body is malformed | Events: splits the batch until the event refused alone is dropped; logs it |
| 413 | | The body is over its limit | Same as 400 |
| 401 | `app.key-invalid`, `app.key-expired` | Unknown, revoked or expired key | Keeps the values held; logs it |
| 403 | `app.key-restricted` | A client key used from where it isn't allowed | Same |
| 403 | `auth.insufficient-perk` | The organization's plan has no experiments | Same |
| 429 | | Throttled; `Retry-After` in seconds | Waits as told (at most an hour), then retries |
| 5xx, network | | | Retries with backoff; events failed three times running are split (`sdk.md`) |

Throttles: `evaluate` and `events` 300 a minute per key and address, `config` 120 a minute per key.
