import 'dart:convert';
import 'package:sqflite/sqflite.dart';
import 'package:crypto/crypto.dart';
import 'creative_workspace.dart';
import 'creative_autonomy_policy.dart';
import 'creative_illustration.dart';

/// Portable, self-contained works. No network credentials or host file paths.
class CreativeContract {
  static const metaPrefix = 'creative_work_v1:';
  static const sourcePrefix = 'creative_source_v1:';
  static const playPrefix = 'creative_play_v1:';
  static const noticePrefix = 'creative_notice_v1:';
  static const playTracePrefix = 'creative_interaction_trace_v1:';
  static const chatPrefix = 'creative_chat_snapshot_v1:';
  static const receiptPrefix = 'creative_receipt_v1:';
  static const maxSnapshotBytes = 48000;
  static const maxHtmlBytes = 800000;
  static const active = {'queued', 'building', 'checking'};
  static const importPauseNote = '从存档恢复；等待你继续';
  static Map<String, dynamic> decode(String? raw) =>
      raw == null || raw.isEmpty ? {} : Map<String, dynamic>.from(jsonDecode(raw) as Map);
  static String hash(String value) => sha256.convert(utf8.encode(value)).toString();
  /// Old generated pages use numeric round counters. Canonicalize without
  /// conflating fractions, unsafe JS integers or arbitrary objects with IDs.
  static String turnId(Object? value) {
    if (value is String && value.trim().isNotEmpty && value.length <= 80) return value;
    if (value is num && value.isFinite && value >= 0 &&
        value <= 9007199254740991 && value == value.truncateToDouble()) {
      return value.toInt().toString();
    }
    throw const FormatException('回合编号需要非空字符串或安全整数');
  }
  static String completionMessageId(String id, String request, String version) =>
      'creative-complete:$id:$request:$version';
  static String clip(Object? value, int limit) {
    final text = value?.toString() ?? '';
    return text.length <= limit ? text : text.substring(0, limit);
  }

  static void validateHtml(String html) {
    if (html.trim().isEmpty || utf8.encode(html).length > maxHtmlBytes) {
      throw const FormatException('作品为空或超过 800 KB');
    }
  }

  static void validateSnapshot(Map<String, dynamic> snapshot) {
    if (snapshot['schema'] != 1 || snapshot['work_id'] is! String ||
        snapshot['version'] is! String || snapshot['session_id'] is! String ||
        snapshot['captured_at'] is! int ||
        utf8.encode(jsonEncode(snapshot)).length > maxSnapshotBytes) {
      throw const FormatException('作品对话状态无效');
    }
  }

  /// Called in the import transaction after legacy chat sequence assignment, and
  /// on first open for an already-suspended pre-538 installation. Never derive
  /// a restore boundary from an old inspiration cursor or the phone's clock.
  static Future<void> establishInspirationBoundary(DatabaseExecutor txn) async {
    final tables = await txn.rawQuery("SELECT name FROM sqlite_master WHERE type = 'table' AND name IN ('settings','messages','public_web_candidates')");
    if (tables.length != 3) return;
    final rows = await txn.query('settings', columns: ['value'], where: 'key = ?',
        whereArgs: [CreativeAutonomyPolicy.stateKey], limit: 1);
    if (rows.isEmpty) return;
    final raw = rows.single['value'] as String?;
    Map<String, dynamic> state;
    try {
      state = decode(raw);
      if (state['suspended'] != true || state['restore_bounded'] == true) return;
      CreativeAutonomyPolicy.validateState(state);
    } on TypeError {
      return;
    } on FormatException {
      // Bad optional feature data must not prevent opening the app.
      return;
    }
    final chat = (await txn.query('messages', columns: ['source_ingest_seq','created_at','id'],
        orderBy: 'source_ingest_seq DESC', limit: 1)).firstOrNull;
    final web = (await txn.query('public_web_candidates', columns: ['read_at','id'],
        where: 'read_at IS NOT NULL', orderBy: 'read_at DESC, id DESC', limit: 1)).firstOrNull;
    final bounded = {...state, 'restore_bounded': true, 'next_at': 0,
      'cursor': {'chat_seq': chat?['source_ingest_seq'] ?? 0, 'chat_at': chat?['created_at'] ?? 0,
        'chat_id': chat?['id'] ?? '', 'web_at': web?['read_at'] ?? 0, 'web_id': web?['id'] ?? ''},
      'ideas': [for (final idea in (state['ideas'] as List).whereType<Map>()) {...idea, 'restore_frozen':true}],
    };
    await txn.update('settings', {'value': jsonEncode(bounded)}, where:'key = ? AND value = ?',
        whereArgs:[CreativeAutonomyPolicy.stateKey,raw]);
  }

