package app.tauri.livekit_mobile

import io.livekit.android.e2ee.E2EEState
import io.livekit.android.room.Room
import io.livekit.android.room.track.LocalTrackPublication
import livekit.org.webrtc.FrameCryptor
import livekit.org.webrtc.FrameCryptor.FrameCryptionState
import livekit.org.webrtc.FrameCryptorAlgorithm
import livekit.org.webrtc.FrameCryptorFactory

/**
 * The frame cryptors of the local tracks.
 *
 * LiveKit keeps its own out of reach, and rotating a key through it replaces
 * the cryptor, which sends every frame of the swap in the clear. These take
 * over from LiveKit's while a track is still silent and then only move their
 * key index.
 */
internal class NativeCallSenderCryptors(
    private val onStateChanged: (sid: String, state: E2EEState) -> Unit,
) {
    private val cryptors = mutableMapOf<String, FrameCryptor>()

    /** The track must be disabled: a new cryptor starts out passing frames through. */
    fun secure(room: Room, publication: LocalTrackPublication, keys: NativeCallE2EEKeys) {
        val sid = publication.sid
        if (sid in cryptors) return
        val identity = checkNotNull(room.localParticipant.identity).value
        val sender = checkNotNull(publication.track?.let(LocalTrackSenders::of))
        val cryptor =
            FrameCryptorFactory.createFrameCryptorForRtpSender(
                checkNotNull(room.e2eeManager).peerConnectionFactory,
                sender,
                identity,
                FrameCryptorAlgorithm.AES_GCM,
                keys.rtcKeyProvider,
            )
        cryptors[sid] = cryptor
        cryptor.keyIndex = keys.getLatestKeyIndex(identity)
        cryptor.setObserver { _, state -> onStateChanged(sid, encryptionStateOf(state)) }
        cryptor.isEnabled = true
    }

    fun setKeyIndex(index: Int) {
        cryptors.values.forEach { it.keyIndex = index }
    }

    fun forget(sid: String) {
        cryptors.remove(sid)?.dispose()
    }

    fun clear() {
        cryptors.values.forEach { it.dispose() }
        cryptors.clear()
    }
}

internal fun encryptionStateOf(state: FrameCryptionState): E2EEState =
    when (state) {
        FrameCryptionState.NEW -> E2EEState.NEW
        FrameCryptionState.OK -> E2EEState.OK
        FrameCryptionState.KEYRATCHETED -> E2EEState.KEY_RATCHETED
        FrameCryptionState.MISSINGKEY -> E2EEState.MISSING_KEY
        FrameCryptionState.ENCRYPTIONFAILED -> E2EEState.ENCRYPTION_FAILED
        FrameCryptionState.DECRYPTIONFAILED -> E2EEState.DECRYPTION_FAILED
        FrameCryptionState.INTERNALERROR -> E2EEState.INTERNAL_ERROR
    }
