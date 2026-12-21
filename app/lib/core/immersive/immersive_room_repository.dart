import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';
import 'package:sqflite/sqflite.dart';

import '../database/app_database.dart';
import '../ai/generation_cancellation.dart';
import '../database/brain_work_fence.dart';
import '../models/immersive_room.dart';
import '../models/chat_message.dart';
import '../reference/world_book_history_policy.dart';
import '../models/generation_job.dart';
import '../models/chat_language_variant.dart';
import '../models/chat_segment.dart';
import '../personality/personality_catalog.dart';
import '../rules/rule_layer_content_immersive.dart';
import 'immersive_shared_memory_policy.dart';

class ImmersiveRoomRepository {
  ImmersiveRoomRepository(this.db, {this.beforeAssistantCommit, this.beforeDraftCommit});

  /// Blocks/throws only at the last transaction await for deterministic races.
  /// Production callers leave this unset; it cannot bypass admission checks.
  @visibleForTesting
  final Future<void> Function(Transaction txn)? beforeAssistantCommit;
  @visibleForTesting
  final Future<void> Function(Transaction txn)? beforeDraftCommit;

  final AppDatabase db;
  final Uuid _uuid = Uuid();
  static const archivePrefix = 'immersive_archive_pending:';
  static String archiveKey(String roomId) => '$archivePrefix$roomId';
  BrainWorkFence? stateFence;

  Future<T> _write<T>(Future<T> Function(Transaction) action, {
    BrainWorkFence? workFence,
  }) async {
    final fence = workFence ?? stateFence;
    final database = await db.database;
    return database.transaction((txn) async {
      if (fence == null ? !await BrainWorkFence.workAllowed(txn)
          : !await fence.matches(txn)) throw const BrainWorkInvalidated();
      return action(txn);
    });
  }


  Future<List<ImmersiveRoom>> listRooms() async {
    final database = await db.database;
    final rows = await database.rawQuery("SELECT r.*, EXISTS(SELECT 1 FROM settings s "
        "WHERE s.key = ? || r.id AND s.value != '') AS archive_pending "
        "FROM immersive_rooms r ORDER BY CASE r.status WHEN 'active' THEN 0 "
        "WHEN 'paused' THEN 1 ELSE 2 END, r.updated_at DESC", [archivePrefix]);
    return rows.map(ImmersiveRoom.fromDb).toList(growable: false);
  }

  Future<ImmersiveRoom?> roomById(String id) async {
    final database = await db.database;
    final rows = await database.rawQuery("SELECT r.*, EXISTS(SELECT 1 FROM settings s "
        "WHERE s.key = ? || r.id AND s.value != '') AS archive_pending "
        "FROM immersive_rooms r WHERE r.id = ? LIMIT 1", [archivePrefix, id]);
    return rows.isEmpty ? null : ImmersiveRoom.fromDb(rows.first);
  }

  Future<ImmersiveRoom> createRoom({
    required String title,
    required String openingScene,
    required bool inheritCurrentChat,
    String fateWheelEntry = '',
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final id = _uuid.v4();
    final activeSpecial = await db.activeSpecialStyleTrial();
    final inheritedSpecialKey = activeSpecial != null &&
            PersonalityCatalog.isKnownSpecial(activeSpecial.styleKey)
        ? activeSpecial.styleKey
        : '';
    await _write((txn) async {
      // Read and copy the current scope in the same transaction. A reset
      // or withdrawal between two independent calls must not leak an old turn.
      final inherited = inheritCurrentChat ? await _entryContext(txn) : '';
      final entryParts = <String>[
        if (openingScene.trim().isNotEmpty) '【开场设定】\n${openingScene.trim()}',
        if (inherited.isNotEmpty) inherited,
        if (fateWheelEntry.trim().isNotEmpty) fateWheelEntry.trim(),
      ];
      await txn.update(
        'immersive_rooms',
        {'status': 'paused', 'updated_at': now},
        where: "status = 'active'",
      );
      await txn.insert('immersive_rooms', {
        'id': id,
        'title': title.trim().isEmpty ? '新的沉浸房间' : title.trim(),
        'status': 'active',
        'novel_rules': immersiveDefaultRoomNovelRules,
        'entry_context': entryParts.join('\n\n'),
        'rolling_summary': '',
        'scene_ledger': openingScene.trim(),
        'shared_memory_summary': '',
        'summarized_message_count': 0,
        'nsfw_active': 0,
        'nsfw_manual_override': '',
        'nsfw_route_source': 'initial',
        'special_style_key': inheritedSpecialKey,
        'special_style_binding': inheritedSpecialKey.isEmpty ? 'inherit' : 'pinned',
        'created_at': now,
        'updated_at': now,
        'ended_at': null,
      });
    });
    return (await roomById(id))!;
  }

  Future<void> activateRoom(String id) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    await _write((txn) async {
      await txn.update(
        'immersive_rooms',
        {'status': 'paused', 'updated_at': now},
        where: "status = 'active' AND id != ?",
        whereArgs: [id],
      );
      await txn.update(
        'immersive_rooms',
        {'status': 'active', 'updated_at': now, 'ended_at': null},
        where: "id = ? AND status != 'ended'",
        whereArgs: [id],
      );
    });
  }

