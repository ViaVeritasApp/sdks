import 'dart:async';

import 'package:viaveritas_core/viaveritas_core.dart';

import 'engine/evaluate.dart';
import 'engine/ruleset.dart';
import 'events.dart';

/// Feature values evaluated on a server, with a server key: the app's whole ruleset is downloaded (`ETag`, 304 while
/// unchanged) and every device evaluated here, with the same engine and test vectors as the API. Each device evaluated is
/// told to the API once a day (an `identify` event), which is how a server's devices count toward the month's.
class LocalExperiments {
  /// `refreshInterval`: the ruleset is asked for again this often; answered 304 while it hasn't changed.
  LocalExperiments(this.client, {Duration refreshInterval = const Duration(seconds: 30)}) {
    if (client.keyKind != AppKeyKind.server) {
      throw ArgumentError('ViaVeritas: LocalExperiments takes a server key (vvsk_…); never ship one in an app');
    }
    _listeners = Listeners((error) => client.logger.error('a change listener failed: $error'));
    if (refreshInterval > Duration.zero) _timer = Timer.periodic(refreshInterval, (_) => unawaited(refresh()));
    _starting = client.ready().then((_) => refresh());
  }

  final ViaVeritas client;
  late final Listeners _listeners;
  late final Future<void> _starting;
  Ruleset? _ruleset;
  String? _version;
  final _exposed = <String>{};
  var _seen = <String>{};
  String _seenDay = '';
  Timer? _timer;

  static const _seenMax = 50000;

  Future<void> ready({Duration timeout = const Duration(seconds: 5)}) => _starting.timeout(timeout, onTimeout: () {}).catchError((_) {});

  /// Asks for the ruleset again now; on failure, or a format this SDK doesn't know, the one held stays.
  Future<void> refresh() async {
    try {
      final response = await client.request('GET', 'experiments/v1/config', etag: _version);
      if (response.status == 304) return;
      final body = response.body;
      if (body is! Map<String, dynamic>) return;
      final next = Ruleset.parse(body['ruleset']);
      if (next == null) return;
      final keys = {...next.features.keys, ...?_ruleset?.features.keys}.toList()..sort();
      _ruleset = next;
      _version = body['version'] as String?;
      _listeners.emit(keys);
    } catch (error) {
      client.logger.warn('could not download the ruleset; keeping the one held: $error');
    }
  }

  String? get rulesetVersion => _version;
  int get revision => _listeners.revision;

  /// How a feature is decided for a device, without reporting anything; `unknown` before the ruleset is held.
  Evaluation evaluate(String key, Map<String, Object?> context) {
    final ruleset = _ruleset;
    return ruleset == null ? const Evaluation(null, 'unknown') : evaluateFeature(ruleset, key, context);
  }

  Object? _read(String key, Map<String, Object?> context) {
    final evaluation = evaluate(key, context);
    final deviceId = context['device_id'];
    if (deviceId is! String) return evaluation.value;
    final day = DateTime.now().toUtc().toIso8601String().substring(0, 10);
    if (day != _seenDay || _seen.length >= _seenMax) {
      _seen = <String>{};
      _seenDay = day;
    }
    if (_seen.add(deviceId)) client.enqueue(eventsRoute, {'type': 'identify', ..._device(context)});
    if (evaluation.reason == 'experiment' && evaluation.experimentId != null && evaluation.variant != null) {
      if (_exposed.length >= _seenMax) _exposed.clear();
      if (_exposed.add('$deviceId:$key:${evaluation.experimentId}:${evaluation.variant}')) {
        client.enqueue(eventsRoute, {...exposureEvent(key, evaluation), ..._device(context)});
      }
    }
    return evaluation.value;
  }

  Map<String, Object?> _device(Map<String, Object?> context) {
    final user = context['user_id'];
    return {...eventDevice(context), 'device_id': context['device_id'], if (user is String && user.isNotEmpty) 'user_id': user};
  }

  bool getBool(String key, bool fallback, Map<String, Object?> context) => readAs(_read(key, context), fallback);
  String getString(String key, String fallback, Map<String, Object?> context) => readAs(_read(key, context), fallback);
  double getDouble(String key, double fallback, Map<String, Object?> context) => readAs(_read(key, context), fallback);
  int getInt(String key, int fallback, Map<String, Object?> context) => readAs(_read(key, context), fallback);
  Object? getJson(String key, Object? fallback, Map<String, Object?> context) => _read(key, context) ?? fallback;

  /// Called with every feature's key when a new ruleset arrives.
  void Function() onChange(void Function(List<String> changed) listener) => _listeners.add(listener);

  /// An event of a device that the app's metrics count.
  void track(Map<String, Object?> context, String name, {num? amount, Map<String, Object?>? properties}) =>
      client.enqueue(eventsRoute, {...trackEvent(name, amount, properties), ..._device(context)});

  void close() => _timer?.cancel();
}
