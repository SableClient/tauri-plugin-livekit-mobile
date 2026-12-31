package app.tauri.livekit_mobile

import android.content.pm.ServiceInfo
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ForegroundServiceStartsTest {
    private val starts = ForegroundServiceStarts()

    @Test
    fun `a stop waits for the start the service has not seen`() {
        starts.requested()
        assertFalse(starts.stop())
        assertTrue(starts.delivered())
    }

    @Test
    fun `a stop waits for every pending start`() {
        starts.requested()
        starts.requested()
        assertFalse(starts.stop())
        assertFalse(starts.delivered())
        assertTrue(starts.delivered())
    }

    @Test
    fun `a running or refused service is stopped directly`() {
        starts.requested()
        assertFalse(starts.delivered())
        starts.requested()
        starts.refused()
        assertTrue(starts.stop())
    }

    @Test
    fun `a new call revokes the stop of the previous one`() {
        starts.requested()
        starts.stop()
        starts.requested()
        assertFalse(starts.delivered())
        assertFalse(starts.delivered())
    }

    @Test
    fun `a refused microphone or camera does not cost the call its service`() {
        val kept =
            ServiceInfo.FOREGROUND_SERVICE_TYPE_PHONE_CALL or
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK
        val all =
            kept or ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE or
                ServiceInfo.FOREGROUND_SERVICE_TYPE_CAMERA
        assertEquals(listOf(all, kept), foregroundTypeAttempts(all))
        assertEquals(listOf(kept), foregroundTypeAttempts(kept))
    }
}