  /// Runs before import mutates the database. Restoring never commissions work.
  static void normalizeImport(Map<String, dynamic> tables) {
    final rawRows = tables['settings'];
    if (rawRows is! List) return;
    final rows = <Object?>[...rawRows];
    tables['settings'] = rows;
    // Even an enabled account with no prior ideas can carry pre-restore chat.
    if (!rows.whereType<Map>().any((r) => r['key'] == CreativeAutonomyPolicy.stateKey)) {
      rows.add({'key': CreativeAutonomyPolicy.stateKey, 'value': jsonEncode({'schema':1,'ideas':[]})});
    }
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      if (row is! Map || row['key'] is! String) continue;
      final key = row['key'] as String;
      if (!key.startsWith('creative_')) continue;
      final value = row['value'];
      if (value is! String) throw const FormatException('作品存档损坏');
      if (key == CreativeIllustration.enabledKey) {
        if (!const {'', '0', '1'}.contains(value)) throw const FormatException('作品配图开关无效');
        continue;
      }
      if (key.startsWith(CreativeIllustration.ownerPrefix)) {
        if (key.length > 256 || !RegExp(r'^[a-f0-9]{64}$').hasMatch(value) ||
            !key.endsWith(':$value') || key.length <= CreativeIllustration.ownerPrefix.length + 65) {
          throw const FormatException('作品配图引用无效');
        }
        continue;
      }
      if (key == CreativeAutonomyPolicy.enabledKey) {
        if (!{'', '0', '1'}.contains(value)) throw const FormatException('自主创作开关无效');
        continue;
      }
      if (key == CreativeAutonomyPolicy.stateKey) {
        final state = decode(value);
        CreativeAutonomyPolicy.validateState(state);
        rows[i] = {...row, 'value': jsonEncode({'schema':1,'ideas':[],...state,'suspended':true,'restore_bounded':false})};
        continue;
      }
      if (key == CreativeAutonomyPolicy.lease || key == CreativeAutonomyPolicy.attemptKey) {
        rows[i] = {...row, 'value': ''}; continue;
      }
      if (key.startsWith(chatPrefix)) {
        if (value.isNotEmpty) validateSnapshot(decode(value));
        continue;
      }
      if (key.startsWith(receiptPrefix)) {
        final receipt = decode(value);
        if (utf8.encode(value).length > 1000 || receipt['work_id'] is! String ||
            receipt['version'] is! String ||
            (receipt.containsKey('request_id') && receipt['request_id'] is! String) ||
            (receipt.containsKey('completed') && receipt['completed'] is! bool) || receipt['message_id'] != key.substring(receiptPrefix.length)) {
          throw const FormatException('作品交付引用无效');
        }
        continue;
      }
      if (key == 'creative_ui_trace_v1') { rows[i] = {...row, 'value': ''}; continue; }
      if (key == 'creative_focus_v1') { rows[i] = {...row, 'value': ''}; continue; }
      if (key.startsWith(noticePrefix)) {
        if (value.isEmpty) continue;
        if (utf8.encode(value).length > 20000) throw const FormatException('作品回报记录过大');
        final notice = decode(value);
        if (notice['schema'] != 1 || notice['id'] != key.substring(noticePrefix.length) ||
            notice['request_id'] is! String || notice['version'] is! String ||
            !{'pending', 'paused', 'delivered', 'cancelled'}.contains(notice['status'])) {
          throw const FormatException('作品回报记录无效');
        }
        if (notice['status'] != 'delivered') {
          notice.addAll({'status': 'cancelled', 'text': '', 'preempt': 'import'});
        }
        rows[i] = {...row, 'value': jsonEncode(notice)};
        continue;
      }
      if (key.startsWith(playTracePrefix)) {
        rows[i] = {...row, 'value': ''};
        continue;
      }
      if (key.startsWith(CreativeWorkspace.prefix)) {
        if (value.isEmpty) continue;
        if (utf8.encode(value).length > CreativeWorkspace.maxStateBytes) throw const FormatException('工作检查点过大');
        final state = decode(value);
        CreativeWorkspace.validate(state, key.substring(CreativeWorkspace.prefix.length));
        // A preview from another installation is not permission to publish.
        state['verification'] = <String, Object?>{};
        state['request_inflight'] = false;
        state['next_at'] = 0;
        state['recovery'] = '从存档恢复。保留文件与已完成工具；提交前重新试玩当前版本。';
        rows[i] = {...row, 'value': jsonEncode(state)};
        continue;
      }
      if (value.isEmpty && key.startsWith(playPrefix)) continue;
      if (key.startsWith(sourcePrefix)) {
        validateHtml(value);
        if (key != '$sourcePrefix${hash(value)}') throw const FormatException('作品校验失败');
      } else if (key.startsWith(metaPrefix) || key.startsWith(playPrefix)) {
        // Metadata now includes the original commission and bounded execution
        // trace in addition to the existing thumbnail; play-state stays small.
        final maxBytes = key.startsWith(metaPrefix) ? 400000 : 300000;
        if (utf8.encode(value).length > maxBytes) throw const FormatException('作品状态过大');
        final data = decode(value);
        if (data['schema'] != 1) throw const FormatException('不支持的作品版本');
        if (key.startsWith(metaPrefix)) {
          CreativeAutonomyPolicy.validateWork(data);
          if (data['id'] != key.substring(metaPrefix.length) || data['updated'] is! int ||
              !{...active, 'paused', 'failed', 'ready', 'deleted'}.contains(data['status'])) {
            throw const FormatException('作品目录损坏');
          }
          for (final field in ['current', 'draft']) {
            final hash = data[field];
            if (hash != null && (hash is! String || (hash.isNotEmpty && !RegExp(r'^[a-f0-9]{64}$').hasMatch(hash)))) {
              throw const FormatException('作品版本引用无效');
            }
          }
          if (data.containsKey('versions') && (data['versions'] is! List ||
              (data['versions'] as List).any((v) => v is! String || !RegExp(r'^[a-f0-9]{64}$').hasMatch(v)))) {
            throw const FormatException('作品历史版本引用无效');
          }
          if (data['status'] == 'ready' && (data['current'] is! String || (data['current'] as String).isEmpty)) {
            throw const FormatException('已完成作品缺少版本引用');
          }
          if (data['cover'] != null) base64Decode(data['cover'] as String);
        } else if (data['version'] is! String || data['turns'] is! Map || data['reports'] is! List) {
          throw const FormatException('作品游玩状态损坏');
        }
        if (key.startsWith(metaPrefix) && CreativeAutonomyPolicy.autonomous(data) &&
            data['visibility'] == 'private' && data['preempt'] != 'self_retired') {
          // Import pauses unfinished work. A finished private work keeps its
          // original schedule and cooldown, including on a second restore of
          // a backup that an older build marked as paused.
          if (data['status'] != 'ready') {
            // All unfinished imports are held outside the private slot budget.
            // A configuration pause also needs its explicit settings action
            // after import. Preserve that reason across later imports without
            // treating an arbitrary pause (including a user stop) as resumable.
            if (active.contains(data['status'])) {
              data['import_pause_origin'] = 'active';
            } else if (data['status'] == 'paused' &&
                data['preempt'] == 'subscription_config' &&
                data['import_pause_origin'] == null) {
              data['import_pause_origin'] = 'subscription_config';
            } else if (data['preempt'] != 'import') {
              data['import_pause_origin'] =
                  data['preempt'] == 'user_stop' ? 'user_stop' : data['status'];
            }
            data['preempt'] = 'import';
          } else if (data['preempt'] == 'import') {
            data['preempt'] = '';
          }
          rows[i] = {...row, 'value': jsonEncode(data)};
        }
        if (key.startsWith(metaPrefix) && active.contains(data['status'])) {
          data['status'] = 'paused';
          data['note'] = importPauseNote;
          data['retry_at'] = 0;
          data['preempt'] = 'import';
          rows[i] = {...row, 'value': jsonEncode(data)};
        }
      } else if (key == 'creative_worker_lease_until' || key == 'creative_delivery_lease_until') {
        rows[i] = {...row, 'value': ''};
      }
    }
    final values = <String, String>{for (final r in rows.whereType<Map>())
      if (r['key'] is String && r['value'] is String) r['key'] as String: r['value'] as String};
    for (final entry in values.entries.where((e) => e.key.startsWith(metaPrefix))) {
      final work = decode(entry.value);
      if (work['status'] == 'deleted') continue;
      for (final version in <Object?>[work['current'], work['draft'], ...(work['versions'] as List? ?? [])]) {
        if (version is String && version.isNotEmpty && !values.containsKey('$sourcePrefix$version')) {
          throw const FormatException('作品源码缺失，未恢复存档');
        }
      }
    }
    // An open game can intentionally stay on an older version after a revision.
    // Its source is part of the saved progress even if no longer in versions.
    // Historical message snapshots/receipts need no source: they are immutable
    // evidence, not a playable session, and only three published versions remain.
    for (final entry in values.entries.where((e) => e.key.startsWith(playPrefix) && e.value.isNotEmpty)) {
      final version = decode(entry.value)['version'];
      if (version is! String || !RegExp(r'^[a-f0-9]{64}$').hasMatch(version) ||
          !values.containsKey('$sourcePrefix$version')) {
        throw const FormatException('游玩进度对应的作品源码缺失，未恢复存档');
      }
    }
  }

}
