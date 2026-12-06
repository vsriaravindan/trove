package app.trove.trove

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.IBinder
import androidx.core.app.NotificationCompat

/**
 * Keeps the Flutter engine (and therefore the sync socket) alive while Trove is
 * in the background.
 *
 * Android kills background processes, which would mean a paired phone could
 * only receive messages while the app is open — exactly the behaviour Trove is
 * meant to avoid. A `dataSync` foreground service with a low-priority
 * notification is the sanctioned way to stay reachable, and the user can turn
 * it off in settings.
 */
class SyncService : Service() {

    companion object {
        private const val CHANNEL_ONGOING = "trove_sync"
        private const val CHANNEL_ALERTS = "trove_alerts"
        private const val NOTIFICATION_ID = 42

        fun createChannels(context: Context) {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
            val manager = context.getSystemService(NotificationManager::class.java) ?: return
            manager.createNotificationChannel(
                NotificationChannel(CHANNEL_ONGOING, "Background sync", NotificationManager.IMPORTANCE_MIN).apply {
                    description = "Keeps Trove reachable on your other devices"
                    setShowBadge(false)
                },
            )
            manager.createNotificationChannel(
                NotificationChannel(CHANNEL_ALERTS, "Alerts", NotificationManager.IMPORTANCE_DEFAULT),
            )
        }

        fun notify(context: Context, id: Int, title: String, body: String) {
            createChannels(context)
            val manager = context.getSystemService(NotificationManager::class.java) ?: return
            val intent = Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP)
            val pending = PendingIntent.getActivity(
                context, 0, intent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            val notification = NotificationCompat.Builder(context, CHANNEL_ALERTS)
                .setSmallIcon(R.drawable.ic_stat_trove)
                .setContentTitle(title)
                .setContentText(body)
                .setContentIntent(pending)
                .setAutoCancel(true)
                .build()
            manager.notify(id, notification)
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        createChannels(this)
        val title = intent?.getStringExtra("title") ?: "Trove"
        val body = intent?.getStringExtra("body") ?: ""
        startForeground(NOTIFICATION_ID, buildNotification(title, body))
        return START_STICKY
    }

    private fun buildNotification(title: String, body: String): Notification {
        val intent = Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP)
        val pending = PendingIntent.getActivity(
            this, 0, intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        return NotificationCompat.Builder(this, CHANNEL_ONGOING)
            .setSmallIcon(R.drawable.ic_stat_trove)
            .setContentTitle(title)
            .setContentText(body)
            .setContentIntent(pending)
            .setOngoing(true)
            .setSilent(true)
            .setPriority(NotificationCompat.PRIORITY_MIN)
            .build()
    }
}
