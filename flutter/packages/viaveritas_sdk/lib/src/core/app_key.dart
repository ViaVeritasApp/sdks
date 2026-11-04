/// What an app key is: a [client] key (`vvpk_…`) is public and ships inside an app, where the API answers only that
/// device's values; a [server] key (`vvsk_…`) is secret, stays on servers, and downloads the rules to evaluate locally.
enum AppKeyKind {
  /// A client key, `vvpk_…`: for apps and pages.
  client,

  /// A server key, `vvsk_…`: for servers only.
  server,
}

/// The kind of the app's environment a key serves: `live` keys a production one, `test` keys a development one.
enum AppKeyEnvironment {
  /// A development environment (staging included): a `test` key.
  development,

  /// A production environment: a `live` key.
  production,
}

/// What an app key says of itself: `vvpk_` a client key, `vvsk_` a server key, then the kind of the app's environment it
/// serves (the key itself names the exact environment to the API).
class AppKey {
  /// Makes a key's description; [parse] reads one from a key.
  const AppKey(this.kind, this.environment);

  /// Whether it is a client key or a server key.
  final AppKeyKind kind;

  /// The kind of the app's environment it serves.
  final AppKeyEnvironment environment;

  /// Reads what an app [key] says of itself (spaces around it are ignored): its kind and environment, or null when it
  /// isn't an app key.
  ///
  /// ```dart
  /// AppKey.parse('vvpk_live_abc'); // client, production
  /// AppKey.parse('nope');          // null
  /// ```
  static AppKey? parse(String key) {
    final parts = key.trim().split('_');
    if (parts.length < 3 || parts.sublist(2).join('_').isEmpty) return null;
    final kind = switch (parts[0]) { 'vvpk' => AppKeyKind.client, 'vvsk' => AppKeyKind.server, _ => null };
    final environment = switch (parts[1]) {
      'test' => AppKeyEnvironment.development,
      'live' => AppKeyEnvironment.production,
      _ => null,
    };
    return kind != null && environment != null ? AppKey(kind, environment) : null;
  }

  @override
  bool operator ==(Object other) => other is AppKey && other.kind == kind && other.environment == environment;

  @override
  int get hashCode => Object.hash(kind, environment);
}
