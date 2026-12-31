import AVFoundation
import AVKit
import Combine
import LiveKit
#if canImport(ScreenCaptureKit)
import ScreenCaptureKit
#endif
import Tauri
import UIKit
import WebKit

/// Serialized owner of the single native LiveKit room behind the bridge.
///
/// All state is main-actor isolated. LiveKit invokes RoomDelegate callbacks
/// on its own multicast queue (not main), so every delegate method hops onto
/// the main actor and verifies `room === self.room` before mutating.
///
/// `attempt` identifies the current call attempt: it is bumped whenever the
/// attempt is replaced or torn down, so stale async work settles its invoke
/// with `cancelled` at its next suspension point instead of mutating state
/// that now belongs to a newer attempt. Media commands never bump it: they
/// record what the user wants in `media` and the room is driven towards that.
///
/// All state mutations publish through `emitSnapshotChanged`, which owns the
/// revision bump.
///
/// LiveKit's AudioManager owns the AVAudioSession for the room lifecycle
/// (category, mode, activation); do not configure it here. The only
/// session-adjacent work in this bridge is the media permission requests
/// before publishing.
@MainActor
final class RoomController: NSObject {
  // Nonisolated init so the plugin can construct the controller off the main
  // actor; all state access stays main-actor serialized.
  nonisolated override init() {
    super.init()
    let center = NotificationCenter.default
    center.addObserver(
      self,
      selector: #selector(handleCaptureSessionInterruption(_:)),
      name: AVCaptureSession.wasInterruptedNotification,
      object: nil
    )
    center.addObserver(
      self,
      selector: #selector(handleCaptureSessionInterruptionEnded),
      name: AVCaptureSession.interruptionEndedNotification,
      object: nil
    )
    center.addObserver(
      self,
      selector: #selector(handleApplicationDidBecomeActive),
      name: UIApplication.didBecomeActiveNotification,
      object: nil
    )
    guard Self.broadcastExtensionInstalled else { return }
    BroadcastManager.shared.shouldPublishTrack = false
    broadcastObserver = BroadcastManager.shared.isBroadcastingPublisher.dropFirst().sink {
      [weak self] isBroadcasting in
      Task { @MainActor [weak self] in
        await self?.handleBroadcast(isBroadcasting)
      }
    }
  }

  nonisolated(unsafe) private var broadcastObserver: AnyCancellable?

  nonisolated static let broadcastExtensionInstalled: Bool = {
    guard let plugins = Bundle.main.builtInPlugInsURL,
      let bundleId = Bundle.main.bundleIdentifier,
      let contents = try? FileManager.default.contentsOfDirectory(
        at: plugins, includingPropertiesForKeys: nil)
    else { return false }
    return contents.contains { Bundle(url: $0)?.bundleIdentifier == "\(bundleId).broadcast" }
  }()

  nonisolated static var capturesSystemScreen: Bool {
    if #available(iOS 27.0, *) { return true }
    return broadcastExtensionInstalled
  }

  nonisolated static var usesBroadcastExtension: Bool {
    if #available(iOS 27.0, *) { return false }
    return broadcastExtensionInstalled
  }

  /// The controller lives as long as the plugin, so the observers are only
  /// dropped with the instance itself.
  deinit {
    NotificationCenter.default.removeObserver(self)
  }

  private var room: Room?
  private var subscriberRooms: [String: Room] = [:]
  private var connectingBackends: Set<String> = []
  private var publisherUrl: String?
  private var connectOptions: ConnectOptions?
  private var channel: Channel?
  private var callId: String?
  /// Per-call E2EE key provider. Non-nil only while the current attempt is
  /// encrypted; created with all initial key material installed before the
  /// Room exists, so rotation is accepted for the whole `connecting` phase.
  private var keyProvider: BaseKeyProvider?
  private var keyIndexes: [String: Int32] = [:]
  private var revision: UInt64 = 0
  private var connectionState: BridgeConnectionState = .idle
  private var microphoneEnabled = false
  private var cameraEnabled = false
  private var screenShareEnabled = false
  private var participantCount = 0
  private var remoteParticipants: [BridgeRemoteParticipant] = []
  private var lastError: BridgeError?
  /// Capture processing for this call's microphone. The room is built with it
  /// and a later change is pushed to the live track.
  private var audioProcessing = AudioCaptureOptions()
  // Reapply volumes when LiveKit replaces tracks.
  private var participantVolumes: [String: Double] = [:]
  private var screenShareVolumes: [String: Double] = [:]
  /// Local connection quality from the last
  /// `room(_:participant:didUpdateConnectionQuality:)` delegate event for the
  /// local participant. Nil until the first such event arrives.
  private var localConnectionQuality: BridgeConnectionQuality? = nil
  private var localSpeaking = false
  private var localEncryptionState: BridgeEncryptionState?
  private var encryptionStates: [String: BridgeEncryptionState] = [:]
  private var deafened = false
  private let microphoneGainProcessor = MicrophoneGainProcessor()
  private var video: BridgeVideoPreferences?
  var media = LocalMediaState()
  private var mediaLanes: [LocalMedia: Task<Void, Error>] = [:]
  private var backendLane: Task<Void, Never>?
  private var subscriptionLane: Task<Void, Never>?
  private var screenShareAudioRequested = false
  private var pendingScreenShare: LocalVideoTrack?
  private var attempt: UInt64 = 0

  // MARK: Remote video overlay state

  /// Weak handle to the Tauri webview, retained from `Plugin.load(webview:)`.
  /// The overlay's frame is positioned in this view's superview.
  private weak var hostWebView: WKWebView?
  /// One non-interactive native renderer per remote video track, in
  /// placement order.
  private var remoteOverlays: [RemoteOverlay] = []

  /// How long a dropped socket may stay in `reconnecting` before the call is
  /// reported as terminally failed.
  /// Pending promotion of a stalled reconnect to `.failed`. Cancelled when the
  /// room reconnects or is torn down.

  // MARK: Native Picture-in-Picture (iOS 15+)

  /// Whether native PiP is enabled for the current call. The JS lane
  /// controls this via `setNativeCallPiPEnabled`.
  private var pipEnabled: Bool = false
  /// The AVPictureInPictureController (iOS 15+) that manages the PiP
  /// lifecycle. Non-nil once PiP is armed against a bound overlay track.
  private var pipController: Any? = nil
  /// The AVPictureInPictureVideoCallViewController that hosts the PiP
  /// renderer.
  private var pipViewController: Any? = nil
  /// The track the PiP view controller is registered on as a renderer, bound
  /// to the same track as the PiP source overlay. Apple's video-call PiP expects a
  /// separate content view controller with the on-screen view as the distinct
  /// `activeVideoCallSourceView`, so the in-app tile is never re-parented into
  /// the PiP window. Kept so a rebind can unregister from the previous track.
  private var pipTrack: VideoTrack?

  private struct OverlaySelection {
    let participantIdentity: String
    let trackSid: String
  }

  private struct RemoteOverlay {
    var selection: OverlaySelection
    let view: VideoView
    var clipVisible = true
  }

  // MARK: Local camera preview overlay state

  /// Second non-interactive native renderer for the local camera track.
  /// Independent from the remote overlays; they can coexist on-screen.
  private var localOverlayView: VideoView?
  private var localClipVisible = true

  // MARK: CallKit integration

  /// Weak reference for pushing system call start/end/mute events back to
  /// the CallKit controller. Set by the plugin after init.
  weak var callKitController: CallKitController?

  /// Called from `Plugin.load(webview:)`; the reference stays weak so the
  /// plugin never extends the webview's lifetime.
  func attachHostWebView(_ webView: WKWebView) {
    hostWebView = webView
  }

  // MARK: - Snapshot

  func snapshot() -> BridgeStateResponse {
    BridgeStateResponse(
      revision: revision,
      callId: callId,
      connectionState: connectionState,
      microphoneEnabled: microphoneEnabled,
      cameraEnabled: cameraEnabled,
      screenShareEnabled: screenShareEnabled,
      participantCount: participantCount,
      remoteParticipants: remoteParticipants,
      lastError: lastError,
      localConnectionQuality: localConnectionQuality,
      subscriberBackends: subscriberRooms.keys.sorted(),
      localSpeaking: localSpeaking,
      localEncryptionState: localEncryptionState,
      deafened: deafened,
      screenShareAudioEnabled: media.sharesScreenAudio)
  }

  /// Publishes the current snapshot on the active call's channel and bumps
  /// the revision. No-op without an active channel.
  private func emitSnapshotChanged() {
    guard let channel else { return }
    revision &+= 1
    try? channel.send(
      BridgeSnapshotEvent(event: .snapshotChanged, snapshot: snapshot()))
  }

  // MARK: - Commands

  func connect(_ args: ConnectArgs, invoke: Invoke) async {
    // An active attempt blocks a different call; the same call is a no-op.
    switch connectionState {
    case .connecting, .connected, .reconnecting:
      if callId == args.callId {
        invoke.resolve(snapshot())
      } else {
        reject(invoke, .busy)
      }
      return
    case .idle, .failed:
      break
    }

    // Decode the optional E2EE key material up front: malformed base64 or
    // negative indexes reject through the bounded invalid-request path
    // without disturbing any state. Absent or empty means unencrypted.
    guard let keyMaterial = Self.decodeKeyMaterial(from: args.encryptionKeys) else {
      reject(invoke, .invalidRequest)
      return
    }

    attempt &+= 1
    let attemptId = attempt

    let staleRoom = room
    let staleSubscribers = takeSubscriberRooms()
    room = nil
    callId = args.callId
    let answered = callKitController?.adoptAnsweredCall(callId: args.callId) ?? false
    channel = args.channel
    resetCallState()
    audioProcessing = args.audioProcessing?.captureOptions ?? AudioCaptureOptions()
    video = args.video
    participantVolumes.removeAll()
    screenShareVolumes.removeAll()
    applyMicrophoneGain(Self.microphoneGain(args.audioProcessing?.microphoneGain))
    media.set(
      .microphone,
      args.microphoneEnabled && callKitController?.isMuted(callId: args.callId) != true)
    applyMicrophoneVolume()

    keyIndexes = Dictionary(
      keyMaterial.map { ($0.identity, $0.keyIndex) }, uniquingKeysWith: { _, last in last })
    if !keyMaterial.isEmpty {
      keyProvider = Self.makeKeyProvider(keyMaterial: keyMaterial)
    }
    connectionState = .connecting
    emitSnapshotChanged()

    await Self.disconnect(staleSubscribers)
    await staleRoom?.disconnect()
    guard attemptId == attempt else {
      rejectCancelled(invoke)
      return
    }

    var microphoneDenied = false
    if media.requested.contains(.microphone) {
      let granted = await Self.requestMicrophonePermission()
      guard attemptId == attempt else {
        rejectCancelled(invoke)
        return
      }
      if !granted {
        microphoneDenied = true
        media.set(.microphone, false)
        applyMicrophoneVolume()
      }
    }

    // Re-gate audio before connecting: the engine must stay suspended until
    // CallKit grants its audio window.
    callKitController?.suspendEngineUntilActivation()

    // CallKit has to accept the call before connecting; answered calls already did.
    var outgoingCall: UUID?
    if let callerName = args.callerName, let callKitController,
      callKitController.isCallKitAvailable, !answered
    {
      let uuid = UUID()
      let failure = await withCheckedContinuation { continuation in
        callKitController.startOutgoingCall(
          uuid: uuid, callId: args.callId, callerName: callerName
        ) { continuation.resume(returning: $0) }
      }
      guard attemptId == attempt else {
        rejectCancelled(invoke)
        return
      }
      if let failure {
        guard CallKitController.fallsBackWithoutCallKit(failure) else {
          failConnect(invoke, error: BridgeError(failure))
          return
        }
        callKitController.handAudioSessionToLiveKit()
      } else {
        outgoingCall = uuid
      }
    }

    // Frame-only E2EE via the legacy options: the newer EncryptionOptions
    // also encrypts data channels, which the web peers do not support.
    let e2eeOptions = keyProvider.map { E2EEOptions(keyProvider: $0) }
    microphoneGainProcessor.gate = keyProvider == nil ? nil : EncryptionGate()
    installMicrophoneProcessor()
    let newRoom = Room(
      delegate: self,
      roomOptions: Self.makeRoomOptions(
        e2eeOptions: e2eeOptions, audioProcessing: audioProcessing, video: video,
        display: Self.displayPixels))
    room = newRoom

    connectOptions = Self.buildConnectOptions(from: args, encrypted: keyProvider != nil)

    do {
      try await newRoom.connect(url: args.url, token: args.token,
                                connectOptions: connectOptions)
    } catch {
      // The thrown error is deliberately discarded: native errors may embed
      // the server URL, and only bounded codes may cross the bridge.
      // failConnect drops this attempt's key provider and index state.
      guard attemptId == attempt else {
        rejectCancelled(invoke)
        return
      }
      room = nil
      await newRoom.disconnect()
      guard attemptId == attempt else {
        rejectCancelled(invoke)
        return
      }
      if outgoingCall != nil {
        callKitController?.endCall(callId: args.callId, remoteEnded: true, reason: .failed)
      }
      failConnect(invoke, error: BridgeError(.connectFailed))
      return
    }
    guard attemptId == attempt else {
      await newRoom.disconnect()
      rejectCancelled(invoke)
      return
    }

    publisherUrl = args.url
    // The delegate hop for the connected transition may still be queued; sync
    // from the room so the resolved snapshot is exact (the hop deduplicates).
    applyConnectionState(.connected, from: newRoom)
    useLocalKeyIndex(in: newRoom)
    if let outgoingCall { callKitController?.reportConnected(uuid: outgoingCall) }

    if microphoneDenied {
      lastError = BridgeError(.permissionDenied)
      emitSnapshotChanged()
    }

    await settleMicrophone(
      in: newRoom, reportsToSystem: !media.requested.contains(.microphone))
    guard attemptId == attempt, room === newRoom else {
      rejectCancelled(invoke)
      return
    }
    invoke.resolve(snapshot())
  }