  Future<ImmersiveRoom?> inheritActiveSpecialStyleIfNeeded(String id) async {
    final current = await roomById(id);
    if (current == null || current.isEnded || current.specialStyleBinding != 'inherit') {
      return current;
    }
    final active = await db.activeSpecialStyleTrial();
    if (active == null || !PersonalityCatalog.isKnownSpecial(active.styleKey)) {
      return current;
    }
    await _write((txn) => txn.update(
      'immersive_rooms',
      {
        'special_style_key': active.styleKey,
        'special_style_binding': 'pinned',
        'updated_at': DateTime.now().millisecondsSinceEpoch,
      },
      where: "id = ? AND status != 'ended' AND special_style_binding = 'inherit'",
      whereArgs: [id],
    ));
    return roomById(id);
  }

  Future<ImmersiveRoom?> pinCurrentSpecialStyle(String id) async {
    final active = await db.activeSpecialStyleTrial();
    if (active == null || !PersonalityCatalog.isKnownSpecial(active.styleKey)) {
      return roomById(id);
    }
    await _write((txn) => txn.update(
      'immersive_rooms',
      {
        'special_style_key': active.styleKey,
        'special_style_binding': 'pinned',
        'updated_at': DateTime.now().millisecondsSinceEpoch,
      },
      where: "id = ? AND status != 'ended'",
      whereArgs: [id],
    ));
    return roomById(id);
  }

  Future<ImmersiveRoom?> disableSpecialStyle(String id) async {
    await _write((txn) => txn.update(
      'immersive_rooms',
      {
        'special_style_key': '',
        'special_style_binding': 'disabled',
        'updated_at': DateTime.now().millisecondsSinceEpoch,
      },
      where: "id = ? AND status != 'ended'",
      whereArgs: [id],
    ));
    return roomById(id);
  }

  Future<void> pauseRoom(String id) async {
    await _write((txn) => txn.update(
      'immersive_rooms',
      {
        'status': 'paused',
        'updated_at': DateTime.now().millisecondsSinceEpoch,
      },
      where: "id = ? AND status != 'ended'",
      whereArgs: [id],
    ));
  }

  Future<void> renameRoom(String id, String title) async {
    await _write((txn) => txn.update(
      'immersive_rooms',
      {
        'title': title.trim().isEmpty ? '未命名房间' : title.trim(),
        'updated_at': DateTime.now().millisecondsSinceEpoch,
      },
      where: 'id = ?',
      whereArgs: [id],
    ));
  }

  static String artPrefix(String roomId) => 'room_art_v1:${Uri.encodeComponent(roomId)}:';
  static String mediaPrefix(String roomId) => 'room_art_media:${Uri.encodeComponent(roomId)}:';

  static Future<void> _removeArt(Transaction txn, String roomId, [String? messageId]) async {
    for (final prefix in [artPrefix(roomId), mediaPrefix(roomId)]) {
      final key = messageId == null ? prefix : '$prefix$messageId:';
      await txn.delete('settings', where: 'key >= ? AND key < ?',
          whereArgs: [key, '$key\uffff']);
    }
  }

