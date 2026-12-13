import 'dart:async';
import 'dart:convert';

import 'package:test/test.dart';
import 'package:viaveritas_sdk/viaveritas_sdk.dart';

class Api {
  Api(this.handler);

  final (int, Object?, Map<String, String>) Function(TransportRequest request) handler;
  final seen = <TransportRequest>[];

  /// While set, answers wait for it.
  Completer<void>? hold;

  Future<TransportResponse> call(TransportRequest request) async {
    seen.add(request);
    final (status, body, headers) = handler(request);
    final waiting = hold;
    if (waiting != null) await waiting.future;
    return TransportResponse(status, body == null ? '' : jsonEncode(body), headers.map((key, value) => MapEntry(key.toLowerCase(), value)));
  }

  List<Map<String, dynamic>> get events => [
        for (final request in seen.where((it) => it.url.path.endsWith('/events')))
          ...((jsonDecode(request.body!) as Map<String, dynamic>)['events'] as List).cast<Map<String, dynamic>>(),
      ];
}

class Quiet extends ViaVeritasLogger {
  const Quiet();

  @override
  void error(String message) {}
}

const clientKey = 'vvpk_live_abcdefghijklmnopqrstuvwxyz012345';
const serverKey = 'vvsk_live_abcdefghijklmnopqrstuvwxyz0123456789abcd';
const experiment = '11111111-1111-4111-8111-111111111111';
const rule = '22222222-2222-4222-8222-222222222222';

final evaluated = {
  'version': 'v1',
  'features': {
    'new-checkout': {'value': true, 'reason': 'rollout', 'rule_id': rule},
    'button-label': {'value': 'Buy now', 'reason': 'experiment', 'rule_id': rule, 'experiment_id': experiment, 'variant': 'treatment'},
    'limit': {'value': 5, 'reason': 'default'},
    'theme': {
      'value': {'dark': true},
      'reason': 'force',
      'rule_id': rule
    },
  },
};

ViaVeritas client(Api api,
        {String key = clientKey, KeyValueStorage? storage, Map<String, Object?> attributes = const {}, String? userId}) =>
    ViaVeritas(
        key: key,
        transport: api.call,
        storage: storage,
        attributes: attributes,
        userId: userId,
        flushInterval: Duration.zero,
        logger: const Quiet());

/// The values the API evaluates for whoever the read's context names.
(int, Object?, Map<String, String>) valuesOfUser(TransportRequest request) {
  if (!request.url.path.endsWith('/evaluate')) return (202, {}, {});
  final context = (jsonDecode(request.body!) as Map<String, dynamic>)['context'] as Map<String, dynamic>;
  return (
    200,
    {
      'version': 'v1',
      'features': {
        'greeting': {'value': 'hello ${context['user_id'] ?? 'nobody'}', 'reason': 'force', 'rule_id': rule},
      },
    },
    {}
  );
}

String? userOf(TransportRequest request) =>
    ((jsonDecode(request.body!) as Map<String, dynamic>)['context'] as Map<String, dynamic>)['user_id'] as String?;

final localRuleset = {
  'format': 2,
  'app_id': 'app',
  'environment': {'id': 'env', 'name': 'Production', 'kind': 'production'},
  'attributes': {'device_id': 'string'},
  'features': {
    'flag': {
      'type': 'boolean',
      'default': false,
      'enabled': true,
      'prerequisites': [],
      'rules': [
        {'id': rule, 'type': 'force', 'conditions': null, 'value': true},
      ],
    },
  },
  'segments': {},
  'overrides': {},
  'holdout': null,
};

Api localApi([Object? ruleset]) =>
    Api((it) => it.url.path.endsWith('/config') ? (200, {'version': 'r1', 'ruleset': ruleset ?? localRuleset}, {}) : (202, {}, {}));

