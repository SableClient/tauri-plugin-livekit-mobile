package app.tauri.livekit_mobile

import android.annotation.SuppressLint
import android.content.Context
import android.content.Intent
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.media.MediaRecorder
import android.os.Build
import android.util.DisplayMetrics
import android.view.WindowManager
import androidx.annotation.RequiresApi
import androidx.core.content.ContextCompat
import app.tauri.plugin.Channel
import app.tauri.plugin.Invoke
import app.tauri.plugin.JSArray
import app.tauri.plugin.JSObject
import io.livekit.android.LiveKit
import io.livekit.android.AudioOptions
import io.livekit.android.LiveKitOverrides
import io.livekit.android.RoomOptions
import io.livekit.android.audio.AudioHandler
import io.livekit.android.audio.AudioProcessorOptions
import io.livekit.android.audio.AudioSwitchHandler
import io.livekit.android.audio.NoAudioHandler
import io.livekit.android.audio.ScreenAudioCapturer
import com.twilio.audioswitch.AudioDevice
import io.livekit.android.e2ee.E2EEOptions
import io.livekit.android.events.RoomEvent
import io.livekit.android.events.collect
import io.livekit.android.room.Room
import io.livekit.android.room.participant.ConnectionQuality
import io.livekit.android.room.participant.Participant
import io.livekit.android.room.participant.AudioTrackPublishOptions
import io.livekit.android.room.participant.RemoteParticipant
import io.livekit.android.room.track.LocalAudioTrack
import io.livekit.android.room.track.LocalAudioTrackOptions
import io.livekit.android.room.track.LocalTrackPublication
import io.livekit.android.room.track.LocalVideoTrack
import io.livekit.android.room.track.RemoteAudioTrack
import io.livekit.android.room.track.RemoteTrackPublication
import io.livekit.android.room.track.Track
import io.livekit.android.room.track.TrackPublication
import io.livekit.android.util.flow
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.cancel
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.job
import kotlinx.coroutines.withTimeoutOrNull
import kotlin.coroutines.coroutineContext
import livekit.LivekitModels
import livekit.org.webrtc.EglBase
import livekit.org.webrtc.audio.JavaAudioDeviceModule
import org.json.JSONObject

/**
 * Serialized owner of the LiveKit room and the native-call wire contract.
 *
 * All room access and snapshot mutation happen on a single daemon-thread
 * dispatcher, and every command settles its invoke exactly once. The snapshot
 * (with its native-owned revision) is authoritative; LiveKit events only feed
 * it. A monotonic attempt counter plus the connect job make an in-flight
 * connect cancellable and guard against callbacks from superseded attempts.
 * Room tokens and raw native errors never cross the bridge.
 */
