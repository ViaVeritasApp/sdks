/// Everything one app's environment serves, as `GET experiments/v1/config` hands it to a server key (`format` 2):
/// features by key, segments by id, and the values test devices are forced to. Kept as the JSON it arrived as, and read
/// as the API's engine reads it.
class Ruleset {
  Ruleset._(this.json);

  /// Reads a ruleset; null for a format this SDK doesn't know, or a shape it can't read.
  static Ruleset? parse(Object? json) {
    if (json is! Map<String, dynamic> || json['format'] != 2 || json['features'] is! Map) return null;
    return Ruleset._(json);
  }

  final Map<String, dynamic> json;

  String get appId => json['app_id'] as String? ?? '';

  /// The app's environment the key serves: `id`, `name`, and `kind` (`production` or `development`).
  Map<String, dynamic> get environment => json['environment'] as Map<String, dynamic>? ?? const {};
  Map<String, dynamic> get attributes => json['attributes'] as Map<String, dynamic>? ?? const {};
  Map<String, dynamic> get features => json['features'] as Map<String, dynamic>;
  Map<String, dynamic> get segments => json['segments'] as Map<String, dynamic>? ?? const {};
  Map<String, dynamic> get overrides => json['overrides'] as Map<String, dynamic>? ?? const {};
  Map<String, dynamic>? get holdout => json['holdout'] as Map<String, dynamic>?;
}
