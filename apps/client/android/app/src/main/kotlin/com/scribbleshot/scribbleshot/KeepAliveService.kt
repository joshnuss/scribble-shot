package com.scribbleshot.scribbleshot

import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder

/** Only promotes the existing Dart process; it never creates an engine or connection. */
class KeepAliveService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val app = application as ScribbleShotApplication
        if (intent?.action == BackgroundNotifications.STOP_ACTION) {
            app.finishStart(false)
            running = false
            stopSelf()
            return START_NOT_STICKY
        }
        try {
            BackgroundNotifications.createChannels(this)
            val notification = BackgroundNotifications.keepAlive(this)
            if (Build.VERSION.SDK_INT >= 29) {
                startForeground(
                    BackgroundNotifications.SERVICE_ID, notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE,
                )
            } else {
                startForeground(BackgroundNotifications.SERVICE_ID, notification)
            }
            running = true
            app.finishStart(true)
        } catch (_: RuntimeException) {
            running = false
            app.finishStart(false)
            stopSelf()
        }
        // No unattended restart after force-stop/process death. Re-open and opt in again.
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        running = false
        stopForeground(STOP_FOREGROUND_REMOVE)
        super.onDestroy()
    }

    companion object {
        var running = false
            private set

        fun stop(context: Context) {
            // Queries and document posts see opt-out immediately, before onDestroy.
            running = false
            context.stopService(Intent(context, KeepAliveService::class.java))
        }
    }
}
