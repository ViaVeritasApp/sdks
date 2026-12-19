import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'app_key.dart';
import 'environment.dart' as environment;
import 'http.dart';
import 'platform.dart';
import 'queue.dart';

/// One app's connection to ViaVeritas, shared by every feature it uses (`Experiments`, and those to come): its key, the
/// device's id kept on the device, what describes the device, and one queue of events sent in batches.
///
/// Make one per app and key, and hand it to each feature. Events are queued per route and sent in batches of at most
/// 500 events and 1 MB: every `flushInterval` (10 s), at once when `flushAt` (50) wait, and when the app leaves the
/// screen. They are kept in [storage] (at most 1000 events and 1 MB per route, none older than 7 days), so a closed app
/// sends them on its next start; a full route drops the new event, never one already waiting. An event the API wouldn't
/// take is dropped before it is queued (logged): one without a `device_id` of 1 to 255 characters, one that can't be
/// written as JSON, or one over 32 KB; a `user_id` over 255 characters is left out. A batch the network or the server
/// failed is tried again later (1 s doubling to a minute, or as the API's `Retry-After` says, at most an hour); one the
/// API refuses as malformed is split until the one event it refuses alone is dropped, and one refused otherwise is
/// dropped.
///
/// Attributes describe the device to the rules. The built-in ones are `device_id`, `user_id`, `platform`, `country`,
/// `language`, `app_version` and `os_version`: the SDK sets `device_id` and `user_id` itself, and for a client key the
/// API fills `platform` and `country` when they are left out. The SDK finds nothing else by itself, so pass `platform`,
/// `os_version`, `app_version` and `language` as `attributes`, with the app's own (`plan`, `beta_tester`…). Every
/// attribute goes to the API with each evaluation; events carry only `platform`, `app_version`, `os_version`,
/// `language` and `country`, never the app's own.
///
/// Only the constructor throws. After it, failures are logged and the SDK goes on with what it holds.
///
/// ```dart
/// import 'package:viaveritas_sdk/viaveritas_sdk.dart';
///
/// final client = ViaVeritas(key: 'vvpk_live_…', attributes: {'app_version': '2.3.0', 'platform': 'android'});
/// final flags = Experiments(client);
///
/// client.setUserId('u-42');               // a signed-in user; null on sign-out
/// client.setAttributes({'plan': 'pro'});  // the app's own attribute; null removes one
/// await client.close();                   // sends what waits
/// ```
class ViaVeritas {
  /// Makes the app's connection and starts it: the device id is read from storage (or made and kept), and the events
  /// the last run left unsent are taken back. Nothing waits for that; [ready] says when it is done.
  ///
  /// - [key]: the app's key, from the app's Keys tab in the ViaVeritas portal. A client key (`vvpk_live_…`,
  ///   `vvpk_test_…`) goes in apps and is public; a server key (`vvsk_live_…`, `vvsk_test_…`) stays on servers and is
  ///   secret. A `live` key serves one of the app's production environments, a `test` key a development one.
  /// - `baseUrl`: the API to call; null for the channel this build was released on (`defaultBaseUrl`,
  ///   `https://edge.viaveritas.app` for a release).
  /// - `deviceId`: the app's own id for the device; null for a random UUID made on the first start and kept in
  ///   [storage], the same for every key on the device.
  /// - `userId`: who uses the device, once known: what a rollout or an experiment by user counts. Change it later with
  ///   [setUserId].
  /// - `attributes`: what describes the device to the rules (see above).
  /// - `storage`: where the device id, the last values and the events not sent yet are kept. Memory by default, so
  ///   nothing outlives the process: in Flutter, wrap `SharedPreferences` (see the README).
  /// - `lifecycle`: when the app comes back to the screen and leaves it. [NoLifecycle] by default: in Flutter, give an
  ///   `AppLifecycleListener` (see the README), so events go out when the app is put away.
  /// - `transport`: what requests are sent with; [httpTransport] (`package:http`) by default.
  /// - `headers`: sent with every request: an Android app's `x-app-package` or an iOS app's `x-ios-bundle-id`, which its
  ///   key may be restricted to.
  /// - `flushInterval`: events wait at most this long (10 s); zero sends them only when `flushAt` wait, when the app
  ///   leaves the screen, or on [flush].
  /// - `flushAt`: events are sent at once when this many wait (50).
  /// - `timeout`: a request gives up after this long (10 s), its answer's body included.
  /// - [logger]: where the SDK says what went wrong; errors only, printed, by default.
  ///
  /// Throws an [ArgumentError] when [key] isn't an app key (`vvpk_` or `vvsk_`, then `live` or `test`, then the
  /// secret).
  ViaVeritas({
    required String key,
    String? baseUrl,
    String? deviceId,
    String? userId,
    Map<String, Object?> attributes = const {},
    KeyValueStorage? storage,
    Lifecycle lifecycle = const NoLifecycle(),
    Transport transport = httpTransport,
    Map<String, String> headers = const {},
    Duration flushInterval = const Duration(seconds: 10),
    int flushAt = 50,
    Duration timeout = const Duration(seconds: 10),
    this.logger = const ViaVeritasLogger(),
  })  : key = key.trim(),
        baseUrl = (baseUrl ?? environment.defaultBaseUrl).replaceFirst(RegExp(r'/+$'), ''),
        storage = storage ?? MemoryStorage(),
        _transport = transport,
        _timeout = timeout,
        _lifecycle = lifecycle,
        _device = deviceId,
        _user = userId,
        _attributes = Map.of(attributes) {
    final parsed = AppKey.parse(key);
    if (parsed == null) throw ArgumentError('ViaVeritas: the key should be an app key, vvpk_… or vvsk_…');
    keyKind = parsed.kind;
    keyEnvironment = parsed.environment;
    _headers = {...headers, 'authorization': 'Bearer ${this.key}', 'x-viaveritas-sdk': 'dart/${environment.sdkVersion}'};
    _queue = EventQueue(
      send: (route, body) => _send('POST', route, body),
      storage: this.storage,
      storageKey: storageKey('events'),
      flushAt: flushAt,
      maxQueued: 1000,
      logger: logger,
    );
    _unsubscribe.add(_lifecycle.onBackground(() => unawaited(_queue.flush(force: true))));
    if (flushInterval > Duration.zero) _timer = Timer.periodic(flushInterval, (_) => unawaited(_queue.flush()));
    _starting = _start();
  }

