package app.tauri.livekit_mobile

/**
 * The one incoming call that may ring at a time, from its report until its call
 * ends. Reports arrive on the main thread, everything else on the bridge thread.
 */
internal class NativeCallRing {
    var callId: String? = null
        @Synchronized get
        private set

    var answered = false
        @Synchronized get
        private set

    /** False while another call rings. */
    @Synchronized
    fun claim(callId: String): Boolean {
        if (this.callId == null) this.callId = callId
        return this.callId == callId
    }

    @Synchronized
    fun answer(callId: String): Boolean {
        if (this.callId != callId) return false
        answered = true
        return true
    }

    @Synchronized
    fun release(callId: String) {
        if (this.callId == callId) clear()
    }

    @Synchronized
    fun clear(): String? {
        val released = callId
        callId = null
        answered = false
        return released
    }
}
