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
        startForeground(41284,builder.setSmallIcon(android.R.drawable.ic_media_play)
            .setContentTitle("小鲸鱼正在读分享的视频").setContentText("打开聊天可查看进度或取消")
            .setOnlyAlertOnce(true).setOngoing(true).build())
        return START_NOT_STICKY
    }
    override fun onTimeout(startId: Int, fgsType: Int) {
        timedOut = true
        stopSelf(startId)
    }
    companion object { @Volatile var timedOut = false }
}