  func disconnect(callId requestedCallId: String, invoke: Invoke) async {
    await teardownMatchingCall(callId: requestedCallId, invoke: invoke)
  }

  /// Rust-side timeout recovery: identical teardown semantics to
  /// `disconnect` for the matching (possibly in-flight) attempt.
  func cancelConnect(callId requestedCallId: String, invoke: Invoke) async {
    await teardownMatchingCall(callId: requestedCallId, invoke: invoke)
  }

  func setMicrophoneEnabled(
    callId requestedCallId: String, enabled: Bool, invoke: Invoke
  ) async {
    guard callId == requestedCallId else {
      invoke.resolve(snapshot())
      return
    }
    guard Self.acceptsMediaToggle(connectionState) else {
      reject(invoke, .invalidRequest)
      return
    }
    let attemptId = attempt
    let failure = await requestMicrophone(enabled)
    guard attemptId == attempt else {
      rejectCancelled(invoke)
      return
    }
    if let failure {
      reject(invoke, failure)
    } else {
      invoke.resolve(snapshot())
    }
  }

  func setMutedBySystem(callId requestedCallId: String, muted: Bool) {
    guard callId == requestedCallId, Self.acceptsMediaToggle(connectionState) else { return }
    if muted {
      _ = media.beginRequest(.microphone)
      media.set(.microphone, false)
      applyMicrophoneVolume()
      microphoneEnabled = false
      emitSnapshotChanged()
      guard let room else { return }
      Task { await settleMicrophone(in: room, reportsToSystem: false) }
    } else {
      Task { _ = await requestMicrophone(true, reportsToSystem: false) }
    }
  }

  private func requestMicrophone(
    _ enabled: Bool, reportsToSystem: Bool = true
  ) async -> BridgeFailureCode? {
    let request = media.beginRequest(.microphone)
    let attemptId = attempt
    if enabled {
      let granted = await Self.requestMicrophonePermission()
      guard attemptId == attempt, media.isLatest(request, for: .microphone) else { return nil }
      guard granted else {
        lastError = BridgeError(.permissionDenied)
        emitSnapshotChanged()
        reportMicrophoneToSystem()
        return .permissionDenied
      }
    }
    media.set(.microphone, enabled)
    applyMicrophoneVolume()
    if !enabled || connectionState != .connected {
      microphoneEnabled = enabled
      emitSnapshotChanged()
    }
    guard let room else {
      if reportsToSystem { reportMicrophoneToSystem() }
      return nil
    }
    return await settleMicrophone(in: room, reportsToSystem: reportsToSystem)
  }

  private func applyMicrophoneVolume() {
    AudioManager.shared.mixer.micVolume = media.microphoneVolume
  }

  private func reportMicrophoneToSystem() {
    guard let callId else { return }
    callKitController?.setMuted(!media.requested.contains(.microphone), for: callId)
  }

  @discardableResult
  private func settleMicrophone(
    in room: Room, reportsToSystem: Bool = true
  ) async -> BridgeFailureCode? {
    let request = media.latestRequest(.microphone)
    var failure: BridgeFailureCode?
    do {
      try await settle(.microphone, in: room)
    } catch {
      guard room === self.room, media.isLatest(request, for: .microphone),
        media.requested.contains(.microphone)
      else { return nil }
      failure = .mediaFailed
      lastError = BridgeError(.mediaFailed)
      media.set(.microphone, false)
      applyMicrophoneVolume()
    }
    guard room === self.room, media.isLatest(request, for: .microphone) else { return nil }
    microphoneEnabled = media.requested.contains(.microphone)
    if reportsToSystem || failure != nil { reportMicrophoneToSystem() }
    emitSnapshotChanged()
    return failure
  }

  private func settle(_ kind: LocalMedia, in room: Room) async throws {
    let previous = mediaLanes[kind]
    let lane = Task { @MainActor in
      _ = await previous?.result
      guard room === self.room else { return }
      switch kind {
      case .microphone: try await applyMicrophone(in: room)
      case .camera: try await applyCamera(in: room)
      case .screenShare: try await applyScreenShare(in: room)
      }
    }
    mediaLanes[kind] = lane
    try await lane.value
  }

  private func applyMicrophone(in room: Room) async throws {
    let publication = room.localParticipant.localAudioTracks.first { $0.source == .microphone }
    if let publication {
      if media.publishes(.microphone) {
        try await publication.unmute()
      } else {
        try await publication.mute()
      }
    } else if media.publishes(.microphone) {
      guard connectionState == .connected else {
        media.publishOnceConnected(.microphone)
        return
      }
      try await room.localParticipant.setMicrophone(enabled: true)
    }
  }

  private func settleAfterConnecting(in room: Room) async {
    var failed = false
    for kind in media.takeUnsettled() {
      if kind == .microphone {
        await settleMicrophone(in: room, reportsToSystem: false)
        continue
      }
      do {
        try await settle(kind, in: room)
      } catch {
        guard room === self.room else { return }
        guard media.publishes(kind) else { continue }
        media.set(kind, false)
        failed = true
      }
    }
    guard room === self.room else { return }
    publishLocalVideoState(in: room)
    if failed {
      lastError = BridgeError(.mediaFailed)
      emitSnapshotChanged()
    }
  }

  private func publishLocalVideoState(in room: Room) {
    let camera = media.publishes(.camera)
    let screenShare = room.localParticipant.isScreenShareEnabled()
    callKitController?.setCameraActive(media.requested.contains(.camera))
    guard camera != cameraEnabled || screenShare != screenShareEnabled else { return }
    cameraEnabled = camera
    screenShareEnabled = screenShare
    emitSnapshotChanged()
  }

  /// Records the processing for later captures and pushes it to a live
  /// microphone track. `setAudioProcessingOptions` throws only when the track
  /// cannot take them, which is the one case that reports a media failure.
  func setAudioProcessing(
    callId requestedCallId: String, processing: AudioCaptureOptions, microphoneGain: Float,
    invoke: Invoke
  ) async {
    guard callId == requestedCallId else {
      invoke.resolve(snapshot())
      return
    }
    audioProcessing = processing
    applyMicrophoneGain(microphoneGain)
    let publication = room?.localParticipant.trackPublications.values
      .first(where: { $0.source == .microphone })
    if let track = publication?.track as? LocalAudioTrack {
      do {
        _ = try track.setAudioProcessingOptions(
          AudioProcessingOptions(
            echoCancellation: processing.echoCancellation,
            autoGainControl: processing.autoGainControl,
            noiseSuppression: processing.noiseSuppression))
      } catch {
        lastError = BridgeError(.mediaFailed)
        emitSnapshotChanged()
        reject(invoke, .mediaFailed)
        return
      }
    }
    invoke.resolve(snapshot())
  }

  func setParticipantVolume(
    callId requestedCallId: String, identity: String, volume: Double,
    screenShare: Bool, invoke: Invoke
  ) async {
    guard callId == requestedCallId else {
      invoke.resolve(snapshot())
      return
    }
    if screenShare {
      screenShareVolumes[identity] = volume
    } else {
      participantVolumes[identity] = volume
    }
    applyParticipantVolumes()
    invoke.resolve(snapshot())
  }

  nonisolated static func microphoneGain(_ requested: Double?) -> Float {
    guard let requested, requested.isFinite else { return 1 }
    return Float(min(max(requested, 0), 4))
  }

  private func applyMicrophoneGain(_ gain: Float) {
    microphoneGainProcessor.gain = gain
    installMicrophoneProcessor()
  }

  private func installMicrophoneProcessor() {
    let processor = microphoneGainProcessor.isNeeded ? microphoneGainProcessor : nil
    guard AudioManager.shared.capturePostProcessingDelegate !== processor else { return }
    AudioManager.shared.capturePostProcessingDelegate = processor
  }

  private func applyParticipantVolumes() {
    for room in callRooms {
      for (identity, participant) in room.remoteParticipants {
        for publication in participant.trackPublications.values
        where publication.source == .microphone || publication.source == .screenShareAudio {
          let screen = publication.source == .screenShareAudio
          let silent =
            deafened || Self.isUnencrypted(publication.encryptionType, encrypted: keyProvider != nil)
          let volume = silent ? 0 : screen
            ? (screenShareVolumes[identity.stringValue] ?? 0)
            : (participantVolumes[identity.stringValue] ?? 1)
          (publication.track as? RemoteAudioTrack)?.volume = volume
        }
      }
    }
  }

  func setDeafened(callId requestedCallId: String, deafened: Bool, invoke: Invoke) {
    guard callId == requestedCallId else {
      invoke.resolve(snapshot())
      return
    }
    self.deafened = deafened
    applyParticipantVolumes()
    for room in callRooms {
      applySubscriptions(in: room, force: true)
    }
    emitSnapshotChanged()
    invoke.resolve(snapshot())
  }

  private func applySubscriptions(in room: Room, force: Bool = false) {
    guard keyProvider != nil || deafened || force else { return }
    let previous = subscriptionLane
    subscriptionLane = Task {
      await previous?.value
      for participant in room.remoteParticipants.values {
        for case let publication as RemoteTrackPublication in participant.trackPublications.values {
          guard callRooms.contains(where: { $0 === room }) else { return }
          let encrypted = keyProvider != nil
          guard encrypted || publication.kind == .audio else { continue }
          try? await publication.set(
            subscribed: Self.subscribes(
              to: publication.kind, encryptionType: publication.encryptionType,
              encrypted: encrypted, deafened: deafened))
        }
      }
    }
  }

  private func stopUnencryptedTrack(of publication: RemoteTrackPublication) {
    guard Self.isUnencrypted(publication.encryptionType, encrypted: keyProvider != nil),
      let track = publication.track
    else { return }
    (track as? RemoteAudioTrack)?.volume = 0
    Task { try? await track.stop() }
  }

  nonisolated static func isUnencrypted(_ type: EncryptionType, encrypted: Bool) -> Bool {
    encrypted && type == .none
  }

  nonisolated static func subscribes(
    to kind: Track.Kind, encryptionType: EncryptionType, encrypted: Bool, deafened: Bool
  ) -> Bool {
    !isUnencrypted(encryptionType, encrypted: encrypted) && !(deafened && kind == .audio)
  }

  func setCameraEnabled(
    callId requestedCallId: String, enabled: Bool, invoke: Invoke
  ) async {
    guard callId == requestedCallId else {
      invoke.resolve(snapshot())
      return
    }
    guard Self.acceptsMediaToggle(connectionState) else {
      reject(invoke, .invalidRequest)
      return
    }
    let request = media.beginRequest(.camera)
    let attemptId = attempt

    if enabled {
      let granted = await Self.requestCameraPermission()
      guard attemptId == attempt else {
        rejectCancelled(invoke)
        return
      }
      guard media.isLatest(request, for: .camera) else {
        invoke.resolve(snapshot())
        return
      }
      guard granted else {
        lastError = BridgeError(.permissionDenied)
        emitSnapshotChanged()
        reject(invoke, .permissionDenied)
        return
      }
    }

    media.set(.camera, enabled)
    if !enabled || connectionState != .connected {
      cameraEnabled = enabled
      emitSnapshotChanged()
    }

    do {
      if let room {
        try await settle(.camera, in: room)
      } else if enabled {
        media.publishOnceConnected(.camera)
      }
    } catch {
      guard attemptId == attempt else {
        rejectCancelled(invoke)
        return
      }
      if media.isLatest(request, for: .camera) {
        media.set(.camera, false)
        cameraEnabled = false
        callKitController?.setCameraActive(false)
        lastError = BridgeError(.mediaFailed)
        emitSnapshotChanged()
        reject(invoke, .mediaFailed)
        return
      }
    }
    guard attemptId == attempt else {
      rejectCancelled(invoke)
      return
    }
    if media.isLatest(request, for: .camera) {
      cameraEnabled = media.publishes(.camera)
      callKitController?.setCameraActive(enabled)
      emitSnapshotChanged()
    }
    invoke.resolve(snapshot())
  }

