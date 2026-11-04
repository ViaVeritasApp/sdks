# viaveritas_experiments

Feature flags, remote config and A/B tests for apps on ViaVeritas. Features, their rules per environment, experiments and
their metrics are made in the ViaVeritas portal; this package reads their values.

## In an app (client key)

The API evaluates the rules and answers only this device's values, kept on the device for the next start.

```dart
import 'package:viaveritas_core/viaveritas_core.dart';
import 'package:viaveritas_experiments/viaveritas_experiments.dart';

final client = ViaVeritas(key: 'vvpk_live_…', attributes: {'app_version': '2.3.0'});
final flags = Experiments(client);
await flags.ready();                                   // the first read, or 3 s with the values kept

flags.getBool('new-checkout', false);                 // the fallback when missing or of another type
flags.getString('button-label', 'Buy');
flags.getInt('free-shipping-from', 50);
flags.getJson('onboarding', {'steps': 3});

flags.onChange((keys) => setState(() {}));
flags.track('purchase', amount: 24.9);
flags.identify('u-42');
```

Reading a value an experiment gave reports the exposure, once per variant. `evaluation(key)` says how a value was decided
without reporting anything.

## On a server (server key)

```dart
final flags = LocalExperiments(ViaVeritas(key: Platform.environment['VIAVERITAS_SERVER_KEY']!));
await flags.ready();
final device = {'device_id': deviceId, 'user_id': userId, 'country': 'GR'};
if (flags.getBool('new-checkout', false, device)) { /* … */ }
```

The ruleset is downloaded (and asked for again every 30 s, answered 304 while unchanged) and evaluated here; each device
is told to ViaVeritas once a day, which is how it counts toward the month's active devices. Never ship a server key in an
app.

MIT. Part of [ViaVeritas's SDKs](https://github.com/ViaVeritasApp/sdks).
