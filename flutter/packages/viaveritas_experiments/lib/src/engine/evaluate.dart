import 'package:viaveritas_core/viaveritas_core.dart';

import 'conditions.dart';
import 'hashing.dart';
import 'ruleset.dart';

/// How a feature was decided for a device. An experiment's names the experiment and variant, which the exposure reports.
class Evaluation {
  const Evaluation(this.value, this.reason, {this.ruleId, this.experimentId, this.variant});

  final Object? value;

  /// `unknown`, `override`, `disabled`, `prerequisite`, `force`, `rollout`, `experiment`, `default` or `quota`.
  final String reason;
  final String? ruleId;
  final String? experimentId;
  final String? variant;

  /// As the API answers it.
  static Evaluation? fromJson(Object? json) {
    if (json is! Map || json['reason'] is! String) return null;
    return Evaluation(json['value'], json['reason'] as String,
        ruleId: json['rule_id'] as String?, experimentId: json['experiment_id'] as String?, variant: json['variant'] as String?);
  }

  Map<String, Object?> toJson() => {
        'value': value,
        'reason': reason,
        if (ruleId != null) 'rule_id': ruleId,
        if (experimentId != null) 'experiment_id': experimentId,
        if (variant != null) 'variant': variant,
      };

  @override
  bool operator ==(Object other) => other is Evaluation && canonicalJson(other.toJson()) == canonicalJson(toJson());

  @override
  int get hashCode => canonicalJson(toJson()).hashCode;
}

/// A feature's value for a device: a test device's forced value, else the default while the feature is off or a
/// prerequisite fails, else the first rule that takes the device, else the default. A feature the ruleset doesn't serve
/// is `unknown`, null: the app keeps the fallback its code holds.
Evaluation evaluateFeature(Ruleset ruleset, String key, Map<String, Object?> context, [List<String> chain = const []]) {
  final feature = ruleset.features[key] as Map<String, dynamic>?;
  if (feature == null) return const Evaluation(null, 'unknown');

  final deviceId = context['device_id'];
  if (deviceId is String) {
    final forced = ruleset.overrides[deviceId];
    if (forced is Map && forced.containsKey(key)) return Evaluation(forced[key], 'override');
  }

  if (feature['enabled'] != true) return Evaluation(feature['default'], 'disabled');

  for (final prerequisite in (feature['prerequisites'] as List? ?? const []).cast<Map<String, dynamic>>()) {
    final other = prerequisite['key'] as String;
    final met = !chain.contains(other) &&
        canonicalJson(evaluateFeature(ruleset, other, context, [...chain, key]).value) == canonicalJson(prerequisite['value']);
    if (!met) return Evaluation(feature['default'], 'prerequisite');
  }

  for (final rule in (feature['rules'] as List? ?? const []).cast<Map<String, dynamic>>()) {
    if (!matches(rule['conditions'], context, ruleset)) continue;
    final ruleId = rule['id'] as String;
    if (rule['type'] == 'force') return Evaluation(rule['value'], 'force', ruleId: ruleId);

    final raw = context[rule['bucket_by'] as String? ?? 'device_id'];
    if (raw == null || raw == '') continue;
    final id = raw is num ? jsString(raw) : raw.toString();

    if (rule['type'] == 'rollout') {
      if (bucket(rule['salt'] as String? ?? '', id) < ((rule['coverage'] as num?) ?? 0)) {
        return Evaluation(rule['value'], 'rollout', ruleId: ruleId);
      }
      continue;
    }

    final experiment = rule['experiment'] as Map<String, dynamic>?;
    final variant = experiment == null ? null : assignVariant(ruleset, experiment, id);
    if (variant != null) {
      return Evaluation(variant['value'], 'experiment',
          ruleId: ruleId, experimentId: experiment!['id'] as String, variant: variant['key'] as String);
    }
  }

  return Evaluation(feature['default'], 'default');
}

/// The variant a device gets, or none when the experiment doesn't take it: held out, outside its layer slice, or above
/// its traffic. The variant comes from a second hash, so changing the traffic never moves a device to another variant.
Map<String, dynamic>? assignVariant(Ruleset ruleset, Map<String, dynamic> experiment, String id) {
  final holdout = ruleset.holdout;
  if (holdout != null && bucket(holdout['salt'] as String, id) < (holdout['coverage'] as num)) return null;

  final salt = experiment['salt'] as String;
  final layer = experiment['layer'] as Map<String, dynamic>?;
  if (layer != null) {
    final slot = bucket(layer['salt'] as String, id);
    if (slot < (layer['from'] as num) || slot >= (layer['to'] as num)) return null;
  } else if (bucket(salt, id) >= ((experiment['traffic'] as num?) ?? 0)) {
    return null;
  }

  final variants = (experiment['variants'] as List? ?? const []).cast<Map<String, dynamic>>();
  final point = bucket('$salt:variant', id);
  var reached = 0;
  for (final variant in variants) {
    reached += (variant['weight'] as num).toInt();
    if (point < reached) return variant;
  }
  return variants.isEmpty ? null : variants.last;
}

/// Every feature the ruleset serves, for one device.
Map<String, Evaluation> evaluateAll(Ruleset ruleset, Map<String, Object?> context) =>
    {for (final key in ruleset.features.keys) key: evaluateFeature(ruleset, key, context)};
