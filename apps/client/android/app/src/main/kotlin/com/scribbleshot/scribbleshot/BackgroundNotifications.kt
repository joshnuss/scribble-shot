package com.scribbleshot.scribbleshot

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.MediaPlayer
import android.media.RingtoneManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import java.io.IOException

internal object BackgroundNotifications {
    const val SERVICE_ID = 4701
    const val DOCUMENT_ID = "com.scribbleshot.document"
    const val STOP_ACTION = "com.scribbleshot.stop_background"
    private const val SERVICE_CHANNEL = "background_connection"
    private const val DOCUMENT_CHANNEL = "new_documents"
    private val soundHandler = Handler(Looper.getMainLooper())
    private var arrivalPlayer: MediaPlayer? = null
    private val stopArrival = Runnable { stopArrivalSound() }

    private fun manager(context: Context) = context.getSystemService(NotificationManager::class.java)

    fun createChannels(context: Context) {
        if (Build.VERSION.SDK_INT >= 26) {
            manager(context).createNotificationChannels(listOf(
                NotificationChannel(SERVICE_CHANNEL, "Background connection", NotificationManager.IMPORTANCE_LOW)
                    .apply { description = "Keeps ScribbleShot available for your desktop connection" },
                NotificationChannel(DOCUMENT_CHANNEL, "New documents", NotificationManager.IMPORTANCE_DEFAULT),
            ))
        }
    }

    private fun notificationsAllowed(context: Context): Boolean {
        if (Build.VERSION.SDK_INT >= 33 &&
            context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) return false
        return manager(context).areNotificationsEnabled()
    }

    fun enabled(context: Context): Boolean {
        if (!notificationsAllowed(context)) return false
        val manager = manager(context)
        if (Build.VERSION.SDK_INT >= 26) {
            for (id in listOf(SERVICE_CHANNEL, DOCUMENT_CHANNEL)) {
                if (manager.getNotificationChannel(id)?.importance == NotificationManager.IMPORTANCE_NONE) return false
            }
        }
        return true
    }

    private fun arrivalSound(context: Context): Uri? {
        val audio = context.getSystemService(AudioManager::class.java)
        val manager = manager(context)
        if (!notificationsAllowed(context) ||
            audio.ringerMode != AudioManager.RINGER_MODE_NORMAL ||
            audio.getStreamVolume(AudioManager.STREAM_NOTIFICATION) == 0 ||
            audio.isStreamMute(AudioManager.STREAM_NOTIFICATION) ||
            manager.currentInterruptionFilter != NotificationManager.INTERRUPTION_FILTER_ALL
        ) return null
        val uri = if (Build.VERSION.SDK_INT >= 26) {
            val channel = manager.getNotificationChannel(DOCUMENT_CHANNEL) ?: return null
            if (channel.importance < NotificationManager.IMPORTANCE_DEFAULT) return null
            if (Build.VERSION.SDK_INT >= 28 && channel.group?.let {
                    manager.getNotificationChannelGroup(it)?.isBlocked
                } == true
            ) return null
            channel.sound ?: return null
        } else {
            RingtoneManager.getDefaultUri(RingtoneManager.TYPE_NOTIFICATION)
        }
        // A default URI can resolve to "None". Never substitute an audible fallback.
        return if (RingtoneManager.isDefault(uri)) {
            RingtoneManager.getActualDefaultRingtoneUri(context, RingtoneManager.getDefaultType(uri))
        } else uri
    }

    /** Dart owns arrival/deduplication policy; this is never called by document(). */
    fun playArrivalSound(app: ScribbleShotApplication) {
        if (app.activity?.isForeground != true) return
        stopArrivalSound()
        try {
            createChannels(app)
            val uri = arrivalSound(app) ?: return
            val player = MediaPlayer()
            arrivalPlayer = player
            player.setAudioAttributes(AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_NOTIFICATION)
                .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                .build())
            player.setOnPreparedListener {
                if (arrivalPlayer !== player) return@setOnPreparedListener
                // Preparation is asynchronous; recheck visibility and mute/DND before starting.
                try {
                    if (app.activity?.isForeground == true && arrivalSound(app) == uri) {
                        player.start()
                        soundHandler.postDelayed(stopArrival, 700)
                    } else stopArrivalSound()
                } catch (_: RuntimeException) {
                    stopArrivalSound()
                }
            }
            player.setOnCompletionListener { if (arrivalPlayer === player) stopArrivalSound() }
            player.setOnErrorListener { _, _, _ ->
                if (arrivalPlayer === player) stopArrivalSound()
                true
            }
            player.setDataSource(app, uri)
            // Also bound loading time: no delayed cue after an unavailable/slow sound provider.
            soundHandler.postDelayed(stopArrival, 1000)
            player.prepareAsync()
        } catch (_: IOException) {
            stopArrivalSound()
        } catch (_: RuntimeException) {
            // Permissions, sound providers and audio devices can disappear between checks.
            stopArrivalSound()
        }
    }

    fun stopArrivalSound() {
        soundHandler.removeCallbacks(stopArrival)
        arrivalPlayer?.release()
        arrivalPlayer = null
    }

    private fun builder(context: Context, channel: String): Notification.Builder =
        (if (Build.VERSION.SDK_INT >= 26) Notification.Builder(context, channel) else Notification.Builder(context))
            .setSmallIcon(R.drawable.ic_notification)
            .setVisibility(Notification.VISIBILITY_PRIVATE)

    private fun openApp(context: Context, id: String? = null): PendingIntent {
        val intent = Intent(context, MainActivity::class.java)
            .setFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
        if (id != null) {
            // Identity is the full encoded id, not a hash that could collide with another document.
            intent.data = Uri.Builder().scheme("scribbleshot").authority("document").appendPath(id).build()
            intent.putExtra(DOCUMENT_ID, id)
        }
        return PendingIntent.getActivity(
            context, 0, intent, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }

    fun keepAlive(context: Context): Notification {
        val stop = PendingIntent.getService(
            context, 0, Intent(context, KeepAliveService::class.java).setAction(STOP_ACTION),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        return builder(context, SERVICE_CHANNEL)
            .setContentTitle("ScribbleShot background connection")
            .setContentText("Enabled for your desktop. Delivery depends on network and battery settings.")
            .setContentIntent(openApp(context))
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .addAction(Notification.Action.Builder(null, "Stop", stop).build())
            .build()
    }

    fun document(context: Context, id: String, title: String) {
        val notification = builder(context, DOCUMENT_CHANNEL)
            .setContentTitle(title.ifBlank { "New document" })
            .setContentText("Tap to annotate in ScribbleShot")
            .setContentIntent(openApp(context, id))
            .setAutoCancel(true)
            .build()
        try {
            manager(context).notify("document:$id", 0, notification)
        } catch (_: SecurityException) {
            // Notification permission can be revoked between the check and notify().
        }
    }
}