  Future<void> deleteRoom(String id) async {
    await _write((txn) async {
      await _removeArt(txn, id);
      await txn.delete('settings', where: 'key = ?', whereArgs: [archiveKey(id)]);
      await txn.delete('settings', where: 'key = ?', whereArgs: ['room_history_detail_v1:immersive:$id']);
      final modelPrefix = 'immersive_message_model_v1:$id:';
      await txn.delete('settings', where: 'key >= ? AND key < ?',
          whereArgs: [modelPrefix, '$modelPrefix\uffff']);
      await txn.delete(
        'immersive_messages',
        where: 'room_id = ?',
        whereArgs: [id],
      );
      await txn.delete(
        'interrupted_turn_displays',
        where: 'surface = ? AND context_id = ?',
        whereArgs: ['immersive', id],
      );
      await txn.delete(
        'immersive_rooms',
        where: 'id = ?',
        whereArgs: [id],
      );
    });
  }

  Future<void> updateRoomDetails({
    required String id,
    required String title,
    required String entryContext,
    required String novelRules,
  }) async {
    await _write((txn) async {
      // Until the first rolling state, scene_ledger is just a copy of the
      // original opening. Editing the entry must not leave that copy active.
      await txn.rawUpdate(
        "UPDATE immersive_rooms SET scene_ledger = '' "
        "WHERE id = ? AND status != 'ended' AND entry_context != ? "
        "AND summarized_message_count = 0 AND rolling_summary = ''",
        [id, entryContext.trim()],
      );
      await txn.update(
        'immersive_rooms',
        {
          'title': title.trim().isEmpty ? '未命名房间' : title.trim(),
          'entry_context': entryContext.trim(),
          'novel_rules': novelRules.trim().isEmpty
              ? immersiveDefaultRoomNovelRules
              : novelRules.trim(),
          'updated_at': DateTime.now().millisecondsSinceEpoch,
        },
        where: "id = ? AND status != 'ended'",
        whereArgs: [id],
      );
    });
  }

  Future<void> setNsfwManualOverride(String id, bool active) async {
    await _write((txn) => txn.update(
      'immersive_rooms',
      {
        'nsfw_active': active ? 1 : 0,
        'nsfw_manual_override': active ? 'on' : 'off',
        'nsfw_route_source': active ? 'manual_pending_on' : 'manual_pending_off',
        'updated_at': DateTime.now().millisecondsSinceEpoch,
      },
      where: "id = ? AND status != 'ended'",
      whereArgs: [id],
    ));
  }

  Future<void> saveNsfwRoute({
    required String id,
    required bool active,
    required String source,
  }) async {
    await _write((txn) => txn.update(
      'immersive_rooms',
      {
        'nsfw_active': active ? 1 : 0,
        'nsfw_manual_override': '',
        'nsfw_route_source': source,
        'updated_at': DateTime.now().millisecondsSinceEpoch,
      },
      where: "id = ? AND status != 'ended'",
      whereArgs: [id],
    ));
  }

  Future<List<ImmersiveMessage>> messagesForRoom(String roomId) async {
    final database = await db.database;
    final rows = await database.query(
      'immersive_messages',
      where: 'room_id = ?',
      whereArgs: [roomId],
      orderBy: 'created_at ASC, rowid ASC',
    );
    return rows.map(ImmersiveMessage.fromDb).toList(growable: false);
  }

  Future<ImmersiveMessage?> messageById(String messageId) async {
    final database = await db.database;
    final rows = await database.query(
      'immersive_messages',
      where: 'id = ?',
      whereArgs: [messageId],
      limit: 1,
    );
    return rows.isEmpty ? null : ImmersiveMessage.fromDb(rows.single);
  }

