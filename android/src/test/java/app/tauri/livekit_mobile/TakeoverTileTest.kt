package app.tauri.livekit_mobile

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class TakeoverTileTest {
    private fun choose(current: String?, withVideo: Set<String>, screens: Set<String> = emptySet()) =
        takeoverTile(current, listOf("a", "b", "c"), withVideo::contains, screens::contains)

    @Test
    fun `no remote video leaves the window to the app`() {
        assertNull(choose(null, emptySet()))
        assertNull(choose("a", emptySet()))
    }

    @Test
    fun `a screen share goes before a camera`() {
        assertEquals("c", choose(null, setOf("a", "c"), screens = setOf("c")))
        assertEquals("a", choose(null, setOf("a", "b")))
    }

    @Test
    fun `the tile stays until its video ends and then the next one takes over`() {
        assertEquals("b", choose("b", setOf("a", "b", "c"), screens = setOf("c")))
        assertEquals("a", choose("b", setOf("a")))
    }

    @Test
    fun `a tile that is gone does not keep the window`() {
        assertEquals("a", choose("gone", setOf("a", "gone")))
    }
}
