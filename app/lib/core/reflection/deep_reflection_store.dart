import '../memory/experience_source_policy.dart';
import 'package:crypto/crypto.dart';
import '../autonomy/public_web_share_contract.dart';
import '../database/conversation_source_store.dart';
import '../database/qq_context_evidence.dart';
import '../memory/memory_revision.dart';
import '../models/memory_item.dart';
import '../self/dream_store.dart';
import '../../features/video/video_records.dart';
import 'dart:convert';
import 'package:sqflite/sqflite.dart';
import '../database/app_database.dart';
import '../database/brain_work_fence.dart';
import 'deep_reflection_contract.dart';

class DeepReflectionStore {
  DeepReflectionStore(this.db);
  final AppDatabase db;
  static const stateKey = 'deep_reflection_state_v1';
  static const enabledKey = 'ai_self_reflection_enabled';
  static const resetKey = 'conversation_context_reset_at';
  static const undoKey = 'deep_reflection_reply_undo_v1';
  static const contactKey = 'deep_reflection_contact_attempt_v1';
  static const diagnosticKey = 'deep_reflection_last_execution_v1';
  static const invitationGap = Duration(days: 3);

  static Map<String, dynamic> decode(String raw) {
    try {
      final value = jsonDecode(raw);
      return value is Map<String, dynamic> ? value : {};
    } catch (_) {
      return {};
    }
  }

  // Older topics persisted the whole candidate manifest, including the
  // previous dream. Validate dependencies in batches, never replay that text.
  static Future<bool> topicAvailable(DatabaseExecutor sql, Map topic) async {
    try {
      final key=topic['source_id'];
      final quote=topic['source_quote'];
      final manifest=topic['source_manifest'];
      if (topic.containsKey('reset') &&
          await BrainWorkFence.value(sql,resetKey)!=topic['reset']) return false;
      if (manifest==null && quote==null) {
        // Legacy, unstamped topic. Retain the old scope check for bare probes.
        if (key is! String || !key.startsWith('chat:')) return true;
        final id=key.substring(5);
        if (!await ExperienceSourcePolicy.allows(sql,id)) return false;
        if (topic.length==1) return true;
        return (await ConversationSourceStore.qualifyMessage(sql,id))?.mayGrow==true;
      }
      if (key is! String || quote is! String || quote.trim().isEmpty ||
          (manifest!=null && (manifest is! List || manifest.length>700))) return false;
      final chat=<String,QualifiedConversationSource>{};
      var usesDream=topic['uses_dream']==true;
      var matched=false;
      for (final item in (manifest as List? ?? const [])) {
        if (item is Map && item.containsKey('stamp')) {
          final source=QualifiedConversationSource.fromJson(item);
          if (source==null || !source.mayGrow) return false;
          chat[source.stamp.id]=source;
        } else if (item is Map && item.containsKey('dream_state_hash')) {
          if ((item['prompt']??'')!='') usesDream=true;
        } else if (item is Map) {
          final snapshot=MemoryRevisionSnapshot.decode(item);
          if (snapshot==null) return false;
          if (key!='memory:${snapshot.id}') continue;
          final rows=await sql.query('memory_items',where:'id=?',whereArgs:[snapshot.id],limit:1);
          if (rows.isEmpty) return false;
          final memory=MemoryItem.fromDb(rows.single);
          if (!memory.isActive || !snapshot.matches(memory)) return false;
          matched=memory.content.contains(quote);
        } else if (item is List && item.length>=2 && item.first is String) {
          if (item.first=='video' && item.length>=3) {
            if (key!='video:${item[1]}') continue;
            final raw=await BrainWorkFence.value(sql,'${VideoRecords.headers}${item[1]}');
            final header=decode(raw);
            if (header['id']!=item[1] || header['at']!=item[2] ||
                item.length>3 && sha256.convert(utf8.encode(raw)).toString()!=item[3]) return false;
            matched='此前用户分享的视频《${header['title']}》，阅读笔记：${header['reply']}'.contains(quote);
          } else {
            final id=item.first as String;
            final webKey=id.startsWith('web:') ? id : 'web:$id';
            if (webKey!=key && item.length!=2) continue;
            final web=await sql.query('public_web_candidates',where:'id=?',
                whereArgs:[webKey.substring(4)],limit:1);
            if (web.isEmpty || DreamStore.webSource(web.first)==null ||
                PublicWebSourceStamp.hashRow(web.first)!=item[1]) return false;
            if (webKey==key) matched='${web.first['title']}\n${web.first['summary']}'.contains(quote);
          }
        } else {
          return false;
        }
      }
      if (usesDream && await BrainWorkFence.value(sql,DreamStore.enabledKey)=='0') return false;
      final ids=chat.keys.toSet();
      if (key.startsWith('chat:') && manifest==null) ids.add(key.substring(5));
      final materials=await ConversationSourceStore.materialsById(sql,ids);
      if (materials.length!=ids.length) return false;
      for (final material in materials) {
        final live=material.source;
        final id=live.stamp.id;
        final saved=chat[id];
        if (!live.mayGrow || !await ExperienceSourcePolicy.allows(sql,id)) return false;
        if (saved!=null && (saved.eligibilityToken!=live.eligibilityToken ||
            saved.stamp.contentHash!=live.stamp.contentHash ||
            saved.stamp.revision!=live.stamp.revision ||
            saved.stamp.ingestSeq!=live.stamp.ingestSeq)) return false;
        if (key=='chat:$id') matched=QqContextEvidence.projected(material).message.content.contains(quote);
      }
      return matched;
    } catch (_) {
      return false;
    }
  }

