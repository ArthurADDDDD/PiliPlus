package com.example.piliplus

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.IBinder

/**
 * Keeps the app process alive and un-frozen while offline downloads are
 * running, so a transfer keeps going with the screen locked or the app in
 * the background.
 *
 * Without this, Android (aggressively so on Pixel/Tensor) freezes the cached
 * process shortly after the app leaves the foreground, which stalls the
 * download sockets -- the reason downloads appeared to "stop" on lock and
 * then fail. Downloading itself still happens in Dart on the main isolate;
 * this service exists purely to hold the process in a foreground state, the
 * same approach mainstream video apps use for offline caching.
 *
 * Uses only platform APIs (no androidx dependency) to keep the build surface
 * minimal.
 */
class DownloadForegroundService : Service() {

    companion object {
        private const val CHANNEL_ID = "piliplus_download"
        private const val NOTIFICATION_ID = 0x7D1

        const val EXTRA_TITLE = "title"
        const val EXTRA_TEXT = "text"
        /** 0..100, or a negative value for an indeterminate bar. */
        const val EXTRA_PROGRESS = "progress"

        /**
         * Starts (or updates) the foreground service.
         *
         * Must be called while the app is in the foreground: since Android
         * 12 a background process is not allowed to start a foreground
         * service, and doing so throws ForegroundServiceStartNotAllowed.
         */
        @JvmStatic
        fun start(context: Context, title: String, text: String, progress: Int) {
            val intent = Intent(context, DownloadForegroundService::class.java)
                .putExtra(EXTRA_TITLE, title)
                .putExtra(EXTRA_TEXT, text)
                .putExtra(EXTRA_PROGRESS, progress)
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
            } catch (e: Exception) {
                // Never let a download-notification problem crash playback or
                // the download itself; the transfer still works in-foreground.
                android.util.Log.w("PiliDownloadFgs", "start failed: $e")
            }
        }

        @JvmStatic
        fun stop(context: Context) {
            try {
                context.stopService(
                    Intent(context, DownloadForegroundService::class.java)
                )
            } catch (e: Exception) {
                android.util.Log.w("PiliDownloadFgs", "stop failed: $e")
            }
        }
    }

    private var started = false

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val title = intent?.getStringExtra(EXTRA_TITLE) ?: "正在缓存"
        val text = intent?.getStringExtra(EXTRA_TEXT) ?: ""
        val progress = intent?.getIntExtra(EXTRA_PROGRESS, -1) ?: -1

        ensureChannel()
        val notification = buildNotification(title, text, progress)
        if (!started) {
            started = true
            // The foregroundServiceType (dataSync) is declared in the
            // manifest, which is what Android 14+ validates; the 2-arg
            // overload then applies every declared type.
            startForeground(NOTIFICATION_ID, notification)
        } else {
            notificationManager()?.notify(NOTIFICATION_ID, notification)
        }
        // Do not auto-restart with a null intent if the process is killed:
        // Dart owns the download queue and re-arms the service itself.
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        started = false
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } else {
            @Suppress("DEPRECATION")
            stopForeground(true)
        }
        super.onDestroy()
    }

    private fun notificationManager(): NotificationManager? =
        getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager

    private fun ensureChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = notificationManager() ?: return
        if (manager.getNotificationChannel(CHANNEL_ID) != null) return
        val channel = NotificationChannel(
            CHANNEL_ID,
            "视频缓存",
            NotificationManager.IMPORTANCE_LOW,
        ).apply {
            description = "显示视频缓存进度，保持后台下载不被系统冻结"
            setShowBadge(false)
            enableVibration(false)
            setSound(null, null)
        }
        manager.createNotificationChannel(channel)
    }

    private fun contentIntent(): PendingIntent? {
        val launch = packageManager.getLaunchIntentForPackage(packageName)
            ?: return null
        launch.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
        var flags = PendingIntent.FLAG_UPDATE_CURRENT
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            flags = flags or PendingIntent.FLAG_IMMUTABLE
        }
        return PendingIntent.getActivity(this, 0, launch, flags)
    }

    private fun buildNotification(
        title: String,
        text: String,
        progress: Int,
    ): Notification {
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        builder
            .setContentTitle(title)
            .setContentText(text)
            .setSmallIcon(android.R.drawable.stat_sys_download)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
        contentIntent()?.let(builder::setContentIntent)
        if (progress in 0..100) {
            builder.setProgress(100, progress, false)
        } else {
            builder.setProgress(0, 0, true)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP) {
            builder.setVisibility(Notification.VISIBILITY_PUBLIC)
        }
        return builder.build()
    }
}
