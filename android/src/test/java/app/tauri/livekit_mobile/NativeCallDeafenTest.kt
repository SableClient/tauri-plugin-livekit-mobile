package app.tauri.livekit_mobile

import io.livekit.android.room.track.Track
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Test

class NativeCallDeafenTest {
    @Test
    fun `deafening unsubscribes microphone and screen share audio`() {
        assertEquals(
            false,
            subscriptionChange(Track.Source.MICROPHONE, desired = true, deafened = true, refused = false),
        )
        assertEquals(
            false,
            subscriptionChange(Track.Source.SCREEN_SHARE_AUDIO, desired = true, deafened = true, refused = false),
        )
    }

    @Test
    fun `undeafening subscribes them again`() {
        assertEquals(
            true,
            subscriptionChange(Track.Source.MICROPHONE, desired = false, deafened = false, refused = false),
        )
        assertEquals(
            true,
            subscriptionChange(Track.Source.SCREEN_SHARE_AUDIO, desired = false, deafened = false, refused = false),
        )
    }

    @Test
    fun `a publication already in the wanted state is left alone`() {
        assertNull(subscriptionChange(Track.Source.MICROPHONE, desired = false, deafened = true, refused = false))
        assertNull(subscriptionChange(Track.Source.MICROPHONE, desired = true, deafened = false, refused = false))
    }

    @Test
    fun `video publications are never touched`() {
        for (source in listOf(Track.Source.CAMERA, Track.Source.SCREEN_SHARE, Track.Source.UNKNOWN)) {
            assertNull(subscriptionChange(source, desired = true, deafened = true, refused = false))
            assertNull(subscriptionChange(source, desired = false, deafened = false, refused = false))
        }
    }

    @Test
    fun `refused media is unsubscribed whatever its source and never comes back`() {
        for (source in Track.Source.entries) {
            for (deafened in listOf(true, false)) {
                assertEquals(false, subscriptionChange(source, desired = true, deafened, refused = true))
                assertNull(subscriptionChange(source, desired = false, deafened, refused = true))
            }
        }
    }

    @Test
    fun `toIdle clears deafened`() {
        assertFalse(
            NativeCallSnapshot(
                callId = "a",
                connectionState = NativeCallWire.STATE_CONNECTED,
                deafened = true,
            ).toIdle().deafened,
        )
    }
}
