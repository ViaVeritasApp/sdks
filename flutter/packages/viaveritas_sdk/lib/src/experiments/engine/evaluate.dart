import '../../core.dart';
import 'conditions.dart';
import 'hashing.dart';
import 'ruleset.dart';

/// How a feature was decided for a device. An experiment's names the experiment and variant, which the exposure reports.
class Evaluation {
  /// Makes an evaluation from its [value] and [reason], and the [ruleId], [experimentId] and [variant] that decided it.
  const Evaluation(this.value, this.reason, {this.ruleId, this.experimentId, this.variant});

  /// The feature's value, any JSON value; null for an `unknown` feature.
  final Object? value;

  /// Why: `unknown` (no such feature), `override` (a test device), `disabled` (the feature is off), `prerequisite`
  /// (another feature it needs didn't match), `force`, `rollout` or `experiment` (the rule [ruleId] took the device),
  /// `default` (no rule did), or `quota` (the organization's monthly devices ran out: the default).
  final String reason;

  /// The rule that decided it, for `force`, `rollout` and `experiment`.
  final String? ruleId;

  /// The experiment, for `experiment`.
  final String? experimentId;

  /// The variant's key, for `experiment`.
  final String? variant;

  /// Reads an evaluation as the API answers it (`{value, reason, rule_id?, experiment_id?, variant?}`); null when
  /// [json] isn't a map with a `reason`.
  static Evaluation? fromJson(Object? json) {
    if (json is! Map || json['reason'] is! String) return null;
    return Evaluation(json['value'], json['reason'] as String,
        ruleId: json['rule_id'] as String?, experimentId: json['experiment_id'] as String?, variant: json['variant'] as String?);
  }

  /// The evaluation as the API answers it: `{value, reason, rule_id?, experiment_id?, variant?}`.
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
///
/// Evaluates the feature [key] of [ruleset] for the device [context] (its attributes, `device_id` among them). [known]
/// holds what this device was already given in the same evaluation, null while a feature is being worked out, so each
/// prerequisite is evaluated once and one that asks for itself is never met; leave it out.
///
/// The engine is the API's, ported line for line, and checked against the shared test vectors. `LocalExperiments`
/// calls it; call it directly only to evaluate a ruleset you hold yourself.
Evaluation evaluateFeature(Ruleset ruleset, String key, Map<String, Object?> context, [Map<String, Evaluation?>? known]) {
  known ??= {};
  final given = known[key];
  if (given != null) return given;

  known[key] = null;
  final evaluation = _evaluate(ruleset, key, context, known);
  known[key] = evaluation;
  return evaluation;
}

Evaluation _evaluate(Ruleset ruleset, String key, Map<String, Object?> context, Map<String, Evaluation?> known) {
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
    final met = !(known.containsKey(other) && known[other] == null) &&
        canonicalJson(evaluateFeature(ruleset, other, context, known).value) == canonicalJson(prerequisite['value']);
    if (!met) return Evaluation(feature['default'], 'prerequisite');
  }

  for (final rule in (feature['rules'] as List? ?? const []).cast<Map<String, dynamic>>()) {
    if (!matches(rule['conditions'], context, ruleset)) continue;
    final ruleId = rule['id'] as String;
    if (rule['type'] == 'force') return Evaluation(rule['value'], 'force', ruleId: ruleId);

    final raw = context[rule['bucket_by'] as String? ?? 'device_id'];
    if ((raw is! String && raw is! num && raw is! bool) || raw == '') continue;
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
///
/// [experiment] is a rule's experiment as the ruleset holds it, [id] what the device is bucketed by (its `device_id`,
/// or the rule's `bucket_by` attribute) as text; [ruleset] gives the holdout. Returns the variant as the ruleset holds
/// it (`{key, value, weight}`), or null.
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

/// Every feature the [ruleset] serves, for one device [context]: each feature's evaluation, by key.
Map<String, Evaluation> evaluateAll(Ruleset ruleset, Map<String, Object?> context) {
  final known = <String, Evaluation?>{};
  return {for (final key in ruleset.features.keys) key: evaluateFeature(ruleset, key, context, known)};
}
