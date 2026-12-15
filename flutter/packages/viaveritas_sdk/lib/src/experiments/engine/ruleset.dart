/// Everything one app's environment serves, as `GET experiments/v1/config` hands it to a server key (`format` 2):
/// features by key, segments by id, and the values test devices are forced to. Kept as the JSON it arrived as, and read
/// as the API's engine reads it.
///
/// Shares (coverage, traffic, weights) are hundredths of a percent, 0 to 10000.
class Ruleset {
  Ruleset._(this.json);

  /// Reads a ruleset as `GET experiments/v1/config` answers it (its `ruleset`); null for a format this SDK doesn't know
  /// (only `2`), or a shape it can't read: a field of the wrong type, or a share outside 0 to 10000.
  static Ruleset? parse(Object? json) {
    if (json is! Map<String, dynamic> || json['format'] != 2 || !_readable(json)) return null;
    return Ruleset._(json);
  }

  static bool _readable(Map<String, dynamic> json) {
    final features = json['features'];
    if (features is! Map<String, dynamic> || !features.values.every(_feature)) return false;
    final attributes = json['attributes'];
    if (attributes != null && (attributes is! Map<String, dynamic> || !attributes.values.every((it) => it is String))) return false;
    final holdout = json['holdout'];
    return _optional<String>(json['app_id']) &&
        _optional<Map<String, dynamic>>(json['environment']) &&
        _optional<Map<String, dynamic>>(json['segments']) &&
        _optional<Map<String, dynamic>>(json['overrides']) &&
        (holdout == null || holdout is Map<String, dynamic> && holdout['salt'] is String && _share(holdout['coverage']));
  }

  static bool _feature(Object? feature) {
    if (feature is! Map<String, dynamic>) return false;
    final prerequisites = feature['prerequisites'];
    final rules = feature['rules'];
    return (prerequisites == null ||
            prerequisites is List && prerequisites.every((it) => it is Map<String, dynamic> && it['key'] is String)) &&
        (rules == null || rules is List && rules.every(_rule));
  }

  static bool _rule(Object? rule) {
    if (rule is! Map<String, dynamic> || rule['id'] is! String) return false;
    final experiment = rule['experiment'];
    return _optional<String>(rule['bucket_by']) &&
        _optional<String>(rule['salt']) &&
        (rule['coverage'] == null || _share(rule['coverage'])) &&
        (experiment == null || _experiment(experiment));
  }

  static bool _experiment(Object? experiment) {
    if (experiment is! Map<String, dynamic> || experiment['id'] is! String || experiment['salt'] is! String) return false;
    final layer = experiment['layer'];
    final variants = experiment['variants'];
    return (experiment['traffic'] == null || _share(experiment['traffic'])) &&
        (layer == null || layer is Map<String, dynamic> && layer['salt'] is String && _share(layer['from']) && _share(layer['to'])) &&
        (variants == null ||
            variants is List && variants.every((it) => it is Map<String, dynamic> && it['key'] is String && _share(it['weight'])));
  }

  static bool _optional<T>(Object? value) => value == null || value is T;

  static bool _share(Object? value) => value is num && value.isFinite && value >= 0 && value <= 10000;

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
