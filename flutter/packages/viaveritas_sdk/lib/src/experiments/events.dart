import 'engine/evaluate.dart';

/// Where every experiments event goes.
const eventsRoute = 'experiments/v1/events';

/// The device's description an event carries, only as the API's event takes it: any other field refuses the batch.
Map<String, Object?> eventDevice(Map<String, Object?> attributes) {
  final out = <String, Object?>{};
  for (final (key, max) in [('platform', 32), ('app_version', 64), ('os_version', 64), ('language', 16)]) {
    final value = attributes[key];
    if (value is String && value.isNotEmpty && value.length <= max) out[key] = value;
  }
  final country = attributes['country'];
  if (country is String && _country.hasMatch(country)) out['country'] = country.toUpperCase();
  return out;
}

final _country = RegExp(r'^[A-Za-z]{2}$');

Map<String, Object?> exposureEvent(String feature, Evaluation evaluation) => {
      'type': 'exposure',
      'feature': feature,
      'value': evaluation.value,
      if (evaluation.ruleId != null) 'rule_id': evaluation.ruleId,
      if (evaluation.experimentId != null) 'experiment_id': evaluation.experimentId,
      if (evaluation.variant != null) 'variant': evaluation.variant,
    };

Map<String, Object?> trackEvent(String name, num? amount, Map<String, Object?>? properties) {
  if (name.isEmpty || name.length > 128) throw ArgumentError('ViaVeritas: an event name is 1 to 128 characters');
  final kept = properties == null ? const <String, Object?>{} : Map.fromEntries(properties.entries.where(_property).take(50));
  return {
    'type': 'track',
    'name': name,
    if (amount != null && amount.isFinite) 'amount': amount,
    if (kept.isNotEmpty) 'properties': kept,
  };
}

bool _property(MapEntry<String, Object?> entry) {
  final MapEntry(:key, :value) = entry;
  if (key.isEmpty || key.length > 64) return false;
  return value == null || value is bool || (value is num && value.isFinite) || (value is String && value.length <= 1024);
}

/// Listeners of the features whose values changed.
class Listeners {
  Listeners(this._onError);

  final void Function(Object error) _onError;
  final _listeners = <void Function(List<String>)>[];

  /// Goes up with every change.
  int revision = 0;

  void Function() add(void Function(List<String> changed) listener) {
    _listeners.add(listener);
    return () => _listeners.remove(listener);
  }

  void emit(List<String> changed) {
    if (changed.isEmpty) return;
    revision += 1;
    for (final listener in List.of(_listeners)) {
      try {
        listener(changed);
      } catch (error) {
        _onError(error);
      }
    }
  }
}

/// A value read as a type: the fallback when it is missing or of another type.
T readAs<T>(Object? value, T fallback) {
  if (fallback is double && value is num) return (value.isFinite ? value.toDouble() : fallback) as T;
  if (fallback is int && value is num) return (value.isFinite && value == value.roundToDouble() ? value.toInt() : fallback) as T;
  if (value is T && value != null) return value;
  return fallback;
}