  Future<DeepReflectionContext?> context({
    DateTime? now,
    bool invite = false,
    bool allowMemory = true,
  }) async {
    try {
      return await _context(now: now, invite: invite, allowMemory:allowMemory);
    } catch (_) {
      return null;
    } // Corrupt optional state must not block chat.
  }

  Future<DeepReflectionContext?> _context({
    required bool allowMemory,
    DateTime? now,
    bool invite = false,
  }) async {
    if (await db.getSetting(enabledKey) == '0') return null;
    final raw = await db.getSetting(stateKey) ?? '';
    final state = decode(raw);
    final topic = state['topic'];
    final reset = await db.getSetting(resetKey) ?? '';
    if (topic is! Map<String, dynamic> ||
        topic['reset'] != reset ||
        topic['id'] is! String ||
        topic['question'] is! String ||
        !allowMemory && (topic['source_id'] ?? '').toString().startsWith('memory:') ||
        !await topicAvailable(await db.database, topic))
      return null;
    final at = now ?? DateTime.now();
    final age =
        at.millisecondsSinceEpoch -
        ((topic['updated_at'] as num?)?.toInt() ?? 0);
    if (invite) {
      final last = int.tryParse(await db.getSetting(contactKey) ?? '') ?? 0;
      if (topic['phase'] != 'ready' ||
          age > const Duration(days: 7).inMilliseconds ||
          at.millisecondsSinceEpoch - last < invitationGap.inMilliseconds)
        return null;
    } else if (topic['phase'] == 'ready' ||
        age > const Duration(days: 30).inMilliseconds) {
      return null;
    }
    // After a quiet week this is a dormant reference, never a pending demand.
    final view = Map<String, dynamic>.from(topic);
    if (!invite &&
        age > const Duration(days: 7).inMilliseconds &&
        {'offered', 'discussing'}.contains(view['phase']))
      view['phase'] = 'paused';
    return DeepReflectionContext(raw: raw, reset: reset, topic: view);
  }

  Future<DeepReflectionContext?> claimInvitation(
    String id,
    DateTime now, {
    BrainWorkFence? workFence,
  }) async {
    final fence = workFence == null
        ? await db.captureBrainWorkFence(settingKeys: [enabledKey, resetKey])
        : await db.extendBrainWorkFence(workFence, settingKeys: [enabledKey, resetKey]);
    if (fence == null) return null;
    final context = await this.context(now: now, invite: true);
    if (context == null || context.topic['id'] != id) return null;
    if (fence.expectedSettings[enabledKey] == '0' ||
        fence.expectedSettings[resetKey] != context.reset)
      return null;
    final last = await db.getSetting(contactKey) ?? '';
    if (now.millisecondsSinceEpoch - (int.tryParse(last) ?? 0) <
        invitationGap.inMilliseconds)
      return null;
    final saved = await db.setSettingsAtomically(
      {contactKey: '${now.millisecondsSinceEpoch}'},
      expectedSettings: {stateKey: context.raw, contactKey: last},
      workFence: fence,
    );
    return saved ? context : null;
  }

  static Future<void> write(DatabaseExecutor tx, String key, String value) => tx
      .insert('settings', {
        'key': key,
        'value': value,
      }, conflictAlgorithm: ConflictAlgorithm.replace)
      .then((_) {});

  static Future<bool> current(
    DatabaseExecutor tx,
    DeepReflectionContext c,
  ) async =>
      await BrainWorkFence.value(tx, enabledKey) != '0' &&
      await BrainWorkFence.value(tx, resetKey) == c.reset &&
      await BrainWorkFence.value(tx, stateKey) == c.raw &&
      await topicAvailable(tx, c.topic);

