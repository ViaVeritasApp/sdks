import 'dart:async';
import 'dart:convert';

import 'package:test/test.dart';
import 'package:viaveritas_sdk/src/core/queue.dart';
// The engine's `matches` would hide the matcher this file uses.
import 'package:viaveritas_sdk/viaveritas_sdk.dart' hide matches;

/// Stands the API up for a test: answers from a handler and remembers every request.
class Api {
  Api(this.handler);

  final (int, Object?, Map<String, String>) Function(List<Map<String, dynamic>> events) handler;
  final seen = <TransportRequest>[];
  final accepted = <Map<String, dynamic>>[];

  Future<TransportResponse> call(TransportRequest request) async {
    seen.add(request);
    final events = ((jsonDecode(request.body!) as Map<String, dynamic>)['events'] as List).cast<Map<String, dynamic>>();
    final (status, body, headers) = handler(events);
    if (status >= 200 && status < 300) accepted.addAll(events);
    return TransportResponse(status, body == null ? '' : jsonEncode(body), headers.map((key, value) => MapEntry(key.toLowerCase(), value)));
  }

  List<String> get names => [for (final event in accepted) event['name'] as String];
}

class Recorder extends ViaVeritasLogger {
  final warnings = <String>[];
  final errors = <String>[];

  @override
  void warn(String message) => warnings.add(message);

  @override
  void error(String message) => errors.add(message);
}

class CountingStorage extends MemoryStorage {
  int sets = 0;

  @override
  void set(String key, String value) {
    sets += 1;
    super.set(key, value);
  }
}

const key = 'vvsk_live_abcdefghijklmnopqrstuvwxyz0123456789abcd';
const route = 'experiments/v1/events';

ViaVeritas client(Api api, {KeyValueStorage? storage, ViaVeritasLogger? logger, Duration flushInterval = Duration.zero}) => ViaVeritas(
    key: key,
    deviceId: 'd1',
    transport: api.call,
    storage: storage,
    flushInterval: flushInterval,
    flushAt: 100000,
    logger: logger ?? Recorder());

EventQueue queue(Future<void> Function(String route, String body) send,
        {KeyValueStorage? storage, int maxQueued = 1000, ViaVeritasLogger? logger}) =>
    EventQueue(
        send: send,
        storage: storage ?? MemoryStorage(),
        storageKey: 'events',
        flushAt: 100000,
        maxQueued: maxQueued,
        logger: logger ?? Recorder());

Map<String, Object?> track(String name, [Map<String, Object?> extra = const {}]) =>
    {'device_id': 'd1', 'type': 'track', 'name': name, ...extra};

/// A track event whose JSON is exactly [bytes] long.
Map<String, Object?> sized(String name, int bytes) {
  final event = track(name, {
    'properties': {'p': ''}
  });
  return track(name, {
    'properties': {'p': 'x' * (bytes - jsonEncode(event).length)}
  });
}

List<String> namesOf(String body) =>
    [for (final event in (jsonDecode(body) as Map<String, dynamic>)['events'] as List) (event as Map<String, dynamic>)['name'] as String];

Future<void> later(ViaVeritas it) async {
  await Future<void>.delayed(const Duration(milliseconds: 5));
  await it.flush();
}

