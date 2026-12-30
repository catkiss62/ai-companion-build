import 'dart:convert';
import 'package:crypto/crypto.dart';
import '../ai/background_cost_policy.dart';
import '../ai/first_channel_model.dart';
import '../ai/first_channel_route.dart';
import '../ai/deepseek_client.dart';
import '../ai/model_profile.dart';
import '../database/app_database.dart';
import '../database/brain_work_fence.dart';
import '../storage/secure_config.dart';
import 'dream_contract.dart';
import 'dream_material.dart';
import 'dream_store.dart';
import 'dream_catchup.dart';
import 'dream_review_diagnostic.dart';
import 'dream_review_budget.dart';

typedef DreamReviewer = Future<Map<String, dynamic>?> Function(Map<String, Object?> material);

/// One bounded step per idle heartbeat. Historical reading is private and resumable.
class DreamEngine {
  DreamEngine(this.db, {this.reviewer, SecureConfig? secureConfig, this.clientFactory})
      : secureConfig = secureConfig ?? SecureConfig.instance;
  final AppDatabase db;
  final DreamReviewer? reviewer;
  final SecureConfig secureConfig;
  final DeepSeekClient Function(Future<bool> Function() abort)? clientFactory;
  static const requestBudgetKey = 'nightly_dream_request_budget_v1';
  static const catchupBatchKey = 'nightly_dream_catchup_batch_limit_v1';

  Future<Map<String, dynamic>?> _review(Map<String, Object?> material,
      BrainWorkFence fence, DeepSeekModelProfile reviewModel) async {
    final firstConnection = await secureConfig.readFirstProfile();
    final key = firstConnection.apiKey;
    if (key.isEmpty) throw const DreamReviewMissingApiKey();
    Future<bool> abort() async => !await db.brainWorkFenceCurrent(fence) ||
        !await DreamStore.idle(await db.database, DateTime.now(), manual: true);
    final client = clientFactory?.call(abort) ?? DeepSeekClient(abortWhen: abort);
    try {
      return await client.jsonCompletion(
        apiKey: key, endpoint: firstConnection.endpoint, model: reviewModel,
        thinking: true, effort: ReasoningEffort.high, maxTokens: 12000,
        requestTimeout: const Duration(seconds: 120), usageLane: 'nightly_dream',
        usageExecutionId: 'dream:${material['day']}:${material['phase']}',
        messages: [
          {'role': 'system', 'content': '${DreamContract.instruction}\n${DreamCatchup.instruction(material['phase'].toString())}'},
          {'role': 'user', 'content': jsonEncode(material)},
        ],
      );
    } finally { client.close(); }
  }

