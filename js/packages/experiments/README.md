# @viaveritas/experiments

Feature flags, remote config and A/B tests for apps on ViaVeritas. Features, their rules per environment, experiments and
their metrics are made in the ViaVeritas portal; this package reads their values.

```sh
npm install @viaveritas/experiments
```

## In an app or a page (client key)

The API evaluates the rules and answers only this device's values. They are kept on the device, so the next start reads
them at once, even offline.

```ts
import {ViaVeritas} from '@viaveritas/core';
import {Experiments} from '@viaveritas/experiments';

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
import {ViaVeritas} from '@viaveritas/core';
import {LocalExperiments} from '@viaveritas/experiments';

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

MIT. Part of [ViaVeritas's SDKs](https://github.com/ViaVeritasApp/sdks).
