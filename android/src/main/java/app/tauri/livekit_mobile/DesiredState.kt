package app.tauri.livekit_mobile

import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/**
 * One piece of call media whose last request wins. A request only records what
 * is wanted; [settle] applies it, one operation at a time, until nothing newer
 * is left. Not thread-safe: the controller owns it on its bridge thread.
 */
internal class DesiredState<T>(
    private val off: T,
    private val apply: suspend (T) -> Boolean,
    private val onFailed: (T) -> Unit = {},
) {
    private val lock = Mutex()
    private var applied = off
    private var stale = false
    private var request = 0L
    private var failedRequest = -1L

    var desired: T = off
        private set

    fun want(value: T) {
        desired = value
        request++
    }

    /** The room behind the applied value is gone; the next [settle] starts over. */
    fun invalidate() {
        applied = off
        stale = true
    }

    /** False when the latest request at the time of the call failed; a request
     * that a newer one replaced has nothing left to fail. */
    suspend fun settle(): Boolean {
        val settling = request
        lock.withLock {
            while (stale || applied != desired) {
                val attempt = request
                val target = desired
                stale = false
                if (apply(target)) {
                    applied = target
                } else if (attempt == request) {
                    desired = applied
                    failedRequest = attempt
                    onFailed(target)
                }
            }
        }
        return failedRequest != settling
    }

    /** Runs [block] while no operation of this state is in flight. */
    suspend fun <R> hold(block: suspend () -> R): R = lock.withLock { block() }
}
