package dev.pylon.pylon

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build

/**
 * Notifications about sessions while Pylon is in the background: one
 * ended, or its program rang the bell. The title is the host's name as the
 * principal gave it and the text is Pylon's own: nothing the host sent (its
 * title or output) is ever shown in one. On the lock screen only "Pylon:
 * a session needs attention" shows (the private version), since a host's
 * name is the principal's business. Cleared when Pylon comes to the front.
 */
object SessionNotes {
    private const val CHANNEL = "sessions"
    private const val TAG = "session"

    fun post(ctx: Context, id: Int, title: String, text: String) {
        val nm = ctx.getSystemService(NotificationManager::class.java) ?: return
        if (Build.VERSION.SDK_INT >= 26) {
            nm.createNotificationChannel(NotificationChannel(CHANNEL, "Sessions", NotificationManager.IMPORTANCE_DEFAULT).apply {
                description = "A session ended or rang the bell while Pylon was in the background"
            })
        }
        val open = PendingIntent.getActivity(ctx, 0, Intent(ctx, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP), PendingIntent.FLAG_IMMUTABLE)
        @Suppress("DEPRECATION")
        fun builder() = if (Build.VERSION.SDK_INT >= 26) Notification.Builder(ctx, CHANNEL) else Notification.Builder(ctx)
        val public = builder()
            .setSmallIcon(R.drawable.ic_launcher_monochrome)
            .setContentTitle("Pylon")
            .setContentText("A session needs attention")
            .build()
        val note = builder()
            .setSmallIcon(R.drawable.ic_launcher_monochrome)
            .setContentTitle(title)
            .setContentText(text)
            .setContentIntent(open)
            .setAutoCancel(true)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setPublicVersion(public)
            .build()
        try {
            nm.notify(TAG, id, note)
        } catch (_: SecurityException) {
            // Notifications not allowed: nothing to show them with.
        }
    }

    fun clear(ctx: Context) {
        val nm = ctx.getSystemService(NotificationManager::class.java) ?: return
        for (n in nm.activeNotifications) {
            if (n.tag == TAG) nm.cancel(TAG, n.id)
        }
    }
}
