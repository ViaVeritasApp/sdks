import 'dart:async';

/// Where the SDK keeps what outlives the process: the device id, the last values, events not sent yet. In Flutter, wrap
/// `SharedPreferences` (see the README).
abstract interface class KeyValueStorage {
  FutureOr<String?> get(String key);
  FutureOr<void> set(String key, String value);
  FutureOr<void> remove(String key);
}

/// Kept in memory only: a server, or a test.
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
abstract interface class Lifecycle {
  void Function() onForeground(void Function() listener);
  void Function() onBackground(void Function() listener);
}

/// Nothing comes or goes: a server, a test.
class NoLifecycle implements Lifecycle {
  const NoLifecycle();

  @override
  void Function() onForeground(void Function() listener) => () {};

  @override
  void Function() onBackground(void Function() listener) => () {};
}

/// Where the SDK says what went wrong; errors only, unless the app passes its own.
class ViaVeritasLogger {
  const ViaVeritasLogger();

  void debug(String message) {}
  void warn(String message) {}
  // ignore: avoid_print
  void error(String message) => print('[viaveritas] $message');
}