  Future<void> saveLanguageVariant(ChatLanguageVariant variant) async {
    if (variant.language == ChatLanguage.chinese ||
        variant.messageId.trim().isEmpty ||
        variant.content.trim().isEmpty ||
        variant.segments.isEmpty) {
      throw StateError('invalid_immersive_message_language_variant');
    }
    final prefix = variant.language == ChatLanguage.japanese ? 'ja' : 'en';
    final updated = await _write((txn) => txn.update(
      'immersive_messages',
      <String, Object?>{
        '${prefix}_content': variant.content,
        '${prefix}_segments_json': ChatSegmentCodec.encode(variant.segments),
      },
      where: 'id = ? AND role = ?',
      whereArgs: [variant.messageId, 'assistant'],
    ));
    if (updated != 1) throw StateError('language_variant_owner_missing');
  }

  Future<List<InterruptedTurnDisplay>> interruptionsForRoom(
    String roomId,
  ) => db.interruptedTurnDisplays(
        surface: 'immersive',
        contextId: roomId,
      );

  Future<InterruptedTurnDisplay?> interruptUserMessageForDisplay({
    required String roomId,
    required String messageId,
    BrainWorkFence? workFence,
    ImmersiveMessage? expectedSourceUser,
  }) => db.interruptImmersiveUserMessageForDisplay(
        roomId: roomId,
        messageId: messageId,
        workFence: workFence ?? stateFence,
        expectedSourceUser: expectedSourceUser,
      );

  /// Assistant admission is tied to the original user snapshot and cancellation
  /// signal. The final synchronous check is the local commit decision point.
  Future<ImmersiveMessage> addAssistantReply({
    required String roomId,
    required ImmersiveMessage sourceUser,
    required GenerationCancellationToken cancellation,
    required BrainWorkFence workFence,
    required String content,
    String reasoningContent = '',
    String formContextJson = '',
    String? expectedDraft,
    String? replacingAssistantId,
    Map<String, Object?>? modelRoute,
  }) {
    if (!sourceUser.isUser || sourceUser.roomId != roomId) {
      throw const BrainWorkInvalidated();
    }
    return _addMessage(roomId: roomId, role: 'assistant', content: content,
        reasoningContent: reasoningContent, formContextJson: formContextJson,
        sourceUser: sourceUser, cancellation: cancellation,
        replacingAssistantId: replacingAssistantId, expectedDraft: expectedDraft,
        workFence: workFence, modelRoute: modelRoute);
  }

  Future<ImmersiveMessage> addMessage({
    required String roomId,
    required String role,
    required String content,
    String reasoningContent = '',
    String formContextJson = '',
  }) => _addMessage(roomId: roomId, role: role, content: content,
      reasoningContent: reasoningContent, formContextJson: formContextJson);

