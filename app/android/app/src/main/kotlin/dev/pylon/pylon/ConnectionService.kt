package dev.pylon.pylon

import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.os.SystemClock

/**
 * Keeps Pylon's network while it has connections open. Android blocks the
 * network of an app that is not in front and destroys its TCP sockets a few
 * seconds later (blocked reason APP_BACKGROUND): an SSH session ended as
 * soon as the principal looked at another app, and a login ended while
 * Symbolon's consent sheet was in front, before they could sign. An app
 * with a foreground service keeps its network, and the notification says
 * that connections are open.
 *
 * Started and updated with the number of live connections (EXTRA_COUNT);
 * stopped at 0.
 *
 * It also wakes the phone briefly every few minutes while connections are
 * open (SPEC 9.8). In deep sleep nothing of Pylon runs, so a Pylon-protocol
 * client sends nothing, and pylond lets a client go after 15 minutes
 * without a word: a phone asleep in a pocket longer than that lost its
 * session, and only a fresh login (a new signature) brought it back. Every
 * WAKE_EVERY_MS an alarm that fires in deep sleep ([LinkAlarm]) holds the
 * CPU for WAKE_HOLD_MS: the client sees it slept (its two clocks) and
 * starts a handshake at once, which pylond answers, and the link lives on.
 * Exact when the principal allowed exact alarms, else as close as Android
 * allows; it costs a few seconds awake every few minutes, and only while
 * something is open.
 */
class ConnectionService : Service() {
    companion object {
        private const val CHANNEL = "connections"
        private const val ID = 1
        private const val EXTRA_COUNT = "count"
        private const val WAKE_EVERY_MS = 5 * 60 * 1000L
        private const val WAKE_HOLD_MS = 8 * 1000L

        /** Live connections: the service runs while there are any. */
        fun update(ctx: Context, count: Int) {
            val i = Intent(ctx, ConnectionService::class.java).putExtra(EXTRA_COUNT, count)
            when {
                count <= 0 -> ctx.stopService(i)
                Build.VERSION.SDK_INT >= 26 -> ctx.startForegroundService(i)
                else -> ctx.startService(i)
            }
            if (count > 0) scheduleWake(ctx) else cancelWake(ctx)
        }

        private fun wakeIntent(ctx: Context) =
            PendingIntent.getBroadcast(ctx, 0, Intent(ctx, LinkAlarm::class.java), PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)

        /** The next wake, WAKE_EVERY_MS from now, firing in deep sleep too. */
        fun scheduleWake(ctx: Context) {
            val am = ctx.getSystemService(AlarmManager::class.java) ?: return
            val at = SystemClock.elapsedRealtime() + WAKE_EVERY_MS
            val pi = wakeIntent(ctx)
            try {
                if (Build.VERSION.SDK_INT < 31 || am.canScheduleExactAlarms()) {
                    am.setExactAndAllowWhileIdle(AlarmManager.ELAPSED_REALTIME_WAKEUP, at, pi)
                } else {
                    am.setAndAllowWhileIdle(AlarmManager.ELAPSED_REALTIME_WAKEUP, at, pi)
                }
            } catch (_: SecurityException) {
                am.setAndAllowWhileIdle(AlarmManager.ELAPSED_REALTIME_WAKEUP, at, pi)
            }
        }

        fun cancelWake(ctx: Context) {
            ctx.getSystemService(AlarmManager::class.java)?.cancel(wakeIntent(ctx))
        }

        /** Holds the CPU long enough for the clients to notice and shake hands. */
        fun holdAwake(ctx: Context) {
            val pm = ctx.getSystemService(PowerManager::class.java) ?: return
            pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "pylon:link").acquire(WAKE_HOLD_MS)
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val n = intent?.getIntExtra(EXTRA_COUNT, 1) ?: 1
        if (Build.VERSION.SDK_INT >= 26) {
            getSystemService(NotificationManager::class.java).createNotificationChannel(NotificationChannel(CHANNEL, "Open connections", NotificationManager.IMPORTANCE_LOW).apply {
                description = "Shown while Pylon keeps SSH and Pylon connections open"
                setShowBadge(false)
            })
        }
        val open = PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP), PendingIntent.FLAG_IMMUTABLE)
        val text = if (n == 1) "1 connection open" else "$n connections open"
        @Suppress("DEPRECATION")
        val b = if (Build.VERSION.SDK_INT >= 26) Notification.Builder(this, CHANNEL) else Notification.Builder(this)
        val note = b
            .setSmallIcon(R.drawable.ic_launcher_monochrome)
            .setContentTitle("Pylon")
            .setContentText(text)
            .setContentIntent(open)
            .setOngoing(true)
            .setCategory(Notification.CATEGORY_SERVICE)
            .build()
        if (Build.VERSION.SDK_INT >= 34) {
            startForeground(ID, note, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
        } else {
            startForeground(ID, note)
        }
        return START_NOT_STICKY
    }

    // The task swiped away: the connections' processes end with the app.
    override fun onTaskRemoved(rootIntent: Intent?) {
        cancelWake(this)
        stopSelf()
        super.onTaskRemoved(rootIntent)
    }

    override fun onDestroy() {
        cancelWake(this)
        super.onDestroy()
    }
}

/**
 * ConnectionService's wake: a few seconds of CPU for the open connections'
 * processes, then the next one (none once the service has stopped and
 * cancelled it).
 */
class LinkAlarm : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        ConnectionService.holdAwake(context)
        ConnectionService.scheduleWake(context)
    }
}
