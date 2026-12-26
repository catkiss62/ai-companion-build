package com.aicompanion.localfirst

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Person
import android.app.PendingIntent
import android.app.RemoteInput
import android.content.Context
import android.content.Intent
import android.media.AudioAttributes
import android.media.RingtoneManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings

object CompanionNotification {
    const val CHANNEL_MESSAGES = "companion_messages"
    const val CHANNEL_MESSAGES_CHIME = "companion_messages_chime_v1"
    const val CHANNEL_MESSAGES_SOFT = "companion_messages_soft_v1"
    const val CHANNEL_MESSAGES_CHIME_V2 = "companion_messages_chime_v2"
    const val CHANNEL_MESSAGES_SOFT_V2 = "companion_messages_soft_v2"
    const val CHANNEL_MESSAGES_BUBBLE_V1 = "companion_messages_bubble_v1"
    const val CHANNEL_MESSAGES_SYSTEM = "companion_messages_system_v1"
    const val CHANNEL_MESSAGES_SILENT = "companion_messages_silent_v1"
    const val CHANNEL_MESSAGES_GENTLE = "companion_messages_gentle"
    const val CHANNEL_SERVICE = "companion_service"
    const val OVERLAY_FOREGROUND_ID = 41001
    const val CONVERSATION_NOTIFICATION_ID = 41003
    const val REMOTE_INPUT_REPLY = "companion_inline_reply"
    const val EXTRA_MESSAGE_ID = "companion_message_id"
    private const val VISIBLE_REPLY_SCOPE = "visible_reply_scope"
    private const val VISIBLE_MESSAGE_ID = "visible_message_id"
    internal val attentionListeners = mutableSetOf<() -> Unit>()
    internal fun attentionChanged() {
        if (Looper.myLooper() != Looper.getMainLooper()) {
            Handler(Looper.getMainLooper()).post { attentionChanged() }
            return
        }
        for (listener in attentionListeners.toList()) runCatching { listener() }
    }
    private const val DIAGNOSTIC_PREFS = "companion_notification_diagnostics"

