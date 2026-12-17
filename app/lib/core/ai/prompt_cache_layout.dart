import 'dart:convert';

/// Stable reference material first, fresh observations last. This only changes
/// serialization; no facts, roles, array order, or live tool results are cached.
class PromptCacheLayout {
  static Object? _canonical(Object? value) {
    if (value is Map<String, Object?>) {
      final keys = value.keys.toList()..sort();
      return {for (final key in keys) key: _canonical(value[key])};
    }
    if (value is List) return value.map(_canonical).toList();
    return value;
  }

  static String material(Map<String, Object?> value, List<String> stableKeys) =>
      jsonEncode({
        for (final key in stableKeys) if (value.containsKey(key)) key: _canonical(value[key]),
        for (final entry in value.entries) if (!stableKeys.contains(entry.key))
          entry.key: _canonical(entry.value),
      });
}

/// Local to one planning loop. Keep the initial registry order and append
/// newly available functions after the survivors. Store names only: permissions
/// and schemas always come from the freshly filtered list.
class PlanningToolOrder {
  List<String> _previous = const [];

  List<Map<String, Object?>> arrange(List<Map<String, Object?>> current) {
    final available = <String, Map<String, Object?>>{};
    for (final tool in current) {
      final function = tool['function'];
      final name = function is Map ? function['name'] : null;
      if (tool['type'] != 'function' || name is! String ||
          name.isEmpty || available.containsKey(name)) {
        // Unknown shapes must reach normal validation without any changes.
        _previous = const [];
        return current;
      }
      available[name] = tool;
    }
    final ordered = <Map<String, Object?>>[];
    final names = <String>[];
    for (final name in _previous) {
      final tool = available.remove(name);
      if (tool != null) {
        names.add(name);
        ordered.add(tool);
      }
    }
    names.addAll(available.keys);
    ordered.addAll(available.values);
    _previous = names;
    return ordered;
  }
}
