import 'dart:convert';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:sqflite/sqflite.dart';
import '../database/app_database.dart';
import '../database/brain_work_fence.dart';
import '../database/generation_attempt_fence.dart';
import '../agent/turn_execution_store.dart';
import '../models/chat_message.dart';
import '../self/dream_store.dart';
import 'creative_control.dart';
import 'creative_model_binding.dart';
import 'creative_contract.dart';
import 'creative_workspace.dart';
import 'creative_autonomy_policy.dart';
import 'creative_share.dart';
import 'creative_release.dart';
import 'creative_route_log.dart';
import 'creative_facts.dart';
import 'creative_illustration.dart';

/// An item shown in settings, bound to the save and permission that exposed it.
class CreativeRestoreChoice {
  const CreativeRestoreChoice._(this.id, this.label, this.isIdea, this._raw, this._fence);
  final String id;
  final String label;
  final bool isIdea;
  final String _raw;
  final BrainWorkFence _fence;
}

/// One clock per lane in each Flutter engine. A local commit wakes both lanes
/// on the next 5s tick. Writes from another isolate are picked up within 30s.
/// Only actually empty queues sleep. Retries and in-progress jobs keep ticking.
class CreativeQueuePoll {
  static int _revision = 0;
  static void wake() { _revision++; }
  int _seen = 0;
  DateTime? _emptyAt;

  bool begin(DateTime at) {
    final empty = _emptyAt;
    if (empty != null && _seen == _revision &&
        at.difference(empty).abs() < const Duration(seconds: 30)) return false;
    // Record this before awaiting SQLite. A commit racing an empty read must
    // invalidate that result, even if the read completes after the commit.
    _seen = _revision;
    _emptyAt = null;
    return true;
  }

  void markEmpty(DateTime at) { _emptyAt = at; }
}

class CreativeStore {
  CreativeStore(this.db, {this.beforeLocalCommit});
  final AppDatabase db;
  /// Test scheduling seam. Admission and all real SQLite writes still run;
  /// production callers leave this unset.
  @visibleForTesting
  final Future<void> Function(Transaction txn)? beforeLocalCommit;
  static String key(String id) => '${CreativeContract.metaPrefix}$id';
  Future<Map<String, dynamic>> get(String id) async => CreativeContract.decode(await db.getSetting(key(id)));

  Future<List<Map<String, dynamic>>> list({bool pendingOnly = false, bool includePrivate = false}) async {
    final handle = await db.database;
    final keys = await handle.query('settings', columns: ['key'],
        where: pendingOnly ? 'key GLOB ? AND (value LIKE ? OR value LIKE ? OR value LIKE ?)' : 'key GLOB ?',
        whereArgs: ['${CreativeContract.metaPrefix}*', if (pendingOnly) ...['%"status":"queued"%', '%"status":"building"%', '%"status":"checking"%']]);
    final works = <Map<String, dynamic>>[];
    for (final row in keys) {
      final work = CreativeContract.decode(await db.getSetting(row['key'] as String));
      if (work.isNotEmpty && work['status'] != 'deleted' &&
          (includePrivate || CreativeAutonomyPolicy.visible(work)) &&
          (!pendingOnly || CreativeContract.active.contains(work['status']))) works.add(work);
    }
    works.sort((a, b) => (b['updated'] as int).compareTo(a['updated'] as int));
    return works;
  }

  /// Bind the companion's actual words (often a nickname) to a published
  /// card. Neither opening a work nor its update time establishes a reference.
  Future<List<Map<String, dynamic>>> conversationTargets(List<ChatMessage> recent) async {
    final works = await list();
    final captions = <String, ChatMessage>{
      for (final message in recent.reversed.take(12))
        if (message.isAssistant) message.id: message,
    };
    for (final work in works) {
      work.remove('recent_card');
      final message = captions[work['completion_message_id']];
      if (message == null || (work['current'] ?? '').toString().isEmpty) continue;
      final receipt = CreativeContract.decode(
        await db.getSetting('${CreativeContract.receiptPrefix}${message.id}'));
      // Older commissioned deliveries have a version but no request_id.
      if (receipt['kind'] != 'delivered' || receipt['message_id'] != message.id ||
          receipt['work_id'] != work['id'] || receipt['version'] != work['current'] ||
          (receipt.containsKey('request_id') && receipt['request_id'] != work['request_id'])) {
        continue;
      }
      work['recent_card'] = {
        'assistant_messages_back': captions.keys.toList().indexOf(message.id),
        'caption': CreativeContract.clip(message.content, 320),
      };
    }
    return works;
  }

  Future<List<Map<String, dynamic>>> forMessage(String messageId) async {
    final receipt = CreativeContract.decode(await db.getSetting('${CreativeContract.receiptPrefix}$messageId'));
    if (receipt.isNotEmpty) {
      final work = await get(receipt['work_id'] as String);
      if (!CreativeAutonomyPolicy.visible(work)) return [];
      final completed = receipt['completed'] == true ||
          (work['request_id'] is String && receipt['request_id'] == work['request_id'] && work['completed_request'] == work['request_id']) ||
          (!receipt.containsKey('request_id') && work['message_id'] == messageId && work['status'] == 'ready');
      return [{...work, 'card_kind': receipt['kind'], 'delivered_version': receipt['version'],
        'record_completed': completed}];
    }
    // Legacy cards retain their existing association without inventing messages.
    return (await list()).where((w) => w['message_id'] == messageId || w['completion_message_id'] == messageId)
        .map((w) => {...w, 'card_kind': w['completion_message_id'] == messageId ? 'delivered' : 'progress',
          'record_completed': w['status'] == 'ready'}).toList();
  }

