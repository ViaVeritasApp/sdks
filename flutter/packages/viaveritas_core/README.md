# viaveritas_core

One app's connection to ViaVeritas, shared by every ViaVeritas package (`viaveritas_experiments`, and those to come): the
app's key, the device's id kept on the device, what describes the device, and one queue of events sent in batches. Pure
Dart: it runs in Flutter on every platform, the web included, and on servers.

```dart
import 'package:viaveritas_core/viaveritas_core.dart';

final client = ViaVeritas(
  key: 'vvpk_live_…',                              // the app's key, from the portal (Integrations › Apps › Keys)
  attributes: {'app_version': '2.3.0', 'platform': 'android'},
);
await client.ready();
client.setUserId('u-42');                         // a signed-in user; null on sign-out
await client.close();                             // sends what waits
```

## In Flutter

Give it the app's storage and lifecycle, so the device id and the values outlive a restart and events go out when the
app is put away:

```dart
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:viaveritas_core/viaveritas_core.dart';

class PreferencesStorage implements KeyValueStorage {
  PreferencesStorage(this.preferences);
  final SharedPreferences preferences;
  @override
  String? get(String key) => preferences.getString(key);
  @override
  Future<void> set(String key, String value) => preferences.setString(key, value);
  @override
  Future<void> remove(String key) => preferences.remove(key);
}

class FlutterLifecycle implements Lifecycle {
  @override
  void Function() onForeground(void Function() listener) => AppLifecycleListener(onResume: listener).dispose;
  @override
  void Function() onBackground(void Function() listener) => AppLifecycleListener(onHide: listener).dispose;
}

final client = ViaVeritas(
  key: 'vvpk_live_…',
  storage: PreferencesStorage(await SharedPreferences.getInstance()),
  lifecycle: FlutterLifecycle(),
  headers: {'x-app-package': 'com.example.shop'},  // Android; `x-ios-bundle-id` on iOS
);
```

MIT. Part of [ViaVeritas's SDKs](https://github.com/ViaVeritasApp/sdks).