internal class NativeCallController(
    private val appContext: Context,
    private val hasMicrophonePermission: () -> Boolean,
    private val hasCameraPermission: () -> Boolean = { false },
    private val videoOverlay: RemoteVideoOverlays =
        RemoteVideoOverlays(webViewProvider = { null }),
    private val localVideoOverlay: LocalVideoOverlay = LocalVideoOverlay { null },
    private val onCallEnded: (systemCallIds: Set<String>) -> Unit = {},
) {
    private val dispatcher =
        Executors.newSingleThreadExecutor { runnable ->
            Thread(runnable, "native-call-bridge").apply { isDaemon = true }
        }.asCoroutineDispatcher()
    private val scope = CoroutineScope(SupervisorJob() + dispatcher)

    /** Authoritative snapshot; only mutated on the bridge thread. */
    @Volatile
    private var snapshot = NativeCallSnapshot()

    private var channel: Channel? = null
    private var room: Room? = null

    private val subscribers = mutableMapOf<String, SubscriberRoom>()

    private var publisherUrl: String? = null

    /** Shared by every room of the call so a renderer stays valid when its
     * track moves to another room. */
    private var eglBase: EglBase? = null

    /** Per-call E2EE state; set before room.connect, destroyed with the rooms.
     * One provider serves every room of the call: the SDK only reads it and
     * never disposes it. */
    private var e2ee: NativeCallE2EEKeys? = null
    private var eventJob: Job? = null
    private var connectJob: Job? = null
    private var attempt = 0L
    private var intentionalDisconnect = false

    /** Capture processing for this call's microphone; the room is built with it
     * and a later change is applied to the live track. */
    private var audioProcessing = LocalAudioTrackOptions()

    private val microphoneGain = MicrophoneGain()

    private var videoPreferences = NativeVideoPreferences()

    // Reapply volumes when LiveKit replaces tracks.
    private val participantVolumes = mutableMapOf<Pair<String, Boolean>, Double>()

    private val encryptionStates = NativeCallEncryptionStates()

    private val senderCryptors =
        NativeCallSenderCryptors { sid, state ->
            scope.launch {
                encryptionStates.record(null, sid, state)
                applyParticipantStateIfChanged()
            }
        }

    private var media: CallMedia? = null

    /** What the foreground-service notification currently shows. */
    private var presentation = NativeCallPresentation.NONE
    private val ring = NativeCallRing()

    /** LiveKit owns the output route for the whole call. */
    @Volatile
    private var audioHandler: AudioSwitchHandler? = null

    @Volatile
    private var chosenRoute: AudioDevice? = null
    private var screenAudio: ScreenAudioCapturer? = null
    private var screenAudioTrack: LocalAudioTrack? = null

    fun audioRoutes(callId: String): List<SystemAudioRoute> {
        if (!isActiveCall(callId)) return emptyList()
        val handler = audioHandler ?: return emptyList()
        val selected = handler.selectedAudioDevice
        return handler.availableAudioDevices.mapNotNull { device ->
            val type = audioRouteType(device) ?: return@mapNotNull null
            SystemAudioRoute(
                id = audioRouteId(device),
                name = audioRouteName(device),
                type = type,
                current = device == selected,
            )
        }
    }

    fun setAudioRoute(callId: String, routeId: String): Boolean {
        if (!isActiveCall(callId)) return false
        val handler = audioHandler ?: return false
        val device =
            handler.availableAudioDevices.firstOrNull { audioRouteId(it) == routeId }
                ?: return false
        handler.selectDevice(device)
        chosenRoute = device
        return true
    }

    @Volatile
    private var preferredInputId: Int? = null

    fun audioInputs(callId: String): List<SystemAudioInput> {
        if (!isActiveCall(callId) || Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return emptyList()
        return inputDevices().mapNotNull { device ->
            val type = audioInputType(device) ?: return@mapNotNull null
            SystemAudioInput(
                id = device.id.toString(),
                name = device.productName?.toString().orEmpty().ifBlank { audioInputName(type) },
                type = type,
                current = device.id == preferredInputId,
            )
        }
    }

    fun setAudioInput(callId: String, inputId: String): Boolean {
        if (!isActiveCall(callId) || Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return false
        val currentRoom = room ?: return false
        val module = audioDeviceModule(currentRoom) ?: return false
        val device = inputDevices().firstOrNull { it.id.toString() == inputId } ?: return false
        module.setPreferredInputDevice(device)
        preferredInputId = device.id
        return true
    }

    private fun supportsUnprocessedAudio(): Boolean =
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.N &&
            (appContext.getSystemService(Context.AUDIO_SERVICE) as AudioManager)
                .getProperty(AudioManager.PROPERTY_SUPPORT_AUDIO_SOURCE_UNPROCESSED) == "true"

    /** A new room comes with its own audio handler and device module. */
    private fun restoreAudioDevices(target: Room) {
        chosenRoute?.let { audioHandler?.selectDevice(it) }
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return
        val input = inputDevices().firstOrNull { it.id == preferredInputId } ?: return
        audioDeviceModule(target)?.setPreferredInputDevice(input)
    }

    @RequiresApi(Build.VERSION_CODES.M)
    private fun inputDevices(): List<AudioDeviceInfo> =
        (appContext.getSystemService(Context.AUDIO_SERVICE) as AudioManager)
            .getDevices(AudioManager.GET_DEVICES_INPUTS)
            .toList()

    private fun audioInputType(device: AudioDeviceInfo): String? =
        when (device.type) {
            AudioDeviceInfo.TYPE_BUILTIN_MIC -> NativeCallWire.INPUT_BUILTIN_MIC
            AudioDeviceInfo.TYPE_WIRED_HEADSET -> NativeCallWire.ROUTE_WIRED_HEADSET
            AudioDeviceInfo.TYPE_USB_DEVICE,
            AudioDeviceInfo.TYPE_USB_HEADSET -> NativeCallWire.INPUT_USB
            AudioDeviceInfo.TYPE_BLUETOOTH_SCO -> NativeCallWire.ROUTE_BLUETOOTH
            else -> null
        }

    private fun audioInputName(type: String): String =
        when (type) {
            NativeCallWire.INPUT_BUILTIN_MIC -> "Phone microphone"
            NativeCallWire.ROUTE_WIRED_HEADSET -> "Headset microphone"
            NativeCallWire.INPUT_USB -> "USB microphone"
            else -> "Bluetooth microphone"
        }

    private fun audioRouteType(device: AudioDevice): String? =
        when (device) {
            is AudioDevice.Earpiece -> NativeCallWire.ROUTE_EARPIECE
            is AudioDevice.Speakerphone -> NativeCallWire.ROUTE_SPEAKER
            is AudioDevice.WiredHeadset -> NativeCallWire.ROUTE_WIRED_HEADSET
            is AudioDevice.BluetoothHeadset -> NativeCallWire.ROUTE_BLUETOOTH
            else -> null
        }

    private fun audioRouteName(device: AudioDevice): String =
        when (device) {
            is AudioDevice.Earpiece -> "Phone"
            is AudioDevice.Speakerphone -> "Speaker"
            is AudioDevice.WiredHeadset -> "Headphones"
            else -> device.name.ifBlank { "Bluetooth" }
        }

    /** The name is what separates two paired headsets. */
    private fun audioRouteId(device: AudioDevice): String =
        "${audioRouteType(device) ?: "unknown"}:${device.name}"

    fun snapshotJson(): JSObject {
        val current = snapshot
        return JSObject().apply {
            put("revision", current.revision)
            val id = current.callId
            if (id != null) put("callId", id) else put("callId", JSONObject.NULL)
            put("connectionState", current.connectionState)
            put("microphoneEnabled", current.microphoneEnabled)
            put("cameraEnabled", current.cameraEnabled)
            put("screenShareEnabled", current.screenShareEnabled)
            put("participantCount", current.participantCount)
            put(
                "remoteParticipants",
                JSArray().apply {
                    current.remoteParticipants.forEach { participant ->
                        put(
                            JSObject().apply {
                                put("identity", participant.identity)
                                participant.camera?.let { camera ->
                                    put(
                                        "camera",
                                        JSObject()
                                            .put("sid", camera.sid)
                                            .put("muted", camera.muted)
                                            .put("subscribed", camera.subscribed),
                                    )
                                }
                                participant.screenShare?.let { screenShare ->
                                    put(
                                        "screenShare",
                                        JSObject()
                                            .put("sid", screenShare.sid)
                                            .put("muted", screenShare.muted)
                                            .put("subscribed", screenShare.subscribed),
                                    )
                                }
                                participant.microphone?.let { microphone ->
                                    put(
                                        "microphone",
                                        JSObject()
                                            .put("sid", microphone.sid)
                                            .put("muted", microphone.muted)
                                            .put("subscribed", microphone.subscribed),
                                    )
                                }
                                participant.screenShareAudio?.let { audio ->
                                    put(
                                        "screenShareAudio",
                                        JSObject()
                                            .put("sid", audio.sid)
                                            .put("muted", audio.muted)
                                            .put("subscribed", audio.subscribed),
                                    )
                                }
                                participant.connectionQuality?.let { quality ->
                                    put("connectionQuality", quality)
                                }
                                if (participant.speaking) put("speaking", true)
                                participant.encryptionState?.let { put("encryptionState", it) }
                            },
                        )
                    }
                },
            )
            current.lastErrorCode?.let { code ->
                put(
                    "lastError",
                    JSObject()
                        .put("code", code)
                        .put("message", NativeCallWire.messageFor(code)),
                )
            }
            current.localConnectionQuality?.let { quality ->
                put("localConnectionQuality", quality)
            }
            putSubscriberBackends(current.subscriberBackends)
            if (current.localSpeaking) put("localSpeaking", true)
            current.localEncryptionState?.let { put("localEncryptionState", it) }
            if (current.deafened) put("deafened", true)
            if (current.screenShareAudioEnabled) put("screenShareAudioEnabled", true)
        }
    }

    fun isBusy(requestedCallId: String): Boolean =
        snapshot.isActive && snapshot.callId != requestedCallId

    fun isActiveCall(callId: String): Boolean =
        snapshot.isActive && snapshot.callId == callId

    fun connect(
        callId: String,
        url: String,
        token: String,
        microphoneEnabled: Boolean,
        encryptionKeys: List<NativeCallKeyMaterial>,
        processing: LocalAudioTrackOptions,
        gain: Float,
        video: NativeVideoPreferences,
        callChannel: Channel,
        invoke: Invoke,
    ) {
        scope.launch {
            if (snapshot.isActive) {
                if (snapshot.callId == callId) {
                    invoke.resolve(snapshotJson())
                } else {
                    reject(invoke, NativeCallWire.ERR_BUSY)
                }
                return@launch
            }
            val currentAttempt = ++attempt
            connectJob = coroutineContext.job
            intentionalDisconnect = false
            audioProcessing = processing
            microphoneGain.gain = gain
            videoPreferences = video
            participantVolumes.clear()
            channel = callChannel
            presentation =
                if (ring.answered) {
                    presentation.ongoing().copy(callId = callId)
                } else {
                    presentation.forCall(callId)
                }
            val microphonePermitted = hasMicrophonePermission()
            val callMedia = CallMedia().also { media = it }
            callMedia.microphone.want(microphoneEnabled && microphonePermitted)
            transition {
                copy(
                    callId = callId,
                    connectionState = NativeCallWire.STATE_CONNECTING,
                    microphoneEnabled = false,
                    cameraEnabled = false,
                    participantCount = 0,
                    remoteParticipants = emptyList(),
                    lastErrorCode = null,
                    localSpeaking = false,
                    localEncryptionState = null,
                    deafened = false,
                    screenShareAudioEnabled = false,
                )
            }
            startCallForegroundService()
            emitSnapshotChanged()

            val newRoom =
                try {
                    eglBase = EglBase.create()
                    // Owning the handler is what makes the route picker
                    // work; a Telecom endpoint change is overridden
                    // before it can be confirmed.
                    createRoom(AudioSwitchHandler(appContext).also { audioHandler = it })
                } catch (_: Exception) {
                    failConnect(currentAttempt, null, invoke, NativeCallWire.ERR_CONNECT_FAILED)
                    return@launch
                }
            room = newRoom
            eventJob =
                launch {
                    newRoom.events.collect { event ->
                        if (currentAttempt == attempt && room === newRoom) {
                            handleRoomEvent(event)
                        }
                    }
                }
            if (encryptionKeys.isNotEmpty()) {
                // E2EE calls only: create a fresh per-call provider, install
                // the full key ring, and wire it before connect. Any JNI/SDK
                // failure settles this invoke through the bounded connect
                // error path, which releases the room and destroys the
                // provider via teardownRoom instead of leaking either.
                try {
                    val keys = NativeCallE2EEKeys()
                    e2ee = keys
                    encryptionKeys.forEach(keys::install)
                    enableE2EE(newRoom, keys)
                } catch (_: Exception) {
                    failConnect(
                        currentAttempt,
                        null,
                        invoke,
                        NativeCallWire.ERR_CONNECT_FAILED,
                    )
                    return@launch
                }
            }
            try {
                newRoom.connect(url, token)
            } catch (cancelled: CancellationException) {
                // A cancel/disconnect raced this attempt; it already owns
                // the snapshot. Settle this invoke and drop the orphan room.
                runCatching { newRoom.disconnect() }
                runCatching { newRoom.release() }
                reject(invoke, NativeCallWire.ERR_CANCELLED)
                return@launch
            } catch (_: Exception) {
                failConnect(currentAttempt, newRoom, invoke, NativeCallWire.ERR_CONNECT_FAILED)
                return@launch
            }
            if (currentAttempt != attempt || room !== newRoom) {
                // Superseded while connecting; the superseder owns the state.
                runCatching { newRoom.disconnect() }
                runCatching { newRoom.release() }
                reject(invoke, NativeCallWire.ERR_CANCELLED)
                return@launch
            }

            publisherUrl = url
            callMedia.connected.complete(newRoom)
            applySubscriptions()
            val microphoneSettled =
                try {
                    callMedia.microphone.settle()
                } catch (_: CancellationException) {
                    reject(invoke, NativeCallWire.ERR_CANCELLED)
                    return@launch
                }
            if (currentAttempt != attempt || room == null) {
                reject(invoke, NativeCallWire.ERR_CANCELLED)
                return@launch
            }

            transition {
                copy(
                    connectionState = NativeCallWire.STATE_CONNECTED,
                    lastErrorCode =
                        when {
                            microphoneEnabled && !microphonePermitted ->
                                NativeCallWire.ERR_PERMISSION_DENIED
                            !microphoneSettled -> NativeCallWire.ERR_MEDIA_FAILED
                            else -> null
                        },
                ).withCallParticipants()
            }
            presentOngoing()
            emitSnapshotChanged()
            invoke.resolve(snapshotJson())
        }
    }

    fun disconnect(callId: String, invoke: Invoke) = endCall(callId, invoke)

    fun cancelConnect(callId: String, invoke: Invoke) = endCall(callId, invoke)

    /** Ends the live call a system surface hung up, if it is that one. A
     * notification without an id means whatever is live. */
    fun disconnectSystemCall(systemCallId: String) {
        scope.launch {
            if (snapshot.callId == null) return@launch
            if (systemCallId.isBlank() || isSystemCall(systemCallId)) endLiveCall()
        }
    }

    /** Telecom knows an incoming call by the ring's id, which the room does not share. */
    private fun isSystemCall(systemCallId: String): Boolean =
        systemCallId == snapshot.callId || (ring.answered && systemCallId == ring.callId)

    /** Cancels any in-flight connect and tears the matching room down; safe to
     * run while a connect is suspended. Settles with an idle snapshot. */
    private fun endCall(callId: String, invoke: Invoke) {
        scope.launch {
            // A stale request must never tear down a replacement call.
            if (snapshot.callId == callId) endLiveCall()
            invoke.resolve(snapshotJson())
        }
    }

    private fun endLiveCall() {
        ++attempt
        intentionalDisconnect = true
        connectJob?.cancel()
        teardownRoom()
        stopCallForegroundService()
        transition { toIdle() }
        emitSnapshotChanged()
        channel = null
    }

    fun setMicrophoneEnabled(callId: String, enabled: Boolean, invoke: Invoke) =
        changeMedia(callId, invoke, permitted = !enabled || hasMicrophonePermission()) { media ->
            media.microphone.also { it.want(enabled) }
        }

    /** Records the processing for later captures and applies it to a live
     * microphone track. `applyOptions` fails on a disposed track, which is the
     * only case that reports a media failure. */
    fun setAudioProcessing(
        callId: String,
        processing: LocalAudioTrackOptions,
        gain: Float,
        invoke: Invoke,
    ) {
        scope.launch {
            if (snapshot.callId != callId) {
                invoke.resolve(snapshotJson())
                return@launch
            }
            audioProcessing = processing
            microphoneGain.gain = gain
            val track =
                room?.localParticipant
                    ?.getTrackPublication(Track.Source.MICROPHONE)
                    ?.track as? LocalAudioTrack
            if (track != null && track.applyOptions(processing).isFailure) {
                transition { copy(lastErrorCode = NativeCallWire.ERR_MEDIA_FAILED) }
                emitSnapshotChanged()
                reject(invoke, NativeCallWire.ERR_MEDIA_FAILED)
                return@launch
            }
            invoke.resolve(snapshotJson())
        }
    }

    fun setParticipantVolume(
        callId: String,
        identity: String,
        volume: Double,
        screenShare: Boolean,
        invoke: Invoke,
    ) {
        scope.launch {
            if (snapshot.callId != callId) {
                invoke.resolve(snapshotJson())
                return@launch
            }
            participantVolumes[identity to screenShare] = volume
            applyParticipantVolumes()
            invoke.resolve(snapshotJson())
        }
    }

    fun setDeafened(callId: String, deafened: Boolean, invoke: Invoke) {
        scope.launch {
            if (snapshot.callId != callId) {
                invoke.resolve(snapshotJson())
                return@launch
            }
            if (room == null) {
                reject(invoke, NativeCallWire.ERR_UNAVAILABLE)
                return@launch
            }
            if (snapshot.deafened != deafened) {
                transition { copy(deafened = deafened) }
                applySubscriptions()
                emitSnapshotChanged()
            }
            invoke.resolve(snapshotJson())
        }
    }

    private fun applySubscriptions() {
        val deafened = snapshot.deafened
        callRooms().flatMap { it.remoteParticipants.values }.forEach { participant ->
            participant.trackPublications.values.filterIsInstance<RemoteTrackPublication>()
                .forEach { publication ->
                    subscriptionChange(
                        publication.source,
                        publication.isDesired,
                        deafened,
                        refused = isRefused(publication),
                    )?.let(publication::setSubscribed)
                }
        }
    }

    /** An encrypted call never plays media the sender did not encrypt. */
    private fun isRefused(publication: TrackPublication): Boolean =
        e2ee != null && publication.encryptionType == LivekitModels.Encryption.Type.NONE

    private fun applyParticipantVolumes() {
        callRooms().flatMap { it.remoteParticipants.entries }.forEach { (identity, participant) ->
            participant.trackPublications.values
                .filter {
                    it.source == Track.Source.MICROPHONE || it.source == Track.Source.SCREEN_SHARE_AUDIO
                }
                .forEach {
                    val screen = it.source == Track.Source.SCREEN_SHARE_AUDIO
                    val volume =
                        participantVolumes[identity.value to screen] ?: if (screen) 0.0 else 1.0
                    (it.track as? RemoteAudioTrack)?.setVolume(volume)
                }
        }
    }

    /** Telecom deactivated the call (another call took priority): stop
     * publishing audio. There is no hold capability to restore from, so the
     * mute lands in the snapshot and the user decides when to undo it. */
    fun muteForSystemInactive(systemCallId: String) = setSystemMuted(systemCallId, true)

    fun setSystemMuted(systemCallId: String, muted: Boolean) {
        scope.launch {
            val current = media ?: return@launch
            if (!isSystemCall(systemCallId)) return@launch
            if (!muted && !hasMicrophonePermission()) return@launch
            current.microphone.want(!muted)
            settleMedia(current.microphone, null)
        }
    }

    /**
     * Announces a call in the foreground-service notification with its direction
     * and name, whether or not a room is behind it yet.
     *
     * core-telecom gives an app five seconds from addCall to post a CallStyle
     * notification, after which the call loses the foreground execution priority
     * Telecom granted it, so an incoming call has to be presented before it is
     * ever answered. Telecom fixes its own display name at addCall time, so this
     * only reaches the notification.
     */
    fun presentCall(callId: String, direction: String, callerName: String) {
        scope.launch {
            // The plugin hosts one room at a time, so a second call must not
            // relabel the running one's notification or steal its hangup button.
            if (snapshot.isActive && snapshot.callId != callId) return@launch
            presentation =
                NativeCallPresentation.announcing(
                    callId,
                    direction,
                    callerName,
                    connected =
                        snapshot.callId == callId &&
                            snapshot.connectionState == NativeCallWire.STATE_CONNECTED,
                )
            startCallForegroundService()
        }
    }

    /** Reserves the one ring there is: the notification is shared and Telecom
     * refuses a second ringing call, so another one must not touch either. */
    fun claimIncomingCall(callId: String): Boolean = !snapshot.isActive && ring.claim(callId)

    /** Posts the ring. Telecom has to know the call first: it ignores a
     * notification that was there before, and only a registered call may show
     * one while notifications are denied. */
    fun presentIncomingCall(
        callId: String,
        callerName: String,
        ringTimeoutMs: Long = LivekitMobileForegroundService.DEFAULT_RING_TIMEOUT_MS,
    ): Boolean {
        if (snapshot.isActive || ring.callId != callId) return false
        if (!ring.answered &&
            !LivekitMobileForegroundService.postIncomingCall(appContext, callId, callerName, ringTimeoutMs)
        ) {
            return false
        }
        scope.launch {
            if (snapshot.isActive || ring.callId != callId) return@launch
            presentation =
                NativeCallPresentation.announcing(
                    callId,
                    LivekitMobileForegroundService.DIRECTION_INCOMING,
                    callerName,
                    connected = ring.answered,
                )
            if (ring.answered) startCallForegroundService()
        }
        return true
    }

    /** Turns the ring into the ongoing call in place: removing the notification
     * first would cost the call the priority Telecom granted for it. */
    fun presentAnswered(callId: String) {
        if (!ring.answer(callId)) return
        scope.launch {
            if (snapshot.isActive || presentation.callId != callId) return@launch
            presentation = presentation.ongoing()
            startCallForegroundService()
        }
    }

    /** Drops the notification of a presented call that never became a room
     * (declined, missed, answered on another device). A live room keeps its own
     * notification: only its own teardown may take that down. */
    fun dismissCallPresentation(callId: String) {
        scope.launch {
            LivekitMobileForegroundService.closeIncomingCallScreen(appContext, callId)
            if (snapshot.isActive) return@launch
            if (presentation.callId == callId) stopCallForegroundService() else ring.release(callId)
        }
    }

    /** The microphone and camera types can only be claimed while the app is in
     * front, so a call answered behind the lock screen claims them here. */
    fun refreshForegroundService() {
        scope.launch {
            if (snapshot.isActive || ring.answered) startCallForegroundService()
        }
    }

    /** Moves the notification off ringing or dialling once the room is up. */
    private fun presentOngoing() {
        val ongoing = presentation.ongoing()
        // The incoming call screen waits to be told that the call connected.
        if (ongoing == presentation && ring.callId == null) return
        presentation = ongoing
        startCallForegroundService()
    }

    /** The service could not enter the foreground (a while-in-use type cannot
     * start from the background): record it so JS sees a call running without
     * one instead of nothing at all. A presented call with no room yet still
     * counts, since that is exactly the incoming-call window. */
    fun reportForegroundServiceFailed() {
        scope.launch {
            if (!snapshot.isActive && !presentation.isPresenting) return@launch
            transition { copy(lastErrorCode = NativeCallWire.ERR_UNAVAILABLE) }
            emitSnapshotChanged()
        }
    }

    fun setCameraEnabled(callId: String, enabled: Boolean, invoke: Invoke) =
        changeMedia(callId, invoke, permitted = !enabled || hasCameraPermission()) { media ->
            media.camera.also { it.want(enabled) }
        }

    /** [projectionData] is the consent Intent; required to enable, ignored to disable. */
    fun setScreenShareEnabled(
        callId: String,
        enabled: Boolean,
        projectionData: Intent?,
        audio: Boolean,
        invoke: Invoke,
    ) =
        changeMedia(callId, invoke, permitted = !enabled || projectionData != null) { media ->
            media.screenShare.also {
                if (!enabled || projectionData == null) {
                    it.want(null)
                } else if (it.desired == null) {
                    it.want(ScreenShareRequest(projectionData, audio))
                }
            }
        }

    private fun changeMedia(
        callId: String,
        invoke: Invoke,
        permitted: Boolean,
        request: (CallMedia) -> DesiredState<*>,
    ) {
        scope.launch {
            val current = media
            when {
                snapshot.callId != callId -> invoke.resolve(snapshotJson())
                current == null -> reject(invoke, NativeCallWire.ERR_UNAVAILABLE)
                !permitted -> reject(invoke, NativeCallWire.ERR_PERMISSION_DENIED)
                else -> settleMedia(request(current), invoke)
            }
        }
    }

    private suspend fun settleMedia(state: DesiredState<*>, invoke: Invoke?) {
        val settled =
            try {
                state.settle()
            } catch (_: CancellationException) {
                invoke?.let { reject(it, NativeCallWire.ERR_CANCELLED) }
                return
            }
        if (invoke == null) return
        if (settled) invoke.resolve(snapshotJson()) else reject(invoke, NativeCallWire.ERR_MEDIA_FAILED)
    }

    /** Runs [operation] in the publisher room once it is connected, and again
     * when the call moved to another room meanwhile. */
    private suspend fun inPublisherRoom(
        media: CallMedia,
        operation: suspend (Room) -> Boolean,
    ): Boolean {
        while (true) {
            val connected = media.connected
            val target = connected.await()
            val applied =
                try {
                    operation(target)
                } catch (_: Exception) {
                    coroutineContext.ensureActive()
                    false
                }
            if (media.connected === connected) return applied
        }
    }

    private fun mediaChanged(change: NativeCallSnapshot.() -> NativeCallSnapshot) {
        transition(change)
        // Every service type follows what is published: a muted call must not
        // keep claiming a microphone it is not using.
        startCallForegroundService()
        emitSnapshotChanged()
    }

    private suspend fun applyMicrophone(media: CallMedia, enabled: Boolean): Boolean {
        val applied =
            inPublisherRoom(media) { target ->
                if (screenAudio != null) {
                    applyScreenAudioRoute(target, enabled)
                } else {
                    publishMicrophone(target, enabled)
                }
            }
        if (applied) mediaChanged { copy(microphoneEnabled = enabled) }
        return applied
    }

    private suspend fun publishMicrophone(target: Room, enabled: Boolean): Boolean {
        val local = target.localParticipant
        if (!enabled || local.getTrackPublication(Track.Source.MICROPHONE) != null) {
            return local.setMicrophoneEnabled(enabled)
        }
        val track = local.getOrCreateDefaultAudioTrack()
        track.prewarm()
        var published = false
        try {
            published = publishSilenced(target, track) { local.publishAudioTrack(track) }
        } finally {
            if (!published) {
                track.stop()
                track.stopPrewarm()
            }
        }
        return published
    }

    private suspend fun applyCamera(media: CallMedia, enabled: Boolean): Boolean {
        val applied = inPublisherRoom(media) { target -> publishCamera(target, enabled) }
        if (applied) mediaChanged { copy(cameraEnabled = enabled) }
        return applied
    }

    private suspend fun publishCamera(target: Room, enabled: Boolean): Boolean {
        val local = target.localParticipant
        if (!enabled || local.getTrackPublication(Track.Source.CAMERA) != null) {
            return local.setCameraEnabled(enabled)
        }
        val track = local.getOrCreateDefaultVideoTrack()
        var published = false
        try {
            track.startCapture()
            published = publishSilenced(target, track) { local.publishVideoTrack(track) }
        } finally {
            if (!published) track.stop()
        }
        return published
    }

    private suspend fun applyScreenShare(media: CallMedia, share: ScreenShareRequest?): Boolean {
        // The service type must be foreground before capture starts.
        if (share != null) startCallForegroundService()
        val applied =
            inPublisherRoom(media) { target ->
                when {
                    share == null -> {
                        media.microphone.hold { stopScreenAudio(target) }
                        target.localParticipant.setScreenShareEnabled(false)
                    }
                    media.screenShare.desired !== share -> false
                    publishScreenShare(target, media, share) -> {
                        if (share.audio) media.microphone.hold { startScreenAudio(target) }
                        true
                    }
                    else -> false
                }
            }
        if (applied) {
            mediaChanged {
                copy(
                    screenShareEnabled = share != null,
                    screenShareAudioEnabled = screenAudio != null,
                )
            }
        }
        return applied
    }

    private suspend fun publishScreenShare(
        target: Room,
        media: CallMedia,
        share: ScreenShareRequest,
    ): Boolean {
        val local = target.localParticipant
        val track =
            local.createScreencastTrack(mediaProjectionPermissionResultData = share.consent) {
                // The system's own "Stop sharing" bypasses us.
                scope.launch {
                    if (media.screenShare.desired !== share) return@launch
                    media.screenShare.want(null)
                    settleMedia(media.screenShare, null)
                }
            }
        var published = false
        try {
            track.startForegroundService(null, null)
            track.startCapture()
            published = publishSilenced(target, track) { local.publishVideoTrack(track) }
        } finally {
            if (!published) {
                track.stop()
                track.dispose()
            }
        }
        return published
    }

    /**
     * Publishes [track] disabled. LiveKit can send before it attaches a frame
     * cryptor, and a mute can arrive while the publish is still in flight.
     */
    private suspend fun publishSilenced(
        target: Room,
        track: Track,
        publish: suspend () -> Boolean,
    ): Boolean {
        track.enabled = false
        if (!publish()) return false
        val local = target.localParticipant
        val publication =
            local.trackPublications.values.firstOrNull { it.track === track } as? LocalTrackPublication
                ?: return false
        try {
            releaseTrack(target, publication)
        } catch (failure: Exception) {
            local.unpublishTrack(track)
            throw failure
        }
        return true
    }

    /** Lets a silenced track send, encrypted if the call is, unless it was
     * switched off meanwhile. */
    private fun releaseTrack(target: Room, publication: LocalTrackPublication) {
        if (target.localParticipant.trackPublications[publication.sid] !== publication) return
        val track = publication.track ?: return
        e2ee?.let { senderCryptors.secure(target, publication, it) }
        if (!isWanted(publication.source)) {
            publication.muted = true
            if (publication.source == Track.Source.CAMERA) (track as? LocalVideoTrack)?.stopCapture()
        } else if (!publication.muted) {
            track.enabled = true
        }
    }

    private fun isWanted(source: Track.Source): Boolean {
        val current = media ?: return false
        return when (source) {
            Track.Source.MICROPHONE -> current.microphone.desired
            Track.Source.CAMERA -> current.camera.desired
            Track.Source.SCREEN_SHARE -> current.screenShare.desired != null
            Track.Source.SCREEN_SHARE_AUDIO ->
                !screenAudioRoute(snapshot.microphoneEnabled).screenAudioMuted
            else -> true
        }
    }

    /** A full reconnect publishes the same tracks again from new senders. */
    private fun silenceForReconnect(target: Room) {
        target.localParticipant.trackPublications.values.forEach { it.track?.enabled = false }
    }

    @SuppressLint("MissingPermission")
    private suspend fun startScreenAudio(currentRoom: Room) {
        if (screenAudio != null) return
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q || !hasMicrophonePermission()) return
        val screen =
            currentRoom.localParticipant.getTrackPublication(Track.Source.SCREEN_SHARE)?.track
                ?: return
        val capturer =
            runCatching { ScreenAudioCapturer.createFromScreenShareTrack(screen) }.getOrNull()
                ?: return
        val local = currentRoom.localParticipant
        val track =
            runCatching { local.createAudioTrack(SCREEN_AUDIO_TRACK_NAME) }.getOrNull()
        if (track == null) {
            capturer.releaseAudioResources()
            return
        }
        val route = screenAudioRoute(snapshot.microphoneEnabled)
        try {
            track.setAudioBufferCallback(capturer)
            audioDeviceModule(currentRoom)?.setAudioRecordEnabled(route.recordMicrophone)
            val published =
                publishSilenced(currentRoom, track) {
                    local.publishAudioTrack(
                        track,
                        AudioTrackPublishOptions(
                            name = SCREEN_AUDIO_TRACK_NAME,
                            base = local.audioTrackPublishDefaults,
                            source = Track.Source.SCREEN_SHARE_AUDIO,
                        ),
                    )
                }
            if (!published) throw IllegalStateException("screen audio not published")
            screenAudioTrack = track
            screenAudio = capturer
        } catch (_: Exception) {
            track.setAudioBufferCallback(null)
            runCatching { local.unpublishTrack(track) }
            runCatching { track.dispose() }
            capturer.releaseAudioResources()
            audioDeviceModule(currentRoom)?.setAudioRecordEnabled(true)
        }
    }

    private suspend fun applyScreenAudioRoute(currentRoom: Room, microphoneEnabled: Boolean): Boolean {
        val route = screenAudioRoute(microphoneEnabled)
        val publication = screenAudioTrack?.let { screenAudioPublication(currentRoom, it) }
        if (route.screenAudioMuted) publication?.muted = true
        if (route.microphoneMuted && !publishMicrophone(currentRoom, false)) return false
        audioDeviceModule(currentRoom)?.setAudioRecordEnabled(route.recordMicrophone)
        var published = route.microphoneMuted
        try {
            if (!published) published = publishMicrophone(currentRoom, true)
        } finally {
            if (!published) audioDeviceModule(currentRoom)?.setAudioRecordEnabled(false)
            if (!published || !route.screenAudioMuted) publication?.muted = false
        }
        return published
    }

    private fun screenAudioPublication(currentRoom: Room, track: LocalAudioTrack): LocalTrackPublication? =
        currentRoom.localParticipant.trackPublications.values
            .firstOrNull { it.track === track } as? LocalTrackPublication

    private fun stopScreenAudio(currentRoom: Room) {
        val capturer = screenAudio ?: return
        screenAudio = null
        val track = screenAudioTrack
        screenAudioTrack = null
        track?.setAudioBufferCallback(null)
        track?.let {
            runCatching { currentRoom.localParticipant.unpublishTrack(it) }
            runCatching { it.dispose() }
        }
        capturer.releaseAudioResources()
        audioDeviceModule(currentRoom)?.setAudioRecordEnabled(true)
    }

    private fun audioDeviceModule(currentRoom: Room): JavaAudioDeviceModule? =
        currentRoom.lkObjects.audioDeviceModule as? JavaAudioDeviceModule

    fun switchCamera(callId: String, invoke: Invoke) {
        scope.launch {
            if (snapshot.callId != callId) {
                invoke.resolve(snapshotJson())
                return@launch
            }
            val currentRoom = room
            if (currentRoom == null) {
                reject(invoke, NativeCallWire.ERR_UNAVAILABLE)
                return@launch
            }
            val cameraTrack =
                currentRoom.localParticipant
                    .getTrackPublication(Track.Source.CAMERA)
                    ?.track as? LocalVideoTrack
            if (cameraTrack == null) {
                // No published camera track yet; enabling must happen first.
                transition { copy(lastErrorCode = NativeCallWire.ERR_MEDIA_FAILED) }
                emitSnapshotChanged()
                reject(invoke, NativeCallWire.ERR_MEDIA_FAILED)
                return@launch
            }
            val previousOptions = cameraTrack.options
            try {
                cameraTrack.switchCamera()
            } catch (_: Exception) {
                transition { copy(lastErrorCode = NativeCallWire.ERR_MEDIA_FAILED) }
                emitSnapshotChanged()
                reject(invoke, NativeCallWire.ERR_MEDIA_FAILED)
                return@launch
            }
            invoke.resolve(snapshotJson())
            withTimeoutOrNull(CAMERA_SWITCH_TIMEOUT_MS) {
                cameraTrack::options.flow.first { it != previousOptions }
            }
            localVideoOverlay.refreshMirror()
        }
    }

    fun setRemoteVideoOverlay(
        callId: String,
        participantIdentity: String,
        trackSid: String,
        x: Double,
        y: Double,
        width: Double,
        height: Double,
        devicePixelRatio: Double,
        clip: CssClip?,
        invoke: Invoke,
    ) {
        scope.launch {
            if (snapshot.callId != callId) {
                invoke.resolve(snapshotJson())
                return@launch
            }
            val currentRoom = room
            if (currentRoom == null) {
                reject(invoke, NativeCallWire.ERR_UNAVAILABLE)
                return@launch
            }
            when (
                videoOverlay.attach(
                    callRooms(),
                    participantIdentity,
                    trackSid,
                    x,
                    y,
                    width,
                    height,
                    devicePixelRatio,
                    clip,
                )
            ) {
                is OverlayAttachResult.Attached -> invoke.resolve(snapshotJson())
                is OverlayAttachResult.InvalidGeometry ->
                    reject(invoke, NativeCallWire.ERR_INVALID_REQUEST)
                is OverlayAttachResult.TrackUnavailable ->
                    reject(invoke, NativeCallWire.ERR_UNAVAILABLE)
                is OverlayAttachResult.HostUnavailable ->
                    reject(invoke, NativeCallWire.ERR_UNAVAILABLE)
                is OverlayAttachResult.Failed ->
                    reject(invoke, NativeCallWire.ERR_UNEXPECTED)
            }
        }
    }

    fun clearRemoteVideoOverlay(callId: String, trackSid: String?, invoke: Invoke) {
        scope.launch {
            if (snapshot.callId != callId) {
                invoke.resolve(snapshotJson())
                return@launch
            }
            if (trackSid == null) videoOverlay.clear() else videoOverlay.clear(trackSid)
            invoke.resolve(snapshotJson())
        }
    }

    fun setLocalVideoOverlay(
        callId: String,
        x: Double,
        y: Double,
        width: Double,
        height: Double,
        devicePixelRatio: Double,
        clip: CssClip?,
        invoke: Invoke,
    ) {
        scope.launch {
            if (snapshot.callId != callId) {
                invoke.resolve(snapshotJson())
                return@launch
            }
            val currentRoom = room
            if (currentRoom == null) {
                reject(invoke, NativeCallWire.ERR_UNAVAILABLE)
                return@launch
            }
            when (
                localVideoOverlay.attach(currentRoom, x, y, width, height, devicePixelRatio, clip)
            ) {
                is OverlayAttachResult.Attached -> invoke.resolve(snapshotJson())
                // The app reports geometry optimistically, possibly before the
                // camera publishes; the publish event rebinds the tile.
                is OverlayAttachResult.TrackUnavailable ->
                    invoke.resolve(snapshotJson())
                is OverlayAttachResult.InvalidGeometry ->
                    reject(invoke, NativeCallWire.ERR_INVALID_REQUEST)
                is OverlayAttachResult.HostUnavailable ->
                    reject(invoke, NativeCallWire.ERR_UNAVAILABLE)
                is OverlayAttachResult.Failed ->
                    reject(invoke, NativeCallWire.ERR_UNEXPECTED)
            }
        }
    }

    fun clearLocalVideoOverlay(callId: String, invoke: Invoke) {
        scope.launch {
            if (snapshot.callId != callId) {
                invoke.resolve(snapshotJson())
                return@launch
            }
            localVideoOverlay.clear()
            invoke.resolve(snapshotJson())
        }
    }

    /**
     * Installs a rotated encryption key into the current call's provider.
     * Works while connecting or connected; installs are serialized on the
     * bridge thread so racing rotations stay ordered. A stale call id or a
     * non-E2EE call resolves the current snapshot unchanged.
     */
    fun setEncryptionKey(
        callId: String,
        material: NativeCallKeyMaterial,
        invoke: Invoke,
    ) {
        scope.launch {
            val keys = e2ee
            if (snapshot.callId != callId || keys == null) {
                invoke.resolve(snapshotJson())
                return@launch
            }
            try {
                keys.install(material)
                if (material.identity == room?.localParticipant?.identity?.value) {
                    senderCryptors.setKeyIndex(material.keyIndex)
                }
            } catch (_: Exception) {
                // A failed install must still settle the invoke, bounded.
                reject(invoke, NativeCallWire.ERR_UNEXPECTED)
                return@launch
            }
            invoke.resolve(snapshotJson())
        }
    }

    fun reconcileBackends(
        callId: String,
        publisherId: String,
        backends: List<NativeCallBackend>,
        invoke: Invoke,
    ) {
        scope.launch {
            if (!isActiveCall(callId)) {
                invoke.resolve(snapshotJson())
                return@launch
            }
            val publisher = backends.firstOrNull { it.id == publisherId }
            if (snapshot.connectionState != NativeCallWire.STATE_CONNECTED || publisher == null) {
                reject(invoke, NativeCallWire.ERR_INVALID_REQUEST)
                return@launch
            }
            val wanted = backends.filter { it.id != publisherId }
            subscribers.keys
                .filter { id -> wanted.none { it.id == id } }
                .forEach { id -> subscribers.remove(id)?.let(::closeSubscriber) }
            if (publisherUrl != publisher.url && !movePublisher(publisher, invoke)) return@launch
            wanted.filter { it.id !in subscribers }.forEach(::connectSubscriber)
            refreshCallParticipants()
            invoke.resolve(snapshotJson())
        }
    }

    private fun connectSubscriber(backend: NativeCallBackend) {
        val subscriber =
            try {
                SubscriberRoom(createRoom(NoAudioHandler()))
            } catch (_: Exception) {
                return
            }
        subscribers[backend.id] = subscriber
        subscriber.job =
            scope.launch {
                launch {
                    subscriber.room.events.collect { event ->
                        if (subscribers[backend.id] === subscriber && subscriber.connected) {
                            handleSubscriberEvent(backend.id, subscriber, event)
                        }
                    }
                }
                try {
                    subscriber.room.connect(backend.url, backend.token)
                } catch (_: Exception) {
                    if (subscribers[backend.id] === subscriber) {
                        subscribers.remove(backend.id)
                        closeSubscriber(subscriber)
                    }
                    return@launch
                }
                subscriber.connected = true
                applySubscriptions()
                applyParticipantVolumes()
                refreshCallParticipants()
            }
    }

    /** Subscriber rooms only feed the merged remote participants: the call's
     * state, media flags and local quality belong to the publisher room. */
    private fun handleSubscriberEvent(id: String, subscriber: SubscriberRoom, event: RoomEvent) {
        when (event) {
            is RoomEvent.Disconnected -> {
                subscribers.remove(id)
                closeSubscriber(subscriber)
                refreshCallParticipants()
            }
            is RoomEvent.Connected,
            is RoomEvent.Reconnecting,
            is RoomEvent.Reconnected -> Unit
            is RoomEvent.ConnectionQualityChanged ->
                if (event.participant is RemoteParticipant) handleRoomEvent(event)
            else -> handleRoomEvent(event)
        }
    }

    private fun closeSubscriber(subscriber: SubscriberRoom) {
        subscriber.job?.cancel()
        runCatching { subscriber.room.disconnect() }
        runCatching { subscriber.room.release() }
    }

    private suspend fun movePublisher(backend: NativeCallBackend, invoke: Invoke): Boolean {
        val oldRoom = room
        val callMedia = media
        if (oldRoom == null || callMedia == null) {
            reject(invoke, NativeCallWire.ERR_UNAVAILABLE)
            return false
        }
        val currentAttempt = ++attempt
        connectJob = coroutineContext.job
        callMedia.leaveRoom()
        eventJob?.cancel()
        encryptionStates.forgetLocal()
        // The screen share dies with the old room.
        screenAudio?.releaseAudioResources()
        screenAudio = null
        screenAudioTrack = null
        transition {
            copy(
                connectionState = NativeCallWire.STATE_RECONNECTING,
                screenShareEnabled = false,
                screenShareAudioEnabled = false,
                localSpeaking = false,
                localEncryptionState = null,
            )
        }
        emitSnapshotChanged()

        val newRoom =
            try {
                createRoom(AudioSwitchHandler(appContext).also { audioHandler = it })
            } catch (_: Exception) {
                failCall()
                reject(invoke, NativeCallWire.ERR_CONNECT_FAILED)
                return false
            }
        room = newRoom
        eventJob =
            scope.launch {
                newRoom.events.collect { event ->
                    if (currentAttempt == attempt && room === newRoom) {
                        handleRoomEvent(event)
                    }
                }
            }
        runCatching { oldRoom.disconnect() }
        runCatching { oldRoom.release() }
        senderCryptors.clear()
        try {
            newRoom.connect(backend.url, backend.token)
        } catch (_: Exception) {
            if (currentAttempt != attempt) {
                reject(invoke, NativeCallWire.ERR_CANCELLED)
            } else {
                failCall()
                reject(invoke, NativeCallWire.ERR_CONNECT_FAILED)
            }
            return false
        }
        if (currentAttempt != attempt || room !== newRoom) {
            reject(invoke, NativeCallWire.ERR_CANCELLED)
            return false
        }
        publisherUrl = backend.url
        restoreAudioDevices(newRoom)
        callMedia.connected.complete(newRoom)
        applySubscriptions()
        try {
            callMedia.microphone.settle()
            callMedia.camera.settle()
        } catch (_: CancellationException) {
            reject(invoke, NativeCallWire.ERR_CANCELLED)
            return false
        }
        if (currentAttempt != attempt || room !== newRoom) {
            reject(invoke, NativeCallWire.ERR_CANCELLED)
            return false
        }
        transition {
            copy(connectionState = NativeCallWire.STATE_CONNECTED).withCallParticipants()
        }
        emitSnapshotChanged()
        return true
    }

    private fun createRoom(handler: AudioHandler): Room {
        val processing = audioProcessing
        return LiveKit.create(
            appContext,
            // Both default to false in the SDK; iOS enables both, and
            // Android is the platform that can least afford to send
            // and decode layers nobody is displaying.
            RoomOptions(
                adaptiveStream = true,
                dynacast = true,
                audioTrackCaptureDefaults = processing,
            ),
            LiveKitOverrides(
                eglBase = eglBase,
                audioOptions = AudioOptions(
                    audioHandler = handler,
                    audioProcessorOptions = AudioProcessorOptions(capturePostProcessor = microphoneGain),
                    javaAudioDeviceModuleCustomizer = { builder ->
                        builder.setAudioSource(
                            captureAudioSource(
                                processing.noiseSuppression,
                                supportsUnprocessedAudio(),
                            ),
                        )
                    },
                ),
            ),
        ).also { created ->
            applyVideoPreferences(created)
            e2ee?.let { enableE2EE(created, it) }
        }
    }

    private fun applyVideoPreferences(target: Room) {
        val video = videoPreferences
        target.videoTrackCaptureDefaults =
            videoCaptureOptions(target.videoTrackCaptureDefaults, video.camera)
        target.videoTrackPublishDefaults =
            videoPublishDefaults(
                target.videoTrackPublishDefaults,
                target.videoTrackCaptureDefaults.captureParams,
                video.camera,
            )
        val display = DisplayMetrics()
        (appContext.getSystemService(Context.WINDOW_SERVICE) as WindowManager)
            .defaultDisplay
            .getRealMetrics(display)
        val screen =
            video.screen?.let { fitScreenEncoding(it, display.widthPixels, display.heightPixels) }
        target.screenShareTrackCaptureDefaults =
            videoCaptureOptions(target.screenShareTrackCaptureDefaults, screen)
        target.screenShareTrackPublishDefaults =
            videoPublishDefaults(
                target.screenShareTrackPublishDefaults,
                target.screenShareTrackCaptureDefaults.captureParams,
                screen,
            )
    }

    private fun enableE2EE(target: Room, keys: NativeCallE2EEKeys) {
        target.e2eeOptions = E2EEOptions(keyProvider = keys)
        target.audioTrackPublishDefaults = target.audioTrackPublishDefaults.copy(red = false)
        target.videoTrackPublishDefaults = withoutBackupCodec(target.videoTrackPublishDefaults)
        target.screenShareTrackPublishDefaults =
            withoutBackupCodec(target.screenShareTrackPublishDefaults)
    }

    private fun callRooms(): List<Room> =
        listOfNotNull(room) + subscribers.values.filter { it.connected }.map { it.room }

    private fun callParticipantsProjection(): List<NativeRemoteParticipant> =
        mergeRemoteParticipants(callRooms().map { remoteParticipantsProjection(it) })

    private fun NativeCallSnapshot.withCallParticipants(): NativeCallSnapshot {
        val participants = callParticipantsProjection()
        return copy(
            participantCount = participants.size,
            remoteParticipants = participants,
            subscriberBackends = subscribers.filterValues { it.connected }.keys.sorted(),
        )
    }

    private fun refreshCallParticipants() {
        videoOverlay.reconcile(callRooms())
        val next = snapshot.withCallParticipants()
        if (next == snapshot) return
        transition { next }
        emitSnapshotChanged()
    }

    private fun forgetVolumesIfGone(identity: String?) {
        if (identity == null) return
        val present =
            callRooms().any { call -> call.remoteParticipants.keys.any { it.value == identity } }
        if (!present) participantVolumes.keys.removeAll { it.first == identity }
    }

    /** Queues teardown on the bridge thread and blocks the caller briefly so
     * onDestroy guarantees the room is released before the scope is cancelled. */
    fun dispose() {
        val done = CountDownLatch(1)
        scope.launch {
            ++attempt
            intentionalDisconnect = true
            connectJob?.cancel()
            channel = null
            teardownRoom()
            stopCallForegroundService()
            transition { toIdle() }
            done.countDown()
        }
        done.await(DISPOSE_TIMEOUT_MS, TimeUnit.MILLISECONDS)
        scope.cancel()
    }

    private fun failConnect(
        currentAttempt: Long,
        failedRoom: Room?,
        invoke: Invoke,
        code: String,
    ) {
        if (currentAttempt != attempt) {
            if (failedRoom != null) {
                runCatching { failedRoom.disconnect() }
                runCatching { failedRoom.release() }
            }
            reject(invoke, NativeCallWire.ERR_CANCELLED)
            return
        }
        transition {
            copy(
                connectionState = NativeCallWire.STATE_FAILED,
                lastErrorCode = NativeCallWire.sanitize(code),
                localSpeaking = false,
                localEncryptionState = null,
                deafened = false,
                screenShareAudioEnabled = false,
            )
        }
        teardownRoom()
        stopCallForegroundService()
        emitSnapshotChanged()
        reject(invoke, code)
    }

    private fun failCall() {
        transition {
            copy(
                connectionState = NativeCallWire.STATE_FAILED,
                lastErrorCode = NativeCallWire.ERR_DISCONNECTED,
                localSpeaking = false,
                localEncryptionState = null,
                deafened = false,
                screenShareAudioEnabled = false,
            )
        }
        teardownRoom()
        stopCallForegroundService()
        emitSnapshotChanged()
    }

    private fun handleRoomEvent(event: RoomEvent) {
        when (event) {
            is RoomEvent.Connected -> {
                transition { copy(connectionState = NativeCallWire.STATE_CONNECTED).withCallParticipants() }
                presentOngoing()
                emitSnapshotChanged()
            }
            is RoomEvent.Reconnecting -> {
                silenceForReconnect(event.room)
                if (snapshot.connectionState != NativeCallWire.STATE_CONNECTED) return
                transition { copy(connectionState = NativeCallWire.STATE_RECONNECTING) }
                emitSnapshotChanged()
            }
            is RoomEvent.Reconnected -> {
                applySubscriptions()
                transition { copy(connectionState = NativeCallWire.STATE_CONNECTED).withCallParticipants() }
                emitSnapshotChanged()
            }
            is RoomEvent.Disconnected -> {
                if (intentionalDisconnect) return
                failCall()
            }
            is RoomEvent.ParticipantConnected -> {
                applySubscriptions()
                transition { withCallParticipants() }
                videoOverlay.reconcile(callRooms())
                emitSnapshotChanged()
            }
            is RoomEvent.ParticipantDisconnected -> {
                forgetVolumesIfGone(event.participant.identity?.value)
                transition { withCallParticipants() }
                videoOverlay.reconcile(callRooms())
                emitSnapshotChanged()
            }
            // Remote publication lifecycle only affects the remote projection;
            // local publishes/mutes must not churn the snapshot. The overlay
            // reconciles on every remote track lifecycle event so it never
            // retains an unpublished/unsubscribed/replaced track.
            is RoomEvent.TrackPublished -> {
                (event.publication as? LocalTrackPublication)?.let { publication ->
                    runCatching { releaseTrack(event.room, publication) }
                        .onFailure { reportMediaFailure() }
                }
                applySubscriptions()
                applyRemoteProjectionIfChanged(event.participant)
                videoOverlay.reconcile(callRooms())
                localVideoOverlay.reconcile(room)
            }
            is RoomEvent.TrackUnpublished -> {
                if (event.publication.source == Track.Source.SCREEN_SHARE ||
                    event.publication.source == Track.Source.SCREEN_SHARE_AUDIO
                ) {
                    participantVolumes.remove(event.participant.identity?.value to true)
                    applyParticipantVolumes()
                }
                forgetEncryptionState(event.room, event.participant, event.publication.sid)
                if (event.room === room) senderCryptors.forget(event.publication.sid)
                applyParticipantStateIfChanged()
                videoOverlay.reconcile(callRooms())
                localVideoOverlay.reconcile(room)
            }
            is RoomEvent.TrackMuted ->
                applyRemoteProjectionIfChanged(event.participant)
            is RoomEvent.TrackUnmuted ->
                applyRemoteProjectionIfChanged(event.participant)
            is RoomEvent.TrackSubscribed -> {
                applySubscriptions()
                applyParticipantVolumes()
                applyRemoteProjectionIfChanged()
                videoOverlay.reconcile(callRooms())
            }
            is RoomEvent.TrackUnsubscribed -> {
                forgetEncryptionState(event.room, event.participant, event.publications.sid)
                applyRemoteProjectionIfChanged()
                videoOverlay.reconcile(callRooms())
            }
            is RoomEvent.ConnectionQualityChanged ->
                if (event.participant is RemoteParticipant) {
                    applyRemoteProjectionIfChanged(event.participant)
                } else {
                    applyLocalConnectionQualityIfChanged(event.quality)
                }
            is RoomEvent.ActiveSpeakersChanged -> applyParticipantStateIfChanged()
            is RoomEvent.TrackE2EEStateEvent -> {
                if (event.publication.track == null) return
                // The local tracks have their own cryptors; LiveKit's are idle.
                val participant = event.participant as? RemoteParticipant ?: return
                val identity = participant.identity?.value ?: return
                encryptionStates.record(identity, event.publication.sid, event.state)
                applyParticipantStateIfChanged()
            }
            else -> Unit
        }
    }

    private fun remoteParticipantsProjection(
        currentRoom: Room?,
    ): List<NativeRemoteParticipant> {
        val participants = currentRoom?.remoteParticipants ?: return emptyList()
        return participants.entries
            .map { (identity, participant) ->
                // sid is non-null in 2.27.0; sort so several publications of the
                // same source project deterministically (matches iOS).
                val publicationFor = { source: Track.Source ->
                    participant.trackPublications.values
                        .filter { it.source == source }
                        .sortedBy { it.sid }
                        .firstOrNull()
                }
                val camera =
                    publicationFor(Track.Source.CAMERA)?.let { publication ->
                        NativeRemoteParticipant.Camera(
                            sid = publication.sid,
                            muted = publication.muted,
                            subscribed = publication.subscribed,
                        )
                    }
                val screenShare =
                    publicationFor(Track.Source.SCREEN_SHARE)?.let { publication ->
                        NativeRemoteParticipant.ScreenShare(
                            sid = publication.sid,
                            muted = publication.muted,
                            subscribed = publication.subscribed,
                        )
                    }
                val microphone =
                    publicationFor(Track.Source.MICROPHONE)?.let { publication ->
                        NativeRemoteParticipant.Microphone(
                            sid = publication.sid,
                            muted = publication.muted,
                            subscribed = publication.subscribed,
                        )
                    }
                val screenShareAudio =
                    publicationFor(Track.Source.SCREEN_SHARE_AUDIO)?.let { publication ->
                        NativeRemoteParticipant.Microphone(
                            sid = publication.sid,
                            muted = publication.muted,
                            subscribed = publication.subscribed,
                        )
                    }
                NativeRemoteParticipant(
                    identity = identity.value,
                    camera = camera,
                    screenShare = screenShare,
                    screenShareAudio = screenShareAudio,
                    microphone = microphone,
                    connectionQuality = connectionQualityWire(participant.connectionQuality),
                    speaking =
                        participant.isSpeaking &&
                            participant.trackPublications.values.any { it.subscribed },
                    encryptionState =
                        encryptionStates.wireFor(
                            identity.value,
                            participant.trackPublications.keys,
                            unencrypted = participant.trackPublications.values.any(::isRefused),
                        ),
                )
            }
            .sortedBy { it.identity }
    }

    private fun connectionQualityWire(quality: ConnectionQuality): String? =
        when (quality) {
            ConnectionQuality.LOST -> NativeCallWire.QUALITY_LOST
            ConnectionQuality.POOR -> NativeCallWire.QUALITY_POOR
            ConnectionQuality.GOOD -> NativeCallWire.QUALITY_GOOD
            ConnectionQuality.EXCELLENT -> NativeCallWire.QUALITY_EXCELLENT
            ConnectionQuality.UNKNOWN -> null
        }

    private fun reportMediaFailure() {
        transition { copy(lastErrorCode = NativeCallWire.ERR_MEDIA_FAILED) }
        emitSnapshotChanged()
    }

    /** Recomputes the remote-only projection after a publication event, skipping
     * local participants and no-op changes (no revision bump, no emit). */
    private fun applyRemoteProjectionIfChanged(participant: Participant? = null) {
        if (participant != null && participant !is RemoteParticipant) return
        val projection = callParticipantsProjection()
        if (snapshot.remoteParticipants == projection) return
        transition { copy(remoteParticipants = projection) }
        emitSnapshotChanged()
    }

    private fun applyParticipantStateIfChanged() {
        val localSpeaking = room?.localParticipant?.isSpeaking == true
        val localEncryptionState =
            room?.localParticipant?.let { encryptionStates.wireFor(null, it.trackPublications.keys) }
        val projection = callParticipantsProjection()
        if (snapshot.localSpeaking == localSpeaking &&
            snapshot.localEncryptionState == localEncryptionState &&
            snapshot.remoteParticipants == projection
        ) {
            return
        }
        transition {
            copy(
                localSpeaking = localSpeaking,
                localEncryptionState = localEncryptionState,
                remoteParticipants = projection,
            )
        }
        emitSnapshotChanged()
    }

    private fun forgetEncryptionState(eventRoom: Room, participant: Participant, sid: String) {
        if (participant is RemoteParticipant) {
            participant.identity?.value?.let { encryptionStates.forget(it, sid) }
        } else if (eventRoom === room) {
            encryptionStates.forget(null, sid)
        }
    }

    private fun applyLocalConnectionQualityIfChanged(quality: ConnectionQuality) {
        val wire = connectionQualityWire(quality)
        if (snapshot.localConnectionQuality == wire) return
        transition { copy(localConnectionQuality = wire) }
        emitSnapshotChanged()
    }

    private fun transition(transform: NativeCallSnapshot.() -> NativeCallSnapshot) {
        val current = snapshot
        val next = current.transform()
        snapshot =
            next.copy(revision = if (current.revision == Long.MAX_VALUE) 1L else current.revision + 1L)
    }

    private fun teardownRoom() {
        microphoneGain.gain = 1f
        media?.end()
        media = null
        audioHandler = null
        chosenRoute = null
        preferredInputId = null
        screenAudio?.releaseAudioResources()
        screenAudio = null
        screenAudioTrack = null
        // The renderer's EGL context belongs to the room: drop it first.
        videoOverlay.clear()
        localVideoOverlay.clear()
        eventJob?.cancel()
        eventJob = null
        val endingRoom = room
        room = null
        if (endingRoom != null) {
            runCatching { endingRoom.disconnect() }
            runCatching { endingRoom.release() }
        }
        subscribers.values.forEach(::closeSubscriber)
        subscribers.clear()
        publisherUrl = null
        // Destroy key material and the native provider after every room (and its
        // frame cryptors) is fully released.
        senderCryptors.clear()
        encryptionStates.clear()
        val endingKeys = e2ee
        e2ee = null
        endingKeys?.destroy()
        eglBase?.release()
        eglBase = null
        onCallEnded(setOfNotNull(snapshot.callId, ring.callId))
    }

    private fun emitSnapshotChanged() {
        val activeChannel = channel ?: return
        activeChannel.send(
            JSObject().apply {
                put("event", NativeCallWire.EVENT_SNAPSHOT_CHANGED)
                put("snapshot", snapshotJson())
            },
        )
    }

    private fun reject(invoke: Invoke, code: String) {
        val safeCode = NativeCallWire.sanitize(code)
        invoke.reject(NativeCallWire.messageFor(safeCode), safeCode)
    }

    /** The microphone and camera service types are only requested once their
     * runtime permission has already been granted, or startForeground throws on
     * Android 14+; every other type the call needs is unconditional. */
    private fun startCallForegroundService() {
        val current = media
        val wantsMicrophone =
            if (current == null) ring.answered else current.microphone.desired || screenAudio != null
        val intent =
            Intent(appContext, LivekitMobileForegroundService::class.java)
                .putExtra(
                    LivekitMobileForegroundService.EXTRA_MICROPHONE,
                    wantsMicrophone && hasMicrophonePermission(),
                )
                .putExtra(
                    LivekitMobileForegroundService.EXTRA_CAMERA,
                    current?.camera?.desired == true && hasCameraPermission(),
                )
                .putExtra(LivekitMobileForegroundService.EXTRA_CALL_ID, presentation.callId)
                .putExtra(LivekitMobileForegroundService.EXTRA_INCOMING_CALL_ID, ring.callId)
                .putExtra(
                    LivekitMobileForegroundService.EXTRA_CONNECTED,
                    snapshot.connectionState == NativeCallWire.STATE_CONNECTED,
                )
                .putExtra(
                    LivekitMobileForegroundService.EXTRA_CALL_DIRECTION,
                    presentation.direction,
                )
                .putExtra(
                    LivekitMobileForegroundService.EXTRA_CALLER_NAME,
                    presentation.callerName,
                )
                .putExtra(LivekitMobileForegroundService.EXTRA_PLAYBACK, true)
                .putExtra(
                    LivekitMobileForegroundService.EXTRA_SCREEN_SHARE,
                    current?.screenShare?.desired != null,
                )
        LivekitMobileForegroundService.starts.requested()
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                ContextCompat.startForegroundService(appContext, intent)
            } else {
                @Suppress("DEPRECATION")
                appContext.startService(intent)
            }
        } catch (_: RuntimeException) {
            LivekitMobileForegroundService.starts.refused()
            if (ring.answered) LivekitMobileForegroundService.cancelNotification(appContext)
            // startForegroundService rejects a background start with
            // ForegroundServiceStartNotAllowedException (an IllegalStateException)
            // and a missing grant with SecurityException; both are
            // RuntimeExceptions. The snapshot has to carry it out: a call running
            // without a foreground service is not a call JS can trust.
            transition { copy(lastErrorCode = NativeCallWire.ERR_UNAVAILABLE) }
            emitSnapshotChanged()
        }
    }

    private fun stopCallForegroundService() {
        ring.clear()?.let { LivekitMobileForegroundService.cancelIncomingCall(appContext, it) }
        presentation = NativeCallPresentation.NONE
        if (!LivekitMobileForegroundService.starts.stop()) return
        runCatching {
            appContext.stopService(Intent(appContext, LivekitMobileForegroundService::class.java))
        }
    }

    private class ScreenShareRequest(val consent: Intent, val audio: Boolean)

    /** What one call publishes. A later call gets its own, so it never waits
     * for an operation still unwinding in the previous call's room. */
    private inner class CallMedia {
        var connected = CompletableDeferred<Room>()
            private set

        val microphone: DesiredState<Boolean> =
            DesiredState(false, { applyMicrophone(this, it) }) { attempted ->
                mediaFailed { copy(microphoneEnabled = !attempted) }
            }
        val camera: DesiredState<Boolean> =
            DesiredState(false, { applyCamera(this, it) }) { attempted ->
                mediaFailed { copy(cameraEnabled = !attempted) }
            }
        val screenShare: DesiredState<ScreenShareRequest?> =
            DesiredState(null, { applyScreenShare(this, it) }) { attempted ->
                mediaFailed { copy(screenShareEnabled = attempted == null) }
            }

        /** The screen share dies with the room; the rest follows into the next. */
        fun leaveRoom() {
            // Whoever still waits for the room this one replaces waits on.
            if (connected.isCompleted) connected = CompletableDeferred()
            screenShare.want(null)
            microphone.invalidate()
            camera.invalidate()
            screenShare.invalidate()
        }

        fun end() {
            connected.cancel()
            connected = CompletableDeferred<Room>().apply { cancel() }
        }

        private fun mediaFailed(revert: NativeCallSnapshot.() -> NativeCallSnapshot) =
            mediaChanged { revert().copy(lastErrorCode = NativeCallWire.ERR_MEDIA_FAILED) }
    }

    private class SubscriberRoom(val room: Room) {
        var job: Job? = null
        var connected = false
    }

    private companion object {
        const val DISPOSE_TIMEOUT_MS = 3_000L
        const val CAMERA_SWITCH_TIMEOUT_MS = 5_000L
        const val SCREEN_AUDIO_TRACK_NAME = "screen_share_audio"
    }
}

internal fun captureAudioSource(noiseSuppression: Boolean, unprocessedSupported: Boolean): Int =
    when {
        noiseSuppression -> MediaRecorder.AudioSource.VOICE_COMMUNICATION
        unprocessedSupported -> MediaRecorder.AudioSource.UNPROCESSED
        else -> MediaRecorder.AudioSource.VOICE_RECOGNITION
    }