  Future<ImmersiveMessage> _addMessage({
    required String roomId,
    required String role,
    required String content,
    String reasoningContent = '',
    String formContextJson = '',
    ImmersiveMessage? sourceUser,
    GenerationCancellationToken? cancellation,
    BrainWorkFence? workFence,
    String? expectedDraft,
    String? replacingAssistantId,
    Map<String, Object?>? modelRoute,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final message = ImmersiveMessage(
      id: _uuid.v4(),
      roomId: roomId,
      role: role,
      content: content.trim(),
      reasoningContent: reasoningContent.trim(),
      formContextJson: formContextJson,
      createdAt: DateTime.fromMillisecondsSinceEpoch(now),
    );
    await _write((txn) async {
      cancellation?.throwIfCancelled();
      final open = await txn.query('immersive_rooms', columns: ['id'],
          where: "id = ? AND status != 'ended'", whereArgs: [roomId], limit: 1);
      if (open.isEmpty) throw const BrainWorkInvalidated();
      final draftKey = 'immersive_pending_reply_${Uri.encodeComponent(roomId)}';
      if (sourceUser != null || role == 'user') {
        if (await BrainWorkFence.value(txn, draftKey) != (expectedDraft ?? '')) {
          throw const BrainWorkInvalidated();
        }
      }
      if (sourceUser != null) {
        if (message.content.isEmpty) throw const BrainWorkInvalidated();
        if (expectedDraft != null) {
          // A delayed projection must not commit different prose under a valid draft key.
          final saved = jsonDecode(expectedDraft) as Map;
          if (saved['user_message_id'] != sourceUser.id ||
              saved['content']?.toString().trim() != message.content ||
              saved['replaces'] != replacingAssistantId) {
            throw const BrainWorkInvalidated();
          }
        }
        await _requireReplySource(txn, roomId, sourceUser, replacingAssistantId);
        if (replacingAssistantId != null) {
          // Only an exact pending +615 draft may still replace on confirmation.
          if (expectedDraft == null) throw const BrainWorkInvalidated();
          await _removeAssistant(txn, roomId, replacingAssistantId);
        }
      }
      cancellation?.throwIfCancelled();
      await txn.insert('immersive_messages', {
        'id': message.id,
        'room_id': roomId,
        'role': role,
        'content': message.content,
        'reasoning_content': message.reasoningContent,
        'form_context_json': message.formContextJson,
        'created_at': now,
      });
      if (role == 'assistant' && modelRoute != null) {
        await txn.insert('settings', {'key': 'immersive_message_model_v1:$roomId:${message.id}',
          'value': jsonEncode({'room_id': roomId, 'message_id': message.id,
            for (final key in const ['source','model','provider','reason'])
              if (modelRoute[key] is String) key: modelRoute[key]})},
          conflictAlgorithm: ConflictAlgorithm.replace);
      }
      await txn.update(
        'immersive_rooms',
        {'status': 'active', 'updated_at': now},
        where: "id = ? AND status != 'ended'",
        whereArgs: [roomId],
      );
      if (expectedDraft != null) {
        await txn.insert('settings', {'key': draftKey, 'value': ''},
            conflictAlgorithm: ConflictAlgorithm.replace);
      }
      if (sourceUser != null && beforeAssistantCommit != null) {
        await beforeAssistantCommit!(txn);
      }
      // Throwing inside the callback rolls back message, room and draft. A
      // false return after insert would still COMMIT them. No awaits follow.
      cancellation?.throwIfCancelled();
    }, workFence: workFence);
    return message;
  }

  Future<void> saveIncompleteReply({
    required String roomId,
    required ImmersiveMessage sourceUser,
    required GenerationCancellationToken cancellation,
    required BrainWorkFence workFence,
    required String rawDraft,
  }) => _write((txn) async {
    cancellation.throwIfCancelled();
    final draft = jsonDecode(rawDraft) as Map;
    await _requireReplySource(txn, roomId, sourceUser, draft['replaces'] as String?);
    if ((await BrainWorkFence.value(txn,
            'immersive_pending_reply_${Uri.encodeComponent(roomId)}')).isNotEmpty) {
      throw const BrainWorkInvalidated();
    }
    cancellation.throwIfCancelled();
    await txn.insert('settings', {
      'key': 'immersive_pending_reply_${Uri.encodeComponent(roomId)}',
      'value': rawDraft,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    if (beforeDraftCommit != null) await beforeDraftCommit!(txn);
    cancellation.throwIfCancelled();
  }, workFence: workFence);

  /// Admit the redo before the first request. Removing a completed reply and
  /// consuming its optional +615 replacement draft are a single decision.
  Future<void> removeLatestAssistantForRegeneration({
    required ImmersiveMessage sourceUser,
    required String? assistantId,
    required String? expectedDraft,
    required BrainWorkFence workFence,
  }) => _write((txn) async {
    final roomId = sourceUser.roomId;
    final key = 'immersive_pending_reply_${Uri.encodeComponent(roomId)}';
    if (await BrainWorkFence.value(txn, key) != (expectedDraft ?? '')) {
      throw const BrainWorkInvalidated();
    }
    if (expectedDraft != null) {
      final draft = jsonDecode(expectedDraft) as Map;
      if (draft['room_id'] != roomId || draft['user_message_id'] != sourceUser.id ||
          draft['replaces'] != assistantId) throw const BrainWorkInvalidated();
    } else if (assistantId == null) {
      throw const BrainWorkInvalidated();
    }
    await _requireReplySource(txn, roomId, sourceUser, assistantId);
    if (assistantId != null) {
      await _removeAssistant(txn, roomId, assistantId);
      await txn.update('immersive_rooms', {'updated_at': DateTime.now().millisecondsSinceEpoch},
          where: 'id = ?', whereArgs: [roomId]);
    }
    if (expectedDraft != null) {
      final cleared = await txn.update('settings', {'value': ''},
          where: 'key = ? AND value = ?', whereArgs: [key, expectedDraft]);
      if (cleared != 1) throw const BrainWorkInvalidated();
    }
  }, workFence: workFence);

  static Future<void> _removeAssistant(Transaction txn, String roomId, String assistantId) async {
    await _removeArt(txn, roomId, assistantId);
    await txn.delete('settings', where: 'key = ?',
        whereArgs: ['immersive_message_model_v1:$roomId:$assistantId']);
    final removed = await txn.delete('immersive_messages',
        where: "room_id = ? AND id = ? AND role = 'assistant'",
        whereArgs: [roomId, assistantId]);
    if (removed != 1) throw const BrainWorkInvalidated();
  }

  static Future<void> _requireReplySource(Transaction txn, String roomId,
      ImmersiveMessage source, String? replacingAssistantId) async {
    if (replacingAssistantId != null) {
      if (!await _canReplace(txn, roomId, source, replacingAssistantId)) {
        throw const BrainWorkInvalidated();
      }
      return;
    }
    final room = await txn.query('immersive_rooms', columns: ['id'],
        where: "id = ? AND status != 'ended'", whereArgs: [roomId], limit: 1);
    final latest = await txn.query('immersive_messages',
        where: 'room_id = ?', whereArgs: [roomId],
        orderBy: 'created_at DESC, rowid DESC', limit: 1);
    if (room.isEmpty || !source.isUser || source.roomId != roomId ||
        latest.isEmpty || !_sameSource(latest.single, source)) {
      throw const BrainWorkInvalidated();
    }
  }

  static bool _sameSource(Map<String, Object?> row, ImmersiveMessage source) =>
      row['id'] == source.id && row['room_id'] == source.roomId &&
      row['role'] == 'user' && row['content'] == source.content &&
      (row['reasoning_content'] ?? '') == source.reasoningContent &&
      (row['form_context_json'] ?? '') == source.formContextJson &&
      row['created_at'] == source.createdAt.millisecondsSinceEpoch;

  static Future<bool> _canReplace(Transaction txn, String roomId,
      ImmersiveMessage source, String assistantId) async {
    final rows = await txn.query('immersive_messages',
        where: 'room_id = ?', whereArgs: [roomId],
        orderBy: 'created_at DESC, rowid DESC', limit: 2);
    if (rows.length != 2 || rows.first['id'] != assistantId ||
        rows.first['role'] != 'assistant' || !_sameSource(rows.last, source)) {
      return false;
    }
    final eligible = await txn.rawQuery('''
      SELECT id FROM immersive_rooms WHERE id = ? AND status != 'ended'
        AND summarized_message_count < (
          SELECT COUNT(*) FROM immersive_messages WHERE room_id = ?)
    ''', [roomId, roomId]);
    return eligible.isNotEmpty;
  }

  Future<void> saveRollingState({
    required String roomId,
    required String rollingSummary,
    required String sceneLedger,
    required int summarizedMessageCount,
  }) async {
    await _write((txn) => txn.update(
      'immersive_rooms',
      {
        'rolling_summary': rollingSummary.trim(),
        'scene_ledger': sceneLedger.trim(),
        'summarized_message_count': summarizedMessageCount,
        'updated_at': DateTime.now().millisecondsSinceEpoch,
      },
      where: "id = ? AND status != 'ended'",
      whereArgs: [roomId],
    ));
  }

  /// End locally and enqueue archive work in the same transaction. No network
  /// result is required to leave a room, and all original messages stay intact.
  Future<void> endRoomLocally(String roomId) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    await _write((txn) async {
      final changed = await txn.update('immersive_rooms',
          {'status': 'ended', 'ended_at': now, 'updated_at': now},
          where: "id = ? AND status != 'ended'", whereArgs: [roomId]);
      if (changed != 1) return;
      await txn.insert('settings', {'key': archiveKey(roomId),
        'value': jsonEncode({'roomId': roomId, 'endedAt': now,
          'attempts': 0, 'nextAttemptAt': 0})},
        conflictAlgorithm: ConflictAlgorithm.replace);
    });
  }

  Future<void> endRoom({
    required String roomId,
    required String archiveSummary,
    required String sceneLedger,
    required List<String> sharedMemories,
    String? expectedArchiveJob,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final admittedMemories = ImmersiveSharedMemoryPolicy.admit(sharedMemories);
    final room = await roomById(roomId);
    final style = PersonalityCatalog.special(room?.specialStyleKey ?? '');
    await _write((txn) async {
      if (expectedArchiveJob != null) {
        if (await BrainWorkFence.value(txn, archiveKey(roomId)) != expectedArchiveJob) {
          throw const BrainWorkInvalidated();
        }
        final expected = jsonDecode(expectedArchiveJob) as Map;
        final current = await txn.query('immersive_rooms', columns: ['status', 'ended_at'],
            where: 'id = ?', whereArgs: [roomId], limit: 1);
        if (current.isEmpty || current.first['status'] != 'ended' ||
            current.first['ended_at'] != expected['endedAt']) {
          throw const BrainWorkInvalidated();
        }
      } else if (room == null || room.isEnded) {
        return;
      }
      await txn.update(
      'immersive_rooms',
      {
        'status': 'ended',
        'rolling_summary': archiveSummary.trim(),
        'scene_ledger': sceneLedger.trim(),
        'shared_memory_summary': admittedMemories.join('\n'),
        'updated_at': now,
        'ended_at': room?.endedAt?.millisecondsSinceEpoch ?? now,
      },
      where: 'id = ?',
      whereArgs: [roomId],
    );
    for (final memory in admittedMemories) {
      final normalized = memory.trim();
      if (normalized.isEmpty) continue;
      await db.insertMemory(
        kind: 'shared_experience',
        content: style.key.isEmpty
            ? normalized
            : '[特殊风格体验·${style.label}] $normalized',
        importance: 0.72,
        confidence: 0.82,
        tags: [
          '沉浸房间',
          if (style.key.isNotEmpty) '特殊风格体验',
          if (style.key.isNotEmpty) style.label,
        ],
        source: 'immersive_room:$roomId${style.key.isNotEmpty ? '|special_style:${style.key}' : ''}',
        semanticType: 'shared_experience',
        transaction: txn,
      );
    }
      await txn.delete('settings', where: 'key = ?', whereArgs: [archiveKey(roomId)]);
    });
  }

  Future<String> currentChatEntryContext() async =>
      (await db.database).transaction((txn) => _entryContext(txn));

  static Future<String> _entryContext(DatabaseExecutor txn) async {
    final reset = int.tryParse(
        await BrainWorkFence.value(txn, 'conversation_context_reset_at')) ?? 0;
    final rows = await txn.query(
      'messages',
      columns: const ['id', 'role', 'content', 'created_at', 'is_proactive',
        'worldbook_context_json', 'form_context_json'],
      where: "created_at >= ? AND role IN ('user','assistant')",
      whereArgs: [reset],
      orderBy: 'created_at DESC, rowid DESC',
      limit: 8,
    );
    final messages = WorldBookHistoryPolicy.withoutRoleplayTurns(
        rows.reversed.map((r) => ChatMessage.fromDb(r)).toList());
    const header = '【进入房间前的普通聊天片段】';
    final lines = <String>[];
    var remaining = 3200 - header.length;
    for (final message in messages.reversed) {
      final text = message.content.trim();
      if (text.isEmpty) continue;
      final label = '${message.isUser ? '用户输入' : 'AI正文'}〔${message.historicalFormLabel}〕：';
      remaining -= 1 + label.length;
      if (remaining < 2) break;
      if (text.length > remaining) {
        // Preserve the latest instruction, including a long message's tail.
        var start = text.length - remaining + 1;
        if ((text.codeUnitAt(start) & 0xfc00) == 0xdc00) start++;
        if (start < text.length) lines.add('$label…${text.substring(start)}');
        break;
      }
      lines.add('$label$text');
      remaining -= text.length;
    }
    return lines.isEmpty ? '' : [header, ...lines.reversed].join('\n');
  }
}
