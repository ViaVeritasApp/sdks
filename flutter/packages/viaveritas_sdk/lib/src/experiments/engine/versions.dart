final _mainPart = RegExp(r'^\d{1,9}$');
final _prePart = RegExp(r'^[0-9A-Za-z-]+$');
final _numeric = RegExp(r'^\d+$');
final _leadingZeros = RegExp(r'^0+');

const _maxLength = 256;

({List<int> main, List<String> pre})? _parse(String input) {
  if (input.length > _maxLength) return null;
  var text = input.trim();
  if (text.startsWith('v') || text.startsWith('V')) text = text.substring(1);
  text = text.split('+').first;
  final dash = text.indexOf('-');
  final mainText = dash == -1 ? text : text.substring(0, dash);
  final preText = dash == -1 ? '' : text.substring(dash + 1);

  final parts = mainText.split('.');
  if (parts.isEmpty || parts.any((it) => !_mainPart.hasMatch(it))) return null;
  final pre = preText.isEmpty ? <String>[] : preText.split('.');
  if (pre.any((it) => !_prePart.hasMatch(it))) return null;
  return (main: parts.map(int.parse).toList(), pre: pre);
}

/// How two versions compare (-1, 0, 1), semver's way with any number of parts (`2.1` is `2.1.0`) and a leading `v`
/// allowed; null when either isn't a version (text longer than 256 characters never is). Build metadata (`+…`) is
/// ignored, pre-releases come before their release (`2.0.0-rc.1` < `2.0.0`), and a numeric pre-release identifier is
/// compared exactly however many digits it has.
///
/// Gives -1 when [a] comes first, 0 when they are equal, and 1 when [b] comes first.
int? compareVersions(String a, String b) {
  final x = _parse(a);
  final y = _parse(b);
  if (x == null || y == null) return null;

  final parts = x.main.length > y.main.length ? x.main.length : y.main.length;
  for (var i = 0; i < parts; i++) {
    final diff = (i < x.main.length ? x.main[i] : 0) - (i < y.main.length ? y.main[i] : 0);
    if (diff != 0) return diff.sign;
  }

  if (x.pre.isEmpty || y.pre.isEmpty) return x.pre.length == y.pre.length ? 0 : (x.pre.isNotEmpty ? -1 : 1);
  final pres = x.pre.length > y.pre.length ? x.pre.length : y.pre.length;
  for (var i = 0; i < pres; i++) {
    if (i >= x.pre.length) return -1;
    if (i >= y.pre.length) return 1;
    final p = x.pre[i];
    final q = y.pre[i];
    final pn = _numeric.hasMatch(p);
    final qn = _numeric.hasMatch(q);
    if (pn && qn) {
      final diff = _compareDigits(p, q);
      if (diff != 0) return diff;
    } else if (pn != qn) {
      return pn ? -1 : 1;
    } else if (p != q) {
      return p.compareTo(q) < 0 ? -1 : 1;
    }
  }
  return 0;
}

// Exactly, however many digits: a number's parse would round long ones together.
int _compareDigits(String a, String b) {
  final x = a.replaceFirst(_leadingZeros, '');
  final y = b.replaceFirst(_leadingZeros, '');
  if (x.length != y.length) return x.length < y.length ? -1 : 1;
  final order = x.compareTo(y);
  return order == 0 ? 0 : (order < 0 ? -1 : 1);
}

/// Whether [value] reads as a version, as [compareVersions] reads it: true for `2`, `2.1.0`, `v2.1.0-beta.3+build.7`;
/// false for `2.x` or `latest`.
bool isVersion(String value) => _parse(value) != null;