  private func applyCamera(in room: Room) async throws {
    let publication = Self.cameraPublication(in: room)
    guard media.requested.contains(.camera) else {
      guard let publication else { return }
      try await publication.mute()
      // Stopping capture alone can keep the hardware session alive;
      // unpublishing guarantees the camera is released.
      guard connectionState == .connected else { return }
      try await room.localParticipant.unpublish(publication: publication)
      return
    }
    if media.cameraInterrupted {
      try await publication?.mute()
      return
    }
    if let publication {
      try await publication.unmute()
    } else {
      guard connectionState == .connected else {
        media.publishOnceConnected(.camera)
        return
      }
      try await publishVideo(.camera, in: room)
    }
    Self.enableMultitaskingCameraAccess(in: room)
  }

  private func applyScreenShare(in room: Room) async throws {
    guard media.requested.contains(.screenShare) else {
      if Self.usesBroadcastExtension, BroadcastManager.shared.isBroadcasting {
        BroadcastManager.shared.requestStop()
      }
      if connectionState == .connected, let publication = Self.screenSharePublication(in: room) {
        try await room.localParticipant.unpublish(publication: publication)
      }
      await stopScreenAudio(in: room)
      return
    }
    if Self.usesBroadcastExtension, !BroadcastManager.shared.isBroadcasting {
      BroadcastManager.shared.requestActivation()
      return
    }
    guard !room.localParticipant.isScreenShareEnabled() else { return }
    guard connectionState == .connected else {
      media.publishOnceConnected(.screenShare)
      return
    }
    if Self.usesBroadcastExtension {
      do {
        try await publishBroadcast(in: room)
      } catch {
        BroadcastManager.shared.requestStop()
        throw error
      }
    } else {
      try await publishVideo(.screenShareVideo, in: room)
      Self.screenSharePublication(in: room).flatMap { $0.track as? LocalVideoTrack }?
        .capturer.add(delegate: self)
    }
    await startScreenAudio(in: room)
  }

  func switchCamera(callId requestedCallId: String, invoke: Invoke) async {
    guard callId == requestedCallId, let room else {
      invoke.resolve(snapshot())
      return
    }
    guard connectionState == .connected else {
      reject(invoke, .invalidRequest)
      return
    }

    let attemptId = attempt

    guard let capturer = Self.cameraCapturer(in: room) else {
      // Nothing to toggle until the camera is publishing.
      reject(invoke, .invalidRequest)
      return
    }

    do {
      try await capturer.switchCameraPosition()
    } catch {
      guard attemptId == attempt else {
        rejectCancelled(invoke)
        return
      }
      lastError = BridgeError(.mediaFailed)
      emitSnapshotChanged()
      reject(invoke, .mediaFailed)
      return
    }
    guard attemptId == attempt else {
      rejectCancelled(invoke)
      return
    }

    // The camera position is intentionally not part of the snapshot.
    invoke.resolve(snapshot())
  }

  func setScreenShareEnabled(
    callId requestedCallId: String, enabled: Bool, audio: Bool, invoke: Invoke
  ) async {
    guard callId == requestedCallId else {
      invoke.resolve(snapshot())
      return
    }
    guard Self.acceptsMediaToggle(connectionState) else {
      reject(invoke, .invalidRequest)
      return
    }
    let request = media.beginRequest(.screenShare)
    let attemptId = attempt
    if enabled { screenShareAudioRequested = audio && Self.capturesSystemScreen }
    media.set(.screenShare, enabled)

    var failure: Error?
    if let room {
      do {
        if !enabled {
          cancelPendingScreenShare()
          _ = try? await room.localParticipant.setScreenShare(enabled: false)
        }
        try await settle(.screenShare, in: room)
      } catch {
        failure = error
      }
    } else if enabled {
      media.publishOnceConnected(.screenShare)
    }
    guard attemptId == attempt else {
      rejectCancelled(invoke)
      return
    }
    guard media.isLatest(request, for: .screenShare) else {
      invoke.resolve(snapshot())
      return
    }
    screenShareEnabled = self.room?.localParticipant.isScreenShareEnabled() ?? false
    if let failure {
      media.set(.screenShare, false)
      if (failure as? LiveKitError)?.type != .cancelled {
        lastError = BridgeError(.mediaFailed)
        emitSnapshotChanged()
        reject(invoke, .mediaFailed)
        return
      }
    }
    emitSnapshotChanged()
    invoke.resolve(snapshot())
  }

  private func handleBroadcast(_ isBroadcasting: Bool) async {
    guard Self.acceptsMediaToggle(connectionState) else { return }
    let request = media.beginRequest(.screenShare)
    media.set(.screenShare, isBroadcasting)
    guard let room else {
      if isBroadcasting { media.publishOnceConnected(.screenShare) }
      return
    }
    var failed = false
    do {
      try await settle(.screenShare, in: room)
    } catch {
      failed = true
    }
    guard room === self.room, media.isLatest(request, for: .screenShare) else { return }
    if failed {
      media.set(.screenShare, false)
      lastError = BridgeError(.mediaFailed)
    }
    screenShareEnabled = room.localParticipant.isScreenShareEnabled()
    emitSnapshotChanged()
  }

  private func publishBroadcast(in room: Room) async throws {
    let track = await LocalVideoTrack.createBroadcastScreenCapturerTrack(
      options: Self.screenShareCaptureOptions(
        video?.screen, display: Self.displayPixels, appAudio: screenShareAudioRequested))
    try await publish(track, encoding: video?.screen, in: room)
  }

  private func publish(
    _ track: LocalVideoTrack, encoding: BridgeVideoEncoding?, in room: Room
  ) async throws {
    if room.e2eeManager != nil { EncryptedVideoProcessor.attach(to: track.capturer) }
    do {
      try await room.localParticipant.publish(
        videoTrack: track, options: Self.videoPublishOptions(encoding, codec: true))
    } catch let error as LiveKitError where error.type == .codecNotSupported {
      try await room.localParticipant.publish(
        videoTrack: track, options: Self.videoPublishOptions(encoding, codec: false))
    }
  }

  nonisolated static func screenSharePublication(in room: Room) -> LocalTrackPublication? {
    room.localParticipant.localVideoTracks.first(where: { $0.source == .screenShareVideo })
  }

  private func handleScreenCaptureStopped(_ capturer: VideoCapturer) async {
    guard let room, let publication = Self.screenSharePublication(in: room),
      (publication.track as? LocalVideoTrack)?.capturer === capturer
    else { return }
    _ = media.beginRequest(.screenShare)
    media.set(.screenShare, false)
    try? await settle(.screenShare, in: room)
    guard room === self.room else { return }
    publishLocalVideoState(in: room)
  }

  private func startScreenAudio(in room: Room) async {
    guard screenShareAudioRequested, !media.sharesScreenAudio,
      room.localParticipant.isScreenShareEnabled(),
      await Self.requestMicrophonePermission(), room === self.room
    else { return }
    media.sharesScreenAudio = true
    try? await settle(.microphone, in: room)
    guard room === self.room else { return }
    media.sharesScreenAudio = room.localParticipant.isMicrophoneEnabled()
  }

  private func stopScreenAudio(in room: Room) async {
    guard media.sharesScreenAudio else { return }
    media.sharesScreenAudio = false
    try? await settle(.microphone, in: room)
  }

  private func endScreenShareCapture() {
    screenShareAudioRequested = false
    media.sharesScreenAudio = false
    media.set(.screenShare, false)
    screenShareEnabled = false
    if Self.usesBroadcastExtension, BroadcastManager.shared.isBroadcasting {
      BroadcastManager.shared.requestStop()
    }
  }

  // MARK: - E2EE key rotation

  /// Installs rotated key material for one participant identity. The input
  /// is validated first, matching the other lanes: invalid decoded input
  /// rejects `invalid_request` regardless of call state. A stale call id or
  /// a current call without an E2EE provider (unencrypted call, failed
  /// attempt) resolves the unchanged snapshot; the provider exists exactly
  /// while an attempt is connecting, connected, or reconnecting, so those
  /// all accept updates. Every key is installed at the index the sender used:
  /// an index selects a slot in that identity's key ring and the sender writes
  /// it into each frame, and indexes are not monotonic because a peer that
  /// rejoins restarts its outbound session at 0, so filtering by index would
  /// strand every frame that peer sends afterwards. Deliberately emits no
  /// snapshot event
  /// and bumps no revision: key state is not part of the bridge contract
  /// and must remain invisible.
  func setEncryptionKey(
    callId requestedCallId: String, identity: String, keyIndex: Int32,
    key: String, invoke: Invoke
  ) {
    guard let material = Self.decodeKey(
      identity: identity, keyIndex: keyIndex, key: key)
    else {
      reject(invoke, .invalidRequest)
      return
    }
    guard callId == requestedCallId, let keyProvider else {
      invoke.resolve(snapshot())
      return
    }
    keyProvider.setKey(
      keyData: material.keyData, participantId: material.identity,
      index: material.keyIndex)
    keyIndexes[material.identity] = material.keyIndex
    if let room { useLocalKeyIndex(in: room) }
    invoke.resolve(snapshot())
  }

  private func useLocalKeyIndex(in room: Room) {
    guard let keyProvider, let identity = room.localParticipant.identity?.stringValue,
      let index = keyIndexes[identity]
    else { return }
    keyProvider.setCurrentKeyIndex(index)
  }

  /// Decoded per-participant key material for one call attempt.
  struct EncryptionKeyMaterial {
    let identity: String
    let keyIndex: Int32
    let keyData: Data
  }

  /// Validates and decodes one wire entry, matching the Rust gate and the
  /// Android lane: blank (empty or whitespace-only) identities, negative
  /// indexes, undecodable base64, and empty decoded key bytes are all
  /// invalid. Key material is never logged.
  nonisolated static func decodeKey(
    identity: String, keyIndex: Int32, key: String
  ) -> EncryptionKeyMaterial? {
    guard !identity.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      keyIndex >= 0,
      let keyData = Data(base64Encoded: key), !keyData.isEmpty
    else { return nil }
    return EncryptionKeyMaterial(
      identity: identity, keyIndex: keyIndex, keyData: keyData)
  }

  /// Decodes optional base64 key payloads. Returns nil when any entry is
  /// undecodable (the caller rejects via the bounded invalid-request path),
  /// an empty array when the payload is absent or empty (unencrypted call).
  nonisolated static func decodeKeyMaterial(
    from payloads: [EncryptionKeyPayload]?
  ) -> [EncryptionKeyMaterial]? {
    guard let payloads, !payloads.isEmpty else { return [] }
    var material: [EncryptionKeyMaterial] = []
    material.reserveCapacity(payloads.count)
    for payload in payloads {
      guard
        let entry = Self.decodeKey(
          identity: payload.identity, keyIndex: payload.keyIndex, key: payload.key)
      else { return nil }
      material.append(entry)
    }
    return material
  }

  /// Builds the per-call key provider matching the web lanes: per-participant
  /// keys (no shared key), HKDF derivation, ratchet window 10, key ring 256;
  /// the ratchet salt and uncrypted magic bytes keep the LiveKit defaults.
  nonisolated static func makeKeyProvider(
    keyMaterial: [EncryptionKeyMaterial]
  ) -> BaseKeyProvider {
    let provider = BaseKeyProvider(
      options: KeyProviderOptions(
        sharedKey: false,
        ratchetWindowSize: 10,
        keyRingSize: 256,
        keyDerivationAlgorithm: .hkdf))
    for key in keyMaterial {
      provider.setKey(
        keyData: key.keyData, participantId: key.identity, index: key.keyIndex)
    }
    return provider
  }