void main() {
  test('a client key reads its values, typed, with fallbacks', () async {
    final api = Api((it) => it.url.path.endsWith('/evaluate') ? (200, evaluated, {}) : (202, {}, {}));
    final vv = client(api, attributes: {'app_version': '2.0.0', 'platform': 'android'});
    final flags = Experiments(vv, refreshInterval: Duration.zero);
    await flags.ready();

    expect((jsonDecode(api.seen.first.body!) as Map)['context'], {'app_version': '2.0.0', 'platform': 'android', 'device_id': vv.deviceId});
    expect(flags.getBool('new-checkout', false), isTrue);
    expect(flags.getString('new-checkout', 'x'), 'x');
    expect(flags.getInt('limit', 1), 5);
    expect(flags.getDouble('limit', 1), 5.0);
    expect(flags.getJson('theme', const {}), {'dark': true});
    expect(flags.getString('missing', 'fallback'), 'fallback');
    expect(flags.rulesetVersion, 'v1');
    flags.close();
  });

  test('an experiment value reports its exposure once, with only the fields the API takes', () async {
    final api = Api((it) => it.url.path.endsWith('/evaluate') ? (200, evaluated, {}) : (202, {'accepted': 1}, {}));
    final vv = client(api, attributes: {'platform': 'android', 'app_version': '3.1', 'plan': 'pro', 'country': 'gr'});
    final flags = Experiments(vv, refreshInterval: Duration.zero);
    await flags.ready();
    flags.getString('button-label', 'Buy');
    flags.getString('button-label', 'Buy');
    flags.getBool('new-checkout', false);
    flags.track('purchase', amount: 12.5, properties: {'sku': 'a1'});
    await vv.flush();

    final events = api.events;
    expect(events, hasLength(2));
    final exposure = Map.of(events[0]);
    expect(exposure.remove('timestamp'), isNotNull);
    expect(exposure, {
      'device_id': vv.deviceId,
      'type': 'exposure',
      'feature': 'button-label',
      'value': 'Buy now',
      'rule_id': rule,
      'experiment_id': experiment,
      'variant': 'treatment',
      'platform': 'android',
      'app_version': '3.1',
      'country': 'GR',
    });
    expect(events[1]['name'], 'purchase');
    expect(events[1]['amount'], 12.5);
    expect(events[1]['properties'], {'sku': 'a1'});
    expect(events[1].containsKey('plan'), isFalse);
    flags.close();
  });

  test('values kept from last time are read at once, even offline', () async {
    final storage = MemoryStorage();
    final first = Experiments(client(Api((_) => (200, evaluated, {})), storage: storage), refreshInterval: Duration.zero);
    await first.ready();
    first.close();
    final again = Experiments(client(Api((_) => (503, null, {})), storage: storage), refreshInterval: Duration.zero);
    await again.ready();
    expect(again.getBool('new-checkout', false), isTrue);
    again.close();
  });

  test('a change is told to listeners with the keys that changed', () async {
    var label = 'Buy now';
    final api = Api((_) => (
          200,
          {
            'version': label,
            'features': {
              ...evaluated['features'] as Map,
              'button-label': {'value': label, 'reason': 'force', 'rule_id': rule}
            },
          },
          {}
        ));
    final vv = client(api);
    final flags = Experiments(vv, refreshInterval: Duration.zero);
    await flags.ready();
    final told = <List<String>>[];
    flags.onChange(told.add);
    label = 'Order';
    await flags.refresh();
    expect(told, [
      ['button-label']
    ]);
    flags.close();
  });

  test('each class takes its own kind of key', () {
    final api = Api((_) => (200, null, {}));
    expect(() => Experiments(client(api, key: serverKey)), throwsArgumentError);
    expect(() => LocalExperiments(client(api)), throwsArgumentError);
  });

  test('a server key downloads once, evaluates here, and counts each device once', () async {
    final ruleset = {
      'format': 2,
      'app_id': 'app',
      'environment': {'id': 'env', 'name': 'Production', 'kind': 'production'},
      'attributes': {'platform': 'string', 'app_version': 'version'},
      'features': {
        'new-checkout': {
          'type': 'boolean',
          'default': false,
          'enabled': true,
          'prerequisites': [],
          'rules': [
            {
              'id': rule,
              'type': 'force',
              'conditions': {'attribute': 'app_version', 'operator': 'gte', 'value': '2.0'},
              'value': true
            },
          ],
        },
      },
      'segments': {},
      'overrides': {},
      'holdout': null,
    };
    final api = Api((it) {
      if (!it.url.path.endsWith('/config')) return (202, {}, {});
      return it.headers['if-none-match'] == '"r1"'
          ? (304, null, {'ETag': '"r1"'})
          : (200, {'version': 'r1', 'ruleset': ruleset}, {'ETag': '"r1"'});
    });
    final vv = client(api, key: serverKey);
    final local = LocalExperiments(vv, refreshInterval: Duration.zero);
    await local.ready();
    await local.refresh();
    expect(api.seen.where((it) => it.url.path.endsWith('/config')), hasLength(2));
    expect(local.rulesetVersion, 'r1');

    expect(local.getBool('new-checkout', false, {'device_id': 'd1', 'app_version': '2.1.0'}), isTrue);
    expect(local.getBool('new-checkout', false, {'device_id': 'd1', 'app_version': '1.9'}), isFalse);
    expect(local.getBool('new-checkout', false, {'device_id': 'd2'}), isFalse);
    expect(local.evaluate('missing', {'device_id': 'd1'}).reason, 'unknown');
    await vv.flush();
    expect(api.events.map((it) => '${it['type']}:${it['device_id']}'), ['identify:d1', 'identify:d2']);
    local.close();
  });

  test('a user change during a read throws its answer away and reads again for the new user', () async {
    final api = Api(valuesOfUser);
    final vv = client(api, userId: 'a');
    final flags = Experiments(vv, refreshInterval: Duration.zero);
    await flags.ready();
    api.hold = Completer<void>();
    final reading = flags.refresh();
    await Future<void>.delayed(Duration.zero);
    vv.setUserId('b');
    final joined = flags.refresh();
    final held = api.hold!;
    api.hold = null;
    held.complete();
    await reading;
    await joined;
    expect(flags.getString('greeting', 'x'), 'hello b');
    expect(api.seen.map(userOf), ['a', 'a', 'b']);
    flags.close();
  });

  test('a change of user drops the values held until the new user\'s are read', () async {
    var up = true;
    final api = Api((it) => up ? valuesOfUser(it) : (503, null, {}));
    final vv = client(api, userId: 'a');
    final flags = Experiments(vv, refreshInterval: Duration.zero);
    await flags.ready();
    expect(flags.getString('greeting', 'x'), 'hello a');
    final told = <List<String>>[];
    flags.onChange(told.add);

    up = false;
    vv.setAttributes({'plan': 'pro'});
    await flags.refresh();
    expect(flags.getString('greeting', 'x'), 'hello a', reason: 'an attribute change keeps the values held');

    vv.setUserId(null);
    expect(flags.getString('greeting', 'x'), 'x');
    expect(told, [
      ['greeting']
    ]);
    await flags.refresh();
    expect(flags.getString('greeting', 'x'), 'x');

    up = true;
    await flags.refresh();
    expect(flags.getString('greeting', 'x'), 'hello nobody');
    flags.close();
  });

  test('values kept from last time are served only to the same user', () async {
    final storage = MemoryStorage();
    final first = Experiments(client(Api(valuesOfUser), storage: storage, userId: 'a'), refreshInterval: Duration.zero);
    await first.ready();
    first.close();

    Future<String> keptFor(String? userId) async {
      final again = Experiments(client(Api((_) => (503, null, {})), storage: storage, userId: userId), refreshInterval: Duration.zero);
      await again.ready();
      again.close();
      return again.getString('greeting', 'fallback');
    }

    expect(await keptFor('a'), 'hello a');
    expect(await keptFor('b'), 'fallback');
    expect(await keptFor(null), 'fallback');
  });

  test('track keeps only the properties the API takes', () async {
    final api = Api((it) => it.url.path.endsWith('/evaluate') ? (200, evaluated, {}) : (202, {}, {}));
    final vv = client(api, attributes: {'country': '12', 'platform': 'p' * 33, 'language': 'el'});
    final flags = Experiments(vv, refreshInterval: Duration.zero);
    await flags.ready();
    flags.track('purchase', amount: double.nan, properties: {
      'sku': 'A-1',
      'price': double.infinity,
      'ratio': double.nan,
      'tags': ['a'],
      'meta': {'a': 1},
      '': 1,
      'k' * 65: 1,
      'note': 'n' * 1025,
      'count': 3,
      'gift': false,
      'coupon': null,
      for (var i = 0; i < 60; i++) 'p$i': i,
    });
    await vv.flush();
    final event = api.events.single;
    expect(event.containsKey('amount'), isFalse);
    expect(event.containsKey('country'), isFalse);
    expect(event.containsKey('platform'), isFalse);
    expect(event['language'], 'el');
    final properties = event['properties'] as Map<String, dynamic>;
    expect(properties, hasLength(50));
    expect(properties.keys.take(5), ['sku', 'count', 'gift', 'coupon', 'p0']);
    expect(properties.keys.last, 'p45');
    flags.close();
  });

  test('a server context without a usable device_id is evaluated, but nothing is counted or sent', () async {
    final api = localApi();
    final vv = client(api, key: serverKey);
    final local = LocalExperiments(vv, refreshInterval: Duration.zero);
    await local.ready();
    for (final id in <Object?>[
      '',
      '   ',
      'x' * 256,
      42,
      double.infinity,
      null,
      ['d1']
    ]) {
      expect(local.getBool('flag', false, {'device_id': id}), isTrue, reason: '$id');
      local.track({'device_id': id}, 'purchase', properties: {'price': double.infinity});
    }
    local.getBool('flag', false, {'device_id': 'd1', 'user_id': 'u' * 256, 'country': 'G1'});
    local.track({'device_id': 'd1', 'user_id': 'u1', 'country': 'gr'}, 'purchase', properties: {'price': double.infinity, 'sku': 'a'});
    await vv.flush();
    expect(api.events.map((it) => '${it['type']}:${it['device_id']}'), ['identify:d1', 'track:d1']);
    expect(api.events[0].containsKey('user_id'), isFalse);
    expect(api.events[0].containsKey('country'), isFalse);
    expect(api.events[1]['user_id'], 'u1');
    expect(api.events[1]['country'], 'GR');
    expect(api.events[1]['properties'], {'sku': 'a'});
    local.close();
  });

  test('a ruleset that can\'t be read is refused, and the one held stays', () async {
    Object? ruleset = localRuleset;
    final api = Api((it) => it.url.path.endsWith('/config') ? (200, {'version': 'r2', 'ruleset': ruleset}, {}) : (202, {}, {}));
    final local = LocalExperiments(client(api, key: serverKey), refreshInterval: Duration.zero);
    await local.ready();
    ruleset = {
      ...localRuleset,
      'features': {
        'flag': {
          ...(localRuleset['features'] as Map)['flag'] as Map,
          'rules': [
            {'id': rule, 'type': 'rollout', 'conditions': null, 'coverage': 20000, 'value': true}
          ],
        },
      },
    };
    await local.refresh();
    expect(api.seen.where((it) => it.url.path.endsWith('/config')), hasLength(2));
    expect(local.rulesetVersion, 'r2');
    expect(local.getBool('flag', false, {'device_id': 'd1'}), isTrue);
    expect(local.evaluate('flag', {'device_id': 'd1'}).reason, 'force');
    local.close();
  });
}
