package app.tauri.livekit_mobile

import android.os.Handler
import android.os.Looper
import android.webkit.WebView
import io.livekit.android.room.Room

internal class RemoteVideoOverlays(
    private val webViewProvider: () -> WebView?,
    private val onTakeoverChanged: (Boolean) -> Unit = {},
) {
    private val mainHandler = Handler(Looper.getMainLooper())

    private val tiles = LinkedHashMap<String, RemoteVideoOverlay>()

    /** Main thread only, like [fullWindow]. */
    private var takeover: RemoteVideoOverlay? = null

    private var fullWindow = false

    fun attach(
        rooms: List<Room>,
        participantIdentity: String,
        trackSid: String,
        x: Double,
        y: Double,
        width: Double,
        height: Double,
        devicePixelRatio: Double,
        clip: CssClip?,
    ): OverlayAttachResult {
        val tile = synchronized(tiles) {
            tiles.getOrPut(trackSid) { RemoteVideoOverlay(webViewProvider) }
        }
        val result = tile.attach(
            rooms,
            participantIdentity,
            trackSid,
            x,
            y,
            width,
            height,
            devicePixelRatio,
            clip,
        )
        updateTakeover()
        return result
    }

    fun reconcile(rooms: List<Room>) {
        all().forEach { it.reconcile(rooms) }
        updateTakeover()
    }

    fun clear(trackSid: String) {
        val tile = synchronized(tiles) { tiles.remove(trackSid) } ?: return
        tile.clear()
        updateTakeover()
    }

    fun clear() {
        val removed = synchronized(tiles) { tiles.values.toList().also { tiles.clear() } }
        removed.forEach { it.clear() }
        updateTakeover()
    }

    /** Main thread only. */
    fun setFullWindow(enabled: Boolean) {
        fullWindow = enabled
        updateTakeover()
    }

    /** Keeps the takeover on a tile that has video for as long as it lasts. */
    private fun updateTakeover() {
        if (Looper.myLooper() != Looper.getMainLooper()) {
            mainHandler.post(::updateTakeover)
            return
        }
        val previous = takeover
        val next =
            if (fullWindow) takeoverTile(previous, all(), { it.bound }, { it.screenShare }) else null
        if (next === previous) return
        takeover = next
        if ((next == null) != (previous == null)) onTakeoverChanged(next != null)
        previous?.setFullWindow(false)
        if (next?.setFullWindow(true) == false) {
            next.clear()
            updateTakeover()
        }
    }

    private fun all(): List<RemoteVideoOverlay> = synchronized(tiles) { tiles.values.toList() }
}

/** A tile that still has video keeps the window; a screen share goes first. */
internal fun <T : Any> takeoverTile(
    current: T?,
    tiles: List<T>,
    hasVideo: (T) -> Boolean,
    screenShare: (T) -> Boolean,
): T? {
    val candidates = tiles.filter(hasVideo)
    return current?.takeIf { it in candidates }
        ?: candidates.firstOrNull(screenShare)
        ?: candidates.firstOrNull()
}
