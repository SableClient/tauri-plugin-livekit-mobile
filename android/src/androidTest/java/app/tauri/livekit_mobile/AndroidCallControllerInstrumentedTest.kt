package app.tauri.livekit_mobile

import android.app.Activity
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.media.AudioManager
import android.os.SystemClock
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import app.tauri.plugin.Plugin
import java.util.concurrent.CompletableFuture
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.TimeUnit
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class AndroidCallControllerInstrumentedTest {
    private val instrumentation = InstrumentationRegistry.getInstrumentation()
    private val context: Context = instrumentation.targetContext
    private val audio = context.getSystemService(AudioManager::class.java)
    private val expired = CopyOnWriteArrayList<String>()
    private lateinit var activity: Activity
    private lateinit var controller: AndroidCallController

    @Before
    fun setUp() {
        instrumentation.uiAutomation.grantRuntimePermission(
            context.packageName, android.Manifest.permission.POST_NOTIFICATIONS,
        )
        assertTrue(LivekitMobileForegroundService.postIncomingCall(context, "ring", "Ada"))
        activity = instrumentation.startActivitySync(
            Intent(context, IncomingCallActivity::class.java)
                .putExtra(LivekitMobileForegroundService.EXTRA_CALL_ID, "ring")
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
        )
        controller = AndroidCallController(
            context,
            object : Plugin(activity) {},
            onRingExpired = { expired.add(it) },
        )
    }

    @After
    fun tearDown() {
        controller.reset()
        awaitMode(AudioManager.MODE_NORMAL)
        context.getSystemService(NotificationManager::class.java).cancelAll()
        instrumentation.runOnMainSync { activity.finish() }
    }

    @Test
    fun anUnansweredCallStopsRingingWithoutTheHost() {
        controller.reportIncomingCall("ring", "Ada", RING_MS)
        assertEquals(AudioManager.MODE_RINGTONE, awaitMode(AudioManager.MODE_RINGTONE))
        assertEquals(AudioManager.MODE_NORMAL, awaitMode(AudioManager.MODE_NORMAL))
        assertEquals(listOf("ring"), expired.toList())
        assertTrue(controller.drainPendingActions().isEmpty())
    }

    @Test
    fun anAnsweredCallOutlivesTheRing() {
        controller.reportIncomingCall("ring", "Ada", RING_MS)
        assertEquals(AudioManager.MODE_RINGTONE, awaitMode(AudioManager.MODE_RINGTONE))
        controller.answerCallFromNotification("ring") {}
        SystemClock.sleep(RING_MS + 2_000L)
        assertEquals(AudioManager.MODE_IN_COMMUNICATION, audio.mode)
        assertTrue(expired.isEmpty())
    }

    @Test
    fun aCallEndedBeforeTelecomTookItDoesNotStayInTelecom() {
        val added = CompletableFuture<Boolean>()
        val ended = CompletableFuture<Boolean>()
        instrumentation.runOnMainSync {
            controller.reportIncomingCall("ring", "Ada", RING_MS) { added.complete(it) }
        }
        instrumentation.runOnMainSync { controller.endCall("ring") { ended.complete(it) } }
        assertTrue(ended.get(10, TimeUnit.SECONDS))
        assertFalse(added.get(10, TimeUnit.SECONDS))
        SystemClock.sleep(1_000)
        assertEquals(AudioManager.MODE_NORMAL, audio.mode)
    }

    private fun awaitMode(mode: Int): Int {
        val deadline = SystemClock.uptimeMillis() + RING_MS + 5_000L
        while (audio.mode != mode && SystemClock.uptimeMillis() < deadline) SystemClock.sleep(50)
        return audio.mode
    }

    private companion object {
        const val RING_MS = 4_000L
    }
}
