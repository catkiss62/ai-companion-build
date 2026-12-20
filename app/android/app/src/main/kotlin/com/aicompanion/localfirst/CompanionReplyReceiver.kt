package com.aicompanion.localfirst

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import android.app.RemoteInput
import android.widget.Toast
import java.util.UUID

/** Receives the inline-reply action from a companion notification.
 *
 * The receiver never touches the SQLite brain directly. It hands the text to
 * the persistent overlay service, which forwards it to the same Dart
 * ChatController used by the full app and true overlay chat.
 */
class CompanionReplyReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        val actual = intent ?: return
        val text = RemoteInput.getResultsFromIntent(actual)
            ?.getCharSequence(CompanionNotification.REMOTE_INPUT_REPLY)
            ?.toString()
            ?.trim()
            .orEmpty()
        if (text.isEmpty()) return

        val target = NotificationReplyTarget.fromInput(actual)
        if (target == null) {
            notifyUnconfirmed(context)
            return
        }
        val replyId = PendingInlineReply.ID_PREFIX + UUID.randomUUID()
        val serviceIntent = target.serviceIntent(context, replyId, text)

        runCatching {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && !OverlayBubbleService.running) {
                context.startForegroundService(serviceIntent)
            } else {
                context.startService(serviceIntent)
            }
        }.onFailure { error ->
            notifyUnconfirmed(context)
            NativeEventStore.addDeviceEvent(
                context = context,
                source = "system",
                eventType = "notification_inline_reply_failed",
                appPackage = context.packageName,
                summary = error.javaClass.simpleName,
            )
        }
    }

    companion object {
        internal fun notifyUnconfirmed(context: Context) {
            Toast.makeText(context, "未确认通知回复，请到聊天里核对后再发送。", Toast.LENGTH_LONG).show()
        }
    }
}
