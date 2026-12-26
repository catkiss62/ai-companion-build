import 'dart:async';

import '../../core/database/app_database.dart';
import '../../core/models/proactive_frequency.dart';
import '../../core/presentation/chat_visuals.dart';
import '../../core/presentation/whale_motion.dart';
import '../../core/sync/snapshot_restore_coordinator.dart';
import '../../widgets/action_tint_text.dart';

abstract final class ChatAppearanceSettings {
  // The same editors can be reached through More while Chat stays mounted.
  // Browsing the drawer itself must not imply a settings visit.
  static int _editorVisit = 0;
  static int get editorVisit => _editorVisit;
  static void recordEditorVisit() => _editorVisit++;

  /// A single query prevents the mounted chat from mixing values across an
  /// import. All these settings are small scalars, never arbitrary text.
  static final _keys = <String>[
    'chat_visual_stage_enabled',
    'emotion_animation_enabled',
    'emotion_sound_enabled',
    'emotion_sound_volume',
    'show_emotion_label',
    'chat_typewriter_enabled',
    ChatDialogueColorOption.settingKey,
    'tts_enabled',
    'show_foreign_replies',
    'tts_language',
    'proactive_notification_sound',
    ProactiveFrequencyPolicy.settingKey,
    'tts_reading_scope',
    'chat_panel_opacity',
    'chat_panel_fraction',
    'chat_portrait_set',
    'chat_portrait_mode',
    'chat_typewriter_ms',
    'chat_background_mode',
    'chat_background_depth',
    'chat_background_depth_strength',
    'chat_portrait_scale',
    'chat_portrait_offset_x',
    'chat_portrait_offset_y',
    for (final set in ChatPortraitSet.values)
      for (final field in const ['scale', 'offset_x', 'offset_y'])
        'chat_portrait_${field}_${set.key}',
  ];

  static Future<Map<String, String?>> read(AppDatabase db) async {
    final sql = await db.database;
    final placeholders = List.filled(_keys.length, '?').join(',');
    final rows = await sql.rawQuery(
      'SELECT key, CASE WHEN length(value) <= 128 THEN value END AS value '
      'FROM settings WHERE key IN ($placeholders)',
      _keys,
    );
    return {
      for (final row in rows) row['key'] as String: row['value'] as String?,
    };
  }

  /// Only the shell owns the subscription. Canceling it also drops late
  /// async results. A visual reload is independent of the native model index.
  static StreamSubscription<bool?> listenForRestore(
    AppDatabase db,
    void Function() refreshChat,
  ) {
    return SnapshotRestoreCoordinator.committedRestoresFor(db)
        .asyncMap<bool?>((_) async {
      final before = WhaleMotion.preference.value;
      try {
        final enabled = await db.getSetting(WhaleMotion.settingKey) != '0';
        return WhaleMotion.preference.value == before ? enabled : null;
      } catch (_) {
        return null;
      }
    }).listen((enabled) {
      if (enabled != null) WhaleMotion.preference.value = enabled;
      refreshChat();
    });
  }
}
