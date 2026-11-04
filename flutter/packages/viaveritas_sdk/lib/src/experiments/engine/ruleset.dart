/// Everything one app's environment serves, as `GET experiments/v1/config` hands it to a server key (`format` 2):
/// features by key, segments by id, and the values test devices are forced to. Kept as the JSON it arrived as, and read
/// as the API's engine reads it.
///
/// Shares (coverage, traffic, weights) are hundredths of a percent, 0 to 10000.
class Ruleset {
  Ruleset._(this.json);

  /// Reads a ruleset as `GET experiments/v1/config` answers it (its `ruleset`); null for a format this SDK doesn't know
  /// (only `2`), or a shape it can't read.
  static Ruleset? parse(Object? json) {
    if (json is! Map<String, dynamic> || json['format'] != 2 || json['features'] is! Map) return null;
    return Ruleset._(json);
  }

  /// The ruleset's JSON, as it arrived.
  final Map<String, dynamic> json;

  /// The app's id.
  String get appId => json['app_id'] as String? ?? '';

  /// The app's environment the key serves: `id`, `name`, and `kind` (`production` or `development`).
  Map<String, dynamic> get environment => json['environment'] as Map<String, dynamic>? ?? const {};

  /// Every attribute the rules may read, by name, with the type it is compared as: `string`, `number`, `boolean` or
  /// `version`.
  Map<String, dynamic> get attributes => json['attributes'] as Map<String, dynamic>? ?? const {};

  /// Every feature, by key: its `type`, `default`, `enabled`, `prerequisites` and `rules`.
  Map<String, dynamic> get features => json['features'] as Map<String, dynamic>;

  /// Every segment's conditions, by id.
  Map<String, dynamic> get segments => json['segments'] as Map<String, dynamic>? ?? const {};

  /// The values test devices are forced to: by device id, then by feature key.
  Map<String, dynamic> get overrides => json['overrides'] as Map<String, dynamic>? ?? const {};

  /// The share of devices held out of every experiment (`salt`, `coverage`), or null.
  Map<String, dynamic>? get holdout => json['holdout'] as Map<String, dynamic>?;
}
