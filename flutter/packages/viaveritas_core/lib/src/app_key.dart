/// What an app key is: a client key ships inside an app, a server key stays on servers.
enum AppKeyKind { client, server }

/// The kind of the app's environment a key serves: `live` keys a production one, `test` keys a development one.
enum AppKeyEnvironment { development, production }

/// What an app key says of itself: `vvpk_` a client key, `vvsk_` a server key, then the kind of the app's environment it
/// serves (the key itself names the exact environment to the API).
class AppKey {
  const AppKey(this.kind, this.environment);

  final AppKeyKind kind;
  final AppKeyEnvironment environment;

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
