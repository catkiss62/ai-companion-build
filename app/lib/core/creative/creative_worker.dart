import '../ai/background_cost_policy.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/services.dart';
import '../agent/agent_native_tool_accumulator.dart';
import '../ai/chat_api_provider.dart';
import '../ai/deepseek_client.dart';
import '../ai/first_channel_route.dart';
import '../ai/model_profile.dart';
import '../database/app_database.dart';
import '../database/brain_work_fence.dart';
import '../diagnostics/model_usage_telemetry.dart';
import '../storage/secure_config.dart';
import '../storage/message_attachment_storage.dart';
import '../storage/generated_image_library.dart';
import '../storage/shared_media_lock.dart';
import '../illustration/illustration_client.dart';
import '../illustration/illustration_planner.dart';
import '../illustration/illustration_prompt.dart';
import 'creative_contract.dart';
import 'creative_illustration.dart';
import 'creative_autonomy_policy.dart';
import 'creative_delivery.dart';
import 'creative_model_binding.dart';
import 'creative_recheck.dart';
import 'creative_release.dart';
import 'creative_route_log.dart';
import 'creative_store.dart';
import 'creative_workspace.dart';
import 'creative_preview_proof.dart';
import 'creative_visual_review.dart';

class CreativeWorker {
  CreativeWorker(this.db, {this.clientFactory, DateTime Function()? now, this.triggerSource = 'direct',CreativeVisualReview? visualReview, IllustrationClient? illustrationClient})
      : now = now ?? DateTime.now,visualReview=visualReview??CreativeVisualReview(),
        illustrationClient=illustrationClient??IllustrationClient();
  final CreativeVisualReview visualReview;
  final IllustrationClient illustrationClient;
  final DeepSeekClient Function(Future<bool> Function() abort)? clientFactory;
  final DateTime Function() now;
  final String triggerSource;
  final AppDatabase db;
  static const lease = 'creative_worker_lease_until';
  static const preview = MethodChannel('ai_companion/creative_preview');
  static const maxModelTurns = 24;
  static const maxFailures = 6;

  static Timer startPolling(AppDatabase db, {String triggerSource = 'foreground_poll'}) {
    var running = false;
    var delivering = false;
    final worker = CreativeWorker(db, triggerSource: triggerSource);
    final delivery = CreativeDelivery(db);
    final workPoll = CreativeQueuePoll();
    final noticePoll = CreativeQueuePoll();
    final recovery = triggerSource == 'foreground_poll' ? CreativeRecheck(db) : null;
    var maintaining = false;
    var workKeysRetired = false;
    DateTime? lastMaintenance;
    DateTime? lastSweep;
    Future<void> maintain() async {
      if (maintaining) return;
      final at = DateTime.now();
      if (lastMaintenance != null && at.difference(lastMaintenance!).abs() < const Duration(minutes: 1)) return;
      maintaining = true;
      lastMaintenance = at;
      try {
        if (!await db.brainWorkAllowed()) return;
        if (!workKeysRetired) {
          try {
            final sql = await db.database;
            final jobs = await sql.query('settings', columns: ['value'],
                where: 'key GLOB ? AND instr(value, ?) > 0',
                whereArgs: ['${CreativeContract.metaPrefix}*', '"api_profile_id"']);
            final ids = <String>{};
            for (final row in jobs) {
              final value = row['value'];
              if (value is! String) continue;
              try {
                final record = jsonDecode(value);
                if (record is Map && record['api_profile_id'] is String) {
                  ids.add(record['api_profile_id'] as String);
                }
              } on FormatException {
                // A damaged job cannot authorize reading any other credential.
              }
            }
            if (!await db.brainWorkAllowed()) return;
            await SecureConfig.instance.retireWorkCredentials(profileIds: ids);
            workKeysRetired = true;
          } catch (_) {
            // A locked keystore postpones cleanup only. The old route is gone.
          }
        }
        final sql = await db.database;
        if (at.hour >= 22) await delivery.deliverGift();
        if (lastSweep == null || at.difference(lastSweep!).abs() >= const Duration(minutes: 15) ||
            CreativeRelease.day(lastSweep!) != CreativeRelease.day(at)) {
          await CreativeRelease.shelveExpired(sql, at);
          lastSweep = at;
          await recovery?.resumeInterrupted();
        }
      } catch (_) {
        // The next poll retries a locked restore or unavailable platform.
      } finally {
        maintaining = false;
      }
    }

    unawaited(maintain());
    return Timer.periodic(const Duration(seconds: 5), (_) {
      unawaited(maintain());
      if (!running) {
        running = true;
        unawaited(() async { try { await worker.runOnce(poll: workPoll); } catch (_) {} finally { running = false; } }());
      }
      if (!delivering) {
        delivering = true;
        unawaited(() async { try { await delivery.runOnce(poll: noticePoll); } catch (_) {} finally { delivering = false; } }());
      }
    });
  }

