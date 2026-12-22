import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import '../models/chat_message.dart';
import '../models/companion_album.dart';
import 'illustration_cue.dart';
import 'illustration_prompt.dart';

enum IllustrationSource { chat, proactive, diary }

/// Durable admission keyed by the exact committed message or diary.
class IllustrationJob {
  const IllustrationJob({
    required this.source,
    required this.ownerId,
    required this.intent,
    this.context = '',
    this.plan,
    this.requiresAutonomy = false,
  });

  final IllustrationSource source;
  final String ownerId;
  final String intent;
  final String context;
  final IllustrationPlan? plan;
  final bool requiresAutonomy;

  static const keyPrefix = 'illustration_job:';
  static const diaryMediaPrefix = 'illustration_diary_media:';
  static const configRevisionKey = 'illustration_config_revision';
  static const diaryEntriesKey = 'simulated_phone_diary_json';

  static String keyFor(IllustrationSource source, String ownerId) =>
      '$keyPrefix${source.name}:$ownerId';

  String get key => keyFor(source, ownerId);

  // Reserve the current instruction before fitting older context. Keep
  // chronology and role labels intact so a past style cannot look current.
  static String chatContext(String request, String reply, List<ChatMessage> previous) {
    const userPrefix = 'user: ';
    const replyPrefix = '\nassistant: ';
    final space = 1600 - userPrefix.length - replyPrefix.length;
    final user = _headTail(request, space - (reply.length < 320 ? reply.length : 320));
    var result = '$userPrefix$user$replyPrefix${_headTail(reply, space - user.length)}';
    for (final message in previous.reversed.take(4)) {
      final remaining = 1600 - result.length - message.role.length - 3;
      if (remaining < 20) break;
      result = '${message.role}: ${_headTail(message.content, remaining)}\n$result';
    }
    return result;
  }

  static String _headTail(String value, int max) {
    if (value.length <= max) return value;
    var cut = (max - 1) ~/ 2;
    var start = value.length - (max - 1 - cut);
    // Do not split surrogate pairs in either retained fragment.
    if ((value.codeUnitAt(cut) & 0xfc00) == 0xdc00) cut--;
    if ((value.codeUnitAt(start) & 0xfc00) == 0xdc00) start++;
    return '${value.substring(0, cut)}…${value.substring(start)}';
  }

  Map<String, dynamic> initial() => {
    'state': 'queued',
    'source': source.name,
    'owner_id': ownerId,
    'at': DateTime.now().millisecondsSinceEpoch,
    'attempts': 0,
    if (requiresAutonomy) 'autonomous': true,
    'intent': _bounded(intent, 800),
    if (context.isNotEmpty) 'context': _bounded(context, 1600),
    if (plan != null) 'plan': plan!.toJson(),
  };

  Future<void> admit(DatabaseExecutor db, {String? userMessageId}) async {
    final state = initial();
    if (source == IllustrationSource.chat && userMessageId != null) {
      // Use this turn's unabridged instruction, never a rewritten drawing cue
      // or earlier messages in the prompt. Retries reuse this queued decision.
      final user = await db.query('messages', columns: ['content'],
        where: "id = ? AND role = 'user'", whereArgs: [userMessageId], limit: 1);
      if (user.isEmpty) return;
      final original = user.single['content'] as String? ?? '';
      if (!IllustrationCue.allowsChatDrawing(original)) return;
      state['save_to_album'] = ChatImageAlbumChoice.forCaption(original) !=
          ChatImageAlbumChoice.skip;
    }
    if (source != IllustrationSource.diary) {
      final rows = await db.query('messages', columns: ['source_revision'],
        where: "id = ? AND role = 'assistant'", whereArgs: [ownerId], limit: 1);
      if (rows.isEmpty) return;
      state['source_revision'] = rows.single['source_revision'];
    }
    await db.insert('settings', {
      'key': key,
      'value': jsonEncode(state),
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
  }

  static String _bounded(String value, int max) =>
      value.length <= max ? value : value.substring(0, max);

  static Map<String, Object?> forPortableSnapshot(Map<String, Object?> row) {
    final key = row['key']?.toString() ?? '';
    if (!key.startsWith(keyPrefix)) return row;
    final job = decode(row['value']?.toString());
    if (job == null || job['state'] != 'queued') return row;
    return {
      ...row,
      'value': jsonEncode({
        'state': 'failed',
        'error': 'restore',
        'source': job['source'],
        'owner_id': job['owner_id'],
        if (job.containsKey('source_revision')) 'source_revision': job['source_revision'],
        'at': job['at'],
        'attempts': job['attempts'],
      }),
    };
  }

  static bool diaryContains(String? raw, String ownerId) {
    if (raw == null || raw.isEmpty) return false;
    try {
      final entries = jsonDecode(raw);
      return entries is List &&
          entries.any((entry) => entry is Map && entry['id'] == ownerId);
    } on FormatException {
      return false;
    }
  }

  static Map<String, dynamic>? decode(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final value = jsonDecode(raw);
      return value is Map<String, dynamic> ? value : null;
    } on FormatException {
      return null;
    }
  }
}
