import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:viaveritas_core/viaveritas_core.dart';
import 'package:viaveritas_experiments/viaveritas_experiments.dart';

/// The vectors every SDK and the API run (`spec/test-vectors/experiments.json`): any difference fails.
void main() {
  // `dart test` runs from the package's directory.
  final vectors = jsonDecode(File('../../../spec/test-vectors/experiments.json').readAsStringSync()) as Map<String, dynamic>;
  List<Map<String, dynamic>> list(String name) => (vectors[name] as List).cast<Map<String, dynamic>>();

  test('the format', () => expect(vectors['format'], 1));

  test('murmur3', () {
    for (final it in list('murmur3')) {
      expect(murmur3(it['input'] as String, it['seed'] as int), it['hash'], reason: it['input'] as String);
    }
  });

  test('bucket', () {
    for (final it in list('bucket')) {
      expect(bucket(it['salt'] as String, it['id'] as String), it['bucket']);
    }
  });

  test('versions', () {
    for (final it in list('versions')) {
      expect(compareVersions(it['a'] as String, it['b'] as String), it['compare'], reason: '${it['a']} vs ${it['b']}');
    }
  });

  test('evaluate', () {
    final evaluate = vectors['evaluate'] as Map<String, dynamic>;
    final ruleset = Ruleset.parse(evaluate['ruleset'])!;
    for (final it in (evaluate['cases'] as List).cast<Map<String, dynamic>>()) {
      final result = evaluateFeature(ruleset, it['feature'] as String, (it['context'] as Map<String, dynamic>).cast<String, Object?>());
      expect(
        canonicalJson({'value': result.value, 'reason': result.reason, if (result.ruleId != null) 'rule_id': result.ruleId}),
        canonicalJson({'value': it['value'], 'reason': it['reason'], if (it['rule_id'] != null) 'rule_id': it['rule_id']}),
        reason: it['name'] as String,
      );
    }
  });
}