  /// One model turn plus its durable tools. Chat has its own client and lease;
  /// an ordinary message neither cancels nor restarts this authorized work.
  Future<void> runOnce({CreativeQueuePoll? poll}) async {
    if (poll != null && !poll.begin(now())) return;
    if (!await db.brainWorkAllowed()) return;
    final store = CreativeStore(db);
    final active = await store.list(pendingOnly: true, includePrivate: true);
    if (active.isEmpty) { poll?.markEmpty(now()); return; }
    final candidates = active.reversed.where(
        (w) => (w['retry_at'] as num? ?? 0) <= now().millisecondsSinceEpoch).toList();
    if (candidates.isEmpty) return;
    final autonomousIdle = await CreativeAutonomyPolicy.idle(await db.database, now());
    candidates.removeWhere((w) => CreativeAutonomyPolicy.autonomous(w) && !autonomousIdle);
    // Private work has no promised publication time. Keep its checkpoints and
    // pending tool receipts intact; commissions remain immediately runnable.
    for (final candidate in candidates.toList()) {
      if (!CreativeAutonomyPolicy.autonomous(candidate)) continue;
      final saved = CreativeContract.decode(await db.getSetting(
          CreativeWorkspace.key(candidate['id'] as String)));
      if (CreativeWorkspace.hasPendingTools(saved, candidate['request_id'])) continue;
      final profile = candidate['api_profile_id'];
      if (profile is! String || profile.isEmpty) continue;
      final connection = await SecureConfig.instance.workConnection(profileId: profile);
      if (connection != null && await BackgroundCostPolicy.deferredUntil(db, now(),
          role: (await CreativeModelBinding.resolve(db, candidate,
              profileId: connection.id)).role,
          endpoint: connection.endpoint, model: candidate['model'] as String?) != null) {
        candidates.remove(candidate);
      }
    }
    candidates.sort((a, b) => (CreativeAutonomyPolicy.autonomous(a) ? 1 : 0).compareTo(CreativeAutonomyPolicy.autonomous(b) ? 1 : 0));
    if (candidates.isEmpty ||
        !await db.tryAcquireLocalLease(lease, holdFor: const Duration(seconds: 90))) return;
    DeepSeekClient? client;
    var renewing = false;
    final heartbeat = Timer.periodic(const Duration(seconds: 25), (_) async {
      if (renewing) return;
      renewing = true;
      try {
        if (!await db.renewLocalLease(lease, holdFor: const Duration(seconds: 90))) client?.close();
      } catch (_) { client?.close(); } finally { renewing = false; }
    });
    try {
      var work = await store.get(candidates.first['id'] as String);
      // A competing runner may have parked this work before we got the lease.
      if (!CreativeContract.active.contains(work['status']) ||
          (work['retry_at'] as num? ?? 0) > now().millisecondsSinceEpoch) return;
      final captured = await db.captureBrainWorkFence(leaseKey: lease, settingKeys: [
        if (CreativeAutonomyPolicy.autonomous(work)) ...[CreativeAutonomyPolicy.enabledKey, CreativeAutonomyPolicy.epochKey]]);
      if (captured == null) return;
      final fence = CreativeAutonomyPolicy.autonomous(work)
          ? CreativeAutonomyFence(captured, now) : captured;
      final id = work['id'] as String;
      var agent = CreativeContract.decode(await db.getSetting(CreativeWorkspace.key(id)));
      Future<bool> current() async => await db.brainWorkFenceCurrent(fence) &&
          jsonEncode(await store.get(id)) == jsonEncode(work) &&
          (!CreativeAutonomyPolicy.autonomous(work) || await CreativeAutonomyPolicy.idle(await db.database, now(), grace: false));
      Future<void> checkpoint(Map<String, dynamic> patch,
          {Map<String, String> extra = const {}, BrainWorkFence? effectFence,
          CreativeAlbumImage? albumImage}) async {
        if (!await current()) throw const BrainWorkInvalidated();
        CreativeWorkspace.validate(agent, id);
        final after = {...work, ...patch,
          'trigger_source': triggerSource,
          'agent_step': (work['agent_step'] as num? ?? 0).toInt() + 1};
        if (!await store.write(work, after, fence: effectFence ?? fence, albumImage: albumImage, extra: {
          ...extra, CreativeWorkspace.key(id): jsonEncode(agent),
        })) throw const BrainWorkInvalidated();
        work = after;
      }
      Future<void> recordRejectedResult() async {
        // Record a rejected late result only within the same state generation
        // and commission. Never write a breadcrumb into an imported/new task.
        if (!await db.brainWorkFenceCurrent(fence)) return;
        final latest = await store.get(id);
        if (latest['request_id'] != work['request_id']) return;
        await store.write(latest, {...latest,
          'late_result_dropped': (latest['late_result_dropped'] as num? ?? 0).toInt() + 1}, fence: fence);
      }
      void feedback(Map<String, Object?> receipt) {
        agent['feedback'] = [...(agent['feedback'] as List? ?? []), receipt]
            .reversed.take(8).toList().reversed.toList();
      }
      List<Object?> traces(Map<String, Object?> event) =>
          [...(work['agent_trace'] as List? ?? []), {'at': now().millisecondsSinceEpoch, ...event}]
              .reversed.take(16).toList().reversed.toList();
      var finishReason = '';
      var contentCharacters = 0;
      var reasoningCharacters = 0;
      var argumentCharacters = 0;
      DeepSeekUsageEvent? usage;
      final watch = Stopwatch()..start();
      try {
        if (agent.isEmpty || agent['request_id'] != work['request_id']) {
          final source = (work['draft'] as String? ?? '').isNotEmpty ? work['draft'] : work['current'];
          final html = source is String && source.isNotEmpty
              ? await db.getSetting('${CreativeContract.sourcePrefix}$source') ?? '' : '';
          agent = CreativeWorkspace.create(id, work['request_id'] as String, html: html);
          final original = await store.originalRequest(work);
          await checkpoint({'original_request': original, 'agent_version': 1,
            'status': 'queued', 'note': html.isEmpty ? '正在构思作品' : '从已保存的作品继续制作'});
        }
        CreativeWorkspace.validate(agent, id);
        if ((agent['pending'] as List).isEmpty) {
          final attempts = (work['attempts'] as num? ?? 0).toInt();
          if (attempts >= maxModelTurns) {
            await checkpoint({'status': 'paused', 'note': _savedNote(agent, '本次制作已到自动运行上限'), 'retry_at': 0});
            return;
          }
          final secure = SecureConfig.instance;
          final rawProfile = work['api_profile_id'];
          final profile = rawProfile is String ? rawProfile : '';
          // Only after all recorded tool calls have drained, replace a verified
          // retired binding in the same fenced checkpoint as the workspace.
          // Never hand another account a stale follow-mode or unverified job.
          final first = profile.isEmpty ? null : await secure.workConnection(profileId: profile);
          final retired = first == null && profile.isNotEmpty &&
              await secure.retiredIndependentWork(profile);
          final connection = retired ? await secure.workConnection() : first;
          if (connection == null) {
            await checkpoint({'status': 'paused', 'preempt': 'subscription_config',
              'note': '请检查第一通道与作品模型，保存后手动继续制作', 'retry_at': 0});
            return;
          }
          if (retired) {
            final savedModel = (await db.getSetting('creative_work_model'))?.trim() ?? '';
            final model = savedModel.isEmpty ? 'deepseek-flash' : savedModel;
            final savedEffort = (await db.getSetting('creative_work_effort'))?.trim() ?? '';
            final fields = (await CreativeModelBinding.capture()).fields(model);
            if (fields['api_profile_id'] != connection.id) {
              await checkpoint({'status': 'paused', 'preempt': 'subscription_config',
                'note': '第一通道配置已变化，请确认后手动继续制作', 'retry_at': 0});
              return;
            }
            await checkpoint({...fields, 'model': model,
              'effort': savedEffort.isEmpty ? 'max' : savedEffort,
              'work_rebound': true});
            if (!await current()) return;
          }
          final apiKey = connection.apiKey;
          final workEndpoint = connection.endpoint;
          final route = await CreativeModelBinding.resolve(db, work,
              profileId: connection.id);
          if (CreativeAutonomyPolicy.autonomous(work) &&
              await BackgroundCostPolicy.deferredUntil(db, now(), endpoint: workEndpoint,
                  role: route.role,
                  model: work['model'] as String?) != null) return;
          final beforeRequest = work;
          final session = FirstChannelSession(
            expectedPlanFingerprint: route.fingerprint,
            expectedWorkProfile: connection.id,
            onAttempt: () { usage = null; },
          );
          if (agent['request_inflight'] == true) {
            agent['recovery'] = '上次请求没有完整返回，未执行其不完整工具。请从现有文件继续，不要重写已完成的部分。';
          }
          // compact() can replace the entire history. Keep its original receipts
          // until a request actually produces output.
          final savedAgent = {...agent, 'request_inflight': false};
          CreativeWorkspace.compact(agent);
          agent['request_inflight'] = true;
          await checkpoint({'status': 'building', 'attempts': attempts + 1,
            if (beforeRequest.containsKey('plan_waits')) 'plan_waits': 0,
            if (beforeRequest.containsKey('plan_rejections')) 'plan_rejections': 0,
            'model_turns': (work['model_turns'] as num? ?? 0).toInt() + 1,
            'note': CreativeWorkspace.files(agent).isEmpty ? '正在构思和制作' : '正在继续制作与检查', 'retry_at': 0});
          client = clientFactory?.call(() async => !await current()) ?? DeepSeekClient(
            abortWhen: () async => !await current(),
            onUsage: (event) async {
              usage = event;
              if (await db.brainWorkFenceCurrent(fence)) await ModelUsageTelemetry.record(db, event);
            });
          final imageTool = await db.getSetting(CreativeIllustration.enabledKey) == '1' &&
              (await SecureConfig.instance.readIllustration()).active &&
              agent['illustration'] == null;
          final content = StringBuffer();
          final reasoning = StringBuffer();
          final calls = AgentNativeToolCallAccumulator();
          Future<void> collect() async {
            await for (final delta in client!.streamChat(
              apiKey: apiKey, endpoint: workEndpoint,
              requestProvider: ChatApiProvider.deepSeek,
              firstChannelRole: route.role, firstChannelSession: session,
              model: DeepSeekModelProfile.fromApiName(work['model'] as String?),
              effort: ReasoningEffort.fromApiName(work['effort'] as String?),
              thinking: true, maxTokens: agent['larger_output'] == true ? 128000 : 64000,
              requestTimeout: const Duration(seconds: 180),
              usageLane: 'creative_build', usageExecutionId: '$id:${work['agent_step']}',
              messages: CreativeWorkspace.messages(agent, work, imageTool: imageTool),
              tools: [...CreativeWorkspace.tools, if (imageTool) CreativeWorkspace.imageTool],
            )) {
              content.write(delta.content); reasoning.write(delta.reasoning);
              calls.addAll(delta.toolCallDeltas);
              contentCharacters += delta.content.length;
              reasoningCharacters += delta.reasoning.length;
              for (final call in delta.toolCallDeltas) { argumentCharacters += call.argumentsFragment.length; }
              if (delta.finishReason != null) finishReason = delta.finishReason!;
              if (contentCharacters + reasoningCharacters + argumentCharacters > 350000 || calls.length > 8) {
                throw const _CreativeResponseError('response_too_large');
              }
            }
          }
          Future<void> park(String note, DateTime? retry, {int? waits, int? rejections}) async {
            // No output was accepted. Restore the pre-request counters and
            // workspace atomically. Stop, delete and restore still win.
            if (!await current()) throw const BrainWorkInvalidated();
            if (!await store.write(work, {
              ...beforeRequest, 'status': retry == null ? 'paused' : 'queued',
              'retry_at': retry?.millisecondsSinceEpoch ?? 0, 'note': note,
              if (retry == null) 'preempt': 'subscription_config',
              if (waits != null) 'plan_waits': waits,
              if (rejections != null) 'plan_rejections': rejections,
            }, fence: fence, extra: {CreativeWorkspace.key(id): jsonEncode(savedAgent)})) {
              throw const BrainWorkInvalidated();
            }
          }
          try {
            await BackgroundCostPolicy.deferrable(db,
              () => collect().timeout(const Duration(minutes: 4)),
              enabled: CreativeAutonomyPolicy.autonomous(work));
          } on CreativePlanBlocked catch (blocked) {
            // Never roll back a partial model turn or replay its tools.
            if (contentCharacters != 0 || reasoningCharacters != 0 ||
                !calls.isEmpty || finishReason.isNotEmpty) rethrow;
            final previous = (beforeRequest['plan_waits'] as num? ?? 0).clamp(0, 4).toInt();
            final delay = blocked.retryAfter * (1 << previous);
            const cap = Duration(minutes: 5);
            final limit = blocked.retryAfter > cap ? blocked.retryAfter : cap;
            final bounded = delay > limit ? limit : delay;
            final rejections = blocked.unknownResponse
                ? (beforeRequest['plan_rejections'] as num? ?? 0).toInt() + 1 : 0;
            final pause = blocked.pause || rejections >= maxFailures;
            if (pause) session.routeDecision = 'paused';
            final action = pause ? '请检查订阅和作品模型配置后手动继续制作' : '稍后自动重试';
            await park(_savedNote(savedAgent, '${blocked.reason}，$action'),
              pause ? null : now().add(bounded),
              waits: pause ? 0 : previous + 1, rejections: pause ? 0 : rejections);
            return;
          } on BackgroundCostDeferred catch (deferred) {
            await park('等待低峰时段继续制作', deferred.until);
            return;
          } finally {
            await CreativeRouteLog.record(db, lane: 'creative_build', session: session,
              usage: usage, work: work, fence: fence,
              automaticRetry: (beforeRequest['plan_waits'] as num? ?? 0) > 0);
          }
          if (!await current()) throw const BrainWorkInvalidated();
          agent['request_inflight'] = false;
          if (finishReason == 'length') {
            agent['larger_output'] = true;
            throw const _CreativeResponseError('length');
          }
          if (finishReason != 'tool_calls' || calls.isEmpty) {
            throw _CreativeResponseError(finishReason.isEmpty ? 'incomplete_stream' : 'missing_tool_calls');
          }
          final built = calls.build(limit: 8);
          if (built.map((c) => c.id).toSet().length != built.length) {
            throw const _CreativeResponseError('duplicate_tool_id');
          }
          agent['history'] = [...(agent['history'] as List), {
            'role': 'assistant', 'content': content.toString(),
            'reasoning_content': reasoning.toString(),
            'tool_calls': built.map((c) => c.toAssistantMap()).toList(),
          }];
          agent['pending'] = built.map((c) => {
            'id': c.id, 'name': c.name, 'arguments': c.arguments,
          }).toList();
          agent['next_tool'] = 0;
          agent['recovery'] = '';
          // Receipt before effects: after a process loss the tools below resume
          // without requesting this already completed model turn again.
          await checkpoint({'agent_trace': traces({
            'kind': 'model', 'finish_reason': finishReason,
            'actual_model': session.modelName ?? work['model'],
            'used_plan': session.usedPlan,
            'content_characters': contentCharacters, 'reasoning_characters': reasoningCharacters,
            'argument_characters': argumentCharacters, 'tool_count': built.length,
            'elapsed_ms': watch.elapsedMilliseconds,
            if (usage != null) 'input_tokens': usage!.inputTokens,
            if (usage != null) 'output_tokens': usage!.outputTokens,
          })});
        }

        final pending = List<Map<String, dynamic>>.from(
            (agent['pending'] as List).map((e) => Map<String, dynamic>.from(e as Map)));
        for (var i = agent['next_tool'] as int; i < pending.length; i++) {
          if (!await current()) throw const BrainWorkInvalidated();
          final call = pending[i];
          final name = call['name'] as String;
          final snapshot = jsonEncode(agent);
          Map<String, Object?> result;
          var patch = <String, dynamic>{'status': 'building', 'note': '正在继续制作'};
          var extra = <String, String>{};
          var published = false;
          CreativeAlbumImage? albumImage;
          try {
            final args = CreativeContract.decode(call['arguments'] as String);
            switch (name) {
              case 'work_plan':
                if (args['title'] is! String || (args['title'] as String).trim().isEmpty ||
                    args['plan'] is! String || args['intro'] is! String ||
                    !{'companion', 'local'}.contains(args['interaction'])) {
                  throw const FormatException('计划需要 title、intro、plan 和 interaction(companion/local)');
                }
                if (work['interaction'] == 'companion' && args['interaction'] != 'companion') {
                  throw const FormatException('委托要求伴侣实际参与，不能改成本地随机对手');
                }
                final milestone = CreativePreviewProof.milestone(args['milestone']);
                agent['plan'] = {'plan': CreativeContract.clip(args['plan'], 2400), 'interaction': args['interaction'],
                  if (milestone != null) 'milestone': milestone,
                  'title': CreativeContract.clip(args['title'], 60), 'intro': CreativeContract.clip(args['intro'], 180)};
                agent['verification'] = <String, Object?>{};
                // A playable current version keeps its own published metadata
                // until the replacement passes preview and is committed.
                if ((work['current'] as String? ?? '').isEmpty) {
                  patch.addAll({'title': agent['plan']['title'], 'intro': agent['plan']['intro']});
                }
                patch['note'] = '正在实现作品构思';
                result = {'ok': true, 'saved_plan': agent['plan']};
              case 'work_read':
                result = {'ok': true, ...CreativeWorkspace.read(agent, args)};
              case 'work_write':
              case 'work_patch':
                result = {'ok': true, ...CreativeWorkspace.edit(agent, args, patch: name == 'work_patch')};
                patch['note'] = name == 'work_patch' ? '正在修改作品细节' : '正在编写作品';
                if ((CreativeWorkspace.files(agent)['index.html'] ?? '').trim().isNotEmpty) {
                  final html = CreativeWorkspace.assemble(agent);
                  final hash = CreativeContract.hash(html);
                  patch['draft'] = hash;
                  extra['${CreativeContract.sourcePrefix}$hash'] = html;
                }
              case 'work_generate_image':
                final previous = agent['illustration'] as Map?;
                if (previous != null) {
                  result = previous['url'] is String
                      ? {'ok': true, 'url': previous['url'], 'description': previous['description']}
                      : _noImage('本次制作已经尝试配图');
                  break;
                }
                final brief = (args['brief'] as String? ?? '').trim();
                if (brief.isEmpty || brief.length > 500) {
                  throw const FormatException('请提供500字以内的配图意图');
                }
                final secure = SecureConfig.instance;
                final connection = await secure.readIllustration();
                final extended = await db.extendBrainWorkFence(fence,
                  settingKeys: [CreativeIllustration.enabledKey]);
                final imageFence = extended == null ? null : CreativeAutonomyPolicy.autonomous(work)
                    ? CreativeAutonomyFence(extended, now) : extended;
                if (imageFence == null || !connection.active ||
                    await db.getSetting(CreativeIllustration.enabledKey) != '1') {
                  result = _noImage('当前未授权作品配图，或生图接口未启用');
                  break;
                }
                Future<bool> imageCurrent() async {
                  if (!await current() || !await db.brainWorkFenceCurrent(imageFence) ||
                      await db.getSetting(CreativeIllustration.enabledKey) != '1') return false;
                  final fresh = await secure.readIllustration();
                  return fresh.active && fresh.sameTarget(connection);
                }
                // Persist the paid action before any external call. After
                // interruption the Agent receives fallback guidance, not a rebill.
                agent['illustration'] = {'state': 'started'};
                await checkpoint({'note': '正在为作品绘制配图'});
                final planner = client ??= clientFactory?.call(() async => !await current()) ??
                    DeepSeekClient(abortWhen: () async => !await current(),
                      onUsage: (event) async {
                        if (await db.brainWorkFenceCurrent(fence)) await ModelUsageTelemetry.record(db, event);
                      });
                try {
                  final plan = await IllustrationPlanner.request(
                    db: db, secure: secure, client: planner, source: 'creative_work',
                    intent: brief, context: CreativeContract.clip(work['brief'], 1000),
                    current: imageCurrent, generalAudience: true,
                  );
                  if (plan == null || !await imageCurrent()) throw const IllustrationFailure('planning');
                  final image = await illustrationClient.generate(connection,
                    IllustrationPrompt.compose(plan, generalAudience: true), seed: IllustrationClient.newSeed());
                  if (!await imageCurrent()) throw const BrainWorkInvalidated();
                  if (image.bytes.length > CreativeIllustration.maxBytes) {
                    throw const IllustrationFailure('image_size');
                  }
                  final storage = MessageAttachmentStorage(db: db);
                  final draft = await storage.prepareImageBytes(
                    bytes: image.bytes, source: 'assistant_illustration:creative_work', mimeType: image.mimeType);
                  try {
                    await SharedMediaLock.run(() async {
                      if (!await imageCurrent()) throw const BrainWorkInvalidated();
                      final attachment = await storage.commitDraft(draft, messageId: id);
                      if (!await imageCurrent()) throw const BrainWorkInvalidated();
                      final blob = attachment.blobId;
                      agent['illustration'] = {'state': 'ready', 'blob_id': blob,
                        'url': CreativeIllustration.url(blob), 'description': plan.description,
                        'depicts_companion': plan.depictsCompanion};
                      await checkpoint({'note': '配图已准备，正在制作作品'}, effectFence: imageFence,
                        extra: {CreativeIllustration.owner(id, blob): blob});
                    }, db: db);
                  } finally {
                    await storage.discardDraft(draft);
                  }
                  result = {'ok': true, 'url': agent['illustration']['url'],
                    'description': plan.description};
                } catch (_) {
                  if (!await current()) throw const BrainWorkInvalidated();
                  agent['illustration'] = {'state': 'unavailable'};
                  result = _noImage('本次配图未能完成');
                }
              case 'work_preview':
                final checks = _checks(args['checks']);
                final goals = CreativePreviewProof.milestoneErrors((agent['plan'] as Map?)?['milestone'], checks);
                if (goals.isNotEmpty) throw FormatException(goals.first);
                final restoreAssertions = CreativePreviewProof.assertions(args['restore_assertions']);
                final html = CreativeWorkspace.assemble(agent);
                final hash = CreativeContract.hash(html);
                final assets = await CreativeIllustration.load(db, id, html, requiredForPreview: true);
                final companion = work['interaction'] == 'companion' || (agent['plan'] as Map?)?['interaction'] == 'companion';
                await checkpoint({'status': 'checking', 'note': '正在后台试玩', 'draft': hash},
                  extra: {'${CreativeContract.sourcePrefix}$hash': html});
                final observed = await preview.invokeMapMethod<String, dynamic>('preview', {
                  'html': html, 'checks': checks, 'restore_assertions': restoreAssertions,
                  if (assets.isNotEmpty) 'images': assets,
                  'require_restore': companion,
                }).timeout(const Duration(seconds: 30));
                if (!await current()) throw const BrainWorkInvalidated();
                final errors = (observed?['errors'] as List? ?? ['未收到试玩结果'])
                    .map((e) => CreativeContract.clip(e, 300)).take(12).toList();
                final choices = (observed?['choose_count'] as num? ?? 0).toInt();
                final reveals = (observed?['reveal_count'] as num? ?? 0).toInt();
                final saves = (observed?['save_count'] as num? ?? 0).toInt();
                final reloads = (observed?['reload_count'] as num? ?? 0).toInt();
                if (companion && (choices < 1 || reveals < 1)) {
                  errors.add('互动作品需要实际完成 companion.choose 和 reveal 的试玩回合，不能只检查标题或随机对手');
                }
                errors.addAll(CreativePreviewProof.errors(observed, sourceHash: hash,
                  companion: companion, checks: checks, assertionCount: restoreAssertions.length));
                final ok = observed?['ok'] == true && errors.isEmpty;
                var cover = '';
                final path = observed?['screenshot'];
                if (ok && path is String) {
                  final file = File(path);
                  if (await file.exists() && await file.length() < 180000) cover = base64Encode(await file.readAsBytes());
                }
                agent['verification'] = {'hash': hash, 'ok': ok, 'checks': checks,
                  'restore_assertions': restoreAssertions, ...CreativePreviewProof.project(observed),
                  'choose_count': choices, 'reveal_count': reveals, 'save_count': saves,
                  'reload_count': reloads, 'cover': cover};
                result = {'ok': ok, 'hash': hash, 'errors': errors,
                  ...CreativePreviewProof.project(observed),
                  'choose_count': choices, 'reveal_count': reveals,
                  'save_count': saves, 'reload_count': reloads,
                  'page_text': CreativeContract.clip(observed?['page_text'], 1800),
                  'elements': CreativeContract.clip(jsonEncode(observed?['elements'] ?? []), 3000)};
                patch.addAll({'errors': errors, 'note': ok ? '试玩通过，正在完成作品' : '试玩发现问题，正在修复'});
              case 'work_visual_review':
                final requestId=work['request_id'] as String;
                final previous=CreativeVisualBudget.prior(agent,requestId);
                if(previous!=null) {result=CreativeVisualBudget.feedback(previous);break;}
                final html=CreativeWorkspace.assemble(agent);
                final hash=CreativeContract.hash(html);
                if(args['source_hash']!=hash)throw const FormatException('视觉复审hash与当前作品不一致');
                final verification=agent['verification'];
                if(verification is! Map)throw const FormatException('先预览当前作品');
                if(verification['ok']!=true || verification['hash']!=hash)throw const FormatException('先成功预览当前版本，不能用视觉复审跳过功能验收');
                final Uint8List pixels;
                try {pixels=CreativeVisualBudget.pixels(verification,hash);}
                on FormatException {
                  agent['visual_review']={...CreativeVisualBudget.reserve(requestId,hash),'status':'unavailable',
                    'advice':'当前预览截图不可用，未调用视觉接口；不声称看图通过，保留已完成的功能验证。'};
                  result=CreativeVisualBudget.feedback(agent['visual_review'] as Map);break;
                }
                agent['visual_review']=CreativeVisualBudget.reserve(requestId,hash);
                // Persist consumption before sending pixels; resume cannot pay twice.
                await checkpoint({'note':'正在复查作品画面'});
                try {
                  final advice=await visualReview.review(db,pixels,work['brief'] as String? ?? '',current);
                  if(!await current())throw const BrainWorkInvalidated();
                  agent['visual_review']={...CreativeVisualBudget.reserve(requestId,hash),'status':'done','advice':advice};
                } catch(error) {
                  if(!await current())throw const BrainWorkInvalidated();
                  // Optional vision failure does not erase its paid reservation,
                  // break functional validation, or trigger an automatic retry.
                  agent['visual_review']={...CreativeVisualBudget.reserve(requestId,hash),'status':'unavailable',
                    'advice':'本次未完成看图复审，不声称画面已通过；按实际功能检查继续。'};
                }
                result=CreativeVisualBudget.feedback(agent['visual_review'] as Map);
                patch={'status':'building','note':'画面复查已记录，正在完成作品'};
              case 'work_finish':
                if (i != pending.length - 1) throw const FormatException('work_finish 必须是本轮最后一个调用');
                if (CreativeWorkspace.pendingHasFailure(agent)) {
                  throw const FormatException('本批次有工具失败；请先读取失败反馈，下一轮修正或确认现有文件后重新试玩和提交');
                }
                final html = CreativeWorkspace.assemble(agent);
                final hash = CreativeContract.hash(html);
                final verified = agent['verification'] as Map? ?? {};
                final plan = agent['plan'] as Map? ?? {};
                if (plan['interaction'] == null || verified['ok'] != true || verified['hash'] != hash) {
                  throw const FormatException('请先明确体验计划，并对当前版本完成 work_preview；修改后的版本需要重新试玩');
                }
                final checks = (verified['checks'] as List? ?? const []).whereType<Map>();
                final goals = CreativePreviewProof.milestoneErrors(plan['milestone'], checks);
                if (goals.isNotEmpty) throw FormatException(goals.first);
                final proofErrors = CreativePreviewProof.errors(verified, sourceHash: hash,
                  companion: work['interaction'] == 'companion' || plan['interaction'] == 'companion',
                  checks: checks,
                  assertionCount: CreativePreviewProof.assertions(verified['restore_assertions']).length);
                if (proofErrors.isNotEmpty) throw FormatException(proofErrors.first);
                if ((work['interaction'] == 'companion' || plan['interaction'] == 'companion') &&
                    ((verified['choose_count'] as num? ?? 0) < 1 || (verified['reveal_count'] as num? ?? 0) < 1 ||
                     (verified['save_count'] as num? ?? 0) < 1 || (verified['reload_count'] as num? ?? 0) < 1)) {
                  throw const FormatException('尚未验证真实伴侣互动路径');
                }
                final versions = <String>{hash, ...(work['versions'] as List? ?? []).whereType<String>()}.take(3).toList();
                final autonomous = CreativeAutonomyPolicy.autonomous(work);
                patch.addAll({'completed_request': work['request_id'], 'completed_at': now().millisecondsSinceEpoch,
                  'current': hash, 'draft': '', 'versions': versions,
                  'preview_experience': CreativePreviewProof.experience(agent, hash),
                  'interaction': plan['interaction'],
                  'title': plan['title'] ?? work['title'], 'intro': plan['intro'] ?? work['intro'],
                  if (!autonomous) 'completion_message_id': CreativeContract.completionMessageId(id, work['request_id'] as String, hash),
                  'status': 'ready', 'note': autonomous ? '作品已私下保存' : '做好了，可以打开试玩',
                  'cover': verified['cover'] ?? '', 'errors': <Object?>[],
                  'updated': now().millisecondsSinceEpoch, 'retry_at': 0});
                final illustration = agent['illustration'] as Map?;
                final blob = illustration?['blob_id'];
                if (blob is String && CreativeIllustration.references(html).contains(blob)) {
                  albumImage = (workId: id, blobId: blob,
                    description: illustration?['description'] as String? ?? '',
                    depictsCompanion: illustration?['depicts_companion'] == true);
                }
                extra['${CreativeContract.sourcePrefix}$hash'] = html;
                if (!autonomous) {
                  extra[CreativeDelivery.key(id)] = jsonEncode(CreativeDelivery.pending(work, hash, verified, now().millisecondsSinceEpoch));
                  final messageId = work['message_id'] as String? ?? '';
                  if (messageId.isNotEmpty) extra['${CreativeContract.receiptPrefix}$messageId'] = jsonEncode({
                    'message_id': messageId, 'work_id': id, 'version': hash, 'kind': 'progress',
                    'request_id': work['request_id'], 'completed': true, 'completed_at': now().millisecondsSinceEpoch});
                }
                result = {'ok': true, 'published': !autonomous, 'saved_private': autonomous, 'hash': hash};
                published = true;
              default:
                throw const FormatException('未知工具，请使用工作区提供的工具');
            }
          } on BrainWorkInvalidated { rethrow;
          } on MissingPluginException { rethrow;
          } on PlatformException { rethrow;
          } catch (error) {
            agent = CreativeContract.decode(snapshot);
            patch = {'status': 'building', 'note': '正在修正制作步骤'};
            extra = {};
            result = {'ok': false, 'error': error is FormatException
                ? CreativeContract.clip(error.message, 300) : '工具参数或执行错误：${error.runtimeType}'};
          }
          final failures = result['ok'] == true ? 0 : (agent['failures'] as num? ?? 0).toInt() + 1;
          agent['failures'] = failures;
          agent['next_tool'] = i + 1;
          agent['history'] = [...(agent['history'] as List), {
            'role': 'tool', 'tool_call_id': call['id'], 'content': jsonEncode(result),
          }];
          final receipt = {...result};
          // Large file reads are already in the current exchange. The compact
          // continuation keeps a receipt, not another copy of the source.
          if (receipt.containsKey('content')) receipt['content'] = '(内容已返回；需要时重新读取文件)';
          feedback({'tool': name, ...receipt});
          if (agent['next_tool'] == pending.length) {
            agent['pending'] = <Object?>[]; agent['next_tool'] = 0;
            CreativeWorkspace.compact(agent);
          }
          if (!published && failures >= maxFailures) {
            patch.addAll({'status': 'paused', 'note': _savedNote(agent, '连续修复未完成，已暂停'), 'retry_at': 0});
          }
          patch['agent_trace'] = traces({'kind': 'tool', 'tool':
            {'work_plan','work_read','work_write','work_patch','work_preview','work_visual_review','work_generate_image','work_finish'}.contains(name) ? name : 'unknown',
            'ok': result['ok'] == true,
            'files': CreativeWorkspace.files(agent).length});
          patch['tool_calls'] = (work['tool_calls'] as num? ?? 0).toInt() + 1;
          if (result['ok'] == true && {'work_write', 'work_patch', 'work_finish'}.contains(name)) {
            patch['committed_mutations'] = (work['committed_mutations'] as num? ?? 0).toInt() + 1;
          }
          // File effects, tool receipt and cursor are one transaction. Replaying
          // after a process exit cannot append the same chunk twice.
          await checkpoint(patch, extra: extra, albumImage: albumImage);
          if (albumImage != null) {
            GeneratedImageLibrary.published(db, albumImage.blobId, fence);
          }
          if (published || failures >= maxFailures) {
            await store.collectUnusedSources();
            return;
          }
        }
        await store.collectUnusedSources();
      } on BrainWorkInvalidated {
        // Stop/delete/import wins. An old loop must not write a failure over it.
        await recordRejectedResult();
      } catch (error) {
        client?.close();
        if (!await current()) { await recordRejectedResult(); return; }
        if (agent.isEmpty) return;
        agent['request_inflight'] = false;
        final failures = (agent['failures'] as num? ?? 0).toInt() + 1;
        agent['failures'] = failures;
        final statusCode = error is DeepSeekException ? error.statusCode : 0;
        final code = error is _CreativeResponseError ? error.code :
            error is TimeoutException ? 'timeout' :
            statusCode != 0 ? 'http_$statusCode' : error.runtimeType.toString();
        final configuration = {400, 401, 402, 403, 404, 422}.contains(statusCode);
        final infrastructure = error is MissingPluginException || error is PlatformException;
        final pause = configuration || infrastructure || failures >= maxFailures;
        final reason = code == 'length'
            ? '输出达到长度上限；未执行截断工具。请缩短单步计划和写入块，使用分块追加，继续已有文件。'
            : code == 'missing_tool_calls' ? '需要调用工作工具才能制作或提交。请执行具体工具步骤，不要只回复说明。'
            : '上一步未完整完成（$code）；保留已有文件，请检查并从现有进度继续。';
        agent['recovery'] = reason;
        feedback({'kind': 'recovery', 'code': code, 'message': reason});
        final delay = error is _CreativeResponseError ? 5 : (15 * (1 << (failures - 1).clamp(0, 4).toInt()));
        await checkpoint({'status': pause ? 'paused' : 'queued',
          if (configuration) 'preempt': 'subscription_config',
          'note': configuration ? _savedNote(agent, 'DeepSeek 配置或余额需要处理') :
              infrastructure ? _savedNote(agent, '后台试玩暂不可用') :
              pause ? _savedNote(agent, '多次恢复未完成，已暂停') :
              _savedNote(agent, code == 'length' ? '输出未完整返回，正在调整后继续' : '制作遇到临时问题，稍后自动继续'),
          'errors': [code], 'retry_at': pause ? 0 : now().add(Duration(seconds: delay)).millisecondsSinceEpoch,
          'agent_trace': traces({'kind': 'recovery', 'code': code,
            'finish_reason': finishReason, 'content_characters': contentCharacters,
            'reasoning_characters': reasoningCharacters, 'argument_characters': argumentCharacters,
            'elapsed_ms': watch.elapsedMilliseconds,
            if (usage != null) 'input_tokens': usage!.inputTokens,
            if (usage != null) 'output_tokens': usage!.outputTokens,
          })});
      }
    } finally {
      heartbeat.cancel();
      client?.close();
      await db.releaseLocalLease(lease);
    }
  }