  /// Manual skips grace/backoff, never evidence, ownership or request ceilings.
  Future<bool> maybeDream({DateTime? now, bool manual = false}) async {
    final instant = now ?? DateTime.now();
    if (!manual && await BackgroundCostPolicy.deferredUntil(db, instant, config: secureConfig) != null) return false;
    final store = DreamStore(db);
    if (await db.getSetting(DreamStore.enabledKey) == '0' ||
        !await DreamStore.idle(await db.database, instant, manual: manual)) return false;
    final interruptedProcess = DreamContract.decode(await db.getSetting(DreamStore.diagnosticKey))['status'] == 'preparing' &&
        !await db.isLocalLeaseHeld(DreamStore.leaseKey);
    if (!await db.tryAcquireLocalLease(DreamStore.leaseKey, holdFor: const Duration(minutes: 4))) return false;
    try {
      final fence = await db.captureBrainWorkFence(leaseKey: DreamStore.leaseKey,
          settingKeys: [DreamStore.enabledKey, 'conversation_context_reset_at', ...DreamStore.busyLeases]);
      if (fence == null || fence.expectedSettings[DreamStore.enabledKey] == '0') return false;
      var raw = await db.getSetting(DreamStore.stateKey) ?? '';
      final state = DreamContract.decode(raw);
      if (raw.isNotEmpty && (state['schema'] != 1 || state['insights'] is! List)) return false;
      final day = DreamContract.day(instant);
      // Restore a legacy empty pass before attempting work. Failure during the
      // first paid review must not silently lock the rest of this day again.
      if (state['last_success_day'] == day && !state.containsKey('last_quiet_day')) {
        final previous = DreamContract.decode(await db.getSetting(DreamStore.diagnosticKey));
        if (previous['status'] == 'quiet' && previous['phase'] == 'ordinary' &&
            previous['at'] == state['last_completed_at']) {
          state.remove('last_success_day');
          state['last_quiet_day'] = day;
          final migrated = jsonEncode(state);
          if (!await db.setSettingsAtomically({DreamStore.stateKey: migrated},
              workFence: fence, expectedSettings: {DreamStore.stateKey: raw})) return false;
          raw = migrated;
        }
      }
      var catchup = DreamCatchup.read(state);
      if (state.containsKey('catchup') && (catchup == null || !DreamCatchup.valid(catchup))) return false;
      // Partition old and future sources atomically. Moving the ordinary cursor
      // does not claim completion: its entire old range remains in this journal.
      if (catchup == null) {
        final started = await DreamCatchup.start(db, state, instant);
        if (started != null) {
          return await store.commit(next: started, expectedRaw: raw,
              stamp: await DreamStore.messageStamp(await db.database), sources: [],
              fence: fence, now: instant, manual: manual, completed: false,
              diagnostic: {'status': 'catchup_started', 'phase': 'catchup_read',
                'at': instant.millisecondsSinceEpoch, 'has_backlog': true, 'content_included': false});
        }
      }
      var ordinaryDue = DreamContract.string(state['last_success_day']).compareTo(day) < 0;
      if (ordinaryDue && state['last_quiet_day'] == day && state['cursor'] is Map) {
        ordinaryDue = await DreamMaterial.hasUnread(db, state['cursor'] as Map, instant);
      }
      if (!ordinaryDue && catchup == null) return false;
      final lastWeekly = DreamContract.number(state['last_weekly_at']);
      final weekly = lastWeekly == 0 || instant.millisecondsSinceEpoch - lastWeekly >= const Duration(days: 7).inMilliseconds;
      final ordinaryLimit = (int.tryParse(await db.getSetting('nightly_dream_batch_limit_v1') ?? '') ?? 48).clamp(6,48).toInt();
      DreamMaterial? ordinary;
      if (ordinaryDue) ordinary = await DreamMaterial.collect(db, state, instant,
          weekly: catchup == null && weekly, batchLimit: ordinaryLimit, characterLimit: 16000);
      var phase = 'ordinary';
      var batchLimit = ordinaryLimit;
      var working = state;
      late DreamMaterial material;
      if (catchup != null && !(ordinaryDue && (ordinary!.hasNew || ordinary.hasBacklog))) {
        if (catchup['ready'] == true) {
          phase = 'catchup_integrate';
          material = await DreamCatchup.integrationMaterial(db, state, catchup);
        } else {
          phase = 'catchup_read';
          batchLimit = (int.tryParse(await db.getSetting(catchupBatchKey) ?? '') ?? 240).clamp(6,240).toInt();
          working = Map<String, dynamic>.from(catchup['draft'] as Map);
          material = await DreamMaterial.collect(db,
              {...working, 'cursor': catchup['cursor']}, instant, weekly: false,
              batchLimit: batchLimit, characterLimit: 64000,
              upperCursor: Map<String, Object?>.from(catchup['boundary'] as Map));
        }
      } else { material = ordinary!; }
      final attempt = DreamContract.decode(await db.getSetting(DreamStore.attemptKey));
      final sameAttemptDay = attempt['day'] == day;
      final previousAttempts = sameAttemptDay ? DreamContract.number(attempt['count']) : 0;
      final attempts = interruptedProcess ? (previousAttempts - 1).clamp(0, 1000).toInt() : previousAttempts;
      final backingOff = !manual && !interruptedProcess && sameAttemptDay &&
          instant.millisecondsSinceEpoch < DreamContract.number(attempt['retry_at']);
      final usable = await store.usableInsights(working);
      final draftUnchanged = catchup != null &&
          jsonEncode((catchup['draft'] as Map)['insights']) == jsonEncode(catchup['baseline_insights']);
      final weeklyReview = phase == 'ordinary' && catchup == null && weekly;
      final liveIds = usable.map((i) => i['id']).toSet();
      final stale = DreamContract.records(working['insights'])
          .where((i) => !liveIds.contains(i['id']) && !DreamStore.scopedEvidence(i)).toList();
      final staleInsights = phase == 'ordinary'
          ? stale.map((i) => i['id']).toSet() : const <Object?>{};
      final repairFingerprint = sha256.convert(utf8.encode(jsonEncode([
        staleInsights.toList()..sort((a,b) => a.toString().compareTo(b.toString())),
        for (final s in material.sources) [s.id,s.fingerprint],
      ]))).toString();
      final pendingRepair = staleInsights.isNotEmpty && working['repair_examined'] != repairFingerprint;
      final needsReview = phase == 'catchup_integrate' ? !draftUnchanged && material.sources.isNotEmpty :
          material.hasNew || (phase == 'ordinary' && (weeklyReview || pendingRepair) && material.sources.isNotEmpty);
      final diagnostic = <String, Object?>{
        'content_included': false,
        'at': instant.millisecondsSinceEpoch, 'weekly': weeklyReview,
        'phase': phase, 'source_count': material.sources.length, 'batch_limit': batchLimit,
        'has_backlog': catchup != null || material.hasBacklog, 'bootstrap': material.bootstrap,
        'recovered_after_process_interruption': interruptedProcess,
      };
      Future<void> preempted(String reason) async {
        final diagnosticFence = BrainWorkFence(identity: fence.identity,
            leaseKey: fence.leaseKey, leaseToken: fence.leaseToken);
        await db.setSettingsAtomically({
          DreamStore.attemptKey: jsonEncode({...attempt, 'day': day, 'count': attempts, 'status':'preempted_by_activity',
            'retry_at': instant.add(const Duration(minutes: 2)).millisecondsSinceEpoch}),
          DreamStore.diagnosticKey: jsonEncode({...diagnostic, 'status': reason}),
        }, workFence: diagnosticFence, expectedSettings: {DreamStore.stateKey: raw});
      }
      Map<String, dynamic>? payload = {'changes': <Object?>[]};
      Map<String, Object?>? requestAttempt;
      Map<String,List<String>>? excerptsSent;
      final historySources = <String, DreamSource>{};
      if (needsReview) {
        final rules = (await db.listRuleLayers()).where((r) => r.key == '04_memory_rules');
        final current = {for (final i in usable) i['id']: {...i}};
        final history = DreamContract.records(working['history']);
        final recent = history.where((i) => !DreamStore.scopedEvidence(i)).take(8).toSet();
        // An upsert stores its reason twice. Keep it only if both sides of
        // that exact revision are verifiable, even after history rolls over
        // or a private catch-up starts without the original history.
        final linked = {
          for (final row in history)
            if (row['superseded_at'] != null && row['revision_reason'] != null &&
                DreamContract.number(row['revision']) + 1 == current[row['id']]?['revision'] &&
                current[row['id']]?['reason'] == row['revision_reason']) row,
        };
        final toCheck = {...recent, ...linked};
        final linkedReasons = <Object?>{};
        Iterable<String> historyIds(Map<String, dynamic> row) sync* {
          for (final key in ['evidence', 'revision_evidence']) {
            for (final ref in DreamContract.records(row[key])) {
              yield DreamContract.string(ref['id']);
            }
          }
        }
        final originals = await DreamStore.originals(await db.database, toCheck.expand(historyIds));
        final revisions = <Map<String, dynamic>>[];
        for (final row in toCheck) {
          if (DreamStore.scopedEvidence(row) ||
              !DreamStore.evidenceAvailable(row['evidence'], originals) ||
              !DreamStore.evidenceAvailable(row['revision_evidence'], originals) ||
              historyIds(row).any((id) => originals[id]!.valley)) continue;
          if (linked.contains(row)) linkedReasons.add(row['id']);
          for (final id in historyIds(row)) {
            historySources[id] = originals[id]!;
          }
          if (!recent.contains(row)) continue;
          revisions.add({
            for (final k in ['id','revision','stance','understanding','choice','revision_reason']) k:row[k],
          });
        }
        for (final active in current.values) {
          if (DreamContract.number(active['revision']) > 1 && !linkedReasons.contains(active['id'])) {
            active.remove('reason');
          }
        }
        // An old paraphrase can reveal just as much as the original quote.
        if(material.backgroundGuard!=null && !await material.backgroundGuard!(await db.database)){
          await preempted('discussion_changed_before_review');
          return false;
        }
        final input = <String, Object?>{
          if (staleInsights.isNotEmpty) 'recheck_existing': staleInsights.toList(),
          'day': day, 'phase': phase, 'weekly': weeklyReview,
          'sources': material.sources.map((s) => s.toJson()).toList(),
          'current': [
            for (final i in current.values) {
              ...i, 'originals_available': true,
              'evidence': DreamContract.records(i['evidence']).where((ref) => material.sources.any(
                  (s) => s.id == ref['id'] && s.fingerprint == ref['fingerprint'])).toList(),
            },
            // Keep the abstract meaning for a possible independent repair,
            // never an old reason, quote or arbitrary historical field.
            for (final i in stale) {
              for (final k in ['id','revision','domain','stance','understanding','choice','uncertainty']) k:i[k],
              'originals_available': false, 'evidence': <Object?>[],
            },
          ],
          'recent_revisions': revisions,
          'background': material.background,
          'memory_policy_context': rules.isEmpty ? '' : DreamStore.clip(rules.first.content, 3000),
          'bootstrap_recent_sample': material.bootstrap,
          'unprocessed_material_remains': material.hasBacklog,
        };
        final reviewModel = await FirstChannelModel.read(db);
        diagnostic['model'] = reviewModel.apiName;
        var inputText = jsonEncode(input);
        final budgetChars = 180000 - DreamContract.instruction.length -
            DreamCatchup.instruction(phase).length - 1;
        if (inputText.length > budgetChars ||
            (phase == 'catchup_integrate' && inputText.length > 155000)) {
          excerptsSent = DreamReviewBudget.compact(
            input: input, sources: material.sources, budget: budgetChars,
            insights: [
              ...DreamContract.records(input['current']),
              if (phase == 'catchup_integrate')
                ...DreamContract.records((catchup!['draft'] as Map)['insights']),
              if (phase == 'catchup_integrate')
                for (final group in material.background)
                  ...DreamContract.records(group['retirements']),
            ],
          );
          inputText = jsonEncode(input);
          diagnostic['historical_excerpts'] = true;
        }
        // Includes existing evidence and background, not just new chat text.
        if (inputText.length > budgetChars) {
          await db.setSettingsAtomically({
            phase == 'catchup_read' ? catchupBatchKey : 'nightly_dream_batch_limit_v1': '${(batchLimit ~/ 2).clamp(6,240)}',
            DreamStore.diagnosticKey: jsonEncode({...diagnostic, 'status': 'input_limit', 'failure_category': 'input_limit'}),
          }, workFence: fence, expectedSettings: {DreamStore.stateKey: raw});
          return false;
        }
        final budget = DreamContract.decode(await db.getSetting(requestBudgetKey));
        final paid = budget['day'] == day ? DreamContract.number(budget['requests']) : 0;
        final key = reviewer == null ? (await secureConfig.readApiKey())?.trim() ?? '' : 'injected';
        if (key.isEmpty) {
          if (backingOff) return false;
          await db.setSettingsAtomically({
            DreamStore.attemptKey: jsonEncode({'day': day, 'count': attempts + 1,
              'retry_at': instant.add(Duration(minutes: 30 * (1 << attempts.clamp(0, 3).toInt()))).millisecondsSinceEpoch}),
            DreamStore.diagnosticKey: jsonEncode({...diagnostic,
              'status': 'unavailable', 'failure_category': 'missing_api_key'})},
            workFence: fence, expectedSettings: {DreamStore.stateKey: raw});
          return false;
        }
        // Configuration repair must immediately unlock a previously failed input.
        // Only the one-way digest is persisted, never credentials or prompt text.
        final plan = reviewer == null ? await FirstChannelPlan.read(secureConfig) : const FirstChannelPlan();
        final config = reviewer == null ? '${await secureConfig.readEndpoint()}|$key'
            '${plan.active ? '|${plan.fingerprint}' : ''}' : key;
        final hash = sha256.convert(utf8.encode('${reviewModel.apiName}|$config|$inputText')).toString();
        final sameFailures = sameAttemptDay && attempt['input_hash'] == hash ? DreamContract.number(attempt['same_failures']) : 0;
        if (backingOff && (attempt['input_hash'] == hash || attempt['status'] == 'preempted_by_activity')) return false;
        if (paid >= 24 || sameFailures >= 3) {
          await db.setSettingsAtomically({DreamStore.diagnosticKey: jsonEncode({...diagnostic,
            'status': paid >= 24 ? 'request_budget_paused' : 'repeated_failure_paused'})},
            workFence: fence, expectedSettings: {DreamStore.stateKey: raw});
          return false;
        }
        requestAttempt = {'day': day, 'count': attempts + 1, 'input_hash': hash, 'same_failures': sameFailures,
          'retry_at': instant.add(Duration(minutes: 30 * (1 << attempts.clamp(0, 3).toInt()))).millisecondsSinceEpoch};
        if (!await db.setSettingsAtomically({
          DreamStore.attemptKey: jsonEncode(requestAttempt),
          requestBudgetKey: jsonEncode({'day': day, 'requests': paid + 1}),
          DreamStore.diagnosticKey: jsonEncode({...diagnostic, 'status': 'preparing'}),
        }, expectedSettings: {DreamStore.stateKey: raw}, workFence: fence)) return false;
        try {
          payload = await BackgroundCostPolicy.deferrable<Map<String, dynamic>?>(db,
            () => reviewer == null ? _review(input, fence, reviewModel) : reviewer!(input),
            enabled: !manual);
        } on BackgroundCostDeferred catch (deferred) {
          await db.setSettingsAtomically({
            DreamStore.attemptKey: jsonEncode({...requestAttempt, 'count': attempts,
              'status':'offpeak_deferred', 'retry_at': deferred.until.millisecondsSinceEpoch}),
            requestBudgetKey: jsonEncode(budget),
            DreamStore.diagnosticKey: jsonEncode({...diagnostic, 'status': 'offpeak_deferred'}),
          }, expectedSettings: {DreamStore.stateKey: raw, DreamStore.attemptKey: jsonEncode(requestAttempt),
            requestBudgetKey: jsonEncode({'day': day, 'requests': paid + 1})}, workFence: fence);
          return false;
        } catch (error) { diagnostic.addAll(DreamReviewDiagnostic.failure(error)); payload = null; }
      }
      if (!await db.brainWorkFenceCurrent(fence) ||
          !await DreamStore.idle(await db.database, DateTime.now(), manual: true)) {
        await preempted('preempted_by_activity'); return false;
      }
      // Integration has one overall mutation budget, not two changes per old batch.
      final tooMany = phase == 'catchup_integrate' && payload?['changes'] is List && (payload!['changes'] as List).length > 2;
      final outsideExcerpt = excerptsSent != null &&
          !DreamReviewBudget.permits(excerptsSent, payload);
      final proposed = tooMany || outsideExcerpt ? null : DreamContract.apply(payload: payload, state: working,
          sources: material.sources, now: instant);
      if (proposed == null) {
        await db.setSettingsAtomically({
          if (diagnostic['failure_category'] == 'output_limit')
            phase == 'catchup_read' ? catchupBatchKey : 'nightly_dream_batch_limit_v1': '${(batchLimit ~/ 2).clamp(6,240)}',
          if (requestAttempt != null) DreamStore.attemptKey: jsonEncode({...requestAttempt,
            'same_failures': payload != null ||
                const {'output_limit', 'invalid_json', 'invalid_evidence'}.contains(diagnostic['failure_category'])
                ? DreamContract.number(requestAttempt['same_failures']) + 1 : 0}),
          DreamStore.diagnosticKey: jsonEncode({...diagnostic,
            'status': payload == null ? 'unavailable' : 'invalid_evidence',
            if (payload == null && !diagnostic.containsKey('failure_category')) 'failure_category': 'unavailable'}),
        }, workFence: fence, expectedSettings: {DreamStore.stateKey: raw});
        return false;
      }
      late Map<String, dynamic> next;
      if (phase == 'catchup_read') {
        final pending = DreamCatchup.retirements(catchup!, proposed);
        next = {...state, 'catchup': {...catchup, 'cursor': material.cursor, 'draft': proposed,
          'pending_retirements': pending,
          'batches': DreamContract.number(catchup['batches']) + 1, 'ready': !material.hasBacklog}};
      } else {
        next = proposed;
        if (phase == 'catchup_integrate') {
          next.remove('catchup');
          next['last_catchup'] = {'completed_at': instant.millisecondsSinceEpoch,
            'batches': catchup!['batches'], 'before_insights': catchup['baseline_insights']};
          diagnostic['has_backlog'] = false;
        } else { next['cursor'] = material.cursor; }
        if (phase == 'ordinary') {
          next['evidence_policy'] = 2;
          if (pendingRepair && needsReview) next['repair_examined'] = repairFingerprint;
          if (needsReview) {
            next['last_success_day'] = day;
            next.remove('last_quiet_day');
          } else if (!material.hasBacklog) {
            next['last_quiet_day'] = day;
          }
        }
        if (needsReview) next['last_reviewed_at'] = instant.millisecondsSinceEpoch;
        next['last_completed_at'] = instant.millisecondsSinceEpoch;
        next['last_weekly_at'] = weeklyReview && needsReview ? instant.millisecondsSinceEpoch : lastWeekly;
      }
      final changed = phase == 'catchup_read' ? 0 :
          DreamContract.records(next['insights']).where((i) => i['updated_at'] == instant.millisecondsSinceEpoch).length +
          DreamContract.records(next['history']).where((i) => i['retired_at'] == instant.millisecondsSinceEpoch).length;
      final committed = await store.commit(next: next, expectedRaw: raw, stamp: material.stamp,
          backgroundGuard:material.backgroundGuard,
          sources: [...material.sources, ...historySources.values], fence: fence, now: instant, manual: manual,
          completed: phase != 'catchup_read', diagnostic: {...diagnostic,
            'status': phase == 'catchup_read' ? 'catchup_read' : needsReview ? 'completed' : 'quiet', 'changed_count': changed});
      if (!committed) await preempted('evidence_changed_before_commit');
      return committed;
    } catch (_) { return false; }
    finally { await db.releaseLocalLease(DreamStore.leaseKey); }
  }
}
