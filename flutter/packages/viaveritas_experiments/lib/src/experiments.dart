import 'dart:async';
import 'dart:convert';

import 'package:viaveritas_core/viaveritas_core.dart';

import 'engine/evaluate.dart';
import 'events.dart';

/// Feature values for this device, with a client key: the API evaluates the rules and answers only this device's values
/// (never the rules, nor anyone else's), kept on the device so the next start reads them at once, even offline. Read with
/// a typed getter and a fallback; reading a value an experiment gave reports the exposure, once per variant.
class Experiments {
  /// - `refreshInterval`: values are read again this often while the app is open; zero only on `refresh()` and coming back.
  /// - `foregroundAfter`: coming back to the screen reads them again when they are older than this.
  Experiments(this.client, {Duration refreshInterval = const Duration(minutes: 5), this.foregroundAfter = const Duration(minutes: 1)}) {
    if (client.keyKind != AppKeyKind.client) {
      throw ArgumentError('ViaVeritas: Experiments takes a client key (vvpk_…); a server key evaluates with LocalExperiments');
    }
    _listeners = Listeners((error) => client.logger.error('a change listener failed: $error'));
    if (refreshInterval > Duration.zero) _timer = Timer.periodic(refreshInterval, (_) => unawaited(refresh()));
    _starting = _start();
  }

  final ViaVeritas client;
  final Duration foregroundAfter;
  late final Listeners _listeners;
  late final Future<void> _starting;
  final _exposed = <String>{};
  final _cleanup = <void Function()>[];
  Map<String, Evaluation> _features = {};
  String? _version;
  DateTime _readAt = DateTime.fromMillisecondsSinceEpoch(0);
  Timer? _timer;
  Future<void>? _loading;

  Future<void> _start() async {
    await client.ready();
    await _restore();
    _cleanup.add(client.onContextChange(() => unawaited(refresh())));
    _cleanup.add(client.onForeground(() {
      if (DateTime.now().difference(_readAt) > foregroundAfter) unawaited(refresh());
    }));
    await refresh();
  }

  /// Completes once the values are read from the API, or after `timeout` with those kept from last time.
  Future<void> ready({Duration timeout = const Duration(seconds: 3)}) => _starting.timeout(timeout, onTimeout: () {}).catchError((_) {});

  /// Reads the values again now; on failure the ones held stay.
  Future<void> refresh() => _loading ??= _load().whenComplete(() => _loading = null);

  Future<void> _load() async {
    try {
      final context = client.context();
      final response = await client.request('POST', 'experiments/v1/evaluate', body: {'context': context});
      final body = response.body;
      if (body is! Map<String, dynamic>) return;
      _readAt = DateTime.now();
      _apply(_parse(body['features']), body['version'] as String?);
      await client.storage.set(
          client.storageKey('experiments'),
          jsonEncode({
            'device_id': context['device_id'],
            'version': _version,
            'features': _features.map((key, value) => MapEntry(key, value.toJson())),
          }));
    } catch (error) {
      client.logger.warn('could not read the feature values; keeping those held: $error');
    }
  }

  Map<String, Evaluation> _parse(Object? features) => {
        if (features is Map<String, dynamic>)
          for (final MapEntry(:key, :value) in features.entries)
            if (Evaluation.fromJson(value) case final evaluation?) key: evaluation,
      };

  Future<void> _restore() async {
    try {
      final saved = await client.storage.get(client.storageKey('experiments'));
      final kept = saved == null ? null : jsonDecode(saved);
      if (kept is Map<String, dynamic> && kept['device_id'] == client.deviceId) {
        _apply(_parse(kept['features']), kept['version'] as String?);
      }
    } catch (error) {
      client.logger.warn('could not read the values kept: $error');
    }
  }

  void _apply(Map<String, Evaluation> next, String? version) {
    final keys = {...next.keys, ..._features.keys};
    final changed = keys.where((key) => next[key] != _features[key]).toList()..sort();
    _features = next;
    _version = version;
    _listeners.emit(changed);
  }

  /// How a feature was decided for this device, without reporting an exposure; null before its first read.
  Evaluation? evaluation(String key) => _features[key];

  /// Every value held, without reporting exposures.
  Map<String, Object?> all() => _features.map((key, value) => MapEntry(key, value.value));

  String? get rulesetVersion => _version;
  int get revision => _listeners.revision;

  Object? _read(String key) {
    final evaluation = _features[key];
    if (evaluation == null) return null;
    if (evaluation.reason == 'experiment' &&
        evaluation.experimentId != null &&
        evaluation.variant != null &&
        _exposed.add('$key:${evaluation.experimentId}:${evaluation.variant}')) {
      client.enqueue(eventsRoute, {...exposureEvent(key, evaluation), ...eventDevice(client.attributes)});
    }
    return evaluation.value;
  }

  bool getBool(String key, bool fallback) => readAs(_read(key), fallback);
  String getString(String key, String fallback) => readAs(_read(key), fallback);
  double getDouble(String key, double fallback) => readAs(_read(key), fallback);
  int getInt(String key, int fallback) => readAs(_read(key), fallback);

  /// Any JSON value: a map, a list, or a scalar; the fallback when it is missing.
  Object? getJson(String key, Object? fallback) => _read(key) ?? fallback;

  /// Called with the keys whose values changed.
  void Function() onChange(void Function(List<String> changed) listener) => _listeners.add(listener);

  /// An event the app's metrics count (`purchase`, with its amount).
  void track(String name, {num? amount, Map<String, Object?>? properties}) =>
      client.enqueue(eventsRoute, {...trackEvent(name, amount, properties), ...eventDevice(client.attributes)});

  /// Who uses the device from now on: the values are read again for them, and the API is told.
  void identify(String? userId) {
    client.setUserId(userId);
    if (userId != null) client.enqueue(eventsRoute, {'type': 'identify', 'user_id': userId, ...eventDevice(client.attributes)});
  }

  /// Stops reading values; the client goes on (`client.close()` sends what waits).
  void close() {
    _timer?.cancel();
    for (final cancel in _cleanup) {
      cancel();
    }
    _cleanup.clear();
  }
}