  /// The app's key, trimmed.
  final String key;

  /// Whether [key] is a client key (`vvpk_`) or a server key (`vvsk_`).
  late final AppKeyKind keyKind;

  /// The kind of the app's environment the key serves: production for a `live` key, development for a `test` key.
  late final AppKeyEnvironment keyEnvironment;

  /// The API every request goes to, without a trailing slash.
  final String baseUrl;

  /// Where the SDK keeps what outlives the process.
  final KeyValueStorage storage;

  /// Where the SDK says what went wrong.
  final ViaVeritasLogger logger;

  final Transport _transport;
  final Duration _timeout;
  final Lifecycle _lifecycle;
  late final Map<String, String> _headers;
  late final EventQueue _queue;
  late final Future<void> _starting;
  final _listeners = <void Function()>[];
  final _unsubscribe = <void Function()>[];
  Timer? _timer;
  String? _device;
  String? _user;
  Map<String, Object?> _attributes;
  bool _closed = false;

  static const _deviceKey = 'vv:device_id';

  Future<void> _start() async {
    if (_device == null) {
      try {
        final kept = await storage.get(_deviceKey);
        _device = kept != null && kept.isNotEmpty ? kept : _randomId();
        if (kept == null || kept.isEmpty) await storage.set(_deviceKey, _device!);
      } catch (error) {
        _device = _randomId();
        logger.warn('could not keep the device id: $error');
      }
    }
    await _queue.restore();
  }

  /// Waits until the client has started: the device id is known and the events left from last time are read.
  ///
  /// Features wait for it themselves, so an app rarely needs it; `Experiments.ready` is what waits for values. It
  /// never fails: storage failing falls back to memory.
  Future<void> ready() => _starting;

  /// The device's id: the app's own (the constructor's `deviceId`), or the random one kept on the device; null until
  /// [ready] completes when the SDK reads it from storage.
  String? get deviceId => _device;

  /// Who uses the device, as last set; null when no one is signed in.
  String? get userId => _user;

  /// What describes this device now, as the app gave it; it can't be changed in place (see [setAttributes]).
  Map<String, Object?> get attributes => Map.unmodifiable(_attributes);

  /// Sets who uses the device from now on. Every feature reads its values again for them.
  ///
  /// This sends nothing by itself; `Experiments.identify` also tells the API who the user is. Pass the signed-in
  /// user's id as [userId], or null when they sign out.
  void setUserId(String? userId) {
    _user = userId;
    _emit();
  }

  /// Changes what describes the device: the keys in [patch] are set, the others kept, and a key given null is removed.
  /// Every feature reads its values again.
  ///
  /// This is how the app's own attributes (`plan`, `beta_tester`…) reach the rules: the SDK can't know them. Values are
  /// text, numbers or booleans.
  ///
  /// ```dart
  /// client.setAttributes({'plan': 'pro', 'beta_tester': true});
  /// client.setAttributes({'beta_tester': null}); // removes it
  /// ```
  void setAttributes(Map<String, Object?> patch) {
    final next = {..._attributes, ...patch}..removeWhere((key, value) => value == null);
    _attributes = next;
    _emit();
  }

