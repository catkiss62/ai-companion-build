import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../database/app_database.dart';

/// Small, content-free timeline for the two chat replies to a video share.
class VideoReplyDiagnostic {
  VideoReplyDiagnostic(this._db, String job, {required this.receipt})
    : _card = sha256.convert(utf8.encode(job)).toString().substring(0, 12);

  final AppDatabase _db;
  final String _card;
  final bool receipt;
  String? _last;
  static const settingKey = 'shared_video_reply_diagnostic_v1';
  static const _limit = 32;
  static Future<void> _pending = Future.value();
  static const _states = {
    'queued',
    'waiting',
    'attempt',
    'retry',
    'stopped',
    'sent',
  };
  static const _reasons = {
    '',
    'writer_busy',
    'chat_busy',
    'owner_changed',
    'device_locked',
    'no_offer',
    'reading_finished',
    'attempt_exception',
    'attempts_exhausted',
    'missing_config',
    'grounding_guard',
    'model_wait',
    'incomplete',
    'no_delivery',
    'commit_rejected',
    'immersive_chat',
    'fatigue',
    'video_conversation_moved',
    'video_delivery_deferred',
    'other',
  };
  static String _reason(String value) {
    if (_reasons.contains(value)) return value;
    if (value.contains('Reality Grounding') && !value.contains('WAIT')) {
      return 'grounding_guard';
    }
    if (value.contains('模型选择 WAIT')) return 'model_wait';
    if (value.contains('写入权限')) return 'owner_changed';
    if (value.contains('截断')) return 'incomplete';
    if (value.contains('没有 API Key')) return 'missing_config';
    if (value.contains('疲劳')) return 'fatigue';
    if (value.contains('沉浸房间聊天页面')) return 'immersive_chat';
    if (value.startsWith('发送条件已变化')) return 'commit_rejected';
    if (value == '这次回复没有实际交付') return 'no_delivery';
    if (value == '用户正在与我聊天' ||
        value.contains('真实用户轮次') ||
        value.startsWith('用户已经开始新的聊天')) {
      return 'chat_busy';
    }
    if (value == '主动心跳正在由另一引擎处理') return 'writer_busy';
    if (value == '设备转移锁定中' || value.contains('Active Brain')) {
      return 'device_locked';
    }
    return 'other';
  }

  /// Do not add IO to the writer path or record repeated polls for the same lease.
  void mark(String state, [String reason = '']) {
    if (_last == 'sent/' || !_states.contains(state)) return;
    final safe = _reason(reason);
    final signature = '$state/$safe';
    if (_last == signature) return;
    _last = signature;
    final event = {
      'at': DateTime.now().millisecondsSinceEpoch,
      'card': _card,
      'stage': receipt ? 'receipt' : 'read',
      'state': state,
      if (safe.isNotEmpty) 'reason': safe,
    };
    _pending = _pending.then((_) async {
      try {
        final sql = await _db.database;
        await sql.transaction((txn) async {
          final rows = await txn.query(
            'settings',
            columns: ['value'],
            where: 'key = ?',
            whereArgs: [settingKey],
          );
          final previous = _events(rows.firstOrNull?['value']);
          previous.add(event);
          if (previous.length > _limit) {
            previous.removeRange(0, previous.length - _limit);
          }
          await txn.rawInsert(
            'INSERT OR REPLACE INTO settings(key, value) VALUES (?, ?)',
            [settingKey, jsonEncode(previous)],
          );
        });
      } catch (_) {
        /* Diagnostics must never affect a reply or expose an exception body. */
      }
    });
  }

  static List<Map<String, Object?>> _events(Object? raw) {
    final events = <Map<String, Object?>>[];
    if (raw is! String || raw.isEmpty) return events;
    try {
      final list = jsonDecode(raw);
      if (list is! List) return events;
      for (final item in list.skip(
        list.length > _limit ? list.length - _limit : 0,
      )) {
        if (item is! Map ||
            item['at'] is! int ||
            item['card'] is! String ||
            !RegExp(r'^[a-f0-9]{12}$').hasMatch(item['card'] as String) ||
            !const {'receipt', 'read'}.contains(item['stage']) ||
            !_states.contains(item['state'])) {
          continue;
        }
        final reason = item['reason'];
        events.add({
          'at': item['at'],
          'card': item['card'],
          'stage': item['stage'],
          'state': item['state'],
          if (reason is String && reason.isNotEmpty)
            'reason': _reasons.contains(reason) ? reason : 'other',
        });
      }
    } catch (_) {
      /* Missing or older malformed diagnostic rows carry no evidence. */
    }
    return events;
  }

  static Future<List<Map<String, Object?>>> snapshot(AppDatabase db) async {
    await _pending;
    try {
      return _events(await db.getSetting(settingKey));
    } catch (_) {
      return [];
    }
  }
}
