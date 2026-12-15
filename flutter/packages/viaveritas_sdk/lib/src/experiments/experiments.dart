import 'dart:async';
import 'dart:convert';

import '../core.dart';
import 'engine/evaluate.dart';
import 'events.dart';

/// Feature values for this device, with a client key: the API evaluates the rules and answers only this device's values
/// (never the rules, nor anyone else's), kept on the device so the next start reads them at once, even offline. Read with
/// a typed getter and a fallback; reading a value an experiment gave reports the exposure, once per variant.
///
/// On start, the values kept from the last run (when they were this device's and this user's) are served at once, then
/// read from the API. They are read again every `refreshInterval` (5 minutes), when the app comes back to the screen and
/// they are over [foregroundAfter] (a minute) old, when the user or the attributes change, and on [refresh]. A read that
/// fails keeps the values held, and nothing it does throws. A read whose answer comes after the user or the attributes
/// changed is thrown away and made again, and a change of user drops the values held at once (the getters answer their
/// fallback) until the new user's are read.
///
/// Use it in apps; on a server, with a server key, use [LocalExperiments].
///
/// ```dart
/// final client = ViaVeritas(key: 'vvpk_live_…', attributes: {'app_version': '2.3.0'});
/// final flags = Experiments(client);
/// await flags.ready(); // the first read, or 3 s with the values kept
///
/// if (flags.getBool('new-checkout', false)) showNewCheckout();
/// final label = flags.getString('button-label', 'Buy');
/// flags.onChange((keys) => setState(() {}));
/// flags.track('purchase', amount: 24.9);
/// ```
class Experiments {
  /// Starts reading the device's values for [client]: the kept ones first, then the API's. Nothing waits for it;
  /// [ready] does.
  ///
  /// - [client]: the app's connection, made with a client key (`vvpk_…`).
  /// - `refreshInterval`: values are read again this often while the app is open (5 minutes); zero reads them only on
  ///   start, on [refresh], on coming back to the screen and when the user or the attributes change.
  /// - [foregroundAfter]: coming back to the screen reads them again when they are older than this (a minute).
  ///
  /// Throws an [ArgumentError] when the client's key is a server key: a server evaluates with [LocalExperiments].
  Experiments(this.client, {Duration refreshInterval = const Duration(minutes: 5), this.foregroundAfter = const Duration(minutes: 1)}) {
    if (client.keyKind != AppKeyKind.client) {
      throw ArgumentError('ViaVeritas: Experiments takes a client key (vvpk_…); a server key evaluates with LocalExperiments');
    }
    _listeners = Listeners((error) => client.logger.error('a change listener failed: $error'));
    if (refreshInterval > Duration.zero) _timer = Timer.periodic(refreshInterval, (_) => unawaited(refresh()));
    _starting = _start();
  }

  /// The app's connection this reads through, and whose events it queues.
  final ViaVeritas client;

  /// Coming back to the screen reads the values again when they are older than this.
  final Duration foregroundAfter;
  late final Listeners _listeners;
  late final Future<void> _starting;
  final _exposed = <String>{};
  final _cleanup = <void Function()>[];
  Map<String, Evaluation> _features = {};
  String? _version;
  String? _user;
  int _generation = 0;
  DateTime _readAt = DateTime.fromMillisecondsSinceEpoch(0);
  Timer? _timer;
  Future<void>? _loading;

  static const _reads = 5;

  Future<void> _start() async {
    await client.ready();
    await _restore();
    _cleanup.add(client.onContextChange(() {
      _generation += 1;
      if (client.userId != _user) {
        _user = client.userId;
        _apply({}, null);
      }
      unawaited(refresh());
    }));
    _cleanup.add(client.onForeground(() {
      if (DateTime.now().difference(_readAt) > foregroundAfter) unawaited(refresh());
    }));
    await refresh();
  }