  /// The room options for every attempt: the SDK defaults
  /// leave adaptive stream and dynacast off, and would suspend the local
  /// camera as soon as the app backgrounds, which freezes the video in PiP.
  nonisolated static func makeRoomOptions(
    e2eeOptions: E2EEOptions?, audioProcessing: AudioCaptureOptions,
    video: BridgeVideoPreferences? = nil, display: CGSize = .zero
  ) -> RoomOptions {
    RoomOptions(
      defaultCameraCaptureOptions: cameraCaptureOptions(video?.camera),
      defaultScreenShareCaptureOptions: screenShareCaptureOptions(video?.screen, display: display),
      defaultAudioCaptureOptions: audioProcessing,
      defaultVideoPublishOptions: videoPublishOptions(video?.screen, codec: true),
      defaultAudioPublishOptions: AudioPublishOptions(red: e2eeOptions == nil),
      adaptiveStream: true, dynacast: e2eeOptions == nil,
      suspendLocalVideoTracksInBackground: false,
      e2eeOptions: e2eeOptions,
      singlePeerConnection: true)
  }

  nonisolated static func cameraCaptureOptions(_ encoding: BridgeVideoEncoding?) -> CameraCaptureOptions {
    let defaults = CameraCaptureOptions()
    return CameraCaptureOptions(
      dimensions: Dimensions(
        width: encoding?.width ?? defaults.dimensions.width,
        height: encoding?.height ?? defaults.dimensions.height),
      fps: encoding?.frameRate ?? defaults.fps)
  }

  static var displayPixels: CGSize {
    let bounds = UIScreen.main.bounds.size
    let scale = UIScreen.main.nativeScale
    return CGSize(width: bounds.width * scale, height: bounds.height * scale)
  }

  nonisolated static func fitScreenDimensions(
    _ encoding: BridgeVideoEncoding?, display: CGSize
  ) -> Dimensions? {
    let width = encoding?.width.flatMap { $0 > 0 ? Double($0) : nil }
    let height = encoding?.height.flatMap { $0 > 0 ? Double($0) : nil }
    guard width != nil || height != nil else { return nil }
    let long = Double(max(display.width, display.height))
    let short = Double(min(display.width, display.height))
    guard short > 0 else { return nil }
    let boundLong = max(width ?? 0, height ?? 0)
    var boundShort = Double.infinity
    if let width, let height { boundShort = min(width, height) }
    let scale = min(1, boundLong / long, boundShort / short)
    let fittedLong = Int32((long * scale).rounded())
    let fittedShort = Int32((short * scale).rounded())
    return display.width >= display.height
      ? Dimensions(width: fittedLong, height: fittedShort)
      : Dimensions(width: fittedShort, height: fittedLong)
  }

  nonisolated static func screenShareCaptureOptions(
    _ encoding: BridgeVideoEncoding?, display: CGSize = .zero, appAudio: Bool = false
  ) -> ScreenShareCaptureOptions {
    let defaults = ScreenShareCaptureOptions()
    return ScreenShareCaptureOptions(
      dimensions: fitScreenDimensions(encoding, display: display) ?? defaults.dimensions,
      fps: encoding?.frameRate ?? defaults.fps,
      appAudio: appAudio,
      useBroadcastExtension: broadcastExtensionInstalled)
  }

  nonisolated static func videoPublishOptions(
    _ encoding: BridgeVideoEncoding?, codec: Bool
  ) -> VideoPublishOptions {
    let bitrate = encoding?.maxBitrate.map {
      VideoEncoding(maxBitrate: $0, maxFps: encoding?.frameRate ?? 30)
    }
    return VideoPublishOptions(
      encoding: bitrate,
      screenShareEncoding: bitrate,
      simulcast: encoding?.simulcast ?? true,
      preferredCodec: codec ? encoding?.codec.flatMap(videoCodec) : nil)
  }

  nonisolated static func videoCodec(_ name: String) -> VideoCodec? {
    switch name {
    case "vp8": return .vp8
    case "vp9": return .vp9
    case "h264": return .h264
    case "av1": return .av1
    default: return nil
    }
  }

  private func publishVideo(_ source: Track.Source, in room: Room) async throws {
    let encoding = source == .camera ? video?.camera : video?.screen
    guard room.e2eeManager == nil else {
      guard let track = await makeVideoTrack(source, encoding: encoding) else { return }
      if source == .screenShareVideo { pendingScreenShare = track }
      defer { if pendingScreenShare === track { pendingScreenShare = nil } }
      try await publish(track, encoding: encoding, in: room)
      return
    }
    let capture: CaptureOptions =
      source == .camera
      ? Self.cameraCaptureOptions(encoding)
      : Self.screenShareCaptureOptions(
        encoding, display: Self.displayPixels, appAudio: screenShareAudioRequested)
    do {
      try await room.localParticipant.set(
        source: source, enabled: true, captureOptions: capture,
        publishOptions: Self.videoPublishOptions(encoding, codec: true))
    } catch let error as LiveKitError where error.type == .codecNotSupported {
      try await room.localParticipant.set(
        source: source, enabled: true, captureOptions: capture,
        publishOptions: Self.videoPublishOptions(encoding, codec: false))
    }
  }

