import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'http.dart';
import 'platform.dart';

/// An event as a route takes it: its fields as JSON, with `timestamp` (ISO 8601) when it carries its own time.
typedef QueuedEvent = Map<String, Object?>;

/// Whether [value] is a `device_id` the API takes: text of 1 to 255 characters once trimmed.
bool isEventDeviceId(Object? value) {
  if (value is! String) return false;
  final length = value.trim().length;
  return length >= 1 && length <= 255;
}

/// Whether [value] is a `user_id` the API takes: text of 1 to 255 characters.
bool isEventUserId(Object? value) => value is String && value.isNotEmpty && value.length <= 255;

/// The length of [text] in UTF-8, a lone surrogate counted as the replacement character it is written as.
int utf8Length(String text) {
  var bytes = 0;
  for (var i = 0; i < text.length; i++) {
    final unit = text.codeUnitAt(i);
    if (unit < 0x80) {
      bytes += 1;
    } else if (unit < 0x800) {
      bytes += 2;
    } else if (unit >= 0xd800 && unit < 0xdc00 && i + 1 < text.length && (text.codeUnitAt(i + 1) & 0xfc00) == 0xdc00) {
      bytes += 4;
      i += 1;
    } else {
      bytes += 3;
    }
  }
  return bytes;
}

class _Queued {
  _Queued(this.json, this.bytes);

  final String json;
  final int bytes;
}

class _Route {
  final events = <_Queued>[];
  int bytes = 0;
  int limit = EventQueue.maxBatch;
  int serverFailures = 0;
  bool sentSinceSplit = false;
  bool full = false;
}

/// Events waiting to be sent, per route: checked against what the API takes as they come, batched (500 events and 1 MB a
/// request at most), sent on an interval, when enough wait, and when the app leaves the screen; kept in storage so a
/// closed app sends them next time. A full route drops the new event, never one already waiting. A batch the network or
/// the server failed waits 1 s doubling to a minute (or the API's `Retry-After`); one refused as malformed is split until
/// the one event refused alone is dropped, and so is one a split left alone that the server fails three times running
/// once other events got through since the split began; one refused otherwise is dropped.
class EventQueue {
  EventQueue(
      {required this.send,
      required this.storage,
      required this.storageKey,
      required this.flushAt,
      required this.maxQueued,
      required this.logger});

  /// Sends one batch's body (`{"events":[…]}`) to its route; throws a [ViaVeritasException] for an answer it refuses.
  final Future<void> Function(String route, String body) send;
  final KeyValueStorage storage;
  final String storageKey;
  final int flushAt;
  final int maxQueued;
  final ViaVeritasLogger logger;

  static const maxBatch = 500;
  static const maxEventBytes = 32 * 1024;
  static const maxBytes = 1000000;
  static const _oldest = Duration(days: 7);
  static const _saveAfter = Duration(milliseconds: 250);
  static const _serverFailuresToSplit = 3;
  static final _bodyBytes = utf8Length('{"events":[]}');

  final _routes = <String, _Route>{};
  Future<void>? _flushing;
  Timer? _saveTimer;
  int _failures = 0;
  DateTime _notBefore = DateTime.fromMillisecondsSinceEpoch(0);

  int get size => _routes.values.fold(0, (sum, it) => sum + it.events.length);

  /// Takes back what the last run left unsent: what the API wouldn't take and what is older than 7 days are dropped, and
  /// the oldest kept within the limits.
  Future<void> restore() async {
    try {
      final saved = await storage.get(storageKey);
      if (saved == null) return;
      final oldest = DateTime.now().subtract(_oldest);
      for (final MapEntry(:key, :value) in (jsonDecode(saved) as Map<String, dynamic>).entries) {
        final kept = <_Queued>[];
        for (final event in (value as List).whereType<Map<String, dynamic>>()) {
          final at = DateTime.tryParse(event['timestamp'] as String? ?? '');
          if (at != null && at.isBefore(oldest)) continue;
          final queued = _check(event, warn: false);
          if (queued != null) kept.add(queued);
        }
        if (kept.isEmpty) continue;
        final route = _routes.putIfAbsent(key, _Route.new);
        final waiting = [...kept, ...route.events];
        route.events.clear();
        route.bytes = 0;
        for (final queued in waiting) {
          if (route.events.length >= maxQueued || route.bytes + queued.bytes > maxBytes) break;
          route.events.add(queued);
          route.bytes += queued.bytes;
        }
      }
    } catch (error) {
      logger.warn('could not read the events left unsent: $error');
    }
  }

  void push(String route, QueuedEvent event) {
    final queued = _check(event, warn: true);
    if (queued == null) return;
    final waiting = _routes.putIfAbsent(route, _Route.new);
    if (waiting.events.length >= maxQueued || waiting.bytes + queued.bytes > maxBytes) {
      if (!waiting.full) logger.warn('too many events wait to be sent; new ones are dropped until there is room');
      waiting.full = true;
      return;
    }
    waiting.full = false;
    waiting.events.add(queued);
    waiting.bytes += queued.bytes;
    _save();
    if (size >= flushAt) unawaited(flush());
  }

