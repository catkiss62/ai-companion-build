import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import '../database/app_database.dart';
import '../database/brain_work_fence.dart';
import 'creative_autonomy_policy.dart';
import 'creative_contract.dart';
import 'creative_illustration.dart';
import 'creative_preview_proof.dart';
import 'creative_release.dart';
import 'creative_store.dart';
import 'creative_worker.dart';
import 'creative_workspace.dart';

/// Only finish work explicitly left pending in an interrupted backup. There
/// is no longer any selection by snapshot, work age or embedded identity list.
/// Never resume a model job or execute tools taken from history.
class CreativeRecheck {
  CreativeRecheck(this.db);
  final AppDatabase db;
  String? _settledEpoch;

  /// The foreground poller owns this object. An import changes the epoch even
  /// within the same process. A settled save needs no more workspace scans.
  Future<void> resumeInterrupted() async {
    const marker = 'creative_migration_v589_v1';
    const epochKey = 'runtime_state_epoch_v1';
    final epoch = await db.getSetting(epochKey) ?? '';
    if (_settledEpoch == epoch) return;
    final fence = await db.captureBrainWorkFence(settingKeys: const [marker]);
    if (fence == null || (fence.identity[epochKey] ?? '') != epoch) return;
    final state = fence.expectedSettings[marker];
    if (state == 'cleanup') {
      await CreativeStore(db).collectUnusedSources(workFence: fence);
      if (!await db.setSettingsAtomically(const {marker: 'done'}, workFence: fence)) return;
    }
    if (state == 'cleanup' || state == 'done') {
      if (!await _drain(epoch)) return;
    }
    _settledEpoch = epoch;
  }

  static String identity(Map work) =>
      CreativeContract.hash(jsonEncode([work['id'], work['request_id'], work['draft']]));

  Future<bool> _drain(String epoch) async {
    if (!await db.brainWorkAllowed()) return false;
    final pending = await (await db.database).query(
      'settings',
      columns: ['key'],
      where: 'key GLOB ? AND instr(value, ?) > 0',
      whereArgs: ['${CreativeContract.metaPrefix}*', '"recheck_v589":true'],
      limit: 2,
    );
    // Two serial native previews, each with a 25 s watchdog. The normal
    // worker uses the same lease in the foreground and background engines.
    if (pending.isEmpty) return true;
    if (!await db.tryAcquireLocalLease(CreativeWorker.lease, holdFor: const Duration(seconds: 90))) {
      return false;
    }
    try {
      final fence = await db.captureBrainWorkFence(leaseKey: CreativeWorker.lease);
      if (fence == null || (fence.identity['runtime_state_epoch_v1'] ?? '') != epoch) return false;
      for (final row in pending) {
        if (!await db.brainWorkFenceCurrent(fence)) return false;
        final id = (row['key'] as String).substring(CreativeContract.metaPrefix.length);
        try {
          await _replay(id, fence);
        } on MissingPluginException {
          return false; // The engine was not ready. Leave both checkpoints intact.
        } on PlatformException {
          return false;
        } on TimeoutException {
          return false;
        } on FormatException {
          // An unreadable work record is not permission to replace it.
          continue;
        }
      }
      // Recheck next sweep after a CAS race or a busy native preview. On
      // success the persisted markers have been removed.
      return false;
    } finally {
      await db.releaseLocalLease(CreativeWorker.lease);
    }
  }

  /// Accept the final failed preview and its matching tool result only. A
  /// previous plan/preview may have described completely different files.
  static Map _lastPreview(Map agent, String hash) {
    final history = agent['history'] as List;
    if (history.length >= 2 && (agent['pending'] as List).isEmpty) {
      final request = history[history.length - 2];
      final reply = history.last;
      final calls = request is Map && request['role'] == 'assistant' ? request['tool_calls'] : null;
      final call = calls is List ? calls.singleOrNull : null;
      final fn = call is Map ? call['function'] : null;
      if (fn is Map &&
          fn['name'] == 'work_preview' &&
          fn['arguments'] is String &&
          call['id'] is String &&
          reply is Map &&
          reply['role'] == 'tool' &&
          reply['tool_call_id'] == call['id'] &&
          reply['content'] is String) {
        final prior = CreativeContract.decode(reply['content'] as String);
        if (prior['ok'] == false && prior['hash'] == hash && prior['source_hash'] == hash) {
          return CreativeContract.decode(fn['arguments'] as String);
        }
      }
    }
    throw const FormatException('没有与当前草稿一致的试玩步骤');
  }

