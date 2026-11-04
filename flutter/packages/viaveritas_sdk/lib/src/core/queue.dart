import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'http.dart';
import 'platform.dart';

/// An event as a route takes it: its fields as JSON, with `timestamp` (ISO 8601) when it carries its own time.
typedef QueuedEvent = Map<String, Object?>;

/// Events waiting to be sent, per route: batched (500 a request), sent on an interval, when enough wait, and when the
/// app leaves the screen; kept in storage so a closed app sends them next time. A batch the network or the server failed
/// waits 1 s doubling to a minute (or the API's `Retry-After`); one the API refuses is dropped.
class EventQueue {
  EventQueue(
      {required this.send,
      required this.storage,
      required this.storageKey,
      required this.flushAt,
      required this.maxQueued,
      required this.logger});

  final Future<void> Function(String route, List<QueuedEvent> events) send;
  final KeyValueStorage storage;
  final String storageKey;
  final int flushAt;
  final int maxQueued;
  final ViaVeritasLogger logger;

  static const _maxBatch = 500;
  static const _oldest = Duration(days: 7);

  final _queues = <String, List<QueuedEvent>>{};
  Future<void>? _flushing;
  int _failures = 0;
  DateTime _notBefore = DateTime.fromMillisecondsSinceEpoch(0);

  int get size => _queues.values.fold(0, (sum, it) => sum + it.length);

  /// Takes back what the last run left unsent.
  Future<void> restore() async {
    try {
      final saved = await storage.get(storageKey);
      if (saved == null) return;
      final oldest = DateTime.now().subtract(_oldest);
      for (final MapEntry(:key, :value) in (jsonDecode(saved) as Map<String, dynamic>).entries) {
        final kept = (value as List).whereType<Map<String, dynamic>>().where((event) {
          final at = DateTime.tryParse(event['timestamp'] as String? ?? '');
          return at == null || !at.isBefore(oldest);
        }).toList();
        if (kept.isNotEmpty) _queues[key] = [...kept, ...?_queues[key]];
      }
    } catch (error) {
      logger.warn('could not read the events left unsent: $error');
    }
  }

  void push(String route, QueuedEvent event) {
    final queue = _queues.putIfAbsent(route, () => []);
    queue.add(event);
    if (queue.length > maxQueued) queue.removeRange(0, queue.length - maxQueued);
    unawaited(persist());
    if (size >= flushAt) unawaited(flush());
  }

  /// Sends what waits, a batch at a time, until done or a failure stops it. `force` ignores the backoff (the app leaving).
  Future<void> flush({bool force = false}) {
    if (_flushing != null) return _flushing!;
    if (!force && DateTime.now().isBefore(_notBefore)) return Future.value();
    final run = _drain().whenComplete(() {
      _flushing = null;
      return persist();
    });
    _flushing = run;
    return run;
  }

  Future<void> _drain() async {
    for (final route in _queues.keys.toList()) {
      final queue = _queues[route]!;
      while (queue.isNotEmpty) {
        final batch = queue.take(_maxBatch).toList();
        try {
          await send(route, batch);
          _failures = 0;
          _notBefore = DateTime.fromMillisecondsSinceEpoch(0);
        } on ViaVeritasException catch (error) {
          if (error.retryable) {
            _failures += 1;
            _notBefore = DateTime.now().add(error.retryAfter ?? Duration(milliseconds: min(60000, 1000 * pow(2, _failures - 1).toInt())));
            logger.warn('events not sent, trying again later: ${error.message}');
            return;
          }
          logger.error('events refused and dropped (${error.code ?? error.status}): ${error.message}');
        }
        queue.removeRange(0, min(batch.length, queue.length));
      }
    }
  }

  Future<void> persist() async {
    try {
      final waiting = {
        for (final MapEntry(:key, :value) in _queues.entries)
          if (value.isNotEmpty) key: value
      };
      if (waiting.isEmpty) {
        await storage.remove(storageKey);
      } else {
        await storage.set(storageKey, jsonEncode(waiting));
      }
    } catch (error) {
      logger.warn('could not keep the events not sent yet: $error');
    }
  }
}
