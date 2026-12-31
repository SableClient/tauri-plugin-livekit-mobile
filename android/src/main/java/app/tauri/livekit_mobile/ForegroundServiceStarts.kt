package app.tauri.livekit_mobile

/**
 * Starts the service has not received yet. Stopping it while one is pending
 * crashes the app, since startForegroundService obliges it to call
 * startForeground first.
 */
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

    /** True when the service can be stopped now; otherwise it stops itself. */
    @Synchronized
    fun stop(): Boolean {
        stopRequested = pending > 0
        return !stopRequested
    }

    /** True when the service has to stop itself. */
    @Synchronized
    fun delivered(): Boolean {
        pending--
        return pending == 0 && stopRequested
    }
}