  Future<bool> write(Map<String, dynamic> before, Map<String, dynamic> after,
      {Map<String, String> extra = const {}, BrainWorkFence? fence,
      CreativeAlbumImage? albumImage}) async {
    final owned = fence ?? await db.captureBrainWorkFence();
    if (owned == null) return false;
    final id = after['id'] as String;
    final saved = await db.setSettingsAtomically({key(id): jsonEncode(after), ...extra},
        expectedSettings: {key(id): before.isEmpty ? '' : jsonEncode(before)},
        workFence: owned, creativeAlbumImage: albumImage);
    if (saved && (extra.containsKey('${CreativeContract.noticePrefix}$id') ||
        (!CreativeContract.active.contains(before['status']) &&
            CreativeContract.active.contains(after['status'])))) CreativeQueuePoll.wake();
    return saved;
  }

  /// Compatibility entry for trusted local callers. Chat tools must use the
  /// typed entry below with the original generation attempt.
  Future<Map<String, dynamic>> commission({required bool deepThinking,
      required String requestId, required String messageId, required String brief,
      required String requestQuote, required String latestText, String workId = '',
      String userMessageId = '', String interaction = 'unspecified'}) async {
    final result = await _commission(deepThinking: deepThinking, requestId: requestId,
      messageId: messageId, brief: brief, requestQuote: requestQuote, latestText: latestText,
      workId: workId, userMessageId: userMessageId, interaction: interaction);
    if (result.isSuccess) return result.work;
    if (result.status == CreativeCommissionStatus.staleAttempt) throw const BrainWorkInvalidated();
    throw FormatException(switch (result.status) {
      CreativeCommissionStatus.targetMissing => '找不到要修改的作品',
      CreativeCommissionStatus.targetBusy => '这件作品正在制作，请先停止或等它完成',
      _ => '本回合已有不同的制作委托；没有另建作品或改写原委托',
    });
  }

  Future<CreativeCommissionResult> commissionResult({required bool deepThinking,
      required String requestId, required String messageId, required String brief,
      required String requestQuote, required String latestText,
      required GenerationAttemptFence attemptFence, bool Function()? isCancelled,
      String? expectedRequestId,
      String workId = '', String userMessageId = '', String interaction = 'unspecified'}) =>
      _commission(deepThinking: deepThinking, requestId: requestId, messageId: messageId,
        brief: brief, requestQuote: requestQuote, latestText: latestText, workId: workId,
        userMessageId: userMessageId.isEmpty ? attemptFence.userMessageId : userMessageId,
        interaction: interaction, attemptFence: attemptFence, isCancelled: isCancelled,
        expectedRequestId: expectedRequestId);

