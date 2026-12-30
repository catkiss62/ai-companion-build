import '../../widgets/caicai_live2d_stage.dart';
import '../database/app_database.dart';
import '../models/chat_message.dart';
import 'caicai_chat_motion.dart';
import 'deepseek_chat_motion.dart';

/// Both avatars use the same turn boundary, with separate playback owners.
class Live2dChatMotion {
  Live2dChatMotion({CaicaiChatMotion? caicai, DeepseekChatMotion? deepseek})
      : _caicai = caicai ?? CaicaiChatMotion(),
        _deepseek = deepseek ?? DeepseekChatMotion();
  final CaicaiChatMotion _caicai;
  final DeepseekChatMotion _deepseek;
  bool get _isDeepseek => CaicaiLive2DService.activeProfile == 'deepseek-avatar';
  Future<void> stop() async { await Future.wait([_caicai.stop(), _deepseek.stop()]); }
  void playbackChanged({required String? ownerId, required bool running}) {
    _caicai.playbackChanged(ownerId: ownerId, running: running);
    _deepseek.playbackChanged(ownerId: ownerId, running: running);
  }
  Future<void> present({required AppDatabase db, required ChatMessage message,
      required String emotion, bool Function()? canContinue}) async {
    // Resolve only after the stage is ready and motion is enabled. A reset or
    // reroll while loading can invalidate even the visible assistant text.
    Future<String?> resolveUser() async {
      final rows = await (await db.database).rawQuery('''
        SELECT u.content FROM messages a
        LEFT JOIN settings s ON s.key = 'conversation_context_reset_at'
        LEFT JOIN generation_jobs g ON a.is_proactive = 0
          AND g.assistant_message_id = a.id AND g.status = 'completed'
          AND g.assistant_source_revision = a.source_revision
        LEFT JOIN messages u ON u.id = g.user_message_id AND u.role = 'user'
          AND u.created_at BETWEEN COALESCE(CAST(s.value AS INTEGER), 0) AND a.created_at
        WHERE a.id = ? AND a.role = 'assistant' AND a.source_revision = ?
          AND a.is_proactive = ? AND a.content = ?
          AND a.created_at >= COALESCE(CAST(s.value AS INTEGER), 0)
      ''', [message.id, message.sourceRevision, message.isProactive ? 1 : 0, message.content]);
      // Missing reply means no request. A current but unpaired reply still
      // gets its own performance, without borrowing a visible user's words.
      if (rows.isEmpty) return null;
      return rows.single['content'] as String? ?? '';
    }
    if (_isDeepseek) {
      await _caicai.stop();
      if (!_isDeepseek) return;
      await _deepseek.present(id: message.id, resolveUser: resolveUser,
        reply: message.content, emotion: emotion, revision: message.sourceRevision,
        canContinue: canContinue);
    } else {
      await _deepseek.stop();
      if (_isDeepseek) return;
      await _caicai.present(id: message.id, resolveUser: resolveUser,
        reply: message.content, emotion: emotion, revision: message.sourceRevision,
        canContinue: canContinue);
    }
  }
  Future<void> resume({required String id, required String reply, required int revision,
      bool Function()? canContinue}) => _isDeepseek
      ? _deepseek.resume(id: id, reply: reply, revision: revision, canContinue: canContinue)
      : _caicai.resume(id: id, reply: reply, revision: revision, canContinue: canContinue);
}
