# @viaveritasapp/sdk

ViaVeritas for apps, in one package: one app's connection to ViaVeritas (the app's key, the device's id kept on the
device, what describes the device, and one queue of events sent in batches), and on it feature flags, remote config and
A/B tests. Features, their rules per environment, experiments and their metrics are made in the ViaVeritas portal; this
package reads their values.

```sh
npm install @viaveritasapp/sdk
```

### Without a bundler

The SDK is also one minified file (10 KB gzipped), in the npm package and attached to every
[GitHub release](https://github.com/ViaVeritasApp/sdks/releases). As a classic script, every export is under the global
`ViaVeritasSDK`:

```html
<script src="https://cdn.jsdelivr.net/npm/@viaveritasapp/sdk@0.1/dist/viaveritas.min.js"></script>
<script>
  const client = new ViaVeritasSDK.ViaVeritas({key: 'vvpk_live_…'});
  const flags = new ViaVeritasSDK.Experiments(client);
</script>
```

Or as a module: `import {ViaVeritas, Experiments} from 'https://cdn.jsdelivr.net/npm/@viaveritasapp/sdk@0.1/dist/viaveritas.min.mjs';`.
`@0.1` follows the newest 0.1.x; name an exact version in production, or copy the file from the release to serve it yourself.

## The client

```ts
import {ViaVeritas} from '@viaveritasapp/sdk';

const client = new ViaVeritas({
  key: 'vvpk_live_…',                    // the app's key, from the portal (Experiments › Apps › Keys)
  attributes: {app_version: '2.3.0'},    // what rules target: built-in ones and the app's own
});

client.setUserId('u-42');                // a signed-in user; null on sign-out
client.setAttributes({plan: 'pro'});     // null removes one
await client.close();                    // sends what waits
```

| Option | |
|---|---|
| `key` | A client key (`vvpk_…`) in an app or a page, a server key (`vvsk_…`) on a server |
| `baseUrl` | The host to call; a release's default is `https://edge.viaveritas.app` |
| `deviceId` | The app's own device id; else a random one, kept |
| `userId`, `attributes` | Who uses the device, and what describes it |
| `storage` | `localStorage` in a browser, memory elsewhere; `asyncStorage(AsyncStorage)` for React Native |
| `lifecycle` | The page's visibility in a browser; `appStateLifecycle(AppState)` for React Native |
| `headers` | A native app's `x-app-package` or `x-ios-bundle-id`, which its key may be restricted to |
| `flushInterval`, `flushAt` | Events go every 10 s, or at once when 50 wait |
| `fetch`, `timeout`, `logger` | `timeout` (10 s) covers the whole answer, its body included |

### Events

Events are stamped with the device id, the user id and the time, and checked against what the API takes before they
are queued: one without a `device_id` of 1 to 255 characters, that can't be written as JSON (a number that isn't finite
included), or over 32 KB is dropped with a warning, and a `user_id` over 255 characters is left out. A tracked event
keeps its first 50 valid properties (a name of 1 to 64 characters; text up to 1024 characters, a finite number, yes or
no, or null).

They are sent in batches of at most 500 events and 1 MB, and kept in storage until sent: at most 1000 events and 1 MB
per route, none older than 7 days. When a route is full, the new event is dropped (one warning until there is room
again), never one already waiting. A batch the network or the server failed is sent again later (1 s doubling to a
minute, or the API's `Retry-After`, an hour at most). A batch refused as malformed is split in halves until the one bad
event is dropped alone, so it never costs the others. One the server fails three times running is split the same way,
and the one event a split leaves is dropped only once other events got through since the split began; otherwise the API
is taken to be down and the event waits.

## In an app or a page (client key)

The API evaluates the rules and answers only this device's values. They are kept on the device, so the next start reads
them at once, even offline.

```ts
import {Experiments, ViaVeritas} from '@viaveritasapp/sdk';

const client = new ViaVeritas({key: 'vvpk_live_…', attributes: {app_version: '2.3.0'}});
const flags = new Experiments(client);
await flags.ready();                                   // the first read, or 3 s with the values kept

flags.getBoolean('new-checkout', false);              // the fallback when missing or of another type
flags.getString('button-label', 'Buy');
flags.getNumber('free-shipping-from', 50);
flags.getJson('onboarding', {steps: 3});

flags.onChange((keys) => render());                    // values read again: every 5 min, on coming back, on a new user
flags.track('purchase', {amount: 24.9});               // what metrics count
flags.identify('u-42');                                // a signed-in user
```

Reading a value an experiment gave reports the exposure (once per variant), which is what the experiment's results count.
`evaluation(key)` says how a value was decided without reporting anything.

The values kept are the device's and the user's: a new start serves them only to the same user. A change of user drops
the values held at once (the getters answer their fallbacks) until the new user's are read, and a read whose answer
comes after the user or the attributes changed is thrown away and made again.

## On a server (server key)

The whole ruleset is downloaded (and asked for again every 30 s, answered 304 while unchanged) and every device
evaluated here, with the same engine as the API.

```ts
import {LocalExperiments, ViaVeritas} from '@viaveritasapp/sdk';

const client = new ViaVeritas({key: process.env.VIAVERITAS_SERVER_KEY!});
const flags = new LocalExperiments(client);
await flags.ready();

const device = {device_id: session.deviceId, user_id: user.id, country: 'GR', plan: user.plan}; // an id your server issued
if (flags.getBoolean('new-checkout', false, device)) { /* … */ }
flags.track(device, 'purchase', {amount: 24.9});
```

Each device a server evaluates is told to ViaVeritas once a day: that is how it counts toward the month's active devices.
So `device_id` must be an id your server issued or authenticated (a signed-in account's, a session your server made),
never a value taken as the request sends it: every new id counts toward the organization's monthly devices. A context
whose `device_id` isn't text of 1 to 255 characters is still evaluated, but nothing is counted or sent for it, and
`track` drops its event with a warning. Never ship a server key in an app.

The engine (`murmur3`, `bucket`, `compareVersions`, `matches`, `evaluateFeature`) is exported too.

## React Native

```ts
import AsyncStorage from '@react-native-async-storage/async-storage';
import {AppState, Platform} from 'react-native';
import {appStateLifecycle, asyncStorage, ViaVeritas} from '@viaveritasapp/sdk';

const client = new ViaVeritas({
  key: 'vvpk_live_…',
  storage: asyncStorage(AsyncStorage),
  lifecycle: appStateLifecycle(AppState),
  headers: Platform.OS === 'android' ? {'x-app-package': 'com.example.shop'} : {'x-ios-bundle-id': 'com.example.shop'},
  attributes: {platform: Platform.OS, os_version: String(Platform.Version), app_version: '2.3.0'},
});
```

For React's hooks, add [`@viaveritasapp/react`](../react).

MIT. Part of [ViaVeritas's SDKs](https://github.com/ViaVeritasApp/sdks).
