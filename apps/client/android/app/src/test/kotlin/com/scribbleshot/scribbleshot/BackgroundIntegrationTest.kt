package com.scribbleshot.scribbleshot

import android.Manifest
import android.app.Notification
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/** JVM Android simulations, not evidence of Doze or physical-device delivery. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [28, 34], application = ScribbleShotApplication::class)
class BackgroundIntegrationTest {
    private lateinit var app: ScribbleShotApplication

    @Before
    fun setup() {
        app = RuntimeEnvironment.getApplication() as ScribbleShotApplication
        app.getSharedPreferences("document_tap", Context.MODE_PRIVATE).edit().clear().commit()
        shadowOf(app).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        BackgroundNotifications.createChannels(app)
    }

    private fun call(method: String, arguments: Any? = null): Any? {
        var value: Any? = Unit
        app.handleCall(MethodCall(method, arguments), object : MethodChannel.Result {
            override fun success(result: Any?) { value = result }
            override fun error(code: String, message: String?, details: Any?) {
                throw AssertionError("$code: $message")
            }
            override fun notImplemented() { throw AssertionError("Not implemented: $method") }
        })
        assertNotEquals("The native call must complete", Unit, value)
        return value
    }

    @Test
    fun `start cannot opt in without a foreground activity`() {
        assertEquals(false, call("start"))
        assertEquals(false, call("isEnabled"))
        assertNull(shadowOf(app).nextStartedService)
    }

    @Test
    fun `initial document survives a new Application instance and is consumed once`() {
        val intent = Intent().putExtra(BackgroundNotifications.DOCUMENT_ID, "document-a")
        app.openDocument(intent)
        assertFalse(intent.hasExtra(BackgroundNotifications.DOCUMENT_ID))
        // Recreate the Application without constructing a Flutter engine.
        val recreated = ScribbleShotApplication()
        val attach = Context::class.java // ContextWrapper owns the protected attach method.
        val method = android.content.ContextWrapper::class.java.getDeclaredMethod("attachBaseContext", attach)
        method.isAccessible = true
        method.invoke(recreated, app.baseContext)
        app = recreated
        assertEquals("document-a", call("initialDocument"))
        assertNull(call("initialDocument"))
    }

    @Test
    fun `latest pending tap wins before Dart registers a listener`() {
        app.openDocument(Intent().putExtra(BackgroundNotifications.DOCUMENT_ID, "old"))
        app.openDocument(Intent().putExtra(BackgroundNotifications.DOCUMENT_ID, "new"))
        assertEquals("new", call("initialDocument"))
        assertNull(call("initialDocument"))
    }

    @Test
    fun `service is foreground and non sticky with a visible stop action`() {
        val controller = Robolectric.buildService(KeepAliveService::class.java).create()
        val service = controller.get()
        assertEquals(Service.START_NOT_STICKY, service.onStartCommand(Intent(), 0, 1))
        assertTrue(KeepAliveService.running)
        assertEquals(true, call("isEnabled"))
        val notification = shadowOf(service).lastForegroundNotification
        assertNotNull(notification)
        assertNotEquals(0, notification.flags and Notification.FLAG_ONGOING_EVENT)
        assertEquals("Stop", notification.actions.single().title)
        assertEquals(
            BackgroundNotifications.STOP_ACTION,
            shadowOf(notification.actions.single().actionIntent).savedIntent.action,
        )
        assertEquals(Service.START_NOT_STICKY, service.onStartCommand(
            Intent().setAction(BackgroundNotifications.STOP_ACTION), 0, 2,
        ))
        assertTrue(shadowOf(service).isStoppedBySelf)
        assertEquals(false, call("isEnabled"))
        controller.destroy()
        assertFalse(KeepAliveService.running)
    }

    @Test
    fun `bridge stop disables native state before service destruction`() {
        val controller = Robolectric.buildService(KeepAliveService::class.java).create()
        controller.get().onStartCommand(Intent(), 0, 1)
        assertEquals(true, call("isEnabled"))
        call("stop")
        assertEquals(false, call("isEnabled"))
        controller.destroy()
    }

    @Test
    fun `document notifications have independent immutable tap intents`() {
        // Aa and BB collide with String.hashCode; full URI/tag identity must distinguish them.
        for (id in listOf("Aa", "BB", "doc / # 3")) BackgroundNotifications.document(app, id, "Image $id")
        val manager = app.getSystemService(NotificationManager::class.java)
        val notifications = manager.activeNotifications
        assertEquals(3, notifications.size)
        for (entry in notifications) {
            val notification = entry.notification
            val pending = notification.contentIntent
            val intent = shadowOf(pending).savedIntent
            val id = intent.getStringExtra(BackgroundNotifications.DOCUMENT_ID)
            assertEquals("document:$id", entry.tag)
            assertEquals(id, intent.data?.lastPathSegment)
            assertEquals(MainActivity::class.java.name, intent.component?.className)
            assertNotEquals(0, notification.flags and Notification.FLAG_AUTO_CANCEL)
            assertEquals(Notification.VISIBILITY_PRIVATE, notification.visibility)
            assertNotEquals(0, shadowOf(pending).flags and PendingIntent.FLAG_IMMUTABLE)
        }
    }

    @Test
    fun `blocked notification channel disables opt in readiness`() {
        assertTrue(BackgroundNotifications.enabled(app))
        val manager = app.getSystemService(NotificationManager::class.java)
        val channel = manager.getNotificationChannel("new_documents")
        channel.importance = NotificationManager.IMPORTANCE_NONE
        manager.createNotificationChannel(channel)
        assertFalse(BackgroundNotifications.enabled(app))
    }

    @Test
    @Config(sdk = [34])
    fun `Android 13 notification permission is required`() {
        shadowOf(app).denyPermissions(Manifest.permission.POST_NOTIFICATIONS)
        assertFalse(BackgroundNotifications.enabled(app))
        shadowOf(app).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        assertTrue(BackgroundNotifications.enabled(app))
    }

    @Test
    fun `bridge suppresses document notifications without the opt in service`() {
        call("notifyDocument", mapOf("id" to "document", "title" to "Image"))
        assertEquals(0, app.getSystemService(NotificationManager::class.java).activeNotifications.size)
    }
}