void main() {
  test('an event the API would not take is dropped before it is queued, and the others are sent', () async {
    final api = Api((_) => (202, {}, {}));
    final logger = Recorder();
    final it = client(api, logger: logger);
    for (final event in <Map<String, Object?>>[
      {'device_id': '', 'name': 'empty'},
      {'device_id': '   ', 'name': 'blank'},
      {'device_id': 'x' * 256, 'name': 'long'},
      {'device_id': 42, 'name': 'number'},
      {'device_id': double.infinity, 'name': 'infinite'},
      {'name': 'nan', 'amount': double.nan},
      {
        'name': 'nested',
        'properties': {
          'p': [double.infinity]
        }
      },
      {
        'name': 'large',
        'properties': {'p': 'x' * 33000}
      },
    ]) {
      it.enqueue(route, {'type': 'track', ...event});
    }
    it.enqueue(route, {'type': 'track', 'name': 'edge', 'device_id': 'x' * 255});
    it.enqueue(route, {'type': 'track', 'name': 'trimmed', 'device_id': ' ${'x' * 255} '});
    it.enqueue(route, {'type': 'track', 'name': 'user', 'user_id': 'u' * 256});
    it.enqueue(route, {'type': 'track', 'name': 'kept-user', 'user_id': 'u' * 255});
    await it.flush();

    expect(api.names, ['edge', 'trimmed', 'user', 'kept-user']);
    expect(api.accepted[2].containsKey('user_id'), isFalse);
    expect(api.accepted[3]['user_id'], 'u' * 255);
    expect(logger.warnings.where((it) => it.startsWith('event dropped')), hasLength(8));
  });

  test('a full route drops the new event, warns once, and loses nothing it held', () async {
    final sent = <List<String>>[];
    final gate = Completer<void>();
    final logger = Recorder();
    final events = queue((_, body) async {
      sent.add(namesOf(body));
      if (sent.length == 1) await gate.future;
    }, maxQueued: 3, logger: logger);
    for (final name in ['a', 'b', 'c', 'd', 'e']) {
      events.push(route, track(name));
    }
    expect(events.size, 3);
    expect(logger.warnings.where((it) => it.contains('too many events')), hasLength(1));

    final flushing = events.flush();
    events.push(route, track('f'));
    gate.complete();
    await flushing;
    events.push(route, track('g'));
    await events.flush();
    expect(sent, [
      ['a', 'b', 'c'],
      ['g']
    ]);
  });

  test('a route holds at most 1 MB of events', () async {
    final bodies = <String>[];
    final events = queue((_, body) async => bodies.add(body));
    for (var i = 0; i < 40; i++) {
      events.push(route, sized('e$i', 30000));
    }
    expect(events.size, 33);
    await events.flush();
    expect(bodies.expand(namesOf), [for (var i = 0; i < 33; i++) 'e$i']);
  });

  test('a batch is cut at 1 MB of body', () async {
    final bodies = <String>[];
    final events = queue((_, body) async => bodies.add(body));
    for (var i = 0; i < 500; i++) {
      events.push(route, sized('e$i', 2000));
    }
    expect(events.size, 500);
    await events.flush();
    expect(bodies.map((it) => namesOf(it).length), [499, 1]);
    expect(bodies.every((it) => utf8.encode(it).length <= 1000000), isTrue);
  });

  test('a batch refused as malformed is split until the one bad event is dropped', () async {
    final api = Api((events) => events.any((it) => it['name'] == 'bad') ? (400, {'message': 'bad event'}, {}) : (202, {}, {}));
    final logger = Recorder();
    final it = client(api, logger: logger);
    for (var i = 0; i < 10; i++) {
      it.enqueue(route, {'type': 'track', 'name': i == 6 ? 'bad' : 'e$i'});
    }
    await it.flush();
    expect(api.names, [
      for (var i = 0; i < 10; i++)
        if (i != 6) 'e$i'
    ]);
    expect(api.seen.map((it) => namesOf(it.body!).length), [10, 5, 5, 3, 2, 1, 1, 3]);
    expect(logger.errors.single, contains('refused and dropped'));
  });

  test('a body over its limit is split the same way', () async {
    final api = Api((events) => events.length > 2 ? (413, null, {}) : (202, {}, {}));
    final it = client(api);
    for (var i = 0; i < 5; i++) {
      it.enqueue(route, {'type': 'track', 'name': 'e$i'});
    }
    await it.flush();
    expect(api.names, ['e0', 'e1', 'e2', 'e3', 'e4']);
  });

  test('an event the server fails three times running is dropped once other events got through', () async {
    final api = Api((events) => events.any((it) => it['name'] == 'bad') ? (503, null, {'Retry-After': '0.001'}) : (202, {}, {}));
    final logger = Recorder();
    final it = client(api, logger: logger);
    for (final name in ['g1', 'bad', 'g2', 'g3']) {
      it.enqueue(route, {'type': 'track', 'name': name});
    }
    await it.flush();
    for (var i = 0; i < 9; i++) {
      await later(it);
    }
    expect(api.names, ['g1', 'g2', 'g3']);
    expect(api.seen.map((it) => namesOf(it.body!).length), [4, 4, 4, 2, 2, 2, 1, 1, 1, 1, 2]);
    expect(logger.errors.single, contains('failed 3 times running'));
  });

  test('an event the server fails while nothing gets through is kept: the API looks down', () async {
    var up = false;
    final api = Api((_) => up ? (202, {}, {}) : (503, null, {'Retry-After': '0.001'}));
    final it = client(api);
    it.enqueue(route, {'type': 'track', 'name': 'only'});
    await it.flush();
    for (var i = 0; i < 7; i++) {
      await later(it);
    }
    expect(api.accepted, isEmpty);
    up = true;
    await later(it);
    expect(api.names, ['only']);
  });

  test('a lone event the server fails after an earlier success is kept: no split left it alone', () async {
    var up = true;
    final api = Api((_) => up ? (202, {}, {}) : (503, null, {'Retry-After': '0.001'}));
    final logger = Recorder();
    final it = client(api, logger: logger);
    it.enqueue(route, {'type': 'track', 'name': 'first'});
    await it.flush();
    expect(api.names, ['first']);

    up = false;
    it.enqueue(route, {'type': 'track', 'name': 'lone'});
    await it.flush();
    for (var i = 0; i < 7; i++) {
      await later(it);
    }
    expect(api.names, ['first']);
    expect(logger.errors, isEmpty);
    up = true;
    await later(it);
    expect(api.names, ['first', 'lone']);
  });

  test('Retry-After is a finite number of seconds, at most an hour', () async {
    Future<Duration?> waitFor(String header) async {
      final it = client(Api((_) => (429, null, {'Retry-After': header})));
      try {
        await it.request('POST', route, body: {'events': []});
      } on ViaVeritasException catch (error) {
        return error.retryAfter;
      }
      fail('no refusal');
    }

    expect(await waitFor('2.5'), const Duration(milliseconds: 2500));
    expect(await waitFor('1e9'), const Duration(hours: 1));
    expect(await waitFor('Infinity'), isNull);
    expect(await waitFor('1e999'), isNull);
    expect(await waitFor('NaN'), isNull);
    expect(await waitFor('0'), isNull);
    expect(await waitFor('-3'), isNull);
    expect(await waitFor('Wed, 21 Oct 2026 07:28:00 GMT'), isNull);
  });

  test('nothing the send throws escapes the drain: the event it was over is dropped', () async {
    final sent = <String>[];
    final logger = Recorder();
    final events = queue((_, body) async {
      final names = namesOf(body);
      if (names.contains('boom')) throw StateError('boom');
      sent.addAll(names);
    }, logger: logger);
    for (final name in ['a', 'boom', 'b']) {
      events.push(route, track(name));
    }
    await events.flush();
    expect(sent, ['a', 'b']);
    expect(events.size, 0);
    expect(logger.errors.single, contains('boom'));
  });

  test('the flush timer survives an event no JSON can hold', () async {
    final errors = <Object>[];
    final api = Api((_) => (202, {}, {}));
    late ViaVeritas it;
    await runZonedGuarded(() async {
      it = client(api, flushInterval: const Duration(milliseconds: 10));
      it.enqueue(route, {'type': 'track', 'name': 'bad', 'device_id': double.infinity});
      it.enqueue(route, {
        'type': 'track',
        'name': 'bad',
        'properties': {'price': double.infinity}
      });
      it.enqueue(route, {'type': 'track', 'name': 'good'});
      await Future<void>.delayed(const Duration(milliseconds: 60));
      it.enqueue(route, {'type': 'track', 'name': 'later'});
      await Future<void>.delayed(const Duration(milliseconds: 60));
      await it.close();
    }, (error, _) => errors.add(error));
    expect(errors, isEmpty);
    expect(api.names, ['good', 'later']);
  });

  test('what waits is written to storage at most every 250 ms, and when a flush ends', () async {
    final storage = CountingStorage();
    final events = queue((_, body) async {}, storage: storage);
    for (var i = 0; i < 200; i++) {
      events.push(route, track('e$i'));
    }
    expect(storage.sets, 0);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(storage.sets, 1);
    expect((jsonDecode(storage.get('events')!) as Map)[route], hasLength(200));
    await events.flush();
    expect(storage.get('events'), isNull);
  });

  test('restoring drops what the API would not take, what is older than 7 days, and past the limits', () async {
    final storage = MemoryStorage();
    final old = DateTime.now().toUtc().subtract(const Duration(days: 8)).toIso8601String();
    storage.set(
        'events',
        jsonEncode({
          route: [
            track('old', {'timestamp': old}),
            {'type': 'track', 'name': 'no-device'},
            track('long-user', {'user_id': 'u' * 300}),
            for (var i = 0; i < 1100; i++) track('e$i'),
          ]
        }));
    final sent = <String>[];
    Map<String, dynamic>? withUser;
    final events = queue((_, body) async {
      final batch = ((jsonDecode(body) as Map<String, dynamic>)['events'] as List).cast<Map<String, dynamic>>();
      withUser ??= batch.first;
      sent.addAll(batch.map((it) => it['name'] as String));
    }, storage: storage);
    await events.restore();
    expect(events.size, 1000);
    await events.flush();
    expect(sent.first, 'long-user');
    expect(withUser!.containsKey('user_id'), isFalse);
    expect(sent.last, 'e998');
  });

  test('the UTF-8 length counts as the encoder does', () {
    for (final text in ['', 'abc', 'é', '€', '😀', 'a\ud800b', '\udc00']) {
      expect(utf8Length(text), utf8.encode(text).length, reason: text);
    }
  });
}
