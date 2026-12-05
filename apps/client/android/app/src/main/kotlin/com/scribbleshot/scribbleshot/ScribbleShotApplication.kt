package com.scribbleshot.scribbleshot

import android.Manifest
import android.app.Application
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.UUID

/** Owns exactly one engine/channel. No service-side network client or polling. */
class ScribbleShotApplication : Application() {
    var activity: MainActivity? = null
    private var flutterEngine: FlutterEngine? = null
    private var channel: MethodChannel? = null
    private var pendingStart: MethodChannel.Result? = null
    private var listening = false
    private var dispatching = false
    private val taps get() = getSharedPreferences("document_tap", MODE_PRIVATE)

    fun engine(): FlutterEngine {
        flutterEngine?.let { return it }
        val engine = FlutterEngine(this)
        flutterEngine = engine
        channel = MethodChannel(engine.dartExecutor.binaryMessenger, "com.scribbleshot/background")
            .also { it.setMethodCallHandler(::handleCall) }
        engine.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint.createDefault())
        return engine
    }

    internal fun handleCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "start" -> start(result)
            "isEnabled" -> result.success(KeepAliveService.running && BackgroundNotifications.enabled(this))
            "stop" -> {
                finishStart(false)
                KeepAliveService.stop(this)
                result.success(null)
            }
            "playArrivalSound" -> {
                BackgroundNotifications.playArrivalSound(this)
                result.success(null)
            }
            "notifyDocument" -> {
                val id = call.argument<String>("id")
                val title = call.argument<String>("title")
                if (id.isNullOrBlank() || title == null) {
                    result.error("invalid_document", "A document id and title are required", null)
                } else {
                    // The Dart caller decides whether the UI is backgrounded.
                    // Do not post after the user has stopped background delivery.
                    if (KeepAliveService.running && BackgroundNotifications.enabled(this)) {
                        BackgroundNotifications.document(this, id, title)
                    }
                    result.success(null)
                }
            }
            "initialDocument" -> {
                val id = if (dispatching) null else taps.getString("id", null)
                if (id != null) taps.edit().clear().commit()
                result.success(id)
            }
            "onDocumentOpened" -> {
                listening = call.arguments == true
                result.success(null)
                dispatchDocument()
            }
            else -> result.notImplemented()
        }
    }

    private fun start(result: MethodChannel.Result) {
        val host = activity
        // Opt-in must originate from a visible activity, never a background auto-start.
        if (host == null || !host.isForeground || pendingStart != null) {
            result.success(false)
            return
        }
        pendingStart = result
        BackgroundNotifications.createChannels(this)
        if (Build.VERSION.SDK_INT >= 33 &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            host.requestPermissions(
                arrayOf(Manifest.permission.POST_NOTIFICATIONS), NOTIFICATION_PERMISSION_REQUEST,
            )
        } else {
            startAfterPermission()
        }
    }

    fun startAfterPermission() {
        if (pendingStart == null) return
        if (activity == null || !BackgroundNotifications.enabled(this)) {
            finishStart(false)
            return
        }
        try {
            val intent = Intent(this, KeepAliveService::class.java)
            if (Build.VERSION.SDK_INT >= 26) startForegroundService(intent) else startService(intent)
            // Result is completed only after Service.startForeground has succeeded.
        } catch (_: RuntimeException) {
            finishStart(false)
        }
    }

    fun finishStart(enabled: Boolean) {
        pendingStart?.success(enabled)
        pendingStart = null
    }

    fun openDocument(intent: Intent) {
        val id = intent.getStringExtra(BackgroundNotifications.DOCUMENT_ID) ?: return
        if (id.isBlank()) return
        // Synchronous persistence covers engine startup and process recreation.
        taps.edit().putString("id", id).putString("token", UUID.randomUUID().toString()).commit()
        intent.removeExtra(BackgroundNotifications.DOCUMENT_ID)
        dispatchDocument()
    }

    private fun dispatchDocument() {
        val bridge = channel ?: return
        if (!listening || dispatching) return
        val id = taps.getString("id", null) ?: return
        val token = taps.getString("token", null)
        dispatching = true
        bridge.invokeMethod("openDocument", id, object : MethodChannel.Result {
            override fun success(result: Any?) {
                dispatching = false
                if (result == true) {
                    if (taps.getString("token", null) == token) taps.edit().clear().commit()
                    dispatchDocument()
                }
            }

            override fun error(code: String, message: String?, details: Any?) {
                dispatching = false // Keep the tap for initialDocument or the next listener.
            }

            override fun notImplemented() {
                dispatching = false
                listening = false
            }
        })
    }

    companion object {
        const val NOTIFICATION_PERMISSION_REQUEST = 4701
    }
}