  private func makeVideoTrack(
    _ source: Track.Source, encoding: BridgeVideoEncoding?
  ) async -> LocalVideoTrack? {
    guard source == .screenShareVideo else {
      return await LocalVideoTrack.createCameraTrack(options: Self.cameraCaptureOptions(encoding))
    }
    let options = Self.screenShareCaptureOptions(
      encoding, display: Self.displayPixels, appAudio: screenShareAudioRequested)
    #if canImport(ScreenCaptureKit) && !targetEnvironment(macCatalyst)
    if #available(iOS 27.0, *), SCContentSharingPicker.shared.isAvailable {
      return await LocalVideoTrack.createIOSScreenShareTrack(options: options)
    }
    #endif
    guard Self.broadcastExtensionInstalled else {
      return await LocalVideoTrack.createInAppScreenShareTrack(options: options)
    }
    guard BroadcastManager.shared.isBroadcasting else {
      BroadcastManager.shared.requestActivation()
      return nil
    }
    return await LocalVideoTrack.createBroadcastScreenCapturerTrack(options: options)
  }

  private func cancelPendingScreenShare() {
    #if canImport(ScreenCaptureKit) && !targetEnvironment(macCatalyst)
    if #available(iOS 27.0, *), let capturer = pendingScreenShare?.capturer as? IOSScreenCapturer {
      capturer.contentSharingPicker(.shared, didCancelFor: nil)
    }
    #endif
  }

  /// Builds ``ConnectOptions`` from optional connect-args fields. Returns nil
  /// when every option keeps its default.
  nonisolated static func buildConnectOptions(
    from args: ConnectArgs, encrypted: Bool
  ) -> ConnectOptions? {
    let ice = args.iceServers?.compactMap { s -> IceServer? in
      let urls = s.urls.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
      guard !urls.isEmpty else { return nil }
      let username = s.username.flatMap { $0.isEmpty ? nil : $0 }
      let credential = s.credential.flatMap { $0.isEmpty ? nil : $0 }
      return IceServer(urls: urls, username: username, credential: credential)
    }
    let hasIce = ice.flatMap { !$0.isEmpty } ?? false
    let hasReconn = args.reconnectAttempts != nil
    guard hasIce || hasReconn || encrypted else { return nil }

    if let attempts = args.reconnectAttempts {
      return ConnectOptions(
        autoSubscribe: !encrypted,
        reconnectAttempts: max(attempts, 0),
        iceServers: ice ?? [])
    }
    return ConnectOptions(autoSubscribe: !encrypted, iceServers: ice ?? [])
  }

  // MARK: - Multi-server calls

  private var callRooms: [Room] {
    (room.map { [$0] } ?? []) + subscriberRooms.values
  }

  private func takeSubscriberRooms() -> [Room] {
    let rooms = Array(subscriberRooms.values)
    subscriberRooms = [:]
    connectingBackends = []
    publisherUrl = nil
    return rooms
  }

  private nonisolated static func disconnect(_ rooms: [Room]) async {
    for room in rooms {
      await room.disconnect()
    }
  }

  func reconcileBackends(
    callId requestedCallId: String, publisherId: String, backends: [BackendArgs],
    invoke: Invoke
  ) async {
    let previous = backendLane
    let lane = Task { @MainActor in
      await previous?.value
      await applyBackends(
        callId: requestedCallId, publisherId: publisherId, backends: backends, invoke: invoke)
    }
    backendLane = lane
    await lane.value
  }

  private func applyBackends(
    callId requestedCallId: String, publisherId: String, backends: [BackendArgs],
    invoke: Invoke
  ) async {
    guard callId == requestedCallId, room != nil else {
      invoke.resolve(snapshot())
      return
    }
    guard connectionState == .connected,
      let publisher = backends.first(where: { $0.id == publisherId })
    else {
      reject(invoke, .invalidRequest)
      return
    }

    let wanted = Set(backends.map(\.id)).subtracting([publisherId])
    let dropped = subscriberRooms.filter { !wanted.contains($0.key) }
    for backendId in dropped.keys {
      subscriberRooms.removeValue(forKey: backendId)
    }
    connectingBackends.formIntersection(wanted)
    Task { await Self.disconnect(Array(dropped.values)) }

    if publisherUrl != publisher.url {
      guard await movePublisher(to: publisher, invoke: invoke) else { return }
    }

    for backend in backends
    where wanted.contains(backend.id) && subscriberRooms[backend.id] == nil
      && !connectingBackends.contains(backend.id)
    {
      connectSubscriber(backend, callId: requestedCallId)
    }
    refreshCallParticipants(force: !dropped.isEmpty)
    invoke.resolve(snapshot())
  }

  private func connectSubscriber(_ backend: BackendArgs, callId startedCallId: String) {
    connectingBackends.insert(backend.id)
    let newRoom = Room(
      delegate: self,
      roomOptions: Self.makeRoomOptions(
        e2eeOptions: keyProvider.map { E2EEOptions(keyProvider: $0) },
        audioProcessing: audioProcessing, video: video,
        display: Self.displayPixels))
    let options = connectOptions
    Task {
      let connected: Bool
      do {
        try await newRoom.connect(
          url: backend.url, token: backend.token, connectOptions: options)
        connected = true
      } catch {
        connected = false
      }
      guard callId == startedCallId, connectingBackends.remove(backend.id) != nil, connected
      else {
        await newRoom.disconnect()
        return
      }
      subscriberRooms[backend.id] = newRoom
      applySubscriptions(in: newRoom)
      applyParticipantVolumes()
      refreshCallParticipants(force: true)
    }
  }

  private func movePublisher(to backend: BackendArgs, invoke: Invoke) async -> Bool {
    guard let oldRoom = room else { return false }
    let attemptId = attempt

    let newRoom = Room(
      delegate: self,
      roomOptions: Self.makeRoomOptions(
        e2eeOptions: keyProvider.map { E2EEOptions(keyProvider: $0) },
        audioProcessing: audioProcessing, video: video,
        display: Self.displayPixels))
    room = newRoom
    mediaLanes = [:]
    endScreenShareCapture()
    media.publishAllOnceConnected()
    applyConnectionState(.reconnecting)
    await oldRoom.disconnect()
    guard attemptId == attempt, room === newRoom else {
      rejectCancelled(invoke)
      return false
    }

    do {
      try await newRoom.connect(
        url: backend.url, token: backend.token, connectOptions: connectOptions)
    } catch {
      guard attemptId == attempt else {
        rejectCancelled(invoke)
        return false
      }
      failCall(from: newRoom)
      reject(invoke, .connectFailed)
      return false
    }
    guard attemptId == attempt, room === newRoom else {
      await newRoom.disconnect()
      rejectCancelled(invoke)
      return false
    }
    publisherUrl = backend.url
    applyConnectionState(.connected, from: newRoom)
    useLocalKeyIndex(in: newRoom)
    return true
  }

  // MARK: - Remote video overlay

  /// Attaches the track's non-interactive `VideoView` to the resolved remote
  /// video track and positions it over the matching DOM rect. `frame` is the
  /// viewport-relative CSS rect: CSS pixels map 1:1 to iOS logical points, so
  /// it is converted into the webview's superview coordinate space via
  /// `UIView.convert` and clipped to the webview's bounds. `devicePixelRatio`
  /// is validated but intentionally never applied on iOS. `clip` only masks
  /// the placed view, and an empty intersection hides it.
  ///
  /// A call for the same track with a new rect only repositions the view. A
  /// missing or replaced track (unpublished/unsubscribed between the snapshot
  /// the caller acted on and this command) clears the attachment safely and
  /// still resolves the current snapshot; the selection is kept so a later
  /// track event can rebind it.
  func setRemoteVideoOverlay(
    callId requestedCallId: String,
    participantIdentity: String,
    trackSid: String,
    frame: CGRect,
    devicePixelRatio: Double,
    clip: CGRect?,
    invoke: Invoke
  ) {
    guard callId == requestedCallId, room != nil else {
      invoke.resolve(snapshot())
      return
    }
    guard connectionState == .connected else {
      reject(invoke, .invalidRequest)
      return
    }
    // The shared lane already bounds the geometry; mirror the bound here so
    // the native side is safe on its own. Partially off-screen tiles are
    // legal, so x/y only need to be finite; size and pixel ratio must be
    // positive.
    guard Self.overlayGeometryIsValid(frame, devicePixelRatio: devicePixelRatio)
    else {
      reject(invoke, .invalidRequest)
      return
    }
    guard let webView = hostWebView, let container = webView.superview else {
      reject(invoke, .unavailable)
      return
    }
    guard let clipped = Self.overlayFrame(
      viewportRect: frame, in: webView, container: container)
    else {
      // The tile is entirely outside the visible webview area.
      reject(invoke, .invalidRequest)
      return
    }

    let view = ensureOverlayView(
      for: OverlaySelection(participantIdentity: participantIdentity, trackSid: trackSid),
      above: webView, in: container)
    let visible = Self.applyOverlayClip(
      clip, placed: clipped, to: view, in: webView, container: container)
    if let index = remoteOverlays.firstIndex(where: { $0.view === view }) {
      remoteOverlays[index].clipVisible = visible
    }

    guard
      let track = remoteVideoTrack(
        participantIdentity: participantIdentity, trackSid: trackSid)
    else {
      // Clears safely: detach without failing the command.
      detachOverlay(from: view)
      if #available(iOS 15.0, *) { refreshPiP() }
      invoke.resolve(snapshot())
      return
    }

    if view.track !== track {
      view.track = track
    }
    view.layoutMode = Self.overlayLayoutMode(for: track)
    view.frame = clipped
    view.isHidden = !visible
    if #available(iOS 15.0, *) { refreshPiP() }
    invoke.resolve(snapshot())
  }

  /// A shared screen is letterboxed: `VideoView` defaults to `.fill`, which
  /// cuts the sides off a desktop shown in a portrait slot. Cameras keep
  /// `.fill`, where covering the tile is what you want.
  nonisolated static func overlayLayoutMode(for track: VideoTrack) -> VideoView.LayoutMode {
    track.source == .screenShareVideo ? .fit : .fill
  }

  /// Removes the overlay view of `trackSid`, or all of them when nil. A stale
  /// call id is a no-op resolve, matching the other call-scoped commands.
  func clearRemoteVideoOverlay(
    callId requestedCallId: String, trackSid: String?, invoke: Invoke
  ) {
    guard callId == requestedCallId else {
      invoke.resolve(snapshot())
      return
    }
    if let trackSid {
      removeOverlayView(trackSid: trackSid)
    } else {
      removeOverlayViews()
    }
    if #available(iOS 15.0, *) { refreshPiP() }
    invoke.resolve(snapshot())
  }

  /// Returns the track's overlay view, creating it as a non-interactive
  /// sibling directly above the host webview on first use.
  private func ensureOverlayView(
    for selection: OverlaySelection, above webView: UIView, in container: UIView
  ) -> VideoView {
    if let index = remoteOverlays.firstIndex(where: {
      $0.selection.trackSid == selection.trackSid
    }) {
      remoteOverlays[index].selection = selection
      let view = remoteOverlays[index].view
      if view.superview !== container {
        view.removeFromSuperview()
        container.insertSubview(view, aboveSubview: webView)
      }
      return view
    }
    let view = VideoView()
    // The web content keeps all interaction; the overlay must not intercept
    // touches meant for the WebView's controls.
    view.isUserInteractionEnabled = false
    view.isHidden = true
    container.insertSubview(view, aboveSubview: webView)
    remoteOverlays.append(RemoteOverlay(selection: selection, view: view))
    return view
  }

  /// Detaches the renderer but keeps the (hidden) view for the next bind.
  private func detachOverlay(from view: VideoView) {
    view.track = nil
    view.isHidden = true
  }

  /// Fully releases an overlay (clear, disconnect, teardown, attempt
  /// replacement): detach the track first so `VideoView` drops its renderer
  /// subscriptions, then hide and remove from the hierarchy. A later set
  /// recreates the view cleanly.
  private func releaseOverlay(_ view: VideoView) {
    view.track = nil
    view.isHidden = true
    view.removeFromSuperview()
  }

  private func removeOverlayView(trackSid: String) {
    guard let index = remoteOverlays.firstIndex(where: { $0.selection.trackSid == trackSid })
    else { return }
    releaseOverlay(remoteOverlays.remove(at: index).view)
  }

  private func removeOverlayViews() {
    let removed = remoteOverlays
    remoteOverlays = []
    removed.forEach { releaseOverlay($0.view) }
  }

  /// Re-resolves every selected overlay track after participant/track
  /// lifecycle events: rebinds to the (possibly replaced) live track, or
  /// clears the attachment when the track is gone (unpublish, unsubscribe, or
  /// the participant left). Never recreates a removed view.
  private func reconcileOverlay() {
    guard !remoteOverlays.isEmpty else { return }
    for overlay in remoteOverlays {
      let view = overlay.view
      guard
        let track = remoteVideoTrack(
          participantIdentity: overlay.selection.participantIdentity,
          trackSid: overlay.selection.trackSid)
      else {
        detachOverlay(from: view)
        continue
      }
      if view.track !== track {
        view.track = track
      }
      view.layoutMode = Self.overlayLayoutMode(for: track)
      view.isHidden = !overlay.clipVisible
    }
    if #available(iOS 15.0, *) { refreshPiP() }
  }

  /// Bounds for the overlay rect and pixel ratio. Tiles may be partially
  /// off-screen, so the origin only needs to be finite; the size and the
  /// pixel ratio must be finite and positive. The raw `size` is inspected:
  /// `CGRect.width`/`height` normalize away negative sizes.
  nonisolated static func overlayGeometryIsValid(
    _ rect: CGRect, devicePixelRatio: Double
  ) -> Bool {
    rect.minX.isFinite && rect.minY.isFinite
      && rect.size.width.isFinite && rect.size.height.isFinite
      && rect.size.width > 0 && rect.size.height > 0
      && devicePixelRatio.isFinite && devicePixelRatio > 0
  }

  /// Maps the viewport-relative CSS rect into the webview's superview
  /// coordinate space (via the view hierarchy, so transforms are honored) and
  /// clips it to the webview's own bounds. Nil when the intersection is
  /// empty; the device's pixel ratio is intentionally not applied because
  /// CSS pixels already map 1:1 to logical points. MainActor-isolated with
  /// the rest of the controller: UIView geometry is main-thread state.
  static func overlayFrame(
    viewportRect: CGRect, in webView: UIView, container: UIView
  ) -> CGRect? {
    let converted = webView.convert(viewportRect, to: container)
    let hostBounds = webView.convert(webView.bounds, to: container)
    let clipped = converted.intersection(hostBounds)
    // `isEmpty` covers null/infinite rects and non-positive dimensions.
    guard !clipped.isNull, !clipped.isEmpty else { return nil }
    return clipped
  }

  /// The part of the placed overlay that the viewport-relative clip leaves
  /// visible, in the overlay view's own coordinates. Nil when nothing is left.
  static func overlayClipBounds(
    _ clip: CGRect, placed: CGRect, in webView: UIView, container: UIView
  ) -> CGRect? {
    let visible = webView.convert(clip, to: container).intersection(placed)
    guard !visible.isNull, !visible.isEmpty else { return nil }
    return visible.offsetBy(dx: -placed.minX, dy: -placed.minY)
  }

  /// Masks the view to the clip, or removes the mask without one. Returns
  /// whether any of the view stays visible.
  static func applyOverlayClip(
    _ clip: CGRect?, placed: CGRect, to view: UIView, in webView: UIView, container: UIView
  ) -> Bool {
    guard let clip else {
      view.mask = nil
      return true
    }
    guard
      let bounds = overlayClipBounds(clip, placed: placed, in: webView, container: container)
    else {
      view.mask = nil
      return false
    }
    let mask = view.mask ?? UIView()
    mask.backgroundColor = .black
    mask.frame = bounds
    view.mask = mask
    return true
  }

  private func remoteVideoTrack(participantIdentity: String, trackSid: String) -> VideoTrack? {
    for room in callRooms {
      if let track = Self.remoteVideoTrack(
        participantIdentity: participantIdentity, trackSid: trackSid, in: room)
      {
        return track
      }
    }
    return nil
  }

  /// Resolves one remote participant's video track by identity plus track
  /// SID; nil when the participant or the publication is gone, when the
  /// publication is unsubscribed (so an unsubscribe detaches the overlay
  /// immediately), or when it carries no video track.
  nonisolated static func remoteVideoTrack(
    participantIdentity: String, trackSid: String, in room: Room
  ) -> VideoTrack? {
    guard
      let participant = room.remoteParticipants.first(where: {
        $0.key.stringValue == participantIdentity
      })?.value,
      let publication = participant.trackPublications.values
        .first(where: { $0.sid.stringValue == trackSid }),
      publication.isSubscribed,
      let track = publication.track as? VideoTrack
    else { return nil }
    return track
  }

  // MARK: - Local camera preview overlay

  /// Attaches a second, independent `VideoView` to the local camera track
  /// and positions it over the matching DOM rect. The local camera track is
  /// resolved internally (there is at most one camera track per room). The
  /// view is mirrored (selfie preview). Same geometry validation and clipping
  /// as the remote overlay.
  func setLocalVideoOverlay(
    callId requestedCallId: String,
    frame: CGRect,
    devicePixelRatio: Double,
    clip: CGRect?,
    invoke: Invoke
  ) {
    guard callId == requestedCallId, let room else {
      invoke.resolve(snapshot())
      return
    }
    guard connectionState == .connected else {
      reject(invoke, .invalidRequest)
      return
    }
    guard Self.overlayGeometryIsValid(frame, devicePixelRatio: devicePixelRatio) else {
      reject(invoke, .invalidRequest)
      return
    }
    guard let webView = hostWebView, let container = webView.superview else {
      reject(invoke, .unavailable)
      return
    }
    guard let clipped = Self.overlayFrame(
      viewportRect: frame, in: webView, container: container)
    else {
      reject(invoke, .invalidRequest)
      return
    }

    let view = ensureLocalOverlayView(in: container)
    localClipVisible = Self.applyOverlayClip(
      clip, placed: clipped, to: view, in: webView, container: container)

    guard
      let publication = Self.cameraPublication(in: room),
      let track = publication.track as? VideoTrack
    else {
      detachLocalOverlay(from: view)
      invoke.resolve(snapshot())
      return
    }

    if view.track !== track {
      view.track = track
    }
    view.frame = clipped
    view.isHidden = !localClipVisible
    invoke.resolve(snapshot())
  }

  /// Removes the local overlay view. A stale call id is a no-op resolve.
  func clearLocalVideoOverlay(callId requestedCallId: String, invoke: Invoke) {
    guard callId == requestedCallId else {
      invoke.resolve(snapshot())
      return
    }
    removeLocalOverlayView()
    invoke.resolve(snapshot())
  }

  /// Returns the single local overlay view, creating it as a non-interactive,
  /// mirrored sibling of the host webview on first use.
  private func ensureLocalOverlayView(in container: UIView) -> VideoView {
    if let localOverlayView {
      if localOverlayView.superview !== container {
        localOverlayView.removeFromSuperview()
        container.addSubview(localOverlayView)
      }
      return localOverlayView
    }
    let view = VideoView()
    view.isUserInteractionEnabled = false
    view.isHidden = true
    view.mirrorMode = .auto
    container.addSubview(view)
    localOverlayView = view
    return view
  }

  /// Detaches the local renderer but keeps the (hidden) view.
  private func detachLocalOverlay(from view: VideoView) {
    view.track = nil
    view.isHidden = true
  }

  /// Fully releases the local overlay: detach, hide, remove from hierarchy,
  /// drop the reference.
  private func removeLocalOverlayView() {
    guard let view = localOverlayView else { return }
    view.track = nil
    view.isHidden = true
    view.removeFromSuperview()
    localOverlayView = nil
    localClipVisible = true
  }

  /// Re-resolves the local camera track after track lifecycle events:
  /// rebinds to the (possibly replaced) live track, or clears the attachment
  /// when the track is gone. Never recreates a removed view.
  private func reconcileLocalOverlay(in room: Room) {
    guard let view = localOverlayView else { return }
    guard
      let publication = Self.cameraPublication(in: room),
      let track = publication.track as? VideoTrack
    else {
      detachLocalOverlay(from: view)
      return
    }
    if view.track !== track {
      view.track = track
    }
    view.isHidden = !localClipVisible
  }

  private func resetCallState() {
    pipEnabled = false
    microphoneEnabled = false
    cameraEnabled = false
    screenShareEnabled = false
    participantCount = 0
    remoteParticipants = []
    keyProvider = nil
    keyIndexes = [:]
    lastError = nil
    localConnectionQuality = nil
    localSpeaking = false
    localEncryptionState = nil
    encryptionStates = [:]
    deafened = false
    media = LocalMediaState()
    mediaLanes = [:]
    applyMicrophoneVolume()
    applyMicrophoneGain(1)
    endScreenShareCapture()
    callKitController?.setCameraActive(false)
    callKitController?.reclaimAudioSession()
    AudioManager.shared.audioSession.isSpeakerOutputPreferred = true
    removeOverlayViews()
    removeLocalOverlayView()
    if #available(iOS 15.0, *) { stopPiP() }
  }

  /// Silent teardown for plugin deinit; bumps the attempt identity so
  /// in-flight work settles with `cancelled`.
  func tearDown() async {
    attempt &+= 1
    let roomToClose = room
    let subscribers = takeSubscriberRooms()
    room = nil
    channel = nil
    if let callId { callKitController?.endCall(callId: callId, remoteEnded: true) }
    callId = nil
    connectionState = .idle
    resetCallState()
    await Self.disconnect(subscribers)
    await roomToClose?.disconnect()
  }

  // MARK: - Native Picture-in-Picture (iOS 15+)

  /// Enables or disables native PiP for the current call. Arming needs a bound
  /// overlay track, which the lane usually only creates after this call, so
  /// the request is recorded and `refreshPiP` arms it as soon as the overlay
  /// binds. The controller's `canStartPictureInPictureAutomaticallyFromInline`
  /// flag lets the system auto-start PiP when the app backgrounds.
  func setNativeCallPiPEnabled(callId requestedCallId: String, enabled: Bool, invoke: Invoke) {
    guard callId == requestedCallId, room != nil else {
      invoke.resolve(snapshot())
      return
    }
    guard connectionState == .connected else {
      reject(invoke, .invalidRequest)
      return
    }

    pipEnabled = enabled
    if #available(iOS 15.0, *) {
      refreshPiP()
      if enabled, UIApplication.shared.applicationState == .background,
        let ctrl = pipController as? AVPictureInPictureController,
        ctrl.isPictureInPicturePossible
      {
        ctrl.startPictureInPicture()
      }
    }

    invoke.resolve(snapshot())
  }

  // MARK: PiP controller lifecycle (private)

  private var pipSourceView: VideoView? {
    let bound = remoteOverlays.map(\.view).filter { $0.track != nil }
    return bound.first { $0.track?.source == .screenShareVideo } ?? bound.first
  }

  /// Arms, rebinds or releases PiP against the current overlay binding. Called
  /// whenever `pipEnabled` or an overlay's track changes.
  @available(iOS 15.0, *)
  private func refreshPiP() {
    guard pipEnabled, let sourceView = pipSourceView, let track = sourceView.track
    else {
      stopPiP()
      return
    }
    guard let vc = pipViewController as? PiPVideoCallViewController,
      let controller = pipController as? AVPictureInPictureController
    else {
      armPiP(sourceView: sourceView, track: track)
      return
    }
    if controller.contentSource?.activeVideoCallSourceView !== sourceView {
      controller.contentSource = AVPictureInPictureController.ContentSource(
        activeVideoCallSourceView: sourceView, contentViewController: vc)
    }
    guard pipTrack !== track else { return }
    pipTrack?.remove(videoRenderer: vc)
    track.add(videoRenderer: vc)
    pipTrack = track
  }

  /// Builds the PiP controller over its own renderer. The on-screen overlay is
  /// only handed over as the `activeVideoCallSourceView`, so the in-app tile
  /// keeps rendering untouched.
  @available(iOS 15.0, *)
  private func armPiP(sourceView: VideoView, track: VideoTrack) {
    guard AVPictureInPictureController.isPictureInPictureSupported() else { return }

    let vc = PiPVideoCallViewController()
    // Drives the PiP window's aspect ratio until the first frame refines it.
    if let dimensions = track.dimensions {
      vc.preferredContentSize = CGSize(
        width: CGFloat(dimensions.width), height: CGFloat(dimensions.height))
    }
    track.add(videoRenderer: vc)

    let source = AVPictureInPictureController.ContentSource(
      activeVideoCallSourceView: sourceView, contentViewController: vc)
    let controller = AVPictureInPictureController(contentSource: source)
    controller.canStartPictureInPictureAutomaticallyFromInline = true
    controller.delegate = self
    pipController = controller
    pipViewController = vc
    pipTrack = track
    logRoom("PiP armed (auto-start on background)")
  }

  /// Stops active PiP and releases the controller. An active PiP window is
  /// dismissed with an animation, so the release is handed off to the stop
  /// callback rather than pulling the renderer out mid-animation.
  @available(iOS 15.0, *)
  private func stopPiP() {
    guard let ctrl = pipController as? AVPictureInPictureController else { return }
    if ctrl.isPictureInPictureActive {
      ctrl.stopPictureInPicture()
      return
    }
    releasePiP()
  }

  /// Unregisters the PiP renderer from its track and drops the view controller
  /// and controller.
  private func releasePiP() {
    if #available(iOS 15.0, *),
      let vc = pipViewController as? PiPVideoCallViewController
    {
      pipTrack?.remove(videoRenderer: vc)
    }
    pipTrack = nil
    pipViewController = nil
    pipController = nil
    logRoom("PiP released")
  }

  // MARK: - Shared helpers (main actor)

  /// Tears down the matching attempt, emits the final idle snapshot on its
  /// outgoing channel, and resolves. A stale call id is a no-op resolve: it
  /// must never tear down a newer call that reused this controller.
  private func teardownMatchingCall(
    callId requestedCallId: String, invoke: Invoke
  ) async {
    guard callId == requestedCallId else {
      invoke.resolve(snapshot())
      return
    }
    await clearCurrentCall(endSystemCall: true)
    invoke.resolve(snapshot())
  }

  /// Native teardown for a CallKit end action the system raised itself (a
  /// lock-screen decline, the system call UI's end button). The CX call is
  /// already ending, so `endSystemCall` is false: re-entering `endCall` would
  /// race the action's own fulfillment.
  func tearDownForSystemEnd(callId requestedCallId: String) async {
    guard callId == requestedCallId else { return }
    await clearCurrentCall(endSystemCall: false)
  }

  /// Tears the current attempt down, emits the final idle snapshot on its
  /// outgoing channel, and closes the room.
  private func clearCurrentCall(endSystemCall: Bool) async {
    attempt &+= 1

    let roomToClose = room
    let subscribers = takeSubscriberRooms()
    room = nil
    connectionState = .idle
    resetCallState()
    if endSystemCall, let callId {
      callKitController?.endCall(callId: callId, remoteEnded: false)
    }
    callId = nil
    emitSnapshotChanged()
    channel = nil

    await Self.disconnect(subscribers)
    await roomToClose?.disconnect()
    callKitController?.refreshRegion()
  }

  private func applyConnectionState(
    _ newState: BridgeConnectionState, from room: Room? = nil
  ) {
    guard connectionState != newState else { return }
    connectionState = newState
    if newState == .connected, let room {
      remoteParticipants = projectCallParticipants()
      participantCount = remoteParticipants.count
      localSpeaking = room.localParticipant.isSpeaking
      localEncryptionState = Self.encryptionState(of: room.localParticipant, in: encryptionStates)
      applySubscriptions(in: room)
      Task { await settleAfterConnecting(in: room) }
    }
    emitSnapshotChanged()
  }

  private func failConnect(_ invoke: Invoke, error: BridgeError) {
    let subscribers = takeSubscriberRooms()
    Task { await Self.disconnect(subscribers) }
    connectionState = .failed
    resetCallState()
    lastError = error
    emitSnapshotChanged()
    invoke.reject(error.message, code: error.code.rawValue)
  }

  private func reject(_ invoke: Invoke, _ code: BridgeFailureCode) {
    invoke.reject(code.message, code: code.rawValue)
  }

  private func rejectCancelled(_ invoke: Invoke) {
    reject(invoke, .cancelled)
  }

  // MARK: - Remote participant projection

  /// Minimal remote-only projection: identity (from the room's participant
  /// key) plus the camera, screen-share and microphone publications with
  /// remote-aware mute/subscription state. Sorted by identity so the snapshot
  /// is stable.
  nonisolated static func projectRemoteParticipants(
    in room: Room, encryptionStates: [String: BridgeEncryptionState] = [:],
    encrypted: Bool = false
  ) -> [BridgeRemoteParticipant] {
    room.remoteParticipants
      .map { identity, participant in
        let camera =
          participant.trackPublications.values
          .filter { $0.source == .camera }
          .sorted { $0.sid.stringValue < $1.sid.stringValue }
          .first
          .map {
            BridgeRemoteCamera(
              sid: $0.sid.stringValue, muted: $0.isMuted,
              subscribed: $0.isSubscribed)
          }
        let screenShare =
          participant.trackPublications.values
          .filter { $0.source == .screenShareVideo }
          .sorted { $0.sid.stringValue < $1.sid.stringValue }
          .first
          .map {
            BridgeRemoteScreenShare(
              sid: $0.sid.stringValue, muted: $0.isMuted,
              subscribed: $0.isSubscribed)
          }
        let microphone =
          participant.trackPublications.values
          .filter { $0.source == .microphone }
          .sorted { $0.sid.stringValue < $1.sid.stringValue }
          .first
          .map {
            BridgeRemoteMicrophone(
              sid: $0.sid.stringValue, muted: $0.isMuted,
              subscribed: $0.isSubscribed)
          }
        let screenShareAudio =
          participant.trackPublications.values
          .filter { $0.source == .screenShareAudio }
          .sorted { $0.sid.stringValue < $1.sid.stringValue }
          .first
          .map {
            BridgeRemoteMicrophone(
              sid: $0.sid.stringValue, muted: $0.isMuted,
              subscribed: $0.isSubscribed)
          }
        return BridgeRemoteParticipant(
          identity: identity.stringValue, camera: camera,
          screenShare: screenShare,
          screenShareAudio: screenShareAudio,
          microphone: microphone,
          connectionQuality: Self.connectionQualityWire(participant.connectionQuality),
          speaking: participant.isSpeaking ? true : nil,
          encryptionState: Self.encryptionState(
            of: participant, in: encryptionStates, encrypted: encrypted))
      }
      .sorted { $0.identity < $1.identity }
  }

  /// Extracts a human-readable room name from a LiveKit URL for CallKit
  /// caller-id display. Takes the last path component (after the final `/`).
  nonisolated static func roomName(from url: String) -> String {
    guard let parsed = URL(string: url) else { return "Call" }
    let name = parsed.lastPathComponent
    return name.isEmpty ? "Call" : name
  }

  // MARK: - Camera helpers

  /// The published camera publication if any; identified by track source via
  /// the public local video list.
  nonisolated static func cameraPublication(in room: Room) -> LocalTrackPublication? {
    room.localParticipant.localVideoTracks.first(where: { $0.source == .camera })
  }

  /// The capturer behind the published camera track, which owns the real
  /// `AVCaptureSession`.
  nonisolated static func cameraCapturer(in room: Room) -> CameraCapturer? {
    guard
      let publication = cameraPublication(in: room),
      let track = publication.track as? LocalVideoTrack
    else { return nil }
    return track.capturer as? CameraCapturer
  }

  /// Lets the camera keep capturing while the app is not the only foreground
  /// app, which is what PiP is. The capturer reports it unsupported below
  /// iOS 16, where the setter is a no-op.
  nonisolated static func enableMultitaskingCameraAccess(in room: Room) {
    guard let capturer = cameraCapturer(in: room),
      capturer.isMultitaskingAccessSupported
    else { return }
    capturer.isMultitaskingAccessEnabled = true
    logRoom("Multitasking camera access enabled")
  }

  /// The interruption reasons that mean the camera is genuinely unusable for
  /// the duration: the screen locked or the app backgrounded, another session
  /// took the device, or multitasking camera access was refused.
  ///
  /// `audioDeviceInUseByAnotherClient` says nothing about the camera and fires
  /// on ordinary audio contention, so acting on it muted the local video at
  /// call start. `videoDeviceNotAvailableDueToSystemPressure` is left out too:
  /// AVFoundation lifts it once thermal duress eases, and muting restarts the
  /// capture session on unmute, which is the opposite of what a device under
  /// pressure needs. Anything else, including reasons added by a future iOS,
  /// is ignored rather than guessed at.
  nonisolated static func interruptionStopsCamera(
    _ reason: AVCaptureSession.InterruptionReason
  ) -> Bool {
    switch reason {
    case .videoDeviceNotAvailableInBackground, .videoDeviceInUseByAnotherClient,
      .videoDeviceNotAvailableWithMultipleForegroundApps:
      return true
    default:
      return false
    }
  }

  /// The camera capture session was interrupted. The notification is posted on
  /// an arbitrary thread, so the work hops onto the main actor with the rest of
  /// the state. It is also posted for every `AVCaptureSession` in the process
  /// and for audio-only outages, so the reason is decoded into its enum and
  /// filtered before anything is muted.
  @objc private nonisolated func handleCaptureSessionInterruption(
    _ notification: Notification
  ) {
    guard
      let raw = notification.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int,
      let reason = AVCaptureSession.InterruptionReason(rawValue: raw)
    else { return }
    guard Self.interruptionStopsCamera(reason) else {
      logRoom("Camera capture session interrupted, ignored: reason=\(raw)")
      return
    }
    Task { @MainActor [weak self] in
      await self?.muteCameraForInterruption(reason: reason)
    }
  }

  /// The interruption ended while the session was still the system's to
  /// resume, which is the case whenever the app kept running in the
  /// foreground (another app gave the camera back, system pressure eased).
  @objc private nonisolated func handleCaptureSessionInterruptionEnded() {
    Task { @MainActor [weak self] in
      await self?.restoreCameraAfterInterruption()
    }
  }

  /// The second restore trigger, and the only one for a locked screen. Muting
  /// a local video track stops its capture session, and AVFoundation only
  /// preserves the pending `startRunning` (and therefore only posts
  /// `interruptionEndedNotification`) for a backgrounded session that was
  /// never explicitly stopped, per the
  /// `AVCaptureSessionInterruptionReasonVideoDeviceNotAvailableInBackground`
  /// documentation. Becoming active again is what tells us the camera is
  /// usable once more.
  @objc private nonisolated func handleApplicationDidBecomeActive() {
    Task { @MainActor [weak self] in
      await self?.restoreCameraAfterInterruption()
    }
  }

  /// Mutes the interrupted camera so remote peers render the participant as
  /// camera-off instead of the last captured frame, which they would otherwise
  /// keep showing for the whole interruption. CallKit is deliberately left
  /// alone: `setCameraActive(false)` re-applies the `.voiceChat` audio mode and
  /// would move a still-video call from the speaker to the earpiece over a
  /// transient camera outage.
  private func muteCameraForInterruption(
    reason: AVCaptureSession.InterruptionReason
  ) async {
    logRoom("Camera capture session interrupted: reason=\(reason.rawValue)")
    // `videoDeviceNotAvailableInBackground` describes a session interrupted
    // because its app is no longer in the foreground, so the same reason while
    // the app is active cannot be about the camera this call publishes.
    if reason == .videoDeviceNotAvailableInBackground,
      UIApplication.shared.applicationState == .active
    {
      return
    }
    guard media.publishes(.camera), let room else { return }
    media.cameraInterrupted = true
    do {
      try await settle(.camera, in: room)
    } catch {
      logRoom("Failed to mute the interrupted camera")
    }
    guard room === self.room else { return }
    publishLocalVideoState(in: room)
  }

  private func restoreCameraAfterInterruption() async {
    guard media.cameraInterrupted, let room else { return }
    media.cameraInterrupted = false
    do {
      try await settle(.camera, in: room)
    } catch {
      logRoom("Failed to restore the camera after the interruption")
      guard room === self.room else { return }
      media.cameraInterrupted = media.requested.contains(.camera)
    }
    guard room === self.room else { return }
    publishLocalVideoState(in: room)
  }

  // MARK: - Media permissions

  /// Requests microphone access only; LiveKit owns the audio session.
  nonisolated static func requestMicrophonePermission() async -> Bool {
    if #available(iOS 17.0, macOS 14.0, *) {
      switch AVAudioApplication.shared.recordPermission {
      case .granted:
        return true
      case .denied:
        return false
      case .undetermined:
        return await withCheckedContinuation { continuation in
          AVAudioApplication.requestRecordPermission { granted in
            continuation.resume(returning: granted)
          }
        }
      @unknown default:
        return false
      }
    }
    let session = AVAudioSession.sharedInstance()
    switch session.recordPermission {
    case .granted:
      return true
    case .denied:
      return false
    case .undetermined:
      return await withCheckedContinuation { continuation in
        session.requestRecordPermission { granted in
          continuation.resume(returning: granted)
        }
      }
    @unknown default:
      return false
    }
  }

  /// Requests camera access only; LiveKit owns device selection and capture.
  nonisolated static func requestCameraPermission() async -> Bool {
    switch AVCaptureDevice.authorizationStatus(for: .video) {
    case .authorized:
      return true
    case .denied, .restricted:
      return false
    case .notDetermined:
      return await withCheckedContinuation { continuation in
        AVCaptureDevice.requestAccess(for: .video) { granted in
          continuation.resume(returning: granted)
        }
      }
    @unknown default:
      return false
    }
  }
}

