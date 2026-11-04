import 'dart:convert';

import 'package:test/test.dart';
// The engine's `matches` would hide the matcher this file uses.
import 'package:viaveritas_sdk/viaveritas_sdk.dart' hide matches;

/// Stands the API up for a test: answers from a handler and remembers every request.
class FakeApi {
  FakeApi(this.handler);

  final (int, Object?, Map<String, String>) Function(TransportRequest request) handler;
  final seen = <TransportRequest>[];

  Future<TransportResponse> call(TransportRequest request) async {
    seen.add(request);
    final (status, body, headers) = handler(request);
    return TransportResponse(status, body == null ? '' : jsonEncode(body), headers.map((key, value) => MapEntry(key.toLowerCase(), value)));
  }

  List<Map<String, dynamic>> get events => [
        for (final request in seen.where((it) => it.url.path.endsWith('/events')))
          ...((jsonDecode(request.body!) as Map<String, dynamic>)['events'] as List).cast<Map<String, dynamic>>(),
      ];
}

class Silent extends ViaVeritasLogger {
  const Silent();

  @override
  void error(String message) {}
}

const key = 'vvpk_live_abcdefghijklmnopqrstuvwxyz012345';

ViaVeritas client(FakeApi api,
        {KeyValueStorage? storage,
        String? userId,
        Map<String, Object?> attributes = const {},
        String? baseUrl,
        Map<String, String> headers = const {}}) =>
    ViaVeritas(
        key: key,
        transport: api.call,
        storage: storage,
        userId: userId,
        attributes: attributes,
        baseUrl: baseUrl,
        headers: headers,
        flushInterval: Duration.zero,
        logger: const Silent());

void main() {
  test('a key says its kind and environment', () {
    expect(AppKey.parse('vvpk_live_abc'), const AppKey(AppKeyKind.client, AppKeyEnvironment.production));
    expect(AppKey.parse('vvsk_test_abc'), const AppKey(AppKeyKind.server, AppKeyEnvironment.development));
    expect(AppKey.parse('vvsk_dev_abc'), isNull);
    expect(AppKey.parse('vvsk_stg_abc'), isNull);
    expect(AppKey.parse('sk_live_abc'), isNull);
    expect(AppKey.parse('vvpk_prod_abc'), isNull);
    expect(() => ViaVeritas(key: 'nope'), throwsArgumentError);
  });

  test('the device id is made once and kept', () async {
    final storage = MemoryStorage();
    final api = FakeApi((_) => (202, {}, {}));
    final first = client(api, storage: storage);
    await first.ready();
    expect(first.deviceId, matches(RegExp(r'^[0-9a-f-]{36}$')));
    final second = client(api, storage: storage);
    await second.ready();
    expect(second.deviceId, first.deviceId);
  });

  test('requests carry the key and the SDK', () async {
    final api = FakeApi((_) => (200, {'ok': true}, {'ETag': '"v1"'}));
    final it = client(api, baseUrl: 'https://api.example.test/', headers: {'x-app-package': 'com.shop'});
    final result = await it.request('GET', '/experiments/v1/config', etag: 'v0');
    final seen = api.seen.single;
    expect(seen.url.toString(), 'https://api.example.test/experiments/v1/config');
    expect(seen.headers['authorization'], 'Bearer $key');
    expect(seen.headers['if-none-match'], '"v0"');
    expect(seen.headers['x-app-package'], 'com.shop');
    expect(seen.headers['x-viaveritas-sdk'], startsWith('dart/'));
    expect(result.body, {'ok': true});
    expect(result.etag, '"v1"');
  });

  test('a refusal throws with its code', () async {
    final it = client(FakeApi((_) => (401, {'message': 'unknown app key', 'message_code': 'app.key-invalid'}, {})));
    await expectLater(
      it.request('POST', 'experiments/v1/evaluate', body: {}),
      throwsA(isA<ViaVeritasException>()
          .having((e) => e.status, 'status', 401)
          .having((e) => e.code, 'code', 'app.key-invalid')
          .having((e) => e.retryable, 'retryable', false)),
    );
  });

  test('events are batched, kept through a failure, and sent later', () async {
    final storage = MemoryStorage();
    var up = false;
    final api = FakeApi((_) => up ? (202, {'accepted': 1}, {}) : (503, {'message': 'down'}, {}));
    final it = client(api, storage: storage, userId: 'u1');
    await it.ready();
    it.enqueue('experiments/v1/events', {'type': 'track', 'name': 'purchase'});
    it.enqueue('experiments/v1/events', {'type': 'track', 'name': 'signup'});
    await it.flush();
    expect(api.seen, hasLength(1));
    final events = api.events;
    expect(events, hasLength(2));
    expect(events[0]['device_id'], it.deviceId);
    expect(events[0]['user_id'], 'u1');
    expect(DateTime.tryParse(events[0]['timestamp'] as String), isNotNull);
    await it.close();

    up = true;
    final next = client(api, storage: storage);
    await next.flush();
    expect(api.seen, hasLength(2), reason: "close() keeps to the backoff: no second try");
    final sent = (jsonDecode(api.seen.last.body!) as Map<String, dynamic>)['events'] as List;
    expect(sent, hasLength(2));
    expect((sent[1] as Map)['name'], 'signup');
  });

  test('a batch the API refuses is dropped', () async {
    final api = FakeApi((_) => (400, {'message': 'bad'}, {}));
    final it = client(api);
    it.enqueue('r', {'type': 'track', 'name': 'x'});
    await it.flush();
    await it.flush();
    expect(api.seen, hasLength(1));
  });

  test('attributes change by patch', () async {
    final it = client(FakeApi((_) => (200, null, {})), attributes: {'app_version': '1.2.0', 'plan': 'pro'});
    await it.ready();
    var told = 0;
    it.onContextChange(() => told++);
    it.setAttributes({'plan': null, 'country': 'GR'});
    expect(it.context(), {'app_version': '1.2.0', 'country': 'GR', 'device_id': it.deviceId});
    it.setUserId('u2');
    expect(it.context()['user_id'], 'u2');
    expect(told, 2);
  });

  test('numbers read as JavaScript reads them', () {
    expect(jsString(5), '5');
    expect(jsString(5.0), '5');
    expect(jsString(1.5), '1.5');
    expect(jsString(1e21), '1e+21');
    expect(jsString(1e-7), '1e-7');
    expect(jsNumber(' 17 '), 17);
    expect(jsNumber('0x10'), 16);
    expect(jsNumber(''), 0);
    expect(jsNumber('abc').isNaN, isTrue);
    expect(
        canonicalJson({
          'b': 1.0,
          'a': [true, null, 'x']
        }),
        '{"a":[true,null,"x"],"b":1}');
  });
}