  Future<CreativeCommissionResult> _commission({required bool deepThinking,
      required String requestId, required String messageId, required String brief,
      required String requestQuote, required String latestText, required String workId,
      required String userMessageId, required String interaction,
      GenerationAttemptFence? attemptFence, bool Function()? isCancelled,
      String? expectedRequestId}) async {
    if (!deepThinking || requestId.isEmpty || messageId.isEmpty ||
        requestQuote.trim().isEmpty || !latestText.contains(requestQuote) || brief.trim().isEmpty) {
      throw const FormatException('本轮未授权制作；需要在深度思考中明确委托');
    }
    final fence = attemptFence?.brainFence ?? await db.captureBrainWorkFence();
    if (fence == null) return const CreativeCommissionResult(CreativeCommissionStatus.staleAttempt);
    final binding = await CreativeModelBinding.capture();
    final handle = await db.database;
    try {
      final result = await handle.transaction((txn) async {
        requireTurnNotCancelled(isCancelled);
        var id = workId.isEmpty ? CreativeContract.hash(requestId).substring(0, 24) : workId;
        var before = CreativeContract.decode(await BrainWorkFence.value(txn, key(id)));
        if (before.isEmpty && workId.isEmpty && attemptFence != null) {
          // Previous releases used the job ID as request identity. Preserve
          // that registered work instead of creating a second stable-slot ID.
          final legacyId = CreativeContract.hash(attemptFence.jobId).substring(0, 24);
          final legacy = CreativeContract.decode(await BrainWorkFence.value(txn, key(legacyId)));
          if (legacy['request_id'] == attemptFence.jobId) { id = legacyId; before = legacy; }
        }
        final previous = workId.isEmpty ? <String, dynamic>{}
            : CreativeContract.decode(await BrainWorkFence.value(txn, CreativeWorkspace.key(id)));
        final priorEffect = attemptFence == null ? null : await TurnExecutionStore.readEffectInTransaction(
          txn, turnId: attemptFence.userMessageId, slot: TurnEffectSlot.creativeCommission);
        final previousPlan = previous['plan'] as Map? ?? const {};
        final inherited = priorEffect?.result['interaction'] ??
          (before['request_id'] == requestId || before['request_id'] == attemptFence?.jobId
            ? before['commission_interaction'] : null) ??
          ({'companion', 'local'}.contains(before['interaction']) ? before['interaction'] : previousPlan['interaction']);
        final effectiveInteraction = {'companion', 'local'}.contains(interaction) ? interaction
          : {'companion', 'local'}.contains(inherited) ? inherited : 'unspecified';
        String normalize(String value) => value.replaceAll('\r\n', '\n').replaceAll('\r', '\n').trim();
        final payload = <String, Object?>{'work_id': workId,
          'target_request_id': expectedRequestId ?? '', 'brief': normalize(brief),
          'interaction': effectiveInteraction, 'request_quote': normalize(requestQuote),
          'user_message_id': userMessageId, 'source_text': normalize(latestText)};
        final payloadHash = turnPayloadHash(payload);
        if (attemptFence != null) {
          final admission = await TurnExecutionStore.inspectLocalInTransaction(txn,
            attempt: attemptFence, slot: TurnEffectSlot.creativeCommission,
            payload: payload, isCancelled: isCancelled);
          if (admission.state == LocalEffectAdmissionState.conflict) {
            return const CreativeCommissionResult(CreativeCommissionStatus.conflict);
          }
          if (admission.state == LocalEffectAdmissionState.replay) {
            final facts = admission.receipt!.result;
            final existing = CreativeContract.decode(await BrainWorkFence.value(txn, key(facts['work_id'] as String)));
            // An old accepted request remains a fact even after a later
            // revision. Do not describe that later revision as this replay.
            final work = existing['request_id'] == facts['request_id'] ? existing : <String, dynamic>{
              'id': facts['work_id'], 'request_id': facts['request_id'],
              'status': existing['status'] == 'deleted' ? 'deleted' : 'superseded',
              'interaction': facts['interaction']};
            return CreativeCommissionResult(CreativeCommissionStatus.replayed, work);
          }
          if (admission.state == LocalEffectAdmissionState.staleAttempt ||
              attemptFence.userMessageId != userMessageId ||
              attemptFence.assistantMessageId != messageId) {
            return const CreativeCommissionResult(CreativeCommissionStatus.staleAttempt);
          }
          final source = await txn.query('messages', columns: ['content'],
            where: 'id = ? AND role = ?', whereArgs: [userMessageId, 'user'], limit: 1);
          if (source.isEmpty || source.first['content'] != latestText) {
            return const CreativeCommissionResult(CreativeCommissionStatus.staleAttempt);
          }
        } else if (!await fence.matches(txn)) {
          return const CreativeCommissionResult(CreativeCommissionStatus.staleAttempt);
        }
        if (attemptFence != null) {
          // Upgrades may have a registered work/card but no stable effect
          // receipt yet. Look for the whole turn before admitting any new
          // target, including older revisions whose IDs are not hash(jobId).
          final rows = await txn.query('settings', columns: ['key', 'value'],
            where: 'key LIKE ? OR key LIKE ?',
            whereArgs: ['${CreativeContract.metaPrefix}%', '${CreativeContract.receiptPrefix}%']);
          for (final row in rows) {
            final saved = CreativeContract.decode(row['value'] as String?);
            final meta = (row['key'] as String).startsWith(CreativeContract.metaPrefix);
            final sameTurn = saved['request_id'] == attemptFence.jobId ||
              saved['request_id'] == requestId ||
              (meta && saved['user_message_id'] == attemptFence.userMessageId) ||
              (!meta && saved['message_id'] == attemptFence.assistantMessageId);
            if (!sameTurn) continue;
            final savedId = saved[meta ? 'id' : 'work_id'];
            if (savedId != id || saved['request_id'] != before['request_id'] ||
                (before['request_id'] != requestId && before['request_id'] != attemptFence.jobId)) {
              // A different or superseded old registration cannot authorize
              // another work. Keep the historical fact without guessing its
              // missing payload or changing either target.
              return const CreativeCommissionResult(CreativeCommissionStatus.conflict);
            }
          }
        }
        if (before['request_id'] == requestId ||
            (attemptFence != null && before['request_id'] == attemptFence.jobId)) {
          final savedHash = before['commission_payload_hash'];
          // Old truncated fields cannot prove equality for oversized input.
          final legacySame = savedHash == null && brief.length <= 8000 && requestQuote.length <= 2000 &&
            latestText.length <= 12000 && before['brief'] == normalize(brief) &&
            before['request_quote'] == requestQuote && before['original_request'] == latestText &&
            (before['user_message_id'] ?? '') == userMessageId &&
            (before['interaction'] ?? 'unspecified') == effectiveInteraction;
          if (savedHash == payloadHash || legacySame) {
            if (attemptFence != null) {
              // Claim the same stable slot for a proven older registration.
              // Otherwise a second target could bypass this legacy replay.
              await TurnExecutionStore.writeEffectInTransaction(txn, LocalEffectReceipt(
                turnId: attemptFence.userMessageId, slot: TurnEffectSlot.creativeCommission,
                payloadHash: payloadHash, state: LocalEffectState.committed,
                result: {'work_id': id, 'request_id': before['request_id'],
                  'interaction': effectiveInteraction, 'status': 'accepted'},
                runToken: attemptFence.runToken,
                createdAt: before['updated'] as int? ?? DateTime.now().millisecondsSinceEpoch));
              if (beforeLocalCommit != null) await beforeLocalCommit!(txn);
              requireTurnNotCancelled(isCancelled);
            }
            return CreativeCommissionResult(CreativeCommissionStatus.replayed, before);
          }
          return const CreativeCommissionResult(CreativeCommissionStatus.conflict);
        }
        if (workId.isNotEmpty && !CreativeAutonomyPolicy.visible(before)) {
          return const CreativeCommissionResult(CreativeCommissionStatus.targetMissing);
        }
        if (attemptFence != null && workId.isNotEmpty &&
            (expectedRequestId == null || expectedRequestId.isEmpty || before['request_id'] != expectedRequestId)) {
          return const CreativeCommissionResult(CreativeCommissionStatus.conflict);
        }
        if (CreativeContract.active.contains(before['status'])) {
          return const CreativeCommissionResult(CreativeCommissionStatus.targetBusy);
        }
        final model = await BrainWorkFence.value(txn, 'creative_work_model');
        final effort = await BrainWorkFence.value(txn, 'creative_work_effort');
        final now = DateTime.now().millisecondsSinceEpoch;
        final after = <String, dynamic>{...before,
          'schema': 1, 'id': id, 'origin': 'commission', 'visibility': 'shared',
          'creation_kind': workId.isEmpty ? 'new' : 'edit',
          'request_id': requestId, 'message_id': messageId, 'user_message_id': userMessageId,
          if (attemptFence != null) 'job_id': attemptFence.jobId,
          'commission_payload_hash': payloadHash, 'commission_interaction': effectiveInteraction,
          'request_quote': CreativeContract.clip(requestQuote, 2000),
          'original_request': CreativeContract.clip(latestText, 12000), 'interaction': effectiveInteraction,
          'brief': CreativeContract.clip(normalize(brief), 8000), 'title': before['title'] ?? '新的小作品',
          'intro': before['intro'] ?? '', 'status': 'queued', 'attempts': 0, 'updated': now,
          'model': model.isEmpty ? 'deepseek-flash' : model, 'effort': effort.isEmpty ? 'max' : effort,
          ...binding.fields(model.isEmpty ? 'deepseek-flash' : model),
          'note': '等待后台制作', 'draft': workId.isEmpty ? '' : before['draft'] ?? '', 'errors': <Object?>[],
          'retry_at': 0, 'agent_step': 0, 'agent_trace': <Object?>[], 'model_turns': 0,
          'tool_calls': 0, 'committed_mutations': 0, 'late_result_dropped': 0, 'preempt': '',
          'versions': before['versions'] ?? <Object?>[],
        };
        var nextWorkspace = '';
        if (workId.isNotEmpty && previous.isNotEmpty) {
          final next = CreativeWorkspace.create(id, requestId);
          next['files'] = CreativeWorkspace.files(previous);
          CreativeWorkspace.validate(next, id);
          nextWorkspace = jsonEncode(next);
        }
        after.remove('resumed_at');
        after.remove('plan_waits');
        after.remove('plan_rejections');
        after.remove('completion_message_id'); after.remove('completed_request'); after.remove('completed_at');
        final previousReceiptKey = '${CreativeContract.receiptPrefix}${before['message_id']}';
        final previousReceipt = CreativeContract.decode(await BrainWorkFence.value(txn, previousReceiptKey));
        final values = <String, String>{key(id): jsonEncode(after), CreativeWorkspace.key(id): nextWorkspace,
          '${CreativeContract.noticePrefix}$id': '',
          if (before['message_id'] is String && (before['message_id'] as String).isNotEmpty && before['message_id'] != messageId)
            previousReceiptKey: jsonEncode({...previousReceipt, 'message_id': before['message_id'],
              'work_id': id, 'version': previousReceipt['version'] ?? before['current'] ?? '', 'kind': 'progress',
              'request_id': before['request_id'], 'completed': previousReceipt['completed'] == true ||
                (before['request_id'] is String && before['completed_request'] == before['request_id']) || before['status'] == 'ready'}),
          if (before['completion_message_id'] is String)
            '${CreativeContract.receiptPrefix}${before['completion_message_id']}': jsonEncode({'message_id': before['completion_message_id'],
              'work_id': id, 'version': before['current'] ?? '', 'kind': 'delivered'}),
          '${CreativeContract.receiptPrefix}$messageId': jsonEncode({'message_id': messageId,
            'work_id': id, 'version': '', 'kind': 'progress', 'request_id': requestId, 'completed': false})};
        for (final entry in values.entries) {
          await txn.insert('settings', {'key': entry.key, 'value': entry.value}, conflictAlgorithm: ConflictAlgorithm.replace);
        }
        if (attemptFence != null) {
          await TurnExecutionStore.writeEffectInTransaction(txn, LocalEffectReceipt(
            turnId: attemptFence.userMessageId, slot: TurnEffectSlot.creativeCommission,
            payloadHash: payloadHash, state: LocalEffectState.committed,
            result: {'work_id': id, 'request_id': requestId, 'interaction': effectiveInteraction, 'status': 'accepted'},
            runToken: attemptFence.runToken, createdAt: now));
        }
        if (beforeLocalCommit != null) await beforeLocalCommit!(txn);
        requireTurnNotCancelled(isCancelled);
        return CreativeCommissionResult(CreativeCommissionStatus.accepted, after);
      });
      if (result.accepted) CreativeQueuePoll.wake();
      return result;
    } on TurnCommitCancelled {
      return const CreativeCommissionResult(CreativeCommissionStatus.staleAttempt);
    }
  }

