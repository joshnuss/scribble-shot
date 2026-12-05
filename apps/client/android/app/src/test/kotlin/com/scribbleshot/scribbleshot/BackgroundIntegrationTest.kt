package com.scribbleshot.scribbleshot

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationChannelGroup
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.RingtoneManager
import android.net.Uri
import android.os.Looper
import android.provider.Settings
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.android.controller.ActivityController
import org.robolectric.shadows.ShadowMediaPlayer
import org.robolectric.shadows.util.DataSource
import java.io.IOException
import java.time.Duration

/** JVM Android simulations, not evidence of Doze or physical-device delivery. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [28, 34], application = ScribbleShotApplication::class)
class BackgroundIntegrationTest {
    private lateinit var app: ScribbleShotApplication
    private val players = mutableListOf<ShadowMediaPlayer>()
    private val sound = Uri.parse("content://media/internal/audio/media/42")

    @Before
    fun setup() {
        app = RuntimeEnvironment.getApplication() as ScribbleShotApplication
        app.getSharedPreferences("document_tap", Context.MODE_PRIVATE).edit().clear().commit()
        shadowOf(app).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        app.getSystemService(AudioManager::class.java).apply {
            ringerMode = AudioManager.RINGER_MODE_NORMAL
            setStreamVolume(AudioManager.STREAM_NOTIFICATION, 5, 0)
        }
        val manager = app.getSystemService(NotificationManager::class.java)
        shadowOf(manager).setNotificationPolicyAccessGranted(true)
        manager.setInterruptionFilter(NotificationManager.INTERRUPTION_FILTER_ALL)
        Settings.System.putString(app.contentResolver, Settings.System.NOTIFICATION_SOUND, sound.toString())
        ShadowMediaPlayer.addMediaInfo(DataSource.toDataSource(app, sound), ShadowMediaPlayer.MediaInfo(5000, 0))
        ShadowMediaPlayer.setCreateListener { _, player -> players.add(player) }
    }

    @After
    fun cleanup() {
        BackgroundNotifications.stopArrivalSound()
    }

    private fun foreground(): ActivityController<MainActivity> {
        // No Flutter engine/JNI on the JVM: set only the native activity visibility input.
        val controller = Robolectric.buildActivity(MainActivity::class.java)
        app.activity = controller.get()
        MainActivity::class.java.getDeclaredField("isForeground").apply {
            isAccessible = true
            setBoolean(app.activity, true)
        }
        return controller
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
        BackgroundNotifications.createChannels(app)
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
        BackgroundNotifications.createChannels(app)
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
        BackgroundNotifications.createChannels(app)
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

    @Test
    fun `arrival cue is foreground only`() {
        assertNull(call("playArrivalSound"))
        assertTrue(players.isEmpty())
        app.activity = Robolectric.buildActivity(MainActivity::class.java).get()
        call("playArrivalSound")
        assertTrue(players.isEmpty())
    }

    @Test
    fun `foreground cue uses selected channel sound with notification usage and releases after 700ms`() {
        foreground()
        val customSound = Uri.parse("content://media/internal/audio/media/99")
        ShadowMediaPlayer.addMediaInfo(DataSource.toDataSource(app, customSound), ShadowMediaPlayer.MediaInfo(5000, 0))
        val manager = app.getSystemService(NotificationManager::class.java)
        manager.createNotificationChannel(NotificationChannel("new_documents", "Documents", NotificationManager.IMPORTANCE_DEFAULT).apply {
            setSound(customSound, AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_NOTIFICATION).build())
        })
        assertNull(call("playArrivalSound"))
        shadowOf(Looper.getMainLooper()).idle()
        val player = players.single()
        assertEquals(DataSource.toDataSource(app, customSound), player.dataSource)
        assertEquals(AudioAttributes.USAGE_NOTIFICATION, player.audioAttributes.usage)
        assertEquals(AudioAttributes.CONTENT_TYPE_SONIFICATION, player.audioAttributes.contentType)
        assertTrue(player.isReallyPlaying)
        assertEquals(0, manager.activeNotifications.size)
        assertFalse(KeepAliveService.running)
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(699))
        assertTrue(player.isReallyPlaying)
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(1))
        assertEquals(ShadowMediaPlayer.State.END, player.state)
        assertFalse(player.isReallyPlaying)
    }

    @Test
    fun `ringer silent and vibrate and zero or muted notification volume suppress cue`() {
        foreground()
        val audio = app.getSystemService(AudioManager::class.java)
        for (mode in listOf(AudioManager.RINGER_MODE_SILENT, AudioManager.RINGER_MODE_VIBRATE)) {
            audio.ringerMode = mode
            call("playArrivalSound")
            assertTrue(players.isEmpty())
        }
        audio.ringerMode = AudioManager.RINGER_MODE_NORMAL
        audio.setStreamVolume(AudioManager.STREAM_NOTIFICATION, 0, 0)
        call("playArrivalSound")
        assertTrue(players.isEmpty())
        audio.setStreamVolume(AudioManager.STREAM_NOTIFICATION, 5, 0)
        shadowOf(audio).setIsStreamMute(AudioManager.STREAM_NOTIFICATION, true)
        call("playArrivalSound")
        assertTrue(players.isEmpty())
    }

    @Test
    fun `all DND modes except all suppress cue even priority mode`() {
        foreground()
        val manager = app.getSystemService(NotificationManager::class.java)
        for (filter in listOf(NotificationManager.INTERRUPTION_FILTER_NONE,
            NotificationManager.INTERRUPTION_FILTER_PRIORITY, NotificationManager.INTERRUPTION_FILTER_ALARMS,
            NotificationManager.INTERRUPTION_FILTER_UNKNOWN)) {
            manager.setInterruptionFilter(filter)
            call("playArrivalSound")
            assertTrue(players.isEmpty())
        }
    }

    @Test
    fun `app notifications blocked suppress cue`() {
        foreground()
        shadowOf(app.getSystemService(NotificationManager::class.java)).setNotificationsEnabled(false)
        call("playArrivalSound")
        assertTrue(players.isEmpty())
    }

    @Test
    @Config(sdk = [34])
    fun `notification permission denied suppresses cue`() {
        foreground()
        shadowOf(app).denyPermissions(Manifest.permission.POST_NOTIFICATIONS)
        call("playArrivalSound")
        assertTrue(players.isEmpty())
    }

    @Test
    fun `silent channel suppresses cue`() {
        foreground()
        app.getSystemService(NotificationManager::class.java).createNotificationChannel(
            NotificationChannel("new_documents", "Documents", NotificationManager.IMPORTANCE_DEFAULT).apply {
                setSound(null, null)
            },
        )
        call("playArrivalSound")
        assertTrue(players.isEmpty())
    }

    @Test
    fun `low importance and blocked document channel suppress cue`() {
        foreground()
        val manager = app.getSystemService(NotificationManager::class.java)
        for (importance in listOf(NotificationManager.IMPORTANCE_LOW, NotificationManager.IMPORTANCE_NONE)) {
            manager.createNotificationChannel(NotificationChannel("new_documents", "Documents", importance))
            call("playArrivalSound")
            assertTrue(players.isEmpty())
        }
    }

    @Test
    fun `blocked document channel group suppresses cue`() {
        foreground()
        val manager = app.getSystemService(NotificationManager::class.java)
        val group = NotificationChannelGroup("documents", "Documents")
        // Blocking is a user-only platform operation; emulate its result, not an app setting.
        NotificationChannelGroup::class.java.getDeclaredMethod("setBlocked", Boolean::class.javaPrimitiveType)
            .invoke(group, true)
        manager.createNotificationChannelGroup(group)
        manager.createNotificationChannel(NotificationChannel("new_documents", "Documents", NotificationManager.IMPORTANCE_DEFAULT).apply {
            setGroup("documents")
        })
        call("playArrivalSound")
        assertTrue(players.isEmpty())
    }

    @Test
    fun `default sound set to none suppresses cue without fallback`() {
        foreground()
        Settings.System.putString(app.contentResolver, Settings.System.NOTIFICATION_SOUND, null)
        assertNull(RingtoneManager.getActualDefaultRingtoneUri(app, RingtoneManager.TYPE_NOTIFICATION))
        call("playArrivalSound")
        assertTrue(players.isEmpty())
    }

    @Test
    fun `foreground and mute are rechecked after asynchronous preparation`() {
        foreground()
        call("playArrivalSound")
        app.activity = null
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(ShadowMediaPlayer.State.END, players.single().state)
        foreground()
        call("playArrivalSound")
        app.getSystemService(AudioManager::class.java).ringerMode = AudioManager.RINGER_MODE_VIBRATE
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(ShadowMediaPlayer.State.END, players.last().state)
        assertTrue(players.none { it.isReallyPlaying })
    }

    @Test
    fun `new cue replaces rather than overlaps prior sound and stop releases it`() {
        foreground()
        call("playArrivalSound")
        shadowOf(Looper.getMainLooper()).idle()
        call("playArrivalSound")
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(2, players.size)
        assertEquals(ShadowMediaPlayer.State.END, players.first().state)
        assertTrue(players.last().isReallyPlaying)
        BackgroundNotifications.stopArrivalSound()
        assertEquals(ShadowMediaPlayer.State.END, players.last().state)
    }

    @Test
    fun `activity pause stops cue immediately`() {
        val activity = foreground()
        call("playArrivalSound")
        shadowOf(Looper.getMainLooper()).idle()
        assertTrue(players.single().isReallyPlaying)
        activity.pause()
        assertFalse(activity.get().isForeground)
        assertEquals(ShadowMediaPlayer.State.END, players.single().state)
    }

    @Test
    @Config(sdk = [24])
    fun `pre channel Android uses system notification sound`() {
        foreground()
        call("playArrivalSound")
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(DataSource.toDataSource(app, sound), players.single().dataSource)
        assertEquals(AudioAttributes.USAGE_NOTIFICATION, players.single().audioAttributes.usage)
        assertTrue(players.single().isReallyPlaying)
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(700))
        assertEquals(ShadowMediaPlayer.State.END, players.single().state)
    }

    @Test
    fun `slow preparation times out without later playback`() {
        foreground()
        ShadowMediaPlayer.addMediaInfo(DataSource.toDataSource(app, sound), ShadowMediaPlayer.MediaInfo(5000, 2000))
        call("playArrivalSound")
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(1000))
        assertEquals(ShadowMediaPlayer.State.END, players.single().state)
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(2000))
        assertFalse(players.single().isReallyPlaying)
    }

    @Test
    fun `unavailable sound is best effort and releases player`() {
        foreground()
        ShadowMediaPlayer.addException(DataSource.toDataSource(app, sound), IOException("Sound removed"))
        assertNull(call("playArrivalSound"))
        assertEquals(ShadowMediaPlayer.State.END, players.single().state)
    }

    @Test
    fun `background document notification does not start a separate cue`() {
        val controller = Robolectric.buildService(KeepAliveService::class.java).create()
        controller.get().onStartCommand(Intent(), 0, 1)
        call("notifyDocument", mapOf("id" to "new-image", "title" to "Image"))
        val notifications = app.getSystemService(NotificationManager::class.java).activeNotifications
        assertEquals(1, notifications.count { it.tag == "document:new-image" })
        assertEquals("new_documents", notifications.single { it.tag == "document:new-image" }.notification.channelId)
        assertTrue(players.isEmpty())
        controller.destroy()
    }
}
