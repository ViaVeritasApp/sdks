import 'package:test/test.dart';
import 'package:viaveritas_sdk/viaveritas_sdk.dart' hide matches;
import 'package:viaveritas_sdk/viaveritas_sdk.dart' as engine show matches;

Map<String, Object?> feature({List<Map<String, Object?>> prerequisites = const [], List<Map<String, Object?>> rules = const []}) =>
    {'type': 'boolean', 'default': false, 'enabled': true, 'prerequisites': prerequisites, 'rules': rules};

Map<String, dynamic> rulesetOf(Map<String, Object?> features, {Map<String, Object?> attributes = const {}, Object? holdout}) => {
      'format': 2,
      'app_id': 'app',
      'environment': {'id': 'env', 'name': 'Production', 'kind': 'production'},
      'attributes': {'device_id': 'string', 'user_id': 'string', ...attributes},
      'features': features,
      'segments': <String, Object?>{},
      'overrides': <String, Object?>{},
      'holdout': holdout,
    };

const force = {'id': 'r1', 'type': 'force', 'conditions': null, 'value': true};

void main() {
  test('each prerequisite is evaluated once however many features ask for it', () {
    const layers = 40;
    final features = <String, Object?>{
      for (var i = 0; i < layers; i++)
        for (final side in ['a', 'b'])
          '$side$i': feature(
            prerequisites: i == layers - 1
                ? const []
                : [
                    {'key': 'a${i + 1}', 'value': true},
                    {'key': 'b${i + 1}', 'value': true},
                  ],
            rules: [force],
          ),
    };
    final ruleset = Ruleset.parse(rulesetOf(features))!;
    final watch = Stopwatch()..start();
    expect(evaluateFeature(ruleset, 'a0', {'device_id': 'd1'}).reason, 'force');
    expect(evaluateAll(ruleset, {'device_id': 'd1'}).values.every((it) => it.reason == 'force'), isTrue);
    expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
  });

  test('a feature that asks for itself through its prerequisites is never met', () {
    final ruleset = Ruleset.parse(rulesetOf({
      'a': feature(prerequisites: [
        {'key': 'b', 'value': true}
      ], rules: [
        force
      ]),
      'b': feature(prerequisites: [
        {'key': 'a', 'value': true}
      ], rules: [
        force
      ]),
    }))!;
    expect(evaluateFeature(ruleset, 'a', {'device_id': 'd1'}).reason, 'prerequisite');
    expect(evaluateAll(ruleset, {'device_id': 'd1'}).values.map((it) => it.reason), ['prerequisite', 'prerequisite']);
  });

  test('a bucketing id that is not text, a number or yes or no passes the rule over', () {
    final ruleset = Ruleset.parse(rulesetOf({
      'f': feature(rules: [
        {'id': 'r1', 'type': 'rollout', 'conditions': null, 'salt': 's', 'coverage': 10000, 'value': true},
      ]),
    }))!;
    for (final id in <Object?>[
      ['d1'],
      {'toString': null},
      null,
      ''
    ]) {
      expect(evaluateFeature(ruleset, 'f', {'device_id': id}).reason, 'default', reason: '$id');
    }
    for (final id in <Object?>['d1', 7, 7.5, true]) {
      expect(evaluateFeature(ruleset, 'f', {'device_id': id}).reason, 'rollout', reason: '$id');
    }
  });

  test('a condition too deep fails the whole condition, under not too', () {
    Object? nest(Object? node, int levels) => levels == 0
        ? node
        : nest({
            'all': [node]
          }, levels - 1);
    final ruleset = Ruleset.parse(rulesetOf(const {}))!;
    final deep = nest({'attribute': 'device_id', 'operator': 'eq', 'value': 'nobody'}, 9);
    expect(engine.matches(deep, {'device_id': 'd1'}, ruleset), isFalse);
    expect(engine.matches({'not': deep}, {'device_id': 'd1'}, ruleset), isFalse);
    expect(
        engine.matches({
          'any': [
            {'attribute': 'device_id', 'operator': 'eq', 'value': 'd1'},
            {'not': deep}
          ]
        }, {
          'device_id': 'd1'
        }, ruleset),
        isTrue,
        reason: 'any stops at the first child that holds');
  });

  test('attribute text over 1024 characters is absent', () {
    expect(attributeValue('string', 'x' * 1024), 'x' * 1024);
    expect(attributeValue('string', 'x' * 1025), isNull);
    expect(attributeValue('number', '1' * 1025), isNull);
    expect(attributeValue('version', '1.${'0' * 1030}'), isNull);
  });

  test('versions: numeric identifiers compared exactly, and long text is no version', () {
    expect(compareVersions('1.0.0-9007199254740993', '1.0.0-9007199254740992'), 1);
    expect(compareVersions('1.0.0-0001', '1.0.0-1'), 0);
    expect(compareVersions('1.0.0-${'9' * 100}', '1.0.0-1${'0' * 100}'), -1);
    expect(compareVersions('1.0.0-${'1' * 240}', '1.0.0-${'1' * 239}2'), -1);
    expect(compareVersions('1.0.0-${'1' * 300}', '1.0.0'), isNull);
    expect(compareVersions('1.0.0', 'v${'1' * 256}'), isNull);
    expect(compareVersions('١.0.0', '1.0.0'), isNull);
    expect(compareVersions('1.0.0-١', '1.0.0-1'), isNull);
  });

  test('numbers from text: no backtracking, and long text is NaN', () {
    expect(jsNumber('1.'), 1);
    expect(jsNumber('.5'), 0.5);
    expect(jsNumber('-1.5e3'), -1500);
    expect(jsNumber('1.2.3').isNaN, isTrue);
    expect(jsNumber('${'1' * 1024}x').isNaN, isTrue);
    expect(jsNumber('1' * 1025).isNaN, isTrue);
    final watch = Stopwatch()..start();
    for (var i = 0; i < 200; i++) {
      jsNumber('${'1' * 1000}x');
      jsNumber('1' * 200000);
    }
    expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
  });

  test('a ruleset with a share out of range or a field of the wrong type is refused', () {
    Map<String, Object?> experiment([Map<String, Object?> change = const {}]) => {
          'id': 'r1',
          'type': 'experiment',
          'conditions': null,
          'experiment': {
            'id': 'e1',
            'salt': 's',
            'traffic': 10000,
            'variants': [
              {'key': 'a', 'value': true, 'weight': 10000}
            ],
            ...change,
          },
        };
    expect(
        Ruleset.parse(rulesetOf({
          'f': feature(rules: [experiment()])
        })),
        isNotNull);
    for (final broken in [
      rulesetOf({
        'f': feature(rules: [
          experiment({'traffic': 10001})
        ])
      }),
      rulesetOf({
        'f': feature(rules: [
          experiment({'traffic': double.infinity})
        ])
      }),
      rulesetOf({
        'f': feature(rules: [
          experiment({
            'variants': [
              {'key': 'a', 'value': true, 'weight': 'all'}
            ]
          })
        ])
      }),
      rulesetOf({
        'f': feature(rules: [
          experiment({
            'layer': {'salt': 's', 'from': -1, 'to': 10}
          })
        ])
      }),
      rulesetOf({
        'f': feature(rules: [
          {'id': 'r1', 'type': 'rollout', 'conditions': null, 'coverage': '50'}
        ])
      }),
      rulesetOf({
        'f': feature(prerequisites: [
          {'key': 3, 'value': true}
        ])
      }),
      rulesetOf({
        'f': feature(rules: [force])
      }, holdout: {
        'salt': 's',
        'coverage': 20000
      }),
      rulesetOf({
        'f': feature(rules: [force])
      }, attributes: {
        'plan': 7
      }),
      rulesetOf({'f': 'on'}),
    ]) {
      expect(Ruleset.parse(broken), isNull);
    }
  });
}