  /// Waits for the first read from the API, at most [timeout] (3 s); the values kept from last time serve meanwhile.
  ///
  /// Calling it is optional: the getters answer at once, with the values kept or the fallback. Wait for it before
  /// reading a value that must not change on screen (a first screen's layout). It never fails, even when the read does.
  ///
  /// ```dart
  /// await flags.ready();
  /// runApp(MyApp(layout: flags.getString('home-layout', 'grid')));
  /// ```
  Future<void> ready({Duration timeout = const Duration(seconds: 3)}) => _starting.timeout(timeout, onTimeout: () {}).catchError((_) {});

  /// Reads the values again now, without waiting for the interval. A call made while a read is under way shares it, and
  /// one whose answer comes after the user or the attributes changed is made again, so it completes with the values of
  /// the context as it is now.
  ///
  /// It never fails: on failure the values held stay, and the failure is logged.
  Future<void> refresh() => _loading ??= _load().whenComplete(() => _loading = null);

  Future<void> _load() async {
    for (var read = 0; read < _reads; read++) {
      final generation = _generation;
      try {
        final context = client.context();
        final response = await client.request('POST', 'experiments/v1/evaluate', body: {'context': context});
        if (generation != _generation) continue;
        final body = response.body;
        if (body is! Map<String, dynamic>) return;
        _readAt = DateTime.now();
        _user = context['user_id'] as String?;
        _apply(_parse(body['features']), body['version'] as String?);
        await client.storage.set(
            client.storageKey('experiments'),
            jsonEncode({
              'device_id': context['device_id'],
              'user_id': _user,
              'version': _version,
              'features': _features.map((key, value) => MapEntry(key, value.toJson())),
            }));
        if (generation != _generation) continue;
        return;
      } catch (error) {
        if (generation != _generation) continue;
        client.logger.warn('could not read the feature values; keeping those held: $error');
        return;
      }
    }
    client.logger.warn('the user or the attributes kept changing during the read; keeping the values held');
  }

  Map<String, Evaluation> _parse(Object? features) => {
        if (features is Map<String, dynamic>)
          for (final MapEntry(:key, :value) in features.entries)
            if (Evaluation.fromJson(value) case final evaluation?) key: evaluation,
      };