  /// The device as the rules see it, what an evaluation sends: the attributes, with `user_id` when a user is set, and
  /// `device_id` (empty until [ready]).
  Map<String, Object?> context() => {..._attributes, if (_user != null) 'user_id': _user, 'device_id': _device ?? ''};

  /// Listens for the user or the attributes changing: how a feature knows to read its values again.
  ///
  /// The [listener] is called after each [setUserId] and [setAttributes]; what it throws is logged. Returns a function
  /// that stops listening.
  void Function() onContextChange(void Function() listener) {
    _listeners.add(listener);
    return () => _listeners.remove(listener);
  }

  void _emit() {
    for (final listener in List.of(_listeners)) {
      try {
        listener();
      } catch (error) {
        logger.error('a context listener failed: $error');
      }
    }
  }

  /// Listens for the app coming back to the screen, as the client's [Lifecycle] tells it.
  ///
  /// The [listener] is called each time the app comes back. Returns a function that stops listening; [close] stops it
  /// too.
  void Function() onForeground(void Function() listener) {
    final cancel = _lifecycle.onForeground(listener);
    _unsubscribe.add(cancel);
    return cancel;
  }

  /// Sends one request to the API with the app's key: how a feature calls its own routes. Apps don't need it.
  ///
  /// [method] is `GET` or `POST`, [path] the route under the base URL (`experiments/v1/evaluate`); [body] is sent as
  /// JSON and [etag] as `If-None-Match` when given. Completes with the status, the parsed body (null for a `304` or an
  /// empty body) and the `ETag`.
  ///
  /// Throws a [ViaVeritasException] for any answer but a 2xx or a `304`, and for the network (status 0).
  Future<HttpResult> request(String method, String path, {Object? body, String? etag}) async =>
      _send(method, path, body == null ? null : jsonEncode(body), etag: etag);

  Future<HttpResult> _send(String method, String path, String? body, {String? etag}) {
    final headers = {..._headers, if (etag != null) 'if-none-match': '"$etag"', if (body != null) 'content-type': 'application/json'};
    final url = Uri.parse('$baseUrl/${path.replaceFirst(RegExp(r'^/+'), '')}');
    return send(_transport, TransportRequest(method, url, headers, body, _timeout));
  }

  /// Queues an [event] for a [route] (`experiments/v1/events`), sent with the next batch: how a feature records its
  /// events. Apps use the feature's own calls instead (`Experiments.track`).
  ///
  /// The event is stamped with the device's id, the user's id and the time, unless it carries its own. It holds only
  /// the fields the route takes: the API refuses a batch with any other. One the API wouldn't take (a `device_id` that
  /// isn't text of 1 to 255 characters, a value JSON can't hold, over 32 KB) is dropped and logged; a `user_id` over 255
  /// characters is left out. Nothing is queued after [close].
  void enqueue(String route, Map<String, Object?> event) {
    if (_closed) return;
    final user = _user;
    final timestamp = DateTime.now().toUtc().toIso8601String();
    unawaited(_starting.then((_) {
      try {
        _queue.push(route, {'device_id': _device ?? '', if (user != null) 'user_id': user, 'timestamp': timestamp, ...event});
      } catch (error) {
        logger.error('an event could not be queued: $error');
      }
    }));
  }

  /// Sends every event waiting now, without waiting for the interval.
  ///
  /// Completes once they are sent, or once a failure stops it (they stay queued for later); it never fails. Nothing is
  /// sent while a failed batch waits to be tried again.
  Future<void> flush() async {
    await _starting;
    // What was enqueued in the same moment lands first.
    await Future<void>.delayed(Duration.zero);
    await _queue.flush();
  }

  /// Sends what waits and stops: an app closing, a server shutting down. Events that can't be sent are kept for the
  /// next start. Calling it again does nothing.
  ///
  /// Close each feature too (`Experiments.close`) to stop its own timers.
  Future<void> close() async {
    if (_closed) return;
    await flush();
    _closed = true;
    for (final cancel in _unsubscribe) {
      cancel();
    }
    _unsubscribe.clear();
    _timer?.cancel();
    await _queue.persist();
  }

  /// A storage key of this app's key, so two apps (or environments) on one device never share their state:
  /// `vv:<the key's first 14 characters>:<name>`, for what is kept under [name] (`events`, `experiments`).
  String storageKey(String name) => 'vv:${key.substring(0, min(14, key.length))}:$name';

  static String _randomId() {
    final random = Random.secure();
    final bytes = List<int>.generate(16, (_) => random.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    final hex = bytes.map((it) => it.toRadixString(16).padLeft(2, '0')).join();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
  }
}
