import LiveKit
import XCTest

@testable import tauri_plugin_livekit_mobile

final class LocalMediaStateTests: XCTestCase {
  func testOnlyTheLastRequestDecides() {
    var media = LocalMediaState()
    let first = media.beginRequest(.microphone)
    let second = media.beginRequest(.microphone)
    XCTAssertFalse(media.isLatest(first, for: .microphone))
    XCTAssertTrue(media.isLatest(second, for: .microphone))
  }

  func testRequestsForOneMediumDoNotSupersedeAnother() {
    var media = LocalMediaState()
    let microphone = media.beginRequest(.microphone)
    _ = media.beginRequest(.camera)
    _ = media.beginRequest(.screenShare)
    XCTAssertTrue(media.isLatest(microphone, for: .microphone))
  }

  func testSharedAudioKeepsTheTrackOpenButTheMicrophoneSilent() {
    var media = LocalMediaState()
    media.set(.microphone, true)
    media.sharesScreenAudio = true
    media.set(.microphone, false)
    XCTAssertTrue(media.publishes(.microphone))
    XCTAssertEqual(media.microphoneVolume, 0)
    media.sharesScreenAudio = false
    XCTAssertFalse(media.publishes(.microphone))
  }

  func testMuteWhileReconnectingIsAppliedAgainOnceConnected() {
    var media = LocalMediaState()
    media.set(.microphone, true)
    media.set(.camera, true)
    media.set(.microphone, false)
    XCTAssertEqual(media.takeUnsettled(), [.microphone, .screenShare])
  }

  func testLiveMediaIsLeftToTheSdkUnlessItCouldNotBePublished() {
    var media = LocalMediaState()
    LocalMedia.allCases.forEach { media.set($0, true) }
    XCTAssertEqual(media.takeUnsettled(), [])
    media.publishOnceConnected(.camera)
    XCTAssertEqual(media.takeUnsettled(), [.camera])
    XCTAssertEqual(media.takeUnsettled(), [])
  }

  func testMovingToAnotherServerPublishesTheLatestWishes() {
    var media = LocalMediaState()
    media.set(.microphone, true)
    media.set(.camera, true)
    media.publishAllOnceConnected()
    media.set(.camera, false)
    XCTAssertEqual(media.takeUnsettled(), [.microphone, .camera, .screenShare])
    XCTAssertFalse(media.publishes(.camera))
  }

  func testAnInterruptedCameraStaysRequested() {
    var media = LocalMediaState()
    media.set(.camera, true)
    media.cameraInterrupted = true
    XCTAssertTrue(media.requested.contains(.camera))
    XCTAssertFalse(media.publishes(.camera))
    media.set(.camera, true)
    XCTAssertTrue(media.publishes(.camera))
  }

  func testUnencryptedStreamsAreOnlyRefusedInEncryptedCalls() {
    func subscribes(_ type: EncryptionType, encrypted: Bool, deafened: Bool = false) -> Bool {
      RoomController.subscribes(
        to: .audio, encryptionType: type, encrypted: encrypted, deafened: deafened)
    }
    XCTAssertFalse(subscribes(.none, encrypted: true))
    XCTAssertTrue(subscribes(.gcm, encrypted: true))
    XCTAssertTrue(subscribes(.none, encrypted: false))
    XCTAssertFalse(subscribes(.gcm, encrypted: true, deafened: true))
    XCTAssertTrue(
      RoomController.subscribes(
        to: .video, encryptionType: .gcm, encrypted: true, deafened: true))
  }

  func testUnencryptedOutranksEveryOtherEncryptionState() {
    typealias Publication = (type: EncryptionType, state: BridgeEncryptionState?)
    let publications: [Publication] = [(.gcm, .decryptionFailed), (.none, nil)]
    XCTAssertEqual(
      RoomController.encryptionState(ofPublications: publications, encrypted: true), .unencrypted)
    XCTAssertEqual(
      RoomController.encryptionState(ofPublications: publications, encrypted: false),
      .decryptionFailed)
    XCTAssertEqual(
      RoomController.encryptionState(ofPublications: [(.gcm, .ok)], encrypted: true), .ok)
  }

  func testEncryptedCallsDoNotSubscribeAutomatically() throws {
    let args = try JSONDecoder().decode(
      ConnectArgs.self,
      from: Data(
        #"{"callId":"c","url":"wss://example.org","token":"t","microphoneEnabled":false}"#.utf8))
    XCTAssertEqual(
      RoomController.buildConnectOptions(from: args, encrypted: true)?.autoSubscribe, false)
    XCTAssertNil(RoomController.buildConnectOptions(from: args, encrypted: false))
  }
}
