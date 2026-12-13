import '../../core.dart';
import 'ruleset.dart';
import 'versions.dart';

// The longest text a context takes: a value an app passes beyond it is absent here as on the API.
const _maxText = 1024;

/// An attribute as its type reads it; null when missing, empty, text longer than 1024 characters, or not of that type.
///
/// [type] is the attribute's type in the ruleset (`string`, `number`, `boolean` or `version`) and [raw] the context's
/// value: a number is read from text as JavaScript reads it, `'true'` and `'false'` as booleans, anything to text for
/// `string` and `version`.
Object? attributeValue(String? type, Object? raw) {
  if (raw == null || raw == '' || (raw is String && raw.length > _maxText)) return null;
  switch (type) {
    case 'number':
      final value = raw is num
          ? raw.toDouble()
          : raw is String
              ? jsNumber(raw)
              : double.nan;
      return value.isFinite ? value : null;
    case 'boolean':
      if (raw is bool) return raw;
      return raw == 'true'
          ? true
          : raw == 'false'
              ? false
              : null;
    case 'string':
    case 'version':
      if (raw is String) return raw;
      if (raw is num) return jsString(raw);
      if (raw is bool) return raw.toString();
      return null;
    default:
      return null;
  }
}

int? _compare(String type, Object actual, Object? expected) {
  if (type == 'version') return expected is String ? compareVersions(actual as String, expected) : null;
  if (type == 'number') {
    final other = attributeValue('number', expected);
    if (other is! double) return null;
    final mine = actual as double;
    return mine > other
        ? 1
        : mine < other
            ? -1
            : 0;
  }
  final other = attributeValue(type, expected);
  return other == null ? null : (actual == other ? 0 : null);
}

bool _equals(String type, Object actual, Object? expected) => _compare(type, actual, expected) == 0;

/// Whether the context is in the node's audience. A comparison with an attribute the device didn't send never holds
/// (`neq` included); `exists` is how to ask for one, and `not` for its absence.
///
/// [node] is a condition, a segment test, or a group (`all`, `any`, `not`), as JSON; null matches everyone. [context]
/// holds the device's attributes, and [ruleset] the attributes' types and the segments. A node deeper than 8 levels
/// fails the whole condition: `not` and `nin_segment` don't turn it around.
bool matches(Object? node, Map<String, Object?> context, Ruleset ruleset) => _match(node, context, ruleset, 0) == true;

// null: a node deeper than 8 levels, which fails the whole condition, so `not` and `nin_segment` can't turn it around.
bool? _match(Object? node, Map<String, Object?> context, Ruleset ruleset, int depth) {
  if (node == null) return true;
  if (depth > 8) return null;
  if (node is! Map) return false;

  if (node.containsKey('all')) {
    for (final it in node['all'] as List? ?? const []) {
      final result = _match(it, context, ruleset, depth + 1);
      if (result != true) return result;
    }
    return true;
  }
  if (node.containsKey('any')) {
    for (final it in node['any'] as List? ?? const []) {
      final result = _match(it, context, ruleset, depth + 1);
      if (result != false) return result;
    }
    return false;
  }
  if (node.containsKey('not')) {
    final result = _match(node['not'], context, ruleset, depth + 1);
    return result == null ? null : !result;
  }

  final operator = node['operator'];
  if (node.containsKey('segment_id')) {
    final segment = ruleset.segments[node['segment_id']];
    if (segment == null) return false;
    final inside = _match(segment, context, ruleset, depth + 1);
    if (inside == null) return null;
    return operator == 'in_segment' ? inside : !inside;
  }

  final attribute = node['attribute'];
  if (attribute is! String) return false;
  final type = ruleset.attributes[attribute] as String?;
  final actual = attributeValue(type, context[attribute]);
  if (operator == 'exists') return actual != null;
  if (actual == null || type == null) return false;

  final expected = node['value'];
  switch (operator) {
    case 'eq':
      return _equals(type, actual, expected);
    case 'neq':
      return !_equals(type, actual, expected);
    case 'in':
      return expected is List && expected.any((it) => _equals(type, actual, it));
    case 'nin':
      return expected is List && !expected.any((it) => _equals(type, actual, it));
    case 'contains':
      return type == 'string' && expected is String && (actual as String).contains(expected);
    case 'starts_with':
      return type == 'string' && expected is String && (actual as String).startsWith(expected);
    case 'ends_with':
      return type == 'string' && expected is String && (actual as String).endsWith(expected);
    case 'gt':
    case 'gte':
    case 'lt':
    case 'lte':
      if (type != 'number' && type != 'version') return false;
      final order = _compare(type, actual, expected);
      if (order == null) return false;
      return switch (operator) { 'gt' => order > 0, 'gte' => order >= 0, 'lt' => order < 0, _ => order <= 0 };
    default:
      return false;
  }
}