  /// Sends what waits, a batch at a time, until done or a failure stops it. `force` ignores the backoff (the app leaving).
  /// It never fails.
  Future<void> flush({bool force = false}) {
    if (_flushing != null) return _flushing!;
    if (!force && DateTime.now().isBefore(_notBefore)) return Future.value();
    final run = Future.sync(_drain).catchError((Object error) => logger.error('events could not be sent: $error')).whenComplete(() {
      _flushing = null;
      return persist();
    });
    _flushing = run;
    return run;
  }

  /// Writes what waits to storage now. It never fails.
  Future<void> persist() async {
    _saveTimer?.cancel();
    _saveTimer = null;
    try {
      final waiting = [
        for (final MapEntry(:key, :value) in _routes.entries)
          if (value.events.isNotEmpty) '${jsonEncode(key)}:[${value.events.map((it) => it.json).join(',')}]'
      ];
      if (waiting.isEmpty) {
        await storage.remove(storageKey);
      } else {
        await storage.set(storageKey, '{${waiting.join(',')}}');
      }
    } catch (error) {
      logger.warn('could not keep the events not sent yet: $error');
    }
  }

  _Queued? _check(Map<String, Object?> event, {required bool warn}) {
    void drop(String why) {
      if (warn) logger.warn('event dropped: $why');
    }

    if (!isEventDeviceId(event['device_id'])) {
      drop('its device_id is not text of 1 to 255 characters');
      return null;
    }
    final checked = isEventUserId(event['user_id']) || !event.containsKey('user_id') ? event : ({...event}..remove('user_id'));
    final String json;
    try {
      json = jsonEncode(checked);
    } catch (error) {
      drop('it cannot be written as JSON ($error)');
      return null;
    }
    final bytes = utf8Length(json);
    if (bytes > maxEventBytes) {
      drop('it is over 32 KB');
      return null;
    }
    return _Queued(json, bytes);
  }

  Future<void> _drain() async {
    for (final MapEntry(key: path, value: route) in _routes.entries.toList()) {
      while (route.events.isNotEmpty) {
        var batch = const <_Queued>[];
        try {
          batch = _batch(route);
          await send(path, '{"events":[${batch.map((it) => it.json).join(',')}]}');
          _sent(route, batch);
        } on ViaVeritasException catch (error) {
          if (!_failed(route, batch, error)) return;
        } catch (error) {
          _malformed(route, batch, 'it could not be sent: $error');
        }
      }
    }
  }

  List<_Queued> _batch(_Route route) {
    final most = min(maxBatch, route.limit);
    var bytes = _bodyBytes;
    var count = 0;
    for (final queued in route.events) {
      if (count >= most || (count > 0 && bytes + 1 + queued.bytes > maxBytes)) break;
      bytes += queued.bytes + (count > 0 ? 1 : 0);
      count += 1;
    }
    return route.events.sublist(0, max(1, count));
  }

  void _sent(_Route route, List<_Queued> batch) {
    _remove(route, batch.length);
    _failures = 0;
    _notBefore = DateTime.fromMillisecondsSinceEpoch(0);
    route.serverFailures = 0;
    route.sentSinceSplit = true;
    if (route.events.isEmpty) route.limit = maxBatch;
  }

  /// Whether to go on sending: false once the network or the server failed and the queue waits.
  bool _failed(_Route route, List<_Queued> batch, ViaVeritasException error) {
    final status = error.status;
    if (status == 400 || status == 413) {
      _malformed(route, batch, '(${error.code ?? status}): ${error.message}');
      return true;
    }
    if (!error.retryable) {
      logger.error('events refused and dropped (${error.code ?? status}): ${error.message}');
      _remove(route, batch.length);
      route.limit = maxBatch;
      route.serverFailures = 0;
      return true;
    }

    _failures += 1;
    _notBefore = DateTime.now().add(error.retryAfter ?? Duration(milliseconds: min(60000, 1000 * (1 << min(_failures - 1, 6)))));
    logger.warn('events not sent, trying again later: ${error.message}');
    if (status < 500) return false;

    route.serverFailures += 1;
    if (route.serverFailures < _serverFailuresToSplit) return false;
    route.serverFailures = 0;
    if (batch.length > 1) {
      if (route.limit == maxBatch) route.sentSinceSplit = false;
      route.limit = (batch.length + 1) ~/ 2;
    } else {
      if (route.limit < maxBatch && route.sentSinceSplit) {
        logger.error('an event the server failed $_serverFailuresToSplit times running was dropped: ${error.message}');
        _remove(route, 1);
      }
      route.limit = maxBatch;
    }
    return false;
  }

  void _malformed(_Route route, List<_Queued> batch, String why) {
    route.serverFailures = 0;
    if (batch.length > 1) {
      route.limit = (batch.length + 1) ~/ 2;
      return;
    }
    logger.error('an event was refused and dropped $why');
    _remove(route, 1);
    route.limit = maxBatch;
  }

  void _remove(_Route route, int count) {
    final removed = route.events.sublist(0, min(count, route.events.length));
    route.events.removeRange(0, removed.length);
    route.bytes -= removed.fold(0, (sum, it) => sum + it.bytes);
  }

  void _save() {
    if (_saveTimer != null) return;
    _saveTimer = Timer(_saveAfter, () {
      _saveTimer = null;
      unawaited(persist());
    });
  }
}