  /// Called only inside the winning message transaction. Missing/bad metadata
  /// cannot block chat or invent a resolution. No side effects before commit.
  static Future<void> commit(
    DatabaseExecutor tx, {
    required DeepReflectionContext? context,
    DeepReflectionUpdate? update,
    required String replyId,
    required String visibleReply,
    required DateTime now,
    String userId = '',
    String userText = '',
    bool invitation = false,
    bool roleplay = false,
  }) async {
    if (context == null ||
        roleplay ||
        visibleReply.trim().isEmpty ||
        !await current(tx, context))
      return;
    final state = decode(context.raw);
    final topic = Map<String, dynamic>.from(state['topic'] as Map);
    if (invitation) {
      if (topic['phase'] != 'ready') return;
      topic['phase'] = 'offered';
      topic['invited_at'] = now.millisecondsSinceEpoch;
    } else {
      final u = update?.data;
      if (u == null || u['id'] != topic['id'] || topic['phase'] == 'ready')
        return;
      if (u['action'] == 'pause' || u['related'] == false) {
        if ({'paused', 'settled'}.contains(topic['phase'])) return;
        topic['phase'] = 'paused';
      } else {
        final userQuote = (u['user_quote'] as String).trim();
        final replyQuote = (u['reply_quote'] as String).trim();
        if (u['related'] != true ||
            userQuote.isEmpty ||
            !QqContextEvidence.personalText(userText).contains(userQuote) ||
            replyQuote.length < 4 ||
            !visibleReply.contains(replyQuote) ||
            (u['view'] as String).trim().isEmpty ||
            (u['progress'] as String).trim().isEmpty)
          return;
        if ({'paused', 'settled'}.contains(context.topic['phase']) &&
            u['resume'] != true)
          return;
        if (u['action'] == 'discuss' &&
            (u['remaining'] as String).trim().isEmpty)
          return;
        topic.addAll({
          'phase': u['action'] == 'settle' ? 'settled' : 'discussing',
          'view': u['view'],
          'remaining': u['remaining'],
          'progress': u['progress'],
        });
      }
    }
    topic['updated_at'] = now.millisecondsSinceEpoch;
    topic['last_reply_id'] = replyId;
    topic['revision'] = ((topic['revision'] as num?)?.toInt() ?? 0) + 1;
    state['topic'] = topic;
    final after = jsonEncode(state);
    await write(tx, stateKey, after);
    await write(
      tx,
      undoKey,
      jsonEncode({
        'reply_id': replyId,
        'user_id': userId,
        'before': context.raw,
        'after': after,
      }),
    );
    await write(
      tx,
      diagnosticKey,
      jsonEncode(
        diagnostic(
          executionId: replyId,
          source: invitation ? 'proactive' : 'user_turn',
          phase: topic['phase'] as String,
          committed: 1,
        ),
      ),
    );
  }

  static Future<void> undo(
    DatabaseExecutor tx, {
    String replyId = '',
    String userId = '',
  }) async {
    final undo = decode(await BrainWorkFence.value(tx, undoKey));
    if (undo.isEmpty ||
        !((replyId.isNotEmpty && undo['reply_id'] == replyId) ||
            (userId.isNotEmpty && undo['user_id'] == userId)))
      return;
    final beforeTopic = decode(undo['before'] as String? ?? '')['topic'];
    final afterTopic = decode(undo['after'] as String? ?? '')['topic'];
    final raw = await BrainWorkFence.value(tx, stateKey);
    // Never erase a later, independent mutation or restore an old reset epoch.
    if (beforeTopic is! Map ||
        afterTopic is! Map ||
        beforeTopic['reset'] != await BrainWorkFence.value(tx, resetKey))
      return;
    if (raw == undo['after']) {
      await write(tx, stateKey, undo['before'] as String);
      await write(
        tx,
        diagnosticKey,
        jsonEncode(
          diagnostic(
            executionId: replyId,
            source: 'regenerate',
            phase: 'rolled_back',
            committed: 1,
          ),
        ),
      );
    } else {
      // A new background preparation may have archived this topic since the
      // last visible reply. Retracting that reply must also retract its archived
      // conclusion, while preserving the new question and its own revision.
      final state = decode(raw);
      final history = (state['history'] as List? ?? []).toList();
      final index = history.indexWhere(
        (t) =>
            t is Map &&
            t['id'] == afterTopic['id'] &&
            t['revision'] == afterTopic['revision'] &&
            t['last_reply_id'] == undo['reply_id'],
      );
      if (index >= 0) {
        history[index] = {...beforeTopic, 'phase': 'paused'};
        state['history'] = history;
        await write(tx, stateKey, jsonEncode(state));
      }
    }
    await write(tx, undoKey, '');
  }

  static Map<String, Object?> diagnostic({
    required String executionId,
    required String source,
    required String phase,
    int committed = 0,
    bool late = false,
  }) => {
    'feature': 'deep_reflection',
    'execution_id': executionId,
    'trigger_source': source,
    'continuation_owner': 'existing_heartbeat_or_final_writer',
    'phase': phase,
    'planning_rounds': 0,
    'tool_calls': 0,
    'committed_mutations': committed,
    'continuation_requested': false,
    'terminal': phase != 'preparing',
    'preempt': false,
    'late_write': late,
    'usage_lane': source == 'heartbeat'
        ? 'deep_reflection'
        : 'existing_final_reply',
  };
}
