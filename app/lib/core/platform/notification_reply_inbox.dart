import '../../features/chat/chat_controller.dart';
import '../database/app_database.dart';
import 'android_bridge.dart';
import 'background_chat_command_server.dart';

/// A notification draft never occupies the regular chat composer. Native
/// storage owns the text until this exact request has a durable receipt.
class NotificationDraft {
  const NotificationDraft(this.id, this.text, this.target);
  final String id, text;
  final NotificationReplyTarget target;

  Future<bool> finish(String status, {String? edited}) =>
      AndroidBridge.instance.finishNotificationReply(id, target.scope, status, text: edited);

  Future<bool> stillPending(AppDatabase db) async {
    if (await db.notificationReplyScope(target.messageId) != target.scope) {
      await finish('retired');
      return false;
    }
    final existing = await db.messageById(id);
    if (existing == null) return true;
    await finish(existing.isUser ? 'accepted' : 'retired');
    return false;
  }

  Future<bool> keep(AppDatabase db, String edited) async {
    final value = edited.trim();
    if (value.isEmpty || !await stillPending(db)) return false;
    return finish('manual', edited: value);
  }

  Future<bool> send(ChatController chat, String edited) async {
    final text = edited.trim();
    // Disarm automatic delivery before submitting. Process death here leaves
    // a recoverable draft. Death after commit is reconciled by the same ID.
    if (!await keep(chat.db, text)) return false;
    final accepted = await BackgroundChatCommandServer.submitTurn(
        chat, text, id, notificationTarget: target);
    if (accepted) await finish('accepted');
    return accepted;
  }

  static Future<List<NotificationDraft>> collect(ChatController chat,
      {required bool Function() visible}) async {
    final pending = <NotificationDraft>[];
    for (final row in await AndroidBridge.instance.pendingNotificationReplies()) {
      if (!visible()) break;
      final id = row['replyId'], text = row['text'];
      final source = row['sourceMessageId'], scope = row['replyScope'];
      if (id is! String || !id.startsWith('notification-reply:') ||
          text is! String || text.trim().isEmpty || source is! String ||
          scope is! String || scope.length != 64) continue;
      final draft = NotificationDraft(id, text, (messageId: source, scope: scope));
      if (row['manual'] == false && visible() && await draft.send(chat, text)) continue;
      if (await draft.stillPending(chat.db)) pending.add(draft);
    }
    return pending;
  }
}