  Future<String> originalRequest(Map<String, dynamic> work) async {
    if (CreativeAutonomyPolicy.autonomous(work)) return '';
    final saved = (work['original_request'] ?? work['request_quote']) as String? ?? '';
    if (saved.isNotEmpty) return saved;
    // +339 cards can reference the assistant message rather than the user.
    // Resolve only that exact turn, never inject the whole recent conversation.
    final handle = await db.database;
    final anchor = await handle.query('messages', columns: ['role', 'content', 'created_at'],
      where: 'id = ?', whereArgs: [work['user_message_id'] ?? work['message_id']], limit: 1);
    if (anchor.isEmpty) return '';
    if (anchor.first['role'] == 'user') return CreativeContract.clip(anchor.first['content'], 12000);
    final user = await handle.query('messages', columns: ['content'],
      where: 'role = ? AND created_at <= ?', whereArgs: ['user', anchor.first['created_at']],
      orderBy: 'created_at DESC', limit: 1);
    return user.isEmpty ? '' : CreativeContract.clip(user.first['content'], 12000);
  }

  Future<CreativeControlTarget?> captureControlTarget(Map<String, dynamic> work,
      {BrainWorkFence? fence}) async {
    final identity = fence ?? await db.captureBrainWorkFence();
    if (identity == null || work['id'] is! String || work['request_id'] is! String) return null;
    return CreativeControlTarget(workId: work['id'] as String,
      requestId: work['request_id'] as String, brainFence: identity);
  }

  Future<CreativeControlResult> stopTarget(CreativeControlTarget target,
      {GenerationAttemptFence? attemptFence, bool Function()? isCancelled}) =>
      _control(target, 'stop', attemptFence: attemptFence, isCancelled: isCancelled);

  Future<CreativeControlResult> resumeTarget(CreativeControlTarget target,
      {GenerationAttemptFence? attemptFence,
      bool Function()? isCancelled}) => _control(target, 'resume',
        attemptFence: attemptFence, isCancelled: isCancelled);

  Future<CreativeControlResult> deleteTarget(CreativeControlTarget target,
      {GenerationAttemptFence? attemptFence, bool Function()? isCancelled}) async {
    final result = await _control(target, 'delete', attemptFence: attemptFence, isCancelled: isCancelled);
    if (result.applied) await collectUnusedSources();
    return result;
  }

