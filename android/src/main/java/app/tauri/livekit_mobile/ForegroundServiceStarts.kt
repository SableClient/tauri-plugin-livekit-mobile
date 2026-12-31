package app.tauri.livekit_mobile

internal class ForegroundServiceStarts {
    private var pending = 0
    private var stopRequested = false

    @Synchronized
    fun requested() {
        pending++
        stopRequested = false
    }

    @Synchronized
    fun refused() {
        pending--
    }

    @Synchronized
    fun stop(): Boolean {
        stopRequested = pending > 0
        return !stopRequested
    }

    @Synchronized
    fun delivered(): Boolean {
        pending--
        return pending == 0 && stopRequested
    }
}
