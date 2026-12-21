package com.aicompanion.localfirst

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import android.app.RemoteInput
import android.provider.Settings
import android.widget.Toast
import java.util.UUID

/** Save the bound reply before waking either Dart engine. The receiver
 * cannot launch the full app on the user's behalf. Its original notification
 * remains tappable until the matching reply is accepted or the user opens it. */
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
        val app = context.applicationContext
        val pending = goAsync()
        InlineReplyStore.run(app, {
            val useOverlay = canDeliverToOverlay(app, OverlayBubbleService.running)
            val item = PendingInlineReply(replyId, text, target, route = if (useOverlay)
                PendingInlineReply.Route.OVERLAY else PendingInlineReply.Route.MAIN)
            enqueue(item)
            if (useOverlay) {
                val service = target.serviceIntent(app, replyId, text)
                val started = runCatching {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && !OverlayBubbleService.running) {
                        app.startForegroundService(service)
                    } else app.startService(service)
                }.getOrNull() != null
                if (!started) updateOverlay(item, item.copy(route = PendingInlineReply.Route.MAIN))
                started
            } else false
        }) { result ->
            try {
                if (result.isFailure) notifyUnconfirmed(app)
                else if (result.getOrNull() == false) {
                    Toast.makeText(app, "通知回复已保存，请打开主聊天继续处理。", Toast.LENGTH_LONG).show()
                    InlineReplyStore.changed()
                }
            } finally {
                pending?.finish()
            }
        }
    }

    companion object {
        // An already-running overlay can process replies while temporarily
        // hidden by a system permission dialog. Never enable it for the user.
        internal fun canDeliverToOverlay(context: Context, running: Boolean): Boolean =
            CompanionRuntimeState.isOverlayUserEnabled(context) && (running || Settings.canDrawOverlays(context))

        internal fun notifyUnconfirmed(context: Context) {
            Toast.makeText(context, "未确认通知回复，请到聊天里核对后再发送。", Toast.LENGTH_LONG).show()
        }
    }
}