    fun ensureChannels(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = context.getSystemService(NotificationManager::class.java)
        val notificationAttributes = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_NOTIFICATION)
            .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
            .build()
        fun soundUri(rawId: Int): Uri = Uri.parse(
            "android.resource://${context.packageName}/$rawId",
        )
        fun popupChannel(
            id: String,
            name: String,
            sound: Uri?,
            silent: Boolean = false,
        ) = NotificationChannel(id, name, NotificationManager.IMPORTANCE_HIGH).apply {
            description = "她主动找你时的系统横幅消息"
            enableLights(true)
            setShowBadge(true)
            if (silent) {
                setSound(null, null)
                enableVibration(false)
            } else {
                setSound(sound, notificationAttributes)
            }
        }
        manager.createNotificationChannels(
            listOf(
                // Keep the historical channel so existing installs retain
                // their user-controlled notification settings.
                popupChannel(
                    CHANNEL_MESSAGES,
                    "AI 女友消息（旧频道）",
                    RingtoneManager.getDefaultUri(RingtoneManager.TYPE_NOTIFICATION),
                ),
                popupChannel(
                    CHANNEL_MESSAGES_CHIME_V2,
                    "AI 女友消息 · 清脆三音",
                    soundUri(R.raw.companion_chime_v2),
                ),
                popupChannel(
                    CHANNEL_MESSAGES_SOFT_V2,
                    "AI 女友消息 · 柔和水滴",
                    soundUri(R.raw.companion_soft_v2),
                ),
                popupChannel(
                    CHANNEL_MESSAGES_BUBBLE_V1,
                    "AI 女友消息 · 气泡轻弹",
                    soundUri(R.raw.companion_bubble_v1),
                ),
                popupChannel(
                    CHANNEL_MESSAGES_SYSTEM,
                    "AI 女友消息 · 系统默认音",
                    RingtoneManager.getDefaultUri(RingtoneManager.TYPE_NOTIFICATION),
                ),
                popupChannel(
                    CHANNEL_MESSAGES_SILENT,
                    "AI 女友消息 · 静音弹窗",
                    null,
                    silent = true,
                ),
            ),
        )
        manager.createNotificationChannel(
            NotificationChannel(
                CHANNEL_MESSAGES_GENTLE,
                "AI 女友轻声消息",
                NotificationManager.IMPORTANCE_LOW,
            ).apply {
                description = "忙碌或低压力时的主动留言；默认不弹出强提醒"
                setShowBadge(true)
            },
        )
        manager.createNotificationChannel(
            NotificationChannel(
                CHANNEL_SERVICE,
                "AI Companion 常驻",
                NotificationManager.IMPORTANCE_LOW,
            ).apply {
                description = "悬浮球和本地陪伴服务"
                setShowBadge(false)
            },
        )
    }

    private fun overlayServiceIntent(context: Context, reason: String): Intent =
        Intent(context, OverlayBubbleService::class.java)
            .setAction(OverlayBubbleService.ACTION_SHOW_CHAT)
            .putExtra("reason", reason.take(120))

    private fun overlayPendingIntent(
        context: Context,
        requestCode: Int,
        reason: String,
    ): PendingIntent {
        val intent = overlayServiceIntent(context, reason)
        val flags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            PendingIntent.getForegroundService(context, requestCode, intent, flags)
        } else {
            PendingIntent.getService(context, requestCode, intent, flags)
        }
    }

    internal fun replyPendingIntent(context: Context, target: NotificationReplyTarget): PendingIntent {
        val flags = PendingIntent.FLAG_UPDATE_CURRENT or
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) PendingIntent.FLAG_MUTABLE else 0
        return requireNotNull(PendingIntent.getBroadcast(
            context, target.messageId.hashCode() xor 0x51A7, target.inputIntent(context), flags,
        ))
    }

    @Synchronized
    fun postMessage(
        context: Context,
        title: String,
        body: String,
        messageId: String,
        intentKind: String = "",
        deliveryStyle: String = "normal",
        soundKey: String = "chime",
        replyScope: String? = null,
    ): Map<String, Any> {
        ensureChannels(context)
        val pending = PendingIntent.getActivity(
            context, CONVERSATION_NOTIFICATION_ID,
            Intent(context, NotificationChatActivity::class.java),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val quiet = deliveryStyle == "quiet"
        val normalizedSound = normalizeSoundKey(soundKey)
        val channelId = if (quiet) {
            CHANNEL_MESSAGES_GENTLE
        } else {
            popupChannelId(normalizedSound)
        }
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            android.app.Notification.Builder(context, channelId)
        } else {
            @Suppress("DEPRECATION") android.app.Notification.Builder(context)
        }
        val target = NotificationReplyTarget.from(messageId, replyScope)
        if (target != null) {
            val replyPending = replyPendingIntent(context, target)
            val remoteInput = RemoteInput.Builder(REMOTE_INPUT_REPLY)
                .setLabel("回复她")
                .build()
            val replyAction = android.app.Notification.Action.Builder(
                android.R.drawable.ic_menu_send,
                "回复",
                replyPending,
            )
                .addRemoteInput(remoteInput)
                .build()
            builder.addAction(replyAction)
        }
        val label = intentLabel(intentKind)
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            @Suppress("DEPRECATION")
            builder.setPriority(
                if (quiet) android.app.Notification.PRIORITY_LOW
                else android.app.Notification.PRIORITY_HIGH,
            )
            if (!quiet) {
                when (normalizedSound) {
                    "silent" -> builder.setSound(null)
                    "system" -> builder.setSound(
                        RingtoneManager.getDefaultUri(RingtoneManager.TYPE_NOTIFICATION),
                    )
                    "soft" -> builder.setSound(
                        Uri.parse("android.resource://${context.packageName}/${R.raw.companion_soft_v2}"),
                    )
                    "bubble" -> builder.setSound(
                        Uri.parse("android.resource://${context.packageName}/${R.raw.companion_bubble_v1}"),
                    )
                    else -> builder.setSound(
                        Uri.parse("android.resource://${context.packageName}/${R.raw.companion_chime_v2}"),
                    )
                }
            }
        }
        val style = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            val user = Person.Builder().setName("你").build()
            val companion = Person.Builder().setName(title.ifBlank { "她" }).build()
            android.app.Notification.MessagingStyle(user)
                .addMessage(body, System.currentTimeMillis(), companion)
        } else {
            android.app.Notification.BigTextStyle().bigText(body)
        }
        val notification = builder
            .setSmallIcon(android.R.drawable.ic_dialog_email)
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(style)
            .setContentIntent(pending)
            .setAutoCancel(true)
            .setOnlyAlertOnce(quiet)
            .setSubText(label)
            .setCategory(android.app.Notification.CATEGORY_MESSAGE)
            .setWhen(System.currentTimeMillis())
            .setShowWhen(true)
            .build()
        val manager = context.getSystemService(NotificationManager::class.java)
        val blocked = try {
            MessageChannelStatus.blockedReason(manager, channelId)
        } catch (_: RuntimeException) {
            // A failed settings query is inconclusive for a probe. Still
            // attempt real messages on devices with a broken settings API.
            if (intentKind == "diagnostic_test") "channel_check_failed" else null
        }
        if (blocked != null) {
            recordOutcome(
                context,
                posted = false,
                reason = blocked,
                channelId = channelId,
                soundKey = normalizedSound,
            )
            NativeEventStore.addDeviceEvent(
                context,
                source = "system",
                eventType = "companion_notification_suppressed",
                appPackage = context.packageName,
                summary = "本次通知未发布，请检查系统通知和对应频道。",
                metadata = mapOf("channel" to channelId, "reason" to blocked),
            )
            return mapOf(
                "posted" to false,
                "reason" to blocked,
                "channelId" to channelId,
                "soundKey" to normalizedSound,
            )
        }
        val result = runCatching {
            // A single relationship conversation replaces its previous banner;
            // durable chat history remains in SQLite, not in NotificationManager.
            manager.notify(CONVERSATION_NOTIFICATION_ID, notification)
            context.getSharedPreferences(DIAGNOSTIC_PREFS, Context.MODE_PRIVATE)
                .edit().putString(VISIBLE_REPLY_SCOPE, target?.scope)
                .putString(VISIBLE_MESSAGE_ID, messageId).apply()
            attentionChanged()
        }
        result.onSuccess {
            recordOutcome(
                context,
                posted = true,
                reason = "posted",
                channelId = channelId,
                soundKey = normalizedSound,
            )
            NativeEventStore.addDeviceEvent(
                context,
                source = "system",
                eventType = "companion_notification_posted",
                appPackage = context.packageName,
                summary = "主动消息通知已交给 Android。",
                metadata = mapOf(
                    "channel" to channelId,
                    "sound" to normalizedSound,
                    "quiet" to quiet,
                ),
            )
        }.onFailure { error ->
                recordOutcome(
                    context,
                    posted = false,
                    reason = error.javaClass.simpleName,
                    channelId = channelId,
                    soundKey = normalizedSound,
                )
                NativeEventStore.addDeviceEvent(
                    context,
                    source = "system",
                    eventType = "companion_notification_failed",
                    appPackage = context.packageName,
                    summary = "${error.javaClass.simpleName}: ${error.message ?: "unknown"}",
                )
            }
        return mapOf(
            "posted" to result.isSuccess,
            "reason" to if (result.isSuccess) "posted" else
                (result.exceptionOrNull()?.javaClass?.simpleName ?: "unknown"),
            "channelId" to channelId,
            "soundKey" to normalizedSound,
        )
    }

    fun diagnosticStatus(context: Context): Map<String, Any> {
        val prefs = context.getSharedPreferences(DIAGNOSTIC_PREFS, Context.MODE_PRIVATE)
        val manager = context.getSystemService(NotificationManager::class.java)
        val channelId = prefs.getString("last_channel", "") ?: ""
        val importance = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && channelId.isNotBlank()) {
            manager.getNotificationChannel(channelId)?.importance ?: -1
        } else {
            -1
        }
        return mapOf(
            "companionNotificationsEnabled" to
                (Build.VERSION.SDK_INT < Build.VERSION_CODES.N || manager.areNotificationsEnabled()),
            "companionNotificationLastPosted" to prefs.getBoolean("last_posted", false),
            "companionNotificationLastAt" to prefs.getLong("last_at", 0L),
            "companionNotificationLastReason" to
                (prefs.getString("last_reason", "") ?: ""),
            "companionNotificationLastChannel" to channelId,
            "companionNotificationLastChannelImportance" to importance,
            "companionNotificationLastSound" to
                (prefs.getString("last_sound", "") ?: ""),
            "companionNotificationLastAcknowledgedAt" to
                prefs.getLong("last_acknowledged_at", 0L),
            "companionNotificationLastAcknowledgeReason" to
                (prefs.getString("last_acknowledge_reason", "") ?: ""),
            "companionNotificationStyle" to "messaging",
        )
    }

    // Badge and banner may belong to different messages. Only the main
    // thread updates the badge. Matching a banner alone cannot clear it.
    @Synchronized
    internal fun acknowledgePresented(
        context: Context, ids: Set<String>, latestScope: String?, reason: String = "full_chat_visible",
    ): Boolean {
        if (ids.isEmpty()) return false
        val banner = context.getSharedPreferences(DIAGNOSTIC_PREFS, Context.MODE_PRIVATE)
        val visible = banner.getString(VISIBLE_MESSAGE_ID, null)
        // +614 stored only the scope. Require an exact scope match for it.
        val legacy = visible == null && !latestScope.isNullOrEmpty() &&
            latestScope == banner.getString(VISIBLE_REPLY_SCOPE, null)
        if (legacy || (visible != null && visible in ids)) {
            acknowledgeMessages(context, reason)
        }
        val badge = context.getSharedPreferences(OverlayBubbleService.PREFS, Context.MODE_PRIVATE)
        val owner = badge.getString(OverlayBubbleService.KEY_UNREAD_OWNER, null)
        return badge.getInt(OverlayBubbleService.KEY_UNREAD, 0) > 0 &&
            (if (owner == null) legacy else owner in ids)
    }

    // The banner may have been replaced while input was queued or retrying.
    @Synchronized
    internal fun acknowledgeReply(context: Context, target: NotificationReplyTarget): Boolean {
        val visible = context.getSharedPreferences(DIAGNOSTIC_PREFS, Context.MODE_PRIVATE)
            .getString(VISIBLE_REPLY_SCOPE, null)
        if (target.scope != visible) return false
        acknowledgeMessages(context, "notification_inline_reply")
        return true
    }

    @Synchronized
    fun acknowledgeMessages(context: Context, reason: String) {
        context.getSystemService(NotificationManager::class.java)
            .cancel(CONVERSATION_NOTIFICATION_ID)
        context.getSharedPreferences(DIAGNOSTIC_PREFS, Context.MODE_PRIVATE)
            .edit()
            .remove(VISIBLE_REPLY_SCOPE)
            .remove(VISIBLE_MESSAGE_ID)
            .putLong("last_acknowledged_at", System.currentTimeMillis())
            .putString("last_acknowledge_reason", reason.take(80))
            .apply()
    }

    fun openMessageChannelSettings(context: Context, soundKey: String) {
        ensureChannels(context)
        val intent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Intent(Settings.ACTION_CHANNEL_NOTIFICATION_SETTINGS)
                .putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
                .putExtra(
                    Settings.EXTRA_CHANNEL_ID,
                    popupChannelId(normalizeSoundKey(soundKey)),
                )
        } else {
            Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                .putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
        }
        context.startActivity(intent)
    }

    internal fun normalizeSoundKey(soundKey: String): String = when (soundKey) {
        "soft", "bubble", "system", "silent" -> soundKey
        else -> "chime"
    }

    internal fun popupChannelId(soundKey: String): String = when (soundKey) {
        "soft" -> CHANNEL_MESSAGES_SOFT_V2
        "bubble" -> CHANNEL_MESSAGES_BUBBLE_V1
        "system" -> CHANNEL_MESSAGES_SYSTEM
        "silent" -> CHANNEL_MESSAGES_SILENT
        else -> CHANNEL_MESSAGES_CHIME_V2
    }

    internal fun bundledSoundResource(soundKey: String): Int? = when (
        normalizeSoundKey(soundKey)
    ) {
        "chime" -> R.raw.companion_chime_v2
        "soft" -> R.raw.companion_soft_v2
        "bubble" -> R.raw.companion_bubble_v1
        else -> null
    }

    private fun recordOutcome(
        context: Context,
        posted: Boolean,
        reason: String,
        channelId: String,
        soundKey: String,
    ) {
        context.getSharedPreferences(DIAGNOSTIC_PREFS, Context.MODE_PRIVATE)
            .edit()
            .putBoolean("last_posted", posted)
            .putLong("last_at", System.currentTimeMillis())
            .putString("last_reason", reason.take(80))
            .putString("last_channel", channelId.take(80))
            .putString("last_sound", soundKey.take(20))
            .apply()
    }

    private fun intentLabel(intentKind: String): String = when (intentKind) {
        "miss_you" -> "想你"
        "followup" -> "想起之前的话"
        "share_thought" -> "分享念头"
        "curiosity" -> "好奇"
        "social_share" -> "随手分享"
        "intimacy_invitation" -> "亲密邀约"
        "emotional_reach" -> "想靠近你"
        "diagnostic_test" -> "跨 App 测试"
        else -> "主动消息"
    }

    fun buildOverlayForeground(context: Context): android.app.Notification {
        ensureChannels(context)
        val pending = overlayPendingIntent(context, 41002, "foreground_notification")
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            android.app.Notification.Builder(context, CHANNEL_SERVICE)
        } else {
            @Suppress("DEPRECATION") android.app.Notification.Builder(context)
        }
        return builder
            .setSmallIcon(android.R.drawable.ic_dialog_info)
            .setContentTitle("AI Companion 在这里")
            .setContentText("悬浮聊天已开启")
            .setContentIntent(pending)
            .setOngoing(true)
            .setCategory(android.app.Notification.CATEGORY_SERVICE)
            .build()
    }
}
