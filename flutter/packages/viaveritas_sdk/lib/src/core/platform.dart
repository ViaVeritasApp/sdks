import 'dart:async';

/// Where the SDK keeps what outlives the process: the device id, the last values, events not sent yet. In Flutter, wrap
/// `SharedPreferences` (see the README).
///
/// Passed to the client as its `storage`. Each call may answer at once or with a [Future]. Its keys are the SDK's own
/// (`vv:device_id`, and `vv:<the key's first 14 characters>:<name>` for the rest), so it can share a store with the app.
/// A storage that throws never fails the SDK: what it couldn't keep is lost at the end of the process.
abstract interface class KeyValueStorage {
  /// The value kept under [key], or null when there is none.
  FutureOr<String?> get(String key);

  /// Keeps [value] under [key], replacing what was there.
  FutureOr<void> set(String key, String value);

  /// Forgets what is kept under [key].
  FutureOr<void> remove(String key);
}

/// Kept in memory only: a server, or a test. Nothing outlives the process, so a new device id is made on each start
/// unless the app gives its own. The client's default.
class MemoryStorage implements KeyValueStorage {
  final _values = <String, String>{};

  @override
  String? get(String key) => _values[key];

  @override
  void set(String key, String value) => _values[key] = value;

  @override
  void remove(String key) => _values.remove(key);
}

/// When the app comes back to the screen (values are read again) and leaves it (events are sent first). In Flutter, an
/// `AppLifecycleListener` (see the README).
///
/// Passed to the client as its `lifecycle`, so the SDK depends on no platform.
abstract interface class Lifecycle {
  /// Listens for the app coming back to the screen: [listener] is called each time it comes back. Returns a function
  /// that stops listening.
  void Function() onForeground(void Function() listener);

  /// Listens for the app leaving the screen, when it may be stopped: [listener] is called each time it leaves. Returns
  /// a function that stops listening.
  void Function() onBackground(void Function() listener);
}

/// Nothing comes or goes: a server, a test. The client's default.
class NoLifecycle implements Lifecycle {
  /// Makes a lifecycle that never calls its listeners.
  const NoLifecycle();

  @override
  void Function() onForeground(void Function() listener) => () {};

  @override
  void Function() onBackground(void Function() listener) => () {};
}

/// Where the SDK says what went wrong; errors only, unless the app passes its own.
///
/// Extend it and override what you want to see: [debug] and [warn] do nothing, [error] prints. Nothing the SDK does
/// after it is made throws into the app: failures land here instead.
class ViaVeritasLogger {
  /// Makes the logger a client uses unless given one: errors printed, prefixed `[viaveritas]`, and nothing else.
  const ViaVeritasLogger();

  /// What the SDK is doing, for following it closely.
  void debug(String message) {}

  /// What failed and will be tried again, or was worked around: values not read, events not sent yet, storage refused.
  void warn(String message) {}

  /// What failed for good: events the API refused and dropped, a listener that threw.
  // ignore: avoid_print
  void error(String message) => print('[viaveritas] $message');
}
