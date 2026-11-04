# @viaveritas/core

One app's connection to ViaVeritas, shared by every ViaVeritas package (`@viaveritas/experiments`, and those to come):
the app's key, the device's id kept on the device, what describes the device, and one queue of events sent in batches.

```ts
import {ViaVeritas} from '@viaveritas/core';

const client = new ViaVeritas({
  key: 'vvpk_live_…',                    // the app's key, from the portal (Integrations › Apps › Keys)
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

## React Native

```ts
import AsyncStorage from '@react-native-async-storage/async-storage';
import {AppState, Platform} from 'react-native';
import {appStateLifecycle, asyncStorage, ViaVeritas} from '@viaveritas/core';

const client = new ViaVeritas({
  key: 'vvpk_live_…',
  storage: asyncStorage(AsyncStorage),
  lifecycle: appStateLifecycle(AppState),
  headers: Platform.OS === 'android' ? {'x-app-package': 'com.example.shop'} : {'x-ios-bundle-id': 'com.example.shop'},
  attributes: {platform: Platform.OS, os_version: String(Platform.Version), app_version: '2.3.0'},
});
```

MIT. Part of [ViaVeritas's SDKs](https://github.com/ViaVeritasApp/sdks).
