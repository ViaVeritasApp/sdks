# @viaveritasapp/sdk

ViaVeritas for apps, in one package: one app's connection to ViaVeritas (the app's key, the device's id kept on the
device, what describes the device, and one queue of events sent in batches), and on it feature flags, remote config and
A/B tests. Features, their rules per environment, experiments and their metrics are made in the ViaVeritas portal; this
package reads their values.

```sh
npm install @viaveritasapp/sdk
```

### Without a bundler

The SDK is also one minified file (8 KB gzipped), in the npm package and attached to every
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
| `baseUrl` | The API; a release's default is `https://api.viaveritas.app` |
| `deviceId` | The app's own device id; else a random one, kept |
| `userId`, `attributes` | Who uses the device, and what describes it |
| `storage` | `localStorage` in a browser, memory elsewhere; `asyncStorage(AsyncStorage)` for React Native |
| `lifecycle` | The page's visibility in a browser; `appStateLifecycle(AppState)` for React Native |
| `headers` | A native app's `x-app-package` or `x-ios-bundle-id`, which its key may be restricted to |
| `flushInterval`, `flushAt` | Events go every 10 s, or at once when 50 wait |
| `fetch`, `timeout`, `logger` | |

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

## On a server (server key)

The whole ruleset is downloaded (and asked for again every 30 s, answered 304 while unchanged) and every device
evaluated here, with the same engine as the API.

```ts
import {LocalExperiments, ViaVeritas} from '@viaveritasapp/sdk';

const client = new ViaVeritas({key: process.env.VIAVERITAS_SERVER_KEY!});
const flags = new LocalExperiments(client);
await flags.ready();

const device = {device_id: request.deviceId, user_id: user.id, country: 'GR', plan: user.plan};
if (flags.getBoolean('new-checkout', false, device)) { /* … */ }
flags.track(device, 'purchase', {amount: 24.9});
```

Each device a server evaluates is told to ViaVeritas once a day: that is how it counts toward the month's active devices.
Never ship a server key in an app.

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
