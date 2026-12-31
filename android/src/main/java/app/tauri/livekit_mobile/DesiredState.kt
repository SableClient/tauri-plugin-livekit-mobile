package app.tauri.livekit_mobile

import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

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

    fun invalidate() {
        applied = off
        stale = true
    }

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

    suspend fun <R> hold(block: suspend () -> R): R = lock.withLock { block() }
}