  Future<void> _restore() async {
    _user = client.userId;
    try {
      final saved = await client.storage.get(client.storageKey('experiments'));
      final kept = saved == null ? null : jsonDecode(saved);
      if (kept is Map<String, dynamic> && kept['device_id'] == client.deviceId && kept['user_id'] == client.userId) {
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

  /// How the feature [key] was decided for this device, without reporting an exposure: for debugging, or to show which
  /// variant a device is in. Null before the first read, or for a key the API didn't answer.
  ///
  /// [Evaluation.reason] says why: `override` (a test device), `disabled` (the feature is off), `prerequisite` (another
  /// feature it needs didn't match), `force`, `rollout` or `experiment` (the rule [Evaluation.ruleId] took the device),
  /// `default` (no rule did), `quota` (the organization's monthly devices ran out: the default), or `unknown` (no such
  /// feature). An experiment's also names [Evaluation.experimentId] and [Evaluation.variant].
  Evaluation? evaluation(String key) => _features[key];

  /// Every value held, by feature key, without reporting exposures; empty before the first read.
  Map<String, Object?> all() => _features.map((key, value) => MapEntry(key, value.value));

  /// The version of the app's rules the values came from; null before the first read.
  String? get rulesetVersion => _version;

  /// A number that goes up each time any value changes: what a UI's state can compare.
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

  /// The feature [key]'s value for this device as yes or no: a feature flag; [fallback] when the value is missing
  /// (before the first read, an unknown key, null) or isn't a boolean.
  ///
  /// Answers at once from the values held, never waiting for the API. When the value came from an experiment, the
  /// first read of each variant reports an exposure (what the experiment's results count); reading it again doesn't.
  /// [evaluation] reads how it was decided without reporting anything.
  ///
  /// ```dart
  /// if (flags.getBool('new-checkout', false)) showNewCheckout();
  /// ```
  bool getBool(String key, bool fallback) => readAs(_read(key), fallback);

  /// The feature [key]'s value for this device as text (remote config, a variant's label); [fallback] when the value is
  /// missing, null, or isn't text.
  ///
  /// Answers at once from the values held; an experiment's value reports its exposure once per variant, as [getBool]
  /// does.
  String getString(String key, String fallback) => readAs(_read(key), fallback);

  /// The feature [key]'s value for this device as a number (a limit, a price, a delay); [fallback] when the value is
  /// missing, null, or isn't a finite number. A whole number is answered as a double.
  ///
  /// Answers at once from the values held; an experiment's value reports its exposure once per variant, as [getBool]
  /// does.
  double getDouble(String key, double fallback) => readAs(_read(key), fallback);

  /// The feature [key]'s value for this device as a whole number; [fallback] when the value is missing, null, isn't a
  /// finite number, or has a fraction (`2.5`).
  ///
  /// Answers at once from the values held; an experiment's value reports its exposure once per variant, as [getBool]
  /// does.
  int getInt(String key, int fallback) => readAs(_read(key), fallback);

  /// The feature [key]'s value for this device as any JSON value: a map, a list, or a scalar, as it is; [fallback] when
  /// it is missing or null.
  ///
  /// Answers at once from the values held; an experiment's value reports its exposure once per variant, as [getBool]
  /// does.
  ///
  /// ```dart
  /// final onboarding = flags.getJson('onboarding', {'steps': 3}) as Map<String, Object?>;
  /// ```
  Object? getJson(String key, Object? fallback) => _read(key) ?? fallback;

  /// Listens for values changing: after a read from the API, or the values kept from last time being restored.
  ///
  /// The [listener] is called with the keys whose values (or how they were decided) changed, sorted; what it throws is
  /// logged. Returns a function that stops listening.
  void Function() onChange(void Function(List<String> changed) listener) => _listeners.add(listener);

  /// Records an event the app's metrics count (`purchase`, `signup`), sent with the next batch.
  ///
  /// [name] is 1 to 128 characters, as the experiment's metrics name it. [amount] is what Sum and Average metrics add up
  /// (a price, a duration), sent only when finite. [properties] are the event's details: the first 50 that fit are sent,
  /// each name 1 to 64 characters and each value text (up to 1024 characters), a finite number, a boolean or null; any
  /// other is left out.
  ///
  /// The event carries the device's id, the user's id, the time, and the device's `platform`, `app_version`,
  /// `os_version`, `language` and `country` (never the app's own attributes).
  ///
  /// Throws an [ArgumentError] when [name] is empty or longer than 128 characters.
  ///
  /// ```dart
  /// flags.track('purchase', amount: 24.9, properties: {'sku': 'A-1'});
  /// ```
  void track(String name, {num? amount, Map<String, Object?>? properties}) =>
      client.enqueue(eventsRoute, {...trackEvent(name, amount, properties), ...eventDevice(client.attributes)});

  /// Sets who uses the device from now on, and tells the API: the values are read again for them, and an `identify`
  /// event links the device to the user.
  ///
  /// Call it with the signed-in user's id as [userId] when they sign in, and with null when they sign out (the values
  /// are read again; no event is sent). [ViaVeritas.setUserId] sets the user without the event.
  void identify(String? userId) {
    client.setUserId(userId);
    if (userId != null) client.enqueue(eventsRoute, {'type': 'identify', 'user_id': userId, ...eventDevice(client.attributes)});
  }

  /// Stops reading values: the interval, and listening to the client. The values held still answer, and the client
  /// goes on ([ViaVeritas.close] sends what waits).
  void close() {
    _timer?.cancel();
    for (final cancel in _cleanup) {
      cancel();
    }
    _cleanup.clear();
  }
}
