enum LocalMedia: CaseIterable {
  case microphone
  case camera
  case screenShare
}

/// What the user wants published. The room is always driven towards this, so a
/// request made while another one, a reconnect or a server move is in flight
/// still decides the outcome.
struct LocalMediaState {
  private(set) var requested: Set<LocalMedia> = []
  private var requestIds: [LocalMedia: UInt64] = [:]
  private var deferred: Set<LocalMedia> = []
  var cameraInterrupted = false
  /// Shared audio is mixed into the microphone track, which then stays
  /// published while the microphone itself is off.
  var sharesScreenAudio = false

  mutating func beginRequest(_ media: LocalMedia) -> UInt64 {
    requestIds[media, default: 0] &+= 1
    return requestIds[media, default: 0]
  }

  func latestRequest(_ media: LocalMedia) -> UInt64 { requestIds[media, default: 0] }

  func isLatest(_ request: UInt64, for media: LocalMedia) -> Bool {
    requestIds[media, default: 0] == request
  }

  mutating func set(_ media: LocalMedia, _ enabled: Bool) {
    if enabled {
      requested.insert(media)
    } else {
      requested.remove(media)
    }
    if media == .camera { cameraInterrupted = false }
  }

  func publishes(_ media: LocalMedia) -> Bool {
    switch media {
    case .microphone: return requested.contains(.microphone) || sharesScreenAudio
    case .camera: return requested.contains(.camera) && !cameraInterrupted
    case .screenShare: return requested.contains(.screenShare)
    }
  }

  var microphoneVolume: Float { requested.contains(.microphone) ? 1 : 0 }

  mutating func publishOnceConnected(_ media: LocalMedia) {
    deferred.insert(media)
  }

  mutating func publishAllOnceConnected() {
    deferred = Set(LocalMedia.allCases.filter(publishes))
  }

  /// Media to apply once the room is connected. The SDK republishes live tracks
  /// itself after a full reconnect, so publishing those here would double them.
  mutating func takeUnsettled() -> [LocalMedia] {
    defer { deferred = [] }
    return LocalMedia.allCases.filter { deferred.contains($0) || !publishes($0) }
  }
}