// MARK: - RoomDelegate
//
// Called on LiveKit's multicast queue via weak references; every method hops
// onto the main actor and re-verifies room identity before touching state.

extension RoomController: RoomDelegate {
  @objc nonisolated func room(
    _ room: Room, didUpdateConnectionState connectionState: ConnectionState,
    from oldConnectionState: ConnectionState
  ) {
    Task { @MainActor [weak self] in
      self?.handleConnectionState(connectionState, from: room)
    }
  }

  @objc nonisolated func room(
    _ room: Room, didDisconnectWithError error: LiveKitError?
  ) {
    Task { @MainActor [weak self] in
      self?.handleDisconnect(from: room)
    }
  }

  @objc nonisolated func room(
    _ room: Room, didStartReconnectWithMode reconnectMode: ReconnectMode
  ) {
    Task { @MainActor [weak self] in
      self?.handleReconnecting(from: room)
    }
  }

  @objc nonisolated func room(
    _ room: Room, didCompleteReconnectWithMode reconnectMode: ReconnectMode
  ) {
    Task { @MainActor [weak self] in
      self?.handleReconnected(from: room)
    }
  }

  @objc nonisolated func room(
    _ room: Room, participantDidConnect participant: RemoteParticipant
  ) {
    Task { @MainActor [weak self] in
      self?.applySubscriptions(in: room)
      self?.updateRemoteParticipants(from: room)
    }
  }

