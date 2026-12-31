package app.tauri.livekit_mobile

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NativeCallRingTest {
    private val ring = NativeCallRing()

    @Test
    fun `a second call cannot take over the ring`() {
        assertTrue(ring.claim("a"))
        assertFalse(ring.claim("b"))
        assertEquals("a", ring.callId)
        assertTrue(ring.claim("a"))
    }

    @Test
    fun `an answered call keeps the ring until it ends`() {
        ring.claim("a")
        assertFalse(ring.answer("b"))
        assertFalse(ring.answered)
        assertTrue(ring.answer("a"))
        assertFalse(ring.claim("b"))

        assertEquals("a", ring.clear())
        assertFalse(ring.answered)
        assertTrue(ring.claim("b"))
    }

    @Test
    fun `only its own call releases the ring`() {
        ring.claim("a")
        ring.release("b")
        assertEquals("a", ring.callId)
        ring.release("a")
        assertNull(ring.callId)
    }
}
