import 'dart:async';

import '../core.dart';
import '../core/queue.dart' show isEventDeviceId, isEventUserId;
import 'engine/evaluate.dart';
import 'engine/ruleset.dart';
import 'events.dart';

/// Feature values evaluated on a server, with a server key: the app's whole ruleset is downloaded (`ETag`, 304 while
/// unchanged) and every device evaluated here, with the same engine and test vectors as the API. Each device evaluated is
/// told to the API once a day (an `identify` event), which is how a server's devices count toward the month's.
///
/// Every call takes the device it is for, so one instance serves every device. Reading a value counts the device (one
/// `identify` event per device a UTC day) and reports an experiment's exposure once per device, feature, experiment and
/// variant. Before the first download every getter answers its fallback. Never ship a server key in an app.
///
/// A device's context is a map of its attributes. Nothing is filled in for it: not the client's own attributes, not
/// the API's `platform` or `country`. Give each device what its rules target: `device_id` (required: what buckets it
/// and counts it; without it, or when it isn't text of 1 to 255 characters, the value is still answered, but nothing is
/// counted or reported), `user_id`, `platform`, `country`, `language`, `app_version`, `os_version` and the app's own.
///
/// The `device_id` must be an id your server issued or authenticated, never one a request makes up: each new one counts
/// toward the organization's monthly devices.
///
/// ```dart
/// final flags = LocalExperiments(ViaVeritas(key: Platform.environment['VIAVERITAS_SERVER_KEY']!));
/// await flags.ready();
///
/// final device = {'device_id': deviceId, 'user_id': userId, 'country': 'GR'};
/// if (flags.getBool('new-checkout', false, device)) renderNewCheckout();
/// flags.track(device, 'purchase', amount: 24.9);
/// ```
class LocalExperiments {
  /// Starts downloading the app's rules for [client], made with a server key (`vvsk_…`). Nothing waits for it; [ready]
  /// does.
  ///
  /// `refreshInterval`: the rules are asked for again this often (30 s), answered `304` while they haven't changed;
  /// zero asks only on start and on [refresh].
  ///
  /// Throws an [ArgumentError] when the client's key is a client key: an app reads its values with [Experiments].
  LocalExperiments(this.client, {Duration refreshInterval = const Duration(seconds: 30)}) {
    if (client.keyKind != AppKeyKind.server) {
      throw ArgumentError('ViaVeritas: LocalExperiments takes a server key (vvsk_…); never ship one in an app');
    }
    _listeners = Listeners((error) => client.logger.error('a change listener failed: $error'));
    if (refreshInterval > Duration.zero) _timer = Timer.periodic(refreshInterval, (_) => unawaited(refresh()));
    _starting = client.ready().then((_) => refresh());
  }

  /// The app's connection this downloads through, and whose events it queues.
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

  /// Waits for the first download of the rules, at most [timeout] (5 s). Until it lands every getter answers its
  /// fallback, so wait for it before serving. It never fails, even when the download does.
  Future<void> ready({Duration timeout = const Duration(seconds: 5)}) => _starting.timeout(timeout, onTimeout: () {}).catchError((_) {});

  /// Asks for the rules again now, without waiting for the interval.
  ///
  /// It never fails: on failure, or a ruleset format this SDK doesn't know, the rules held stay, and the failure is
  /// logged.
  Future<void> refresh() async {
    try {
      final response = await client.request('GET', 'experiments/v1/config', etag: _version);
      if (response.status == 304) return;
      final body = response.body;
      if (body is! Map<String, dynamic>) return;
      final next = Ruleset.parse(body['ruleset']);
      if (next == null) {
        client.logger.warn('the ruleset downloaded can\'t be read; keeping the one held');
        return;
      }
      final keys = {...next.features.keys, ...?_ruleset?.features.keys}.toList()..sort();
      _ruleset = next;
      _version = body['version'] as String?;
      _listeners.emit(keys);
    } catch (error) {
      client.logger.warn('could not download the ruleset; keeping the one held: $error');
    }
  }

  /// The version of the rules held; null before the first download.
  String? get rulesetVersion => _version;

  /// A number that goes up each time new rules arrive.
  int get revision => _listeners.revision;