  static Map<String, Object?> _noImage(String reason) => {
    'ok': true,
    'available': false,
    'guidance': '$reason。继续完成作品：装饰可改用本地 SVG，主视觉依赖配图时请重新安排版式。不要引用不存在的图片。',
  };

  static String _savedNote(Map<String, dynamic> agent, String reason) =>
      '$reason；${CreativeWorkspace.files(agent).isEmpty ? '尚未生成有效草稿' : '已保存制作进度'}';

  static List<Map<String, String>> previewChecks(Object? raw) => _checks(raw);

  static List<Map<String, String>> _checks(Object? raw) {
    if (raw is! List || raw.isEmpty || raw.length > 6) {
      throw const FormatException('试玩需要 1–6 项检查');
    }
    var clicks = 0;
    return raw.map((item) {
      if (item is! Map || item['selector'] is! String ||
          (item['selector'] as String).trim().isEmpty || item['text'] is! String ||
          (item['click'] != null && item['click'] is! String)) {
        throw const FormatException('每项检查需要 selector 和 text，可选 click');
      }
      final check = <String, String>{'click': (item['click'] as String? ?? '').trim(),
        'selector': (item['selector'] as String).trim(), 'text': item['text'] as String};
      if (item['reload'] != null && item['reload'] is! bool) throw const FormatException('reload 必须为布尔值');
      if (item['reload'] == true) check['reload'] = 'true';
      final repeat = item['repeat'];
      final wait = item['wait_ms'];
      if (repeat != null) {
        if (repeat is! int || repeat < 2 || repeat > 24 || check['click']!.trim().isEmpty) {
          throw const FormatException('repeat 需要有效的 click，次数为2–24');
        }
        check['repeat'] = repeat.toString();
      }
      if (wait != null) {
        if (wait is! int || wait < 250 || wait > 8000) {
          throw const FormatException('wait_ms 等待上限为250–8000毫秒');
        }
        check['wait_ms'] = wait.toString();
      }
      if (check['click']!.trim().isNotEmpty) clicks += (repeat as int?) ?? 1;
      if (clicks > 32) throw const FormatException('单次试玩最多32次点击');
      if (check.values.any((v) => v.length > 300)) throw const FormatException('检查内容超过 300 字符');
      return check;
    }).toList();
  }
}

class _CreativeResponseError implements Exception {
  const _CreativeResponseError(this.code);
  final String code;
}