  @objc nonisolated func room(
    _ room: Room, participantDidDisconnect participant: RemoteParticipant
  ) {
    Task { @MainActor [weak self] in
      if let identity = participant.identity?.stringValue {
        self?.forgetVolumesIfGone(identity)
      }
      self?.updateRemoteParticipants(from: room)
    }
  }

  // The explicit selectors below are required by the SDK: they disambiguate
  // the remote-participant variants from the local ones.

  @objc(room:localParticipant:didUnpublishTrack:) nonisolated func room(
    _ room: Room, participant: LocalParticipant,
    didUnpublishTrack publication: LocalTrackPublication
  ) {
    guard publication.source == .screenShareVideo else { return }
    Task { @MainActor [weak self] in
      self?.syncScreenShare(in: room)
    }
  }

  @objc(room:localParticipant:didPublishTrack:) nonisolated func room(
    _ room: Room, participant: LocalParticipant,
    didPublishTrack publication: LocalTrackPublication
  ) {
    let source = publication.source
    Task { @MainActor [weak self] in
      guard let self, room === self.room else { return }
      switch source {
      case .microphone: try? await settle(.microphone, in: room)
      case .camera: try? await settle(.camera, in: room)
      case .screenShareVideo: syncScreenShare(in: room)
      default: break
      }
    }
  }

  private func syncScreenShare(in room: Room) {
    guard room === self.room, connectionState == .connected || connectionState == .reconnecting,
      screenShareEnabled != room.localParticipant.isScreenShareEnabled()
    else { return }
    screenShareEnabled = room.localParticipant.isScreenShareEnabled()
    emitSnapshotChanged()
  }

  @objc(room:remoteParticipant:didPublishTrack:) nonisolated func room(
    _ room: Room, participant: RemoteParticipant,
    didPublishTrack publication: RemoteTrackPublication
  ) {
    Task { @MainActor [weak self] in
      self?.applySubscriptions(in: room)
      self?.updateRemoteParticipants(from: room)
    }
  }

  @objc(room:remoteParticipant:didUnpublishTrack:) nonisolated func room(
    _ room: Room, participant: RemoteParticipant,
    didUnpublishTrack publication: RemoteTrackPublication
  ) {
    Task { @MainActor [weak self] in
      if publication.source == .screenShareVideo || publication.source == .screenShareAudio,
        let identity = participant.identity?.stringValue
      {
        self?.screenShareVolumes.removeValue(forKey: identity)
        self?.applyParticipantVolumes()
      }
      self?.updateRemoteParticipants(from: room)
    }
  }

  @objc nonisolated func room(
    _ room: Room, participant: RemoteParticipant,
    didSubscribeTrack publication: RemoteTrackPublication
  ) {
    Task { @MainActor [weak self] in
      self?.stopUnencryptedTrack(of: publication)
      self?.applySubscriptions(in: room)
      self?.applyParticipantVolumes()
      self?.updateRemoteParticipants(from: room)
    }
  }

  @objc nonisolated func room(
    _ room: Room, participant: RemoteParticipant,
    didUnsubscribeTrack publication: RemoteTrackPublication
  ) {
    Task { @MainActor [weak self] in
      self?.updateRemoteParticipants(from: room)
    }
  }

  @objc nonisolated func room(
    _ room: Room, trackPublication: TrackPublication, didUpdateE2EEState state: E2EEState
  ) {
    let sid = trackPublication.sid.stringValue
    if let publication = trackPublication as? LocalTrackPublication {
      let gate =
        switch publication.track {
        case let track as LocalVideoTrack:
          (track.capturer.processor as? EncryptedVideoProcessor)?.gate
        default: microphoneGainProcessor.gate
        }
      gate?.update(state) { [weak publication, weak participant = room.localParticipant] in
        guard let publication else { return false }
        return participant?.trackPublications[publication.sid] === publication
      }
    }
    Task { @MainActor [weak self] in
      guard let self, callRooms.contains(where: { $0 === room }) else { return }
      encryptionStates[sid] = Self.encryptionState(state)
      updateRemoteParticipants(from: room)
    }
  }

  nonisolated static func encryptionState(_ state: E2EEState) -> BridgeEncryptionState? {
    switch state {
    case .new: return nil
    case .ok, .key_ratcheted: return .ok
    case .missing_key: return .missingKey
    case .encryption_failed: return .encryptionFailed
    case .decryption_failed: return .decryptionFailed
    case .internal_error: return .internalError
    @unknown default: return .internalError
    }
  }

  nonisolated static func encryptionState(
    of participant: Participant, in states: [String: BridgeEncryptionState],
    encrypted: Bool = false
  ) -> BridgeEncryptionState? {
    encryptionState(
      ofPublications: participant.trackPublications.values
        .sorted { $0.sid.stringValue < $1.sid.stringValue }
        .map { (type: $0.encryptionType, state: states[$0.sid.stringValue]) },
      encrypted: encrypted)
  }

  nonisolated static func encryptionState(
    ofPublications publications: [(type: EncryptionType, state: BridgeEncryptionState?)],
    encrypted: Bool
  ) -> BridgeEncryptionState? {
    if publications.contains(where: { isUnencrypted($0.type, encrypted: encrypted) }) {
      return .unencrypted
    }
    let known = publications.compactMap(\.state)
    return known.first { $0 != .ok } ?? known.first
  }

  @objc nonisolated func room(
    _ room: Room, didUpdateSpeakingParticipants participants: [Participant]
  ) {
    Task { @MainActor [weak self] in
      self?.updateRemoteParticipants(from: room)
    }
  }

  @objc nonisolated func room(
    _ room: Room, participant: Participant,
    trackPublication: TrackPublication, didUpdateIsMuted isMuted: Bool
  ) {
    Task { @MainActor [weak self] in
      self?.updateRemoteParticipants(from: room)
    }
  }

  // MARK: Delegate handlers (main actor)

