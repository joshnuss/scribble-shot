package com.scribbleshot.scribbleshot

import android.content.Context
import android.content.Intent
import android.os.Bundle
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    private val app get() = application as ScribbleShotApplication
    var isForeground = false
        private set

    override fun onCreate(savedInstanceState: Bundle?) {
        // Persist the launch document before Dart can ask for initialDocument.
        if (savedInstanceState == null) app.openDocument(intent)
        app.activity = this
        super.onCreate(savedInstanceState)
    }

    override fun provideFlutterEngine(context: Context): FlutterEngine = app.engine()

    // Activity destruction (including removing its task) must not destroy the socket's isolate.
    override fun shouldDestroyEngineWithHost(): Boolean = false

    override fun onResume() {
        super.onResume()
        isForeground = true
    }

    override fun onPause() {
        isForeground = false
        BackgroundNotifications.stopArrivalSound()
        super.onPause()
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        app.openDocument(intent)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == ScribbleShotApplication.NOTIFICATION_PERMISSION_REQUEST) {
            app.startAfterPermission()
        }
    }

    override fun onDestroy() {
        if (app.activity === this) {
            app.activity = null
            app.finishStart(false)
        }
        super.onDestroy()
    }
}
