package nl.niek.doorbellcompanion

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.os.Build
import android.os.IBinder

/** Keeps Android from suspending the answered call's WebRTC connection after Home. */
class CallPlaybackService : Service() {
    companion object {
        const val RETURN_TO_CALL = "nl.niek.doorbellcompanion.RETURN_TO_CALL"
        private const val CHANNEL = "doorbell_ongoing_calls"
        private const val ID = 2
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val channel = NotificationChannel(
            CHANNEL, getString(R.string.androidOngoingCalls), NotificationManager.IMPORTANCE_LOW,
        )
        getSystemService(NotificationManager::class.java).createNotificationChannel(channel)
        val open = Intent(this, CallActivity::class.java)
            .setAction(RETURN_TO_CALL)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
        val pending = PendingIntent.getActivity(this, 0, open, PendingIntent.FLAG_IMMUTABLE)
        val builder = Notification.Builder(this, CHANNEL)
            .setSmallIcon(R.drawable.ic_stat_doorbell)
            .setContentTitle(getString(R.string.androidCallInProgress))
            .setContentText(getString(R.string.androidReturnToCall))
            .setContentIntent(pending)
            .setCategory(Notification.CATEGORY_CALL)
            .setOngoing(true)
        // The call screen is excluded from Recents, so its return action cannot wait.
        if (Build.VERSION.SDK_INT >= 31) {
            builder.setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE)
        }
        startForeground(ID, builder.build())
        return START_NOT_STICKY
    }
}