  Future<void> _replay(String id, BrainWorkFence fence) async {
    final key = CreativeStore.key(id);
    final raw = await db.getSetting(key);
    if (raw == null) return;
    final work = jsonDecode(raw);
    if (work is! Map<String, dynamic> ||
        work['recheck_v589'] != true ||
        work['id'] != id ||
        !CreativeAutonomyPolicy.autonomous(work) ||
        work['status'] != 'paused' ||
        work['visibility'] != 'private' ||
        work['preempt'] == 'self_retired' ||
        work['request_id'] is! String ||
        work['draft'] is! String ||
        work['shared_at'] != null ||
        (work['completion_message_id'] ?? '') != '' ||
        (work['current'] ?? '') != '' ||
        work['versions'] is! List ||
        (work['versions'] as List).isNotEmpty) {
      return;
    }
    final hash = work['draft'] as String;
    final workspaceKey = CreativeWorkspace.key(id);
    final sourceKey = '${CreativeContract.sourcePrefix}$hash';
    final workspace = await db.getSetting(workspaceKey) ?? '';
    final saved = await db.getSetting(sourceKey) ?? '';
    final expected = {key: raw, workspaceKey: workspace, sourceKey: saved};
    final next = <String, String>{};
    void retainDraft(String message) {
      work
        ..remove('recheck_v589')
        ..remove('recheck_identity_v589');
      next[key] = jsonEncode({
        ...work,
        'errors': [message],
        'note': '重新试玩未通过，草稿已保留。$message',
      });
    }

    try {
      if (work['recheck_identity_v589'] != identity(work)) {
        throw const FormatException('草稿或制作请求已变化，已取消旧版试玩');
      }
      CreativeAutonomyPolicy.validateWork(work);
      final agent = CreativeContract.decode(workspace);
      CreativeWorkspace.validate(agent, id);
      final plan = agent['plan'];
      if (agent['request_id'] != work['request_id'] ||
          plan is! Map ||
          plan['interaction'] != 'local' ||
          work['interaction'] == 'companion' ||
          plan['milestone'] == null ||
          CreativeWorkspace.assemble(agent) != saved ||
          CreativeContract.hash(saved) != hash) {
        throw const FormatException('草稿、计划与原试玩版本不一致');
      }
      final args = _lastPreview(agent, hash);
      final checks = CreativeWorker.previewChecks(args['checks']);
      final goals = CreativePreviewProof.milestoneErrors(plan['milestone'], checks);
      if (goals.isNotEmpty) throw FormatException(goals.first);
      final assertions = CreativePreviewProof.assertions(args['restore_assertions']);
      final images = await CreativeIllustration.load(db, id, saved, requiredForPreview: true);
      if (!await db.brainWorkFenceCurrent(fence)) return;
      final result = await CreativeWorker.preview
          .invokeMapMethod<String, dynamic>('preview', {
            'html': saved,
            'checks': checks,
            'restore_assertions': assertions,
            'require_restore': false,
            if (images.isNotEmpty) 'images': images,
          })
          .timeout(const Duration(seconds: 30));
      final errors = (result?['errors'] as List?) ?? const [];
      if (errors.any((e) => e == '预览正在使用' || (e is String && e.startsWith('独立预览不可用')))) return;
      if (errors.isNotEmpty) {
        throw FormatException(CreativeContract.clip(errors.first, 300));
      }
      final reasons = CreativePreviewProof.errors(
        result,
        sourceHash: hash,
        companion: false,
        assertionCount: assertions.length,
        checks: checks,
      );
      if (reasons.isNotEmpty) throw FormatException(reasons.first);
      if (result == null ||
          result['ok'] != true ||
          result['errors'] is! List ||
          (result['checks'] as List?)?.length != checks.length ||
          assertions.isNotEmpty &&
              (result['restore_verified'] != true || result['restore_required'] != true)) {
        throw const FormatException('重新试玩未取得完整的通过证明');
      }
      var cover = '';
      final path = result['screenshot'];
      if (path is String) {
        final file = File(path);
        try {
          if (await file.exists() && await file.length() < 180000) {
            cover = base64Encode(await file.readAsBytes());
          }
        } on FileSystemException {
          // Android may evict this optional thumbnail after native validation.
        }
      }
      agent['verification'] = {
        'hash': hash,
        'ok': true,
        'checks': checks,
        'restore_assertions': assertions,
        ...CreativePreviewProof.project(result),
        for (final field in ['choose_count', 'reveal_count', 'save_count', 'reload_count'])
          field: result[field] ?? 0,
        'cover': cover,
      };
      agent['failures'] = 0;
      CreativeWorkspace.validate(agent, id);
      final now = DateTime.now();
      final ready = CreativeRelease.shelve({
        ...work,
        'completed_request': work['request_id'],
        'completed_at': now.millisecondsSinceEpoch,
        'updated': now.millisecondsSinceEpoch,
        'status': 'ready',
        'current': hash,
        'draft': '',
        'versions': [hash],
        'preview_experience': CreativePreviewProof.experience(agent, hash),
        'title': plan['title'] ?? work['title'],
        'intro': plan['intro'] ?? work['intro'],
        'interaction': plan['interaction'],
        'cover': cover,
        'errors': <String>[],
        'retry_at': 0,
      }, now);
      CreativeAutonomyPolicy.validateWork(ready);
      next[key] = jsonEncode(ready);
      next[workspaceKey] = jsonEncode(agent);
    } on FormatException catch (e) {
      retainDraft(CreativeContract.clip(e.message, 300));
    } on TypeError {
      retainDraft('试玩记录格式无效');
    }
    // A successful read of the old proof does not entitle a stale write.
    await db.setSettingsAtomically(next, expectedSettings: expected, workFence: fence);
  }
}