  Future<CreativeControlResult> _control(CreativeControlTarget target, String action,
      {CreativeRestoreChoice? restored, GenerationAttemptFence? attemptFence,
      bool Function()? isCancelled}) async {
    final binding = action == 'resume' ? await CreativeModelBinding.capture() : null;
    final handle = await db.database;
    try {
      final result = await handle.transaction((txn) async {
        final payload = {'work_id': target.workId, 'request_id': target.requestId, 'action': action};
        if (attemptFence != null) {
          final admission = await TurnExecutionStore.inspectLocalInTransaction(txn,
            attempt: attemptFence, slot: TurnEffectSlot.creativeControl,
            payload: payload, isCancelled: isCancelled);
          if (admission.state == LocalEffectAdmissionState.replay) {
            final current = CreativeContract.decode(await BrainWorkFence.value(txn, key(target.workId)));
            return CreativeControlResult(CreativeControlStatus.replayed, current);
          }
          if (admission.state == LocalEffectAdmissionState.conflict) {
            return const CreativeControlResult(CreativeControlStatus.conflict);
          }
          if (admission.state == LocalEffectAdmissionState.staleAttempt) {
            return const CreativeControlResult(CreativeControlStatus.staleTarget);
          }
        }
        Future<CreativeControlResult> settled(CreativeControlStatus status, Map<String, dynamic> work) async {
          if (attemptFence != null) {
            await TurnExecutionStore.writeEffectInTransaction(txn, LocalEffectReceipt(
              turnId: attemptFence.userMessageId, slot: TurnEffectSlot.creativeControl,
              payloadHash: turnPayloadHash(payload), state: LocalEffectState.committed,
              result: {...payload, 'status': status.name}, runToken: attemptFence.runToken,
              createdAt: DateTime.now().millisecondsSinceEpoch));
          }
          if (beforeLocalCommit != null) await beforeLocalCommit!(txn);
          requireTurnNotCancelled(isCancelled);
          return CreativeControlResult(status, work);
        }
        if (!await target.brainFence.matches(txn) ||
            (attemptFence != null && !await attemptFence.matches(txn)) ||
            isCancelled?.call() == true) {
          return const CreativeControlResult(CreativeControlStatus.staleTarget);
        }
        final raw = await BrainWorkFence.value(txn, key(target.workId));
        final before = CreativeContract.decode(raw);
        if (before['request_id'] != target.requestId || target.requestId.isEmpty) {
          return const CreativeControlResult(CreativeControlStatus.staleTarget);
        }
        if (restored != null) {
          if (raw != restored._raw || !_resumablePrivate(before)) {
            return const CreativeControlResult(CreativeControlStatus.staleTarget);
          }
          final rows = await txn.query('settings', columns: ['value'],
            where: 'key GLOB ?', whereArgs: ['${CreativeContract.metaPrefix}*']);
          final used = rows.map((row) => CreativeContract.decode(row['value'] as String?))
              .where(CreativeAutonomyPolicy.usesPrivateSlot).length;
          // A live configuration pause still owns its slot. An imported
          // draft must acquire a new one when it is explicitly resumed.
          final otherSlots = used - (CreativeAutonomyPolicy.usesPrivateSlot(before) ? 1 : 0);
          if (otherSlots >= CreativeAutonomyPolicy.maxPrivateWorks) {
            throw const FormatException('自主作品名额已满，等她分享作品后再试。');
          }
        } else if (!CreativeAutonomyPolicy.visible(before)) {
          return CreativeControlResult(CreativeControlStatus.unavailable, before);
        }
        final extra = <String, String>{};
        Map<String, dynamic> after;
        if (action == 'delete') {
          after = {'schema': 1, 'id': target.workId, 'status': 'deleted',
            'request_id': before['request_id'], 'message_id': before['message_id'],
            'commission_payload_hash': before['commission_payload_hash'],
            'commission_interaction': before['commission_interaction'],
            'updated': DateTime.now().millisecondsSinceEpoch};
          for (final prefix in [CreativeContract.playPrefix, CreativeWorkspace.prefix,
            CreativeContract.noticePrefix, CreativeContract.playTracePrefix]) {
            extra['$prefix${target.workId}'] = '';
          }
        } else {
          if (before['status'] == 'ready') {
            return settled(CreativeControlStatus.alreadyFinished, before);
          }
          if (action == 'stop') {
            if (before['status'] == 'paused') return settled(CreativeControlStatus.alreadyPaused, before);
            if (!CreativeContract.active.contains(before['status'])) {
              return CreativeControlResult(CreativeControlStatus.unavailable, before);
            }
            after = {...before, 'status': 'paused', 'note': '已暂停', 'preempt': 'user_stop',
              'updated': DateTime.now().millisecondsSinceEpoch};
          } else {
            if (!{'paused', 'failed'}.contains(before['status'])) {
              return CreativeControlResult(CreativeControlStatus.unavailable, before);
            }
            final agent = CreativeContract.decode(await BrainWorkFence.value(txn, CreativeWorkspace.key(target.workId)));
            if (agent.isNotEmpty && agent['request_id'] == target.requestId) {
              agent['failures'] = 0; agent['next_at'] = 0;
              extra[CreativeWorkspace.key(target.workId)] = jsonEncode(agent);
            }
            final model = await BrainWorkFence.value(txn, 'creative_work_model');
            final effort = await BrainWorkFence.value(txn, 'creative_work_effort');
            final nextModel = model.isNotEmpty ? model : 'deepseek-flash';
            final resumedAt = DateTime.now().millisecondsSinceEpoch;
            after = {...before, 'status': 'queued', 'attempts': 0, 'retry_at': 0, 'preempt': '',
              ...binding!.fields(nextModel),
              'model': nextModel,
              'effort': effort.isNotEmpty ? effort : before['effort'] ?? 'max',
              'updated': resumedAt, 'resumed_at': resumedAt, 'note': '等待继续制作'};
            after.remove('plan_waits');
            after.remove('plan_rejections');
            after.remove('import_pause_origin');
          }
        }
        for (final entry in {key(target.workId): jsonEncode(after), ...extra}.entries) {
          await txn.insert('settings', {'key': entry.key, 'value': entry.value},
            conflictAlgorithm: ConflictAlgorithm.replace);
        }
        // Stop may arrive while the transaction was queued or awaiting its
        // writes. Throwing here rolls back every change, including the card.
        return settled(action == 'delete'
          ? CreativeControlStatus.deleted : CreativeControlStatus.applied, after);
      });
      if (action == 'resume' && result.applied) CreativeQueuePoll.wake();
      return result;
    } on TurnCommitCancelled {
      return const CreativeControlResult(CreativeControlStatus.staleTarget);
    }
  }

