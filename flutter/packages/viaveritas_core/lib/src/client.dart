import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'app_key.dart';
import 'environment.dart' as environment;
import 'http.dart';
import 'platform.dart';
import 'queue.dart';

/// One app's connection to ViaVeritas, shared by every feature package (`viaveritas_experiments`, and those to come):
/// its key, the device's id kept on the device, what describes the device, and one queue of events sent in batches.
class ViaVeritas {
  /// - `key`: a client key (`vvpk_…`) in an app, a server key (`vvsk_…`) on a server.
  /// - `deviceId`: the app's own id for the device; else a random one, kept in `storage`.
  /// - `attributes`: what describes the device (`platform`, `app_version`, `os_version`, `language`, `country`, the app's own).
  /// - `headers`: an Android app's `x-app-package` or an iOS app's `x-ios-bundle-id`, which its key may be restricted to.
  /// - `flushInterval`: events wait at most this long; zero sends them only when `flushAt` wait or on `flush()`.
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
      send: (route, events) => request('POST', route, body: {'events': events}),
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

  final String key;
  late final AppKeyKind keyKind;
  late final AppKeyEnvironment keyEnvironment;
  final String baseUrl;
  final KeyValueStorage storage;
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

  /// Completes once the device id and the events left from last time are read.
  Future<void> ready() => _starting;

  /// The device's id: the app's, or the one kept on the device (null until `ready()`).
  String? get deviceId => _device;
  String? get userId => _user;
  Map<String, Object?> get attributes => Map.unmodifiable(_attributes);

  /// Who uses the device from now on (null when they sign out). Feature packages read their values again.
  void setUserId(String? userId) {
    _user = userId;
    _emit();
  }

  /// Changes what describes the device: a key given null is left out. Feature packages read their values again.
  void setAttributes(Map<String, Object?> patch) {
    final next = {..._attributes, ...patch}..removeWhere((key, value) => value == null);
    _attributes = next;
    _emit();
  }

  /// The device as the rules see it: its attributes, its user and its id.
  Map<String, Object?> context() => {..._attributes, if (_user != null) 'user_id': _user, 'device_id': _device ?? ''};

  /// Called when the user or the attributes change.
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

  void Function() onForeground(void Function() listener) {
    final cancel = _lifecycle.onForeground(listener);
    _unsubscribe.add(cancel);
    return cancel;
  }

  /// A request to the API with the key; a feature package's own route (`experiments/v1/evaluate`).
  Future<HttpResult> request(String method, String path, {Object? body, String? etag}) {
    final headers = {..._headers, if (etag != null) 'if-none-match': '"$etag"', if (body != null) 'content-type': 'application/json'};
    final url = Uri.parse('$baseUrl/${path.replaceFirst(RegExp(r'^/+'), '')}');
    return send(_transport, TransportRequest(method, url, headers, body == null ? null : jsonEncode(body), _timeout));
  }

  /// An event for a route, sent with the next batch; it takes the device's id, user and when it happened unless given.
  void enqueue(String route, Map<String, Object?> event) {
    if (_closed) return;
    final user = _user;
    unawaited(_starting.then((_) => _queue.push(route, {
          'device_id': _device ?? '',
          if (user != null) 'user_id': user,
          'timestamp': DateTime.now().toUtc().toIso8601String(),
          ...event,
        })));
  }

  /// Sends every event waiting now.
  Future<void> flush() async {
    await _starting;
    // What was enqueued in the same moment lands first.
    await Future<void>.delayed(Duration.zero);
    await _queue.flush();
  }

  /// Sends what waits and stops.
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

  /// A storage key of this app's key, so two apps (or environments) on one device never share their state.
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
