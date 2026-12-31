package app.tauri.livekit_mobile

import android.Manifest
import android.content.Context
import android.util.Base64
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import app.tauri.plugin.Channel
import app.tauri.plugin.Invoke
import com.fasterxml.jackson.databind.ObjectMapper
import io.livekit.android.LiveKit
import io.livekit.android.RoomOptions
import io.livekit.android.e2ee.E2EEOptions
import io.livekit.android.e2ee.E2EEState
import io.livekit.android.events.RoomEvent
import io.livekit.android.events.collect
import io.livekit.android.room.ReconnectType
import io.livekit.android.room.Room
import io.livekit.android.room.track.LocalAudioTrackOptions
import io.livekit.android.room.track.Track
import java.util.concurrent.CompletableFuture
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.TimeUnit
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeNotNull
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class CallServerInstrumentedTest {
    private val instrumentation = InstrumentationRegistry.getInstrumentation()
    private val context: Context = instrumentation.targetContext
    private val url = InstrumentationRegistry.getArguments().getString("livekitUrl")
    private val roomName = "call-${System.nanoTime()}"
    private val scope = CoroutineScope(Dispatchers.Default)
    private val peers = mutableListOf<Room>()
    private val providers = mutableListOf<NativeCallE2EEKeys>()
    private lateinit var controller: NativeCallController

    @Before
    fun setUp() {
        assumeNotNull(url)
        for (permission in listOf(Manifest.permission.RECORD_AUDIO, Manifest.permission.POST_NOTIFICATIONS)) {
            instrumentation.uiAutomation.grantRuntimePermission(context.packageName, permission)
        }
        LiveKit.create(context).release()
        controller = NativeCallController(context, hasMicrophonePermission = { true })
    }

    @After
    fun tearDown() {
        if (url == null) return
        controller.dispose()
        scope.cancel()
        peers.forEach { it.release() }
        providers.forEach { it.destroy() }
    }

    @Test
    fun rotatingTheOwnKeyNeverSendsAFrameThePeerCannotDecrypt() = runBlocking {
        val states = CopyOnWriteArrayList<E2EEState>()
        val keys = NativeCallE2EEKeys().also { it.install(key(0)) }
        val peer = join("peer", keys)
        scope.launch {
            peer.events.collect { if (it is RoomEvent.TrackE2EEStateEvent) states.add(it.state) }
        }
        connect(microphone = true, keys = listOf(key(0)))
        await("first decrypted frame") { states.lastOrNull() == E2EEState.OK }

        states.clear()
        for (index in 1..20) {
            keys.install(key(index))
            settle { controller.setEncryptionKey("call", key(index), it) }
            delay(150)
        }
        assertEquals(emptyList<E2EEState>(), states.toList())
        assertEquals("ok", controller.snapshotJson().getString("localEncryptionState"))
    }

    @Test
    fun aFullReconnectSilencesTheMicrophoneEvenWhenHandledLate() = runBlocking {
        connect(microphone = true, keys = listOf(key(0)))
        val room = controllerField<Room>("room")
        val track = room.localParticipant.trackPublications.values.single().track!!
        assertTrue(track.enabled)
        room.setReconnectionType(ReconnectType.FORCE_FULL_RECONNECT)
        controllerField<CoroutineScope>("scope").launch { Thread.sleep(300) }
        Room::class.java.getDeclaredMethod("reconnect").apply { isAccessible = true }.invoke(room)
        await("reconnect") {
            controller.snapshotJson().getString("connectionState") == "reconnecting"
        }
        assertFalse(track.enabled)
        await("microphone after the reconnect") { track.enabled }
    }

    @Test
    fun anUnencryptedPeerIsRefusedInAnEncryptedCall() = runBlocking {
        val peer = join("peer", keys = null)
        connect(microphone = false, keys = listOf(key(0)))
        assertTrue(peer.localParticipant.setMicrophoneEnabled(true))
        await("unencrypted peer") { remote()?.optString("encryptionState") == "unencrypted" }
        delay(1_000)
        assertFalse(remote()!!.getJSONObject("microphone").getBoolean("subscribed"))
    }

    @Test
    fun anUnencryptedPeerIsHeardInAnUnencryptedCall() = runBlocking {
        val peer = join("peer", keys = null)
        connect(microphone = false, keys = emptyList())
        assertTrue(peer.localParticipant.setMicrophoneEnabled(true))
        await("subscription") {
            remote()?.optJSONObject("microphone")?.getBoolean("subscribed") == true
        }
        assertFalse(remote()!!.has("encryptionState"))
    }

    @Test
    fun aMuteDuringTheConnectWins() = runBlocking {
        val peer = join("peer", keys = null)
        val connected = CompletableFuture<String>()
        connectInto(connected, microphone = true, keys = emptyList())
        settle { controller.setMicrophoneEnabled("call", false, it) }
        connected.get(20, TimeUnit.SECONDS)
        await("own participant") { peer.remoteParticipants.isNotEmpty() }
        delay(1_000)
        assertFalse(controller.snapshotJson().getBoolean("microphoneEnabled"))
        val published =
            peer.remoteParticipants.values.single().getTrackPublication(Track.Source.MICROPHONE)
        assertTrue(published == null || published.muted)
    }

    @Test
    fun theLastOfManyMicrophoneRequestsWins() = runBlocking {
        connect(microphone = false, keys = emptyList())
        val results = (1..9).map { request ->
            CompletableFuture<String>().also {
                controller.setMicrophoneEnabled("call", request % 2 == 1, invoke(it))
            }
        }
        results.forEach { it.get(20, TimeUnit.SECONDS) }
        assertTrue(controller.snapshotJson().getBoolean("microphoneEnabled"))
    }

    @Test
    fun aSystemMuteSurvivesAPublisherMove() = runBlocking {
        val peer = join("peer", keys = null)
        connect(microphone = true, keys = emptyList())
        val moved = CompletableFuture<String>()
        val backend = NativeCallBackend("b", "$url/", token("moved"))
        controller.reconcileBackends("call", "b", listOf(backend), invoke(moved))
        controller.setSystemMuted("call", true)
        moved.get(20, TimeUnit.SECONDS)
        await("mute") { !controller.snapshotJson().getBoolean("microphoneEnabled") }
        await("moved publisher") { peer.remoteParticipants.keys.any { it.value == "moved" } }
        delay(1_000)
        val published =
            peer.remoteParticipants.values.single { it.identity?.value == "moved" }
                .getTrackPublication(Track.Source.MICROPHONE)
        assertTrue(published == null || published.muted)
    }

    @Test
    fun aServerChangeDuringAnotherMoveIsApplied() = runBlocking {
        val peer = join("peer", keys = null)
        connect(microphone = false, keys = emptyList())
        val moves = listOf("first" to "$url/", "second" to url!!).map { (id, address) ->
            CompletableFuture<String>().also {
                val backend = NativeCallBackend(id, address, token(id))
                controller.reconcileBackends("call", id, listOf(backend), invoke(it))
            }
        }
        moves.forEach { it.get(20, TimeUnit.SECONDS) }
        await("second server") { peer.remoteParticipants.keys.any { it.value == "second" } }
    }

    @Test
    fun aSystemMuteBeforeTheConnectIsKept() = runBlocking {
        controller.setSystemMuted("call", true)
        connect(microphone = true, keys = emptyList())
        assertFalse(controller.snapshotJson().getBoolean("microphoneEnabled"))
    }

    @Test
    fun aDisconnectCancelsTheConnectInFlight() {
        val connected = CompletableFuture<String>()
        connectInto(connected, microphone = true, keys = emptyList())
        runBlocking { settle { controller.disconnect("call", it) } }
        assertTrue(runCatching { connected.get(10, TimeUnit.SECONDS) }.isFailure)
        assertEquals("idle", controller.snapshotJson().getString("connectionState"))
    }

    @Suppress("UNCHECKED_CAST")
    private fun <T> controllerField(name: String): T =
        NativeCallController::class.java.getDeclaredField(name)
            .apply { isAccessible = true }
            .get(controller) as T

    private fun remote(): JSONObject? =
        controller.snapshotJson().getJSONArray("remoteParticipants").optJSONObject(0)

    private suspend fun join(identity: String, keys: NativeCallE2EEKeys?): Room {
        val room = LiveKit.create(context, RoomOptions(e2eeOptions = keys?.let { E2EEOptions(keyProvider = it) }))
        peers.add(room)
        keys?.let(providers::add)
        room.connect(url!!, token(identity))
        return room
    }

    private suspend fun connect(microphone: Boolean, keys: List<NativeCallKeyMaterial>) {
        val connected = CompletableFuture<String>()
        connectInto(connected, microphone, keys)
        connected.get(20, TimeUnit.SECONDS)
    }

    private fun connectInto(
        result: CompletableFuture<String>,
        microphone: Boolean,
        keys: List<NativeCallKeyMaterial>,
    ) = controller.connect(
        "call", url!!, token("native"), microphone, keys, LocalAudioTrackOptions(), 1f,
        NativeVideoPreferences(), Channel(1, {}, ObjectMapper()), invoke(result),
    )

    private fun settle(command: (Invoke) -> Unit) {
        val result = CompletableFuture<String>()
        command(invoke(result))
        result.get(20, TimeUnit.SECONDS)
    }

    private fun invoke(result: CompletableFuture<String>): Invoke =
        Invoke(
            1, "test", RESOLVE, REJECT,
            { callback, data ->
                if (callback == RESOLVE) {
                    result.complete(data)
                } else {
                    result.completeExceptionally(AssertionError(data))
                }
            },
            "{}", ObjectMapper(),
        )

    private suspend fun await(what: String, condition: () -> Boolean) {
        runCatching { withTimeout(15_000) { while (!condition()) delay(20) } }
            .onFailure { throw AssertionError("no $what: ${controller.snapshotJson()}") }
    }

    private fun key(index: Int) =
        NativeCallKeyMaterial("native", index, ByteArray(32) { (it + index).toByte() })

    private fun token(identity: String): String {
        fun encode(bytes: ByteArray) =
            Base64.encodeToString(bytes, Base64.URL_SAFE or Base64.NO_PADDING or Base64.NO_WRAP)
        val claims =
            JSONObject()
                .put("iss", "devkey")
                .put("sub", identity)
                .put("exp", System.currentTimeMillis() / 1000 + 600)
                .put("video", JSONObject().put("roomJoin", true).put("room", roomName))
        val unsigned =
            encode("""{"alg":"HS256","typ":"JWT"}""".toByteArray()) + "." +
                encode(claims.toString().toByteArray())
        val mac = Mac.getInstance("HmacSHA256").apply { init(SecretKeySpec("secret".toByteArray(), "HmacSHA256")) }
        return unsigned + "." + encode(mac.doFinal(unsigned.toByteArray()))
    }

    private companion object {
        const val RESOLVE = 1L
        const val REJECT = 2L
    }
}
