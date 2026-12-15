import 'dart:convert';

/// JavaScript's `String(number)`, so an id or a value reads the same as on the API: `5`, not `5.0`. Every number the
/// engine turns into text goes through it.
///
/// Gives the text JavaScript would give for [number]: `5`, `0.1`, `1e+21`, `NaN`, `-Infinity`.
String jsString(num number) {
  if (number is int) return number.toString();
  final value = number.toDouble();
  if (value.isNaN) return 'NaN';
  if (value.isInfinite) return value < 0 ? '-Infinity' : 'Infinity';
  if (value == 0) return '0';
  if (value == value.roundToDouble() && value.abs() < 1e21) {
    return value.abs() < 9e15 ? value.toInt().toString() : value.toStringAsFixed(0);
  }
  var text = value.toString();
  final at = text.indexOf('e');
  if (at < 0) return text;
  final mantissa = text.substring(0, at).replaceFirst(RegExp(r'\.0$'), '');
  final exponent = text.substring(at + 1);
  return '${mantissa}e${exponent.startsWith('-') || exponent.startsWith('+') ? exponent : '+$exponent'}';
}

final _decimal = RegExp(r'^[+-]?(\d+(\.\d*)?|\.\d+)([eE][+-]?\d+)?$');
const _maxNumberText = 1024;

/// JavaScript's `Number(text)` for what rules compare: trimmed, hex, binary and octal read, an empty text 0, anything else NaN.
/// Every text the engine reads as a number goes through it.
///
/// Gives the number JavaScript would read from [text]: `' 17 '` is 17, `'0x10'` 16, `''` 0, `'abc'` NaN. Text longer than
/// 1024 characters is NaN.
double jsNumber(String text) {
  if (text.length > _maxNumberText) return double.nan;
  final trimmed = text.trim();
  if (trimmed.isEmpty) return 0;
  if (trimmed == 'Infinity' || trimmed == '+Infinity') return double.infinity;
  if (trimmed == '-Infinity') return double.negativeInfinity;
  final lower = trimmed.toLowerCase();
  for (final (prefix, radix) in [('0x', 16), ('0b', 2), ('0o', 8)]) {
    if (lower.startsWith(prefix)) return int.tryParse(lower.substring(2), radix: radix)?.toDouble() ?? double.nan;
  }
  return _decimal.hasMatch(trimmed) ? double.parse(trimmed) : double.nan;
}

/// JSON with object keys sorted: how two values are compared (a prerequisite's, a vector's).
///
/// Gives [value]'s JSON text, the same for two values that are equal whatever their keys' order, numbers written as
/// JavaScript writes them.
String canonicalJson(Object? value) {
  if (value == null) return 'null';
  if (value is bool) return value.toString();
  if (value is num) return value.isFinite ? jsString(value) : 'null';
  if (value is String) return jsonEncode(value);
  if (value is List) return '[${value.map(canonicalJson).join(',')}]';
  if (value is Map) {
    final keys = value.keys.map((it) => it.toString()).toList()..sort();
    return '{${keys.map((key) => '${jsonEncode(key)}:${canonicalJson(value[key])}').join(',')}}';
  }
  return 'null';
}