  // Immediate trusted callers capture the current target. UI menus and Agent
  // routes use the explicit target APIs so delayed intent cannot switch works.
  Future<void> stop(String id) async {
    final target = await captureControlTarget(await get(id));
    if (target != null) await stopTarget(target);
  }
  Future<void> resume(String id) async {
    final target = await captureControlTarget(await get(id));
    if (target != null) await resumeTarget(target);
  }
  Future<void> delete(String id) async {
    final target = await captureControlTarget(await get(id));
    if (target != null) await deleteTarget(target);
  }


  Future<void> setAutonomyEnabled(bool enabled) async {
    // Compare-and-swap keeps rapid overlapping toggles from sharing an epoch.
    while (true) {
      final raw = await db.getSetting(CreativeAutonomyPolicy.epochKey) ?? '';
      final epoch = int.tryParse(raw) ?? 0;
      final now = DateTime.now().millisecondsSinceEpoch;
      if (await db.setSettingsAtomically({CreativeAutonomyPolicy.enabledKey: enabled ? '1' : '0',
        CreativeAutonomyPolicy.epochKey: '${now > epoch ? now : epoch + 1}'},
        expectedSettings: {CreativeAutonomyPolicy.epochKey: raw})) return;
    }
  }

  static bool _configurationPause(Map work) =>
      (work['preempt'] == 'subscription_config' && work['import_pause_origin'] == null) ||
      (work['preempt'] == 'import' && work['import_pause_origin'] == 'subscription_config');

  static bool _resumablePrivate(Map work) =>
      CreativeAutonomyPolicy.autonomous(work) && work['visibility'] == 'private' &&
      work['status'] == 'paused' &&
      work['request_id'] is String && (work['request_id'] as String).isNotEmpty &&
      work['recheck_v589'] != true && work['shared_at'] == null &&
      (work['completion_message_id'] ?? '') == '' &&
      (_configurationPause(work) ||
          (work['preempt'] == 'import' && (work['import_pause_origin'] == 'active' ||
              (work['import_pause_origin'] == null && work['note'] == CreativeContract.importPauseNote))));

  Future<List<CreativeRestoreChoice>> restoreChoices() async {
    final handle = await db.database;
    return handle.transaction((txn) async {
      final fence = await db.captureBrainWorkFenceInTransaction(txn, settingKeys: const [
        CreativeAutonomyPolicy.enabledKey, CreativeAutonomyPolicy.epochKey,
      ]);
      if (fence == null || fence.expectedSettings[CreativeAutonomyPolicy.enabledKey] != '1') return [];
      final choices = <CreativeRestoreChoice>[];
      final raw = await BrainWorkFence.value(txn, CreativeAutonomyPolicy.stateKey);
      final state = CreativeContract.decode(raw);
      if (state['suspended'] == true && state['restore_bounded'] == true) {
        CreativeAutonomyPolicy.validateState(state);
        final frozen = (state['ideas'] as List).whereType<Map>().where(
            (idea) => idea['status'] == 'held' && idea['restore_frozen'] == true);
        final live = await DreamStore.originals(txn, frozen.expand(CreativeAutonomyPolicy.ideaSources));
        for (final idea in frozen) {
          if (!CreativeAutonomyPolicy.backed(idea, live)) continue;
          final label = CreativeContract.clip(idea['brief'], 80).trim();
          choices.add(CreativeRestoreChoice._(idea['id'] as String,
              label.isEmpty ? '未命名构思' : label, true, raw, fence));
        }
      }
      final rows = await txn.query('settings', columns: ['key', 'value'],
          where: 'key GLOB ? AND (instr(value, ?) > 0 OR instr(value, ?) > 0)',
          whereArgs: ['${CreativeContract.metaPrefix}*', '"import"', '"subscription_config"']);
      for (final row in rows) {
        final saved = row['value'] as String;
        final work = CreativeContract.decode(saved);
        if (!_resumablePrivate(work) || work['id'] is! String || key(work['id'] as String) != row['key']) continue;
        if (_configurationPause(work)) {
          final id = work['id'] as String;
          choices.add(CreativeRestoreChoice._(id,
              '接口配置暂停的自主作品 · ${CreativeContract.hash(id).substring(0, 6)}', false, saved, fence));
          continue;
        }
        final title = work['title']?.toString().trim() ?? '';
        final label = CreativeContract.clip(
            title.isEmpty || title == '小作品' ? work['brief'] : title, 80).trim();
        choices.add(CreativeRestoreChoice._(work['id'] as String,
            label.isEmpty ? '未命名作品' : label, false, saved, fence));
      }
      return choices;
    });
  }

