import 'dart:convert';

import '../database/automatic_memory_permit.dart';
import '../database/brain_work_fence.dart';
import '../database/post_turn_reextract.dart';
import '../models/chat_message.dart';
import '../models/post_turn_job.dart';
import 'valley_notebook.dart';

/// A proposal on the existing post-turn request. Only the phone can supply
/// the turn receipt, scope, notebook revision and identifiers of visible notes.
abstract final class ValleyNoteCapture {
  static const key = '_local_valley_notes_v1';
  static const _kinds = {
    'suggestion', 'plan', 'promise', 'preference', 'experience', 'impression',
  };
  static const instruction = '''

【拉拉米山谷记事本】另加 valley_notes 数组，无变化返回 []，至多 3 条。
只整理本轮用户本人和小鲸鱼确实谈到的山谷内容。忽略引语、外部材料和不许记录的内容。目标索引只是旧摘要，不能单凭它生成新记忆、话题、念头或行动。
每条格式 {"op":"add","target":"","kind":"suggestion","text":"简要转述，保留说话人、条件和意愿，最多96字","user_quote":"本轮用户连续原话","assistant_quote":""}。
kind 可选 suggestion 建议、plan 共同计划、promise 双方约定、preference 明确偏好、experience 分享的经验、impression 印象。建议不等于同意，只有双方确实达成计划或约定才选 plan/promise，并在 assistant_quote 摘出本轮 AI 接受的原话。不要把经验当成已验证进度、把印象变成任务、把任何便条当作执行授权。无需记录完成、看见、拍照或已发送等状态。
用户明确改主意或撤回旧条时用 replace 或 withdraw，target 只能是目标索引里对应的 n 编号，withdraw 只填 op、target、user_quote。目标不明、证据不足或只讨论可能性就不改。''';

  static String references(ValleyNotebookSnapshot? snapshot) {
    if (snapshot == null || snapshot.items.isEmpty) return '';
    final items = snapshot.items;
    return '\n【山谷便条目标索引】${jsonEncode({
      for (var i = 0; i < items.length; i++)
        'n${i + 1}': {'kind': items[i].kind, 'text': items[i].text},
    })}';
  }

  static bool sameIndex(ValleyNotebookSnapshot sent, ValleyNotebookSnapshot? fresh) {
    if (fresh == null || sent.identity != fresh.identity || sent.version != fresh.version ||
        sent.items.length != fresh.items.length) return false;
    for (var i = 0; i < sent.items.length; i++) {
      final a = sent.items[i];
      final b = fresh.items[i];
      if (a.id != b.id || a.text != b.text || a.kind != b.kind) return false;
    }
    return true;
  }

  static String _string(Object? value) => value is String ? value.trim() : '';
  static bool _excerpt(String text, String quote) => quote.isNotEmpty &&
      quote.runes.length <= 160 && text.contains(quote);

  // A compact paraphrase can name the same item, but must not be a copied
  // sentence or reproduce a whole chat turn with a speaker label prepended.
  static bool _copied(String summary, String source) {
    final body = source.trim();
    return body.contains(summary) || body.runes.length >= 8 && summary.contains(body);
  }

  // Keep the excerpt's offsets, not another copy of the user's words. A
  // restored proposal still needs the original pair and notebook revision.
  static void checkpoint(Map<String, dynamic> result, ValleyNotebookSnapshot? snapshot,
      ChatMessage user, ChatMessage assistant) {
    result.remove(key);
    final proposed = result.remove('valley_notes');
    if (snapshot == null || snapshot.version.isEmpty || proposed is! List) return;
    final targets = {
      for (var i = 0; i < snapshot.items.length; i++) 'n${i + 1}': snapshot.items[i].id,
    };
    final rows = <Map<String, Object>>[];
    final touched = <String>{};
    for (final raw in proposed.take(3)) {
      if (raw is! Map) continue;
      final quote = _string(raw['user_quote']);
      if (!_excerpt(user.content, quote)) continue;
      final op = _string(raw['op']);
      if (op != 'add' && op != 'replace' && op != 'withdraw') continue;
      final target = raw['target'] ?? '';
      if (target is! String || (op == 'add' ? target.isNotEmpty : !targets.containsKey(target))) continue;
      final kind = op == 'withdraw' ? '' : _string(raw['kind']);
      final text = op == 'withdraw' ? '' : _string(raw['text']);
      if (op != 'withdraw') {
        if (!_kinds.contains(kind) || text.isEmpty || text.runes.length > 96 ||
            RegExp(r'[\x00-\x1f\x7f]').hasMatch(text) ||
            _copied(text, user.content) || _copied(text, assistant.content)) continue;
        if ((kind == 'plan' || kind == 'promise') &&
            !_excerpt(assistant.content, _string(raw['assistant_quote']))) continue;
      }
      if (target.isNotEmpty && !touched.add(target)) continue;
      rows.add({
        'op': op, 'target': targets[target] ?? '', 'kind': kind, 'text': text,
        'offset': user.content.indexOf(quote), 'length': quote.length,
      });
    }
    if (rows.isNotEmpty) result[key] = {'version': snapshot.version, 'rows': rows};
  }

  static Future<void> apply(ValleyNotebook notebook, Map<String, dynamic> result,
      ChatMessage user, ChatMessage assistant, {required AutomaticMemoryPermit? permit,
      required PostTurnJob? job, required BrainWorkFence? fence}) async {
    final saved = result[key];
    if (permit == null || permit.feature != 'auto_memory' || fence == null ||
        saved is! Map || saved['version'] is! String || saved['rows'] is! List) return;
    final changes = <ValleyChange>[];
    for (final row in (saved['rows'] as List).take(3)) {
      if (row is! Map) continue;
      final offset = row['offset'];
      final length = row['length'];
      if (offset is! int || length is! int || offset < 0 || length <= 0 ||
          length > 320 || offset > user.content.length - length) continue;
      changes.add(ValleyChange(op: _string(row['op']), kind: _string(row['kind']),
          text: _string(row['text']), targetId: _string(row['target']),
          quote: user.content.substring(offset, offset + length)));
    }
    if (changes.isEmpty) return;
    await notebook.apply(user: user, assistant: assistant,
        version: saved['version'] as String, changes: changes, allowed: (tx) async {
      if (!await permit.matches(tx) || !await fence.matches(tx) ||
          !await PostTurnReextract.currentPair(tx, result[PostTurnReextract.sourcesKey],
              user.id, assistant.id)) return false;
      if (job == null) return true;
      if (job.runToken.isEmpty) return false;
      final owned = await tx.query('post_turn_jobs', columns: ['id'], limit: 1,
          where: 'id = ? AND status = ? AND run_token = ? AND user_message_id = ? AND assistant_message_id = ?',
          whereArgs: [job.id, 'running', job.runToken, user.id, assistant.id]);
      return owned.isNotEmpty;
    });
  }
}