  /// How the feature [key] is decided for the device [context], without counting the device or reporting an exposure:
  /// for debugging, or to show which variant a device is in. `unknown` with a null value before the rules are held or
  /// for an unknown key. See [Experiments.evaluation] for what each reason means.
  Evaluation evaluate(String key, Map<String, Object?> context) {
    final ruleset = _ruleset;
    if (ruleset == null) return const Evaluation(null, 'unknown');
    try {
      return evaluateFeature(ruleset, key, context);
    } catch (error) {
      client.logger.error('the feature $key could not be evaluated: $error');
      return const Evaluation(null, 'unknown');
    }
  }

  Object? _read(String key, Map<String, Object?> context) {
    final evaluation = evaluate(key, context);
    final deviceId = context['device_id'];
    if (deviceId is! String || !isEventDeviceId(deviceId)) return evaluation.value;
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
    return {...eventDevice(context), 'device_id': context['device_id'], if (isEventUserId(user)) 'user_id': user};
  }

  /// The feature [key]'s value for the device [context] as yes or no: a feature flag, evaluated here with the rules
  /// held; [fallback] when the value is missing (before the first download, an unknown key, null) or isn't a boolean.
  ///
  /// Reading counts the device (an `identify` event the first time it is seen each UTC day) and, when the value came
  /// from an experiment, reports the exposure once per device, feature, experiment and variant. [evaluate] reads how it
  /// was decided without counting anything.
  ///
  /// ```dart
  /// if (flags.getBool('new-checkout', false, {'device_id': deviceId, 'country': 'GR'})) renderNewCheckout();
  /// ```
  bool getBool(String key, bool fallback, Map<String, Object?> context) => readAs(_read(key, context), fallback);

  /// The feature [key]'s value for the device [context] as text; [fallback] when the value is missing, null, or isn't
  /// text. Counts the device and reports an experiment's exposure as [getBool] does.
  String getString(String key, String fallback, Map<String, Object?> context) => readAs(_read(key, context), fallback);

  /// The feature [key]'s value for the device [context] as a number; [fallback] when the value is missing, null, or
  /// isn't a finite number. Counts the device and reports an experiment's exposure as [getBool] does.
  double getDouble(String key, double fallback, Map<String, Object?> context) => readAs(_read(key, context), fallback);

  /// The feature [key]'s value for the device [context] as a whole number; [fallback] when the value is missing, null,
  /// isn't a finite number, or has a fraction. Counts the device and reports an experiment's exposure as [getBool] does.
  int getInt(String key, int fallback, Map<String, Object?> context) => readAs(_read(key, context), fallback);

  /// The feature [key]'s value for the device [context] as any JSON value, as it is; [fallback] when it is missing or
  /// null. Counts the device and reports an experiment's exposure as [getBool] does.
  Object? getJson(String key, Object? fallback, Map<String, Object?> context) => _read(key, context) ?? fallback;

  /// Listens for new rules arriving.
  ///
  /// The [listener] is called with every feature's key, those before and after, sorted, since any device's value may
  /// have changed; what it throws is logged. Returns a function that stops listening.
  void Function() onChange(void Function(List<String> changed) listener) => _listeners.add(listener);

  /// Records an event of the device [context] that the app's metrics count (`purchase`, `signup`), sent with the next
  /// batch.
  ///
  /// The device's `device_id`, `user_id`, `platform`, `app_version`, `os_version`, `language` and `country` go with the
  /// event. [name], [amount] and [properties] are as [Experiments.track] takes them.
  ///
  /// A context whose `device_id` isn't text of 1 to 255 characters records nothing: the event is dropped and logged.
  ///
  /// Throws an [ArgumentError] when [name] is empty or longer than 128 characters.
  void track(Map<String, Object?> context, String name, {num? amount, Map<String, Object?>? properties}) {
    final event = trackEvent(name, amount, properties);
    if (!isEventDeviceId(context['device_id'])) {
      client.logger.warn('event $name dropped: the context\'s device_id is not text of 1 to 255 characters');
      return;
    }
    client.enqueue(eventsRoute, {...event, ..._device(context)});
  }

  /// Stops asking for the rules again. The rules held still answer; [ViaVeritas.close] sends the events that wait.
  void close() => _timer?.cancel();
}