  Future<bool> resumeImported(CreativeRestoreChoice choice) async {
    final record = CreativeContract.decode(choice._raw);
    if (!choice.isIdea) {
      final target = await captureControlTarget(record, fence: choice._fence);
      return target != null && (await _control(target, 'resume', restored: choice)).applied;
    }
    // Keep the restore cursor, source boundary and every other frozen idea.
    // Move the chosen idea into the recent window used by the next review.
    final ideas = (record['ideas'] as List).cast<Map>().toList();
    final index = ideas.indexWhere((item) => item['id'] == choice.id &&
        item['restore_frozen'] == true && item['status'] == 'held');
    if (index < 0) return false;
    ideas.add({...ideas.removeAt(index), 'restore_kept': true}..remove('restore_frozen'));
    record['ideas'] = ideas;
    CreativeAutonomyPolicy.validateState(record);
    return db.setSettingsAtomically({CreativeAutonomyPolicy.stateKey: jsonEncode(record)},
        workFence: choice._fence, expectedSettings: {CreativeAutonomyPolicy.stateKey: choice._raw},
        sourceGuard: (txn) async => CreativeAutonomyPolicy.backed(ideas.last,
            await DreamStore.originals(txn, CreativeAutonomyPolicy.ideaSources(ideas.last))));
  }

  /// Only called by the private inspiration owner after grounded review.
  Map<String, dynamic> autonomousWork(Map<String, dynamic> idea, DateTime at,
      {required String model, required String effort}) {
    final request = 'autonomous:${idea['id']}';
    final id = CreativeContract.hash(request).substring(0, 24);
    return {'schema': 1, 'id': id, 'origin': 'autonomous', 'visibility': 'private',
      'creation_kind': 'autonomous',
      'idea_id': idea['id'], 'request_id': request, 'message_id': '', 'original_request': '',
      'motive': idea['motive'], 'brief': idea['brief'], 'evidence': idea['evidence'],
      if (idea['experience'] is String) 'experience':idea['experience'],
      'interaction': 'unspecified', 'title': '小作品', 'intro': '', 'status': 'queued',
      'attempts': 0, 'updated': at.millisecondsSinceEpoch, 'model': model, 'effort': effort,
      'note': '等待空闲制作', 'draft': '', 'errors': <Object?>[], 'retry_at': 0,
      'agent_step': 0, 'agent_trace': <Object?>[], 'model_turns': 0, 'tool_calls': 0,
      'committed_mutations': 0, 'late_result_dropped': 0, 'preempt': '', 'versions': <String>[]};
  }

  Future<List<Map<String, dynamic>>> shareCandidates(DateTime now) async {
    if (await db.getSetting(CreativeAutonomyPolicy.enabledKey) != '1') return [];
    return CreativeRelease.candidates(await list(includePrivate: true), now,
        ordinarySent: await CreativeRelease.sentToday(await db.database, now));
  }

  Future<CreativeShare?> claimShare(String id, DateTime now, {BrainWorkFence? workFence}) async {
    if (await db.getSetting(CreativeAutonomyPolicy.enabledKey) != '1') return null;
    final work = await get(id);
    if (!CreativeShare.eligible(work, now) ||
        (CreativeRelease.target(work).isEmpty && await CreativeRelease.sentToday(await db.database, now))) return null;
    const settings = [CreativeAutonomyPolicy.enabledKey, CreativeAutonomyPolicy.epochKey];
    // A proactive selection belongs to its original evaluation. Extending it
    // keeps that reset/lease identity all the way into write's transaction.
    final fence = workFence == null
        ? await db.captureBrainWorkFence(settingKeys: settings)
        : await db.extendBrainWorkFence(workFence, settingKeys: settings);
    if (fence == null || fence.expectedSettings[CreativeAutonomyPolicy.enabledKey] != '1') return null;
    // WAIT and failed writing leave it private; don't buy the same decision on every heartbeat.
    final next = {...work, 'share_after': now.add(const Duration(hours: 2)).millisecondsSinceEpoch};
    if (!await write(work, next, fence: fence)) return null;
    return CreativeShare(next, fence.expectedSettings[CreativeAutonomyPolicy.epochKey] ?? '');
  }

  static const requestContract = '深度思考只决定本轮能否接受新的制作或修改委托。'
      '一旦委托已登记，工作 Agent 使用独立工作模型和思考力度持续制作；关闭聊天深度思考、继续普通聊天不会取消制作。'
      '已有任务只能依据下面的实际记录说明进度，不得要求用户重新打开深度思考或重新委托才能继续。'
      '用户明确暂停、删除、配置错误或达到自动恢复上限才可能暂停；原因以记录为准。';

  Future<String> chatContext({String query = '', String userMessageId = '', bool relevantOnly = false}) async {
    final facts = await CreativeFacts(db).prompt(query: query, userMessageId: userMessageId, relevantOnly: relevantOnly);
    return facts.isEmpty ? '' : '$requestContract\n$facts';
  }