  private func handleConnectionState(_ state: ConnectionState, from room: Room) {
    guard room === self.room else { return }
    switch state {
    case .connecting:
      applyConnectionState(.connecting, from: room)
    case .connected:
      applyConnectionState(.connected, from: room)
    case .reconnecting:
      applyConnectionState(.reconnecting, from: room)
    case .disconnected, .disconnecting:
      // Terminal disconnects surface through didDisconnectWithError; the
      // disconnect path clears state synchronously.
      break
    }
  }

  private func handleDisconnect(from room: Room) {
    if let backendId = subscriberRooms.first(where: { $0.value === room })?.key {
      subscriberRooms.removeValue(forKey: backendId)
      refreshCallParticipants(force: true)
      return
    }
    guard room === self.room, Self.disconnectEndsCall(connectionState) else { return }

    // The SDK only reports this once its own retry ladder is exhausted and the
    // engine is torn down (it clears `e2eeManager` first), so nothing can
    // recover.
    logRoom("Disconnected after a successful connection: failing the call")
    failCall(from: room)
  }

  nonisolated static func acceptsMediaToggle(_ state: BridgeConnectionState) -> Bool {
    state == .connecting || state == .connected || state == .reconnecting
  }

  nonisolated static func disconnectEndsCall(_ state: BridgeConnectionState) -> Bool {
    state != .idle && state != .failed
  }

  private func failCall(from room: Room) {
    guard room === self.room, connectionState != .idle, connectionState != .failed else { return }
    // The call is over as far as LiveKit is concerned, so the system call UI
    // must go with it; leaving it up strands a CX call the user can only end
    // from the lock screen.
    if let callId { callKitController?.endCall(callId: callId, remoteEnded: true, reason: .failed) }
    attempt &+= 1
    self.room = nil
    let subscribers = takeSubscriberRooms()
    Task { await Self.disconnect(subscribers) }
    connectionState = .failed
    resetCallState()
    lastError = BridgeError(.disconnected)
    emitSnapshotChanged()
  }

  private func handleReconnecting(from room: Room) {
    guard room === self.room else { return }
    guard connectionState == .connected else { return }
    applyConnectionState(.reconnecting, from: room)
  }

  private func handleReconnected(from room: Room) {
    if subscriberRooms.values.contains(where: { $0 === room }) { applySubscriptions(in: room) }
    guard room === self.room else { return }
    guard connectionState == .reconnecting else { return }
    applyConnectionState(.connected, from: room)
  }

  // MARK: - Connection-quality delegate & helpers

  @objc(room:participant:didUpdateConnectionQuality:) nonisolated func room(
    _ room: Room, participant: Participant,
    didUpdateConnectionQuality quality: ConnectionQuality
  ) {
    Task { @MainActor [weak self] in
      self?.handleConnectionQuality(quality, participant: participant, from: room)
    }
  }

  /// Maps the LiveKit ``ConnectionQuality`` enum to the bound wire string
  /// vocabulary ("lost" / "poor" / "good" / "excellent" / "unknown").
  nonisolated static func connectionQualityWire(
    _ q: ConnectionQuality
  ) -> BridgeConnectionQuality? {
    switch q {
    case .lost: return .lost
    case .poor: return .poor
    case .good: return .good
    case .excellent: return .excellent
    case .unknown: return nil
    }
  }

  private func handleConnectionQuality(
    _ quality: ConnectionQuality, participant: Participant, from room: Room
  ) {
    guard callRooms.contains(where: { $0 === room }) else { return }
    guard connectionState == .connected || connectionState == .reconnecting
    else { return }

    if participant is LocalParticipant {
      guard room === self.room else { return }
      let wire = Self.connectionQualityWire(quality)
      guard localConnectionQuality != wire else { return }
      localConnectionQuality = wire
      emitSnapshotChanged()
    } else {
      // This event always changes the remote projection (at minimum the
      // quality field), so recompute and emit unconditionally.
      updateRemoteParticipants(from: room)
    }
  }

  /// Recomputes the remote-only projection from a room event and emits one
  /// snapshot_changed when it (and with it the count) actually changed. Any
  /// participant/publication/subscription event also reconciles the video
  /// overlay against the room's current truth, even when the snapshot
  /// projection itself is unchanged.
  private func updateRemoteParticipants(from room: Room) {
    guard callRooms.contains(where: { $0 === room }) else { return }
    refreshCallParticipants(force: false)
  }

  private func refreshCallParticipants(force: Bool) {
    guard let room, connectionState == .connected || connectionState == .reconnecting
    else { return }
    reconcileOverlay()
    reconcileLocalOverlay(in: room)
    let projection = projectCallParticipants()
    let speaking = room.localParticipant.isSpeaking
    let encryption = Self.encryptionState(of: room.localParticipant, in: encryptionStates)
    guard
      force || projection != remoteParticipants || speaking != localSpeaking
        || encryption != localEncryptionState
    else { return }
    remoteParticipants = projection
    localSpeaking = speaking
    localEncryptionState = encryption
    participantCount = projection.count
    emitSnapshotChanged()
  }

  /// A participant can be in several rooms of the call and publishes in one,
  /// so the entry with publications wins.
  private func projectCallParticipants() -> [BridgeRemoteParticipant] {
    var merged: [String: BridgeRemoteParticipant] = [:]
    for room in callRooms {
      for participant in Self.projectRemoteParticipants(
        in: room, encryptionStates: encryptionStates, encrypted: keyProvider != nil)
      {
        if let seen = merged[participant.identity], seen.publishes || !participant.publishes {
          continue
        }
        merged[participant.identity] = participant
      }
    }
    return merged.values.sorted { $0.identity < $1.identity }
  }

  private func forgetVolumesIfGone(_ identity: String) {
    let present = callRooms.contains { room in
      room.remoteParticipants.keys.contains { $0.stringValue == identity }
    }
    guard !present else { return }
    participantVolumes.removeValue(forKey: identity)
    screenShareVolumes.removeValue(forKey: identity)
  }
}

// MARK: - AVPictureInPictureControllerDelegate (RoomController)

@available(iOS 15.0, *)
extension RoomController: AVPictureInPictureControllerDelegate {
  /// The in-app tile was never handed to PiP, so there is nothing to restore.
  nonisolated func pictureInPictureController(
    _ controller: AVPictureInPictureController,
    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler
    completionHandler: @escaping (Bool) -> Void
  ) {
    completionHandler(true)
  }

  /// The controller stays armed when PiP is still enabled, so the system can
  /// auto-start it again the next time the app backgrounds.
  nonisolated func pictureInPictureControllerDidStopPictureInPicture(
    _ controller: AVPictureInPictureController
  ) {
    Task { @MainActor [weak self] in
      guard let self, !pipEnabled else { return }
      releasePiP()
    }
  }
}

// MARK: - PiP content renderer (iOS 15+)

/// The view the PiP window composites. Apple's video-call PiP takes the content
/// view controller's own `view` and displays that view's backing layer, so the
/// sample-buffer layer has to be the layer class itself and not a sublayer.
@available(iOS 15.0, *)
private final class SampleBufferView: UIView {
  override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }

  /// Safe by construction: `layerClass` above decides the layer's type.
  var displayLayer: AVSampleBufferDisplayLayer {
    layer as! AVSampleBufferDisplayLayer
  }
}

/// The PiP window's content, fed by registering as a ``VideoRenderer`` directly
/// on the track.
///
/// A `VideoView` cannot back PiP: it tears down and recreates its primary
/// renderer, and with it a brand new `AVSampleBufferDisplayLayer`, on any track,
/// render-mode or should-render change, which leaves `AVPictureInPictureController`
/// bound to a layer nothing enqueues into any more. A renderer registered on the
/// track owns exactly one layer for the controller's whole lifetime.
@available(iOS 15.0, *)
final class PiPVideoCallViewController: AVPictureInPictureVideoCallViewController,
  VideoRenderer
{
  private let renderingView = SampleBufferView()
  /// Last applied rotation and content size. Frames carry both on every frame,
  /// but re-applying them would run a layer transform and a PiP window resize
  /// 30 times a second for nothing.
  private var appliedRotation: VideoRotation?
  private var appliedContentSize: CGSize?

  override func loadView() {
    renderingView.displayLayer.videoGravity = .resizeAspectFill
    view = renderingView
  }

  // MARK: VideoRenderer

  /// Declares the PiP window a real consumer of the track, so adaptive stream
  /// keeps the subscription enabled and sized for it instead of following only
  /// what the on-screen tile asks for.
  var isAdaptiveStreamEnabled: Bool { true }

  /// The PiP window's size once the system has laid the view out; zero before
  /// that, which adaptive stream skips as "not known yet".
  var adaptiveStreamSize: CGSize { view.bounds.size }

  /// Called on LiveKit's render thread.
  nonisolated func render(frame: VideoFrame) {
    guard let sampleBuffer = frame.toCMSampleBuffer() else { return }
    let rotation = frame.rotation
    let contentSize = frame.rotatedSize
    Task { @MainActor [weak self] in
      self?.display(sampleBuffer, rotation: rotation, contentSize: contentSize)
    }
  }

  private func display(
    _ sampleBuffer: CMSampleBuffer, rotation: VideoRotation, contentSize: CGSize
  ) {
    let layer = renderingView.displayLayer
    // The layer gives up its decoder resources when the app is backgrounded,
    // which is exactly when the PiP window is on screen. Until it is flushed it
    // silently drops every enqueue, so the window would stay black for the rest
    // of the call. A failed status likewise only clears through a flush.
    if #available(iOS 17.0, *) {
      let renderer = layer.sampleBufferRenderer
      if renderer.requiresFlushToResumeDecoding || renderer.status == .failed {
        renderer.flush()
      }
      renderer.enqueue(sampleBuffer)
    } else {
      if layer.requiresFlushToResumeDecoding || layer.status == .failed {
        layer.flush()
      }
      layer.enqueue(sampleBuffer)
    }

    if appliedRotation != rotation {
      appliedRotation = rotation
      layer.setAffineTransform(
        CGAffineTransform(rotationAngle: rotation.rotationAngle))
    }
    // Drives the PiP window's aspect ratio.
    if appliedContentSize != contentSize {
      appliedContentSize = contentSize
      preferredContentSize = contentSize
    }
  }
}

extension VideoRotation {
  /// A frame's pixels are stored unrotated with the rotation carried alongside
  /// them, and the layer displays the buffer as-is, so the layer has to be
  /// transformed by that angle.
  fileprivate var rotationAngle: CGFloat {
    switch self {
    case ._0: return 0
    case ._90: return .pi / 2
    case ._180: return .pi
    case ._270: return 3 * .pi / 2
    }
  }
}

extension VideoFrame {
  /// The frame's dimensions after its rotation is applied, which is what the
  /// PiP window's aspect ratio has to follow.
  fileprivate var rotatedSize: CGSize {
    switch rotation {
    case ._90, ._270:
      return CGSize(width: Int(dimensions.height), height: Int(dimensions.width))
    default:
      return CGSize(width: Int(dimensions.width), height: Int(dimensions.height))
    }
  }
}

// MARK: - Logging helper (RoomController)

private func logRoom(_ message: String) {
  #if DEBUG
  NSLog("[RoomController] \(message)")
  #endif
}

final class MicrophoneGainProcessor: NSObject, AudioCustomProcessingDelegate, @unchecked Sendable {
  private let lock = NSLock()
  private var value: Float = 1
  private var encryptionGate: EncryptionGate?

  var gain: Float {
    get { lock.withLock { value } }
    set { lock.withLock { value = newValue } }
  }

  var gate: EncryptionGate? {
    get { lock.withLock { encryptionGate } }
    set { lock.withLock { encryptionGate = newValue } }
  }

  var isNeeded: Bool { gain != 1 || gate != nil }

  var appliedGain: Float { gate?.isOpen == false ? 0 : gain }

  func audioProcessingInitialize(sampleRate sampleRateHz: Int, channels: Int) {}

  func audioProcessingProcess(audioBuffer: LKAudioBuffer) {
    let gain = appliedGain
    guard gain != 1 else { return }
    for channel in 0..<audioBuffer.channels {
      Self.apply(gain, to: audioBuffer.rawBuffer(forChannel: channel), count: audioBuffer.frames)
    }
  }

  func audioProcessingRelease() {}

  static func apply(_ gain: Float, to samples: UnsafeMutablePointer<Float>, count: Int) {
    for index in 0..<count {
      samples[index] = min(max(samples[index] * gain, -32768), 32767)
    }
  }
}

extension RoomController: VideoCapturerDelegate {
  nonisolated func capturer(_ capturer: VideoCapturer, didUpdate state: VideoCapturer.CapturerState) {
    guard state == .stopped else { return }
    Task { @MainActor [weak self] in
      await self?.handleScreenCaptureStopped(capturer)
    }
  }
}
