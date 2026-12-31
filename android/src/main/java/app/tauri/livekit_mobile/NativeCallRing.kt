package app.tauri.livekit_mobile

internal class NativeCallRing {
    var callId: String? = null
        @Synchronized get
        private set

    var answered = false
        @Synchronized get
        private set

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