  Future<Map<String, Object?>> diagnostics() async {
    final allWorks = await list(includePrivate: true);
    final works = allWorks.where(CreativeAutonomyPolicy.visible);
    final privateCount = allWorks.where(CreativeAutonomyPolicy.usesPrivateSlot).length;
    final frozenCount = allWorks.where((w) => CreativeAutonomyPolicy.autonomous(w) &&
        w['visibility']=='private' && w['status']!='ready' && w['preempt']=='import').length;
    final delivery = <Object?>[];
    final play = <Object?>[];
    for (final work in works.take(20)) {
      final id = work['id'] as String;
      final notice = CreativeContract.decode(await db.getSetting('${CreativeContract.noticePrefix}$id'));
      if (notice.isNotEmpty) delivery.add({'id': id, 'feature': 'creative_completion',
        'execution_id': notice['request_id'], 'trigger_source': 'work_finish',
        'continuation_owner': 'creative_delivery_lease_until', 'usage_lane': 'creative_completion_final',
        'planning_rounds': 0, 'tool_calls': 0, 'committed_mutations': notice['status'] == 'delivered' ? 1 : 0,
        'continuation_requested': notice['status'] == 'pending', 'terminal': notice['status'] != 'pending',
        for (final field in ['status', 'phase', 'attempts', 'failures', 'next_at', 'model_calls', 'provider_failure', 'error', 'preempt', 'late_write'])
          if (notice.containsKey(field)) field: notice[field]});
      final trace = CreativeContract.decode(await db.getSetting('${CreativeContract.playTracePrefix}$id'));
      if (trace.isNotEmpty) play.add({'id': id, 'events': trace['events']});
    }
    bool? restoredSourcesOnly;
    try {
      final inspiration = CreativeContract.decode(await db.getSetting(CreativeAutonomyPolicy.stateKey));
      restoredSourcesOnly = inspiration['suspended'] == true && inspiration['restore_bounded'] == true;
    } on FormatException {
      // Preserve the rest of the diagnostic if this optional JSON is damaged.
    } on TypeError {
      // An older malformed setting can hold a non-object value.
    }
    return {'feature': 'creative_work', 'worker': 'tool_agent_v1',
      'recent_routes': await CreativeRouteLog.recent(db),
      'post_restore_new_sources_only': restoredSourcesOnly,
      'completion_delivery': delivery, 'interaction_events': play,
      'private_imported_paused': frozenCount, 'private_slots_used': privateCount, 'private_slots_limit': CreativeAutonomyPolicy.maxPrivateWorks,
      'autonomy_enabled': await db.getSetting(CreativeAutonomyPolicy.enabledKey) == '1',
      'ui': CreativeContract.decode(await db.getSetting('creative_ui_trace_v1')),
      'continuation_owner': 'creative_worker_lease_until', 'usage_lane': 'creative_build',
      'works': works.take(20).map((work) => {
      'id': work['id'], 'status': work['status'], 'attempts': work['attempts'],
      'execution_id': work['request_id'], 'trigger_source': work['trigger_source'],
      'phase': work['status'], 'planning_rounds': work['model_turns'],
      'tool_calls': work['tool_calls'], 'committed_mutations': work['committed_mutations'],
      'continuation_requested': CreativeContract.active.contains(work['status']),
      'terminal': !CreativeContract.active.contains(work['status']),
      'preempt': work['preempt'], 'late_write': work['late_result_dropped'],
      'agent_step': work['agent_step'], 'retry_at': work['retry_at'],
      'has_draft': (work['draft'] as String? ?? '').isNotEmpty,
      'has_published': (work['current'] as String? ?? '').isNotEmpty,
      'trace': (work['agent_trace'] as List? ?? []).whereType<Map>().map((event) => {
        for (final field in ['at', 'kind', 'code', 'tool', 'ok', 'files', 'finish_reason',
          'content_characters', 'reasoning_characters', 'argument_characters',
          'tool_count', 'elapsed_ms', 'input_tokens', 'output_tokens'])
          if (event.containsKey(field)) field: event[field],
      }).toList(),
    }).toList()};
  }

  Future<void> collectUnusedSources({BrainWorkFence? workFence}) async {
    // Same transaction as the reference scan, so a concurrent publish cannot
    // lose its source. Tombstones fence network completions after deletion.
    final handle = await db.database;
    await handle.transaction((txn) async {
      if (workFence != null && !await workFence.matches(txn)) return;
      if (!await BrainWorkFence.workAllowed(txn)) return;
      final rows = await txn.query('settings', columns: ['key', 'value'],
        where: 'key LIKE ? OR key LIKE ?', whereArgs: [
          '${CreativeContract.metaPrefix}%', '${CreativeContract.playPrefix}%']);
      final versionsByWork = <String, Set<String>>{};
      final draftOwners = <String>{};
      for (final row in rows) {
        final key = row['key'] as String;
        final meta = key.startsWith(CreativeContract.metaPrefix);
        final id = key.substring((meta ? CreativeContract.metaPrefix : CreativeContract.playPrefix).length);
        final data = CreativeContract.decode(row['value'] as String?);
        if (data['status'] == 'deleted') continue;
        final versions = versionsByWork.putIfAbsent(id, () => <String>{});
        for (final field in ['draft', 'current', 'version']) {
          final version = data[field];
          if (version is String && version.isNotEmpty) versions.add(version);
        }
        versions.addAll((data['versions'] as List? ?? []).whereType<String>());
        if (meta && (CreativeContract.active.contains(data['status']) || data['status'] == 'paused')) {
          draftOwners.add(id);
        }
      }
      final keep = versionsByWork.values.expand((versions) => versions).toSet();
      final sources = await txn.query('settings', columns: ['key'], where: 'key LIKE ?',
          whereArgs: ['${CreativeContract.sourcePrefix}%']);
      for (final row in sources) {
        final key = row['key'] as String;
        if (!keep.contains(key.substring(CreativeContract.sourcePrefix.length))) {
          await txn.delete('settings', where: 'key = ?', whereArgs: [key]);
        }
      }
      final owners = await txn.query('settings', columns: ['key', 'value'], where: 'key GLOB ?',
          whereArgs: ['${CreativeIllustration.ownerPrefix}*']);
      final referenced = <String, Set<String>>{};
      for (final row in owners) {
        final key = row['key'] as String;
        final tail = key.substring(CreativeIllustration.ownerPrefix.length);
        final split = tail.lastIndexOf(':');
        final id = split < 0 ? '' : tail.substring(0, split);
        final blob = split < 0 ? '' : tail.substring(split + 1);
        if (id.isNotEmpty && row['value'] == blob) {
          if (draftOwners.contains(id)) continue;
          if (!referenced.containsKey(id)) {
            final ids = referenced[id] = <String>{};
            for (final version in versionsByWork[id] ?? const <String>{}) {
              final source = await BrainWorkFence.value(txn, '${CreativeContract.sourcePrefix}$version');
              ids.addAll(CreativeIllustration.references(source ?? ''));
            }
          }
          if (referenced[id]!.contains(blob)) continue;
        }
        await txn.delete('settings', where: 'key = ?', whereArgs: [key]);
      }
    });
  }
}
