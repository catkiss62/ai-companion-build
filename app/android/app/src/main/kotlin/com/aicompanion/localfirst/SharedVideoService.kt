package com.aicompanion.localfirst

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.os.Build
import android.os.IBinder

class SharedVideoService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        live = java.lang.ref.WeakReference(this)
        startForeground(41284, notification())
        return START_NOT_STICKY
    }
    private fun notification(): Notification {
        val channel = "shared_video_reading"
        val builder = if (Build.VERSION.SDK_INT >= 26) {
            getSystemService(NotificationManager::class.java).createNotificationChannel(
                NotificationChannel(channel, "分享视频", NotificationManager.IMPORTANCE_LOW))
            Notification.Builder(this,channel)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        val launch = packageManager.getLaunchIntentForPackage(packageName)
        if (launch != null) builder.setContentIntent(PendingIntent.getActivity(this,0,launch,
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT))
        val title = when (waitingMobile) {
            true -> "视频等待网络"
            false -> "视频等待 Wi-Fi"
            null -> "小鲸鱼正在读分享的视频"
        }
        return builder.setSmallIcon(android.R.drawable.ic_media_play)
            .setContentTitle(title).setContentText("打开聊天可查看进度或取消")
            .setOnlyAlertOnce(true).setOngoing(true).build()
    }
    override fun onDestroy() {
        if (live?.get() === this) live = null
        super.onDestroy()
    }
    override fun onTimeout(startId: Int, fgsType: Int) {
        timedOut = true
        stopSelf(startId)
    }
    companion object {
        @Volatile var timedOut = false
            private set
        private var live: java.lang.ref.WeakReference<SharedVideoService>? = null
        private var waitingMobile: Boolean? = null
        fun prepareStart() {
            timedOut = false
            waitingMobile = null
        }
        // A notification update never starts a service from the background.
        fun showWait(mobile: Boolean?) {
            if (timedOut || waitingMobile == mobile) return
            waitingMobile = mobile
            val active = live?.get() ?: return
            runCatching {
                val manager = active.getSystemService(android.content.Context.NOTIFICATION_SERVICE) as NotificationManager
                manager.notify(41284, active.notification())
            }
        }
    }
}
