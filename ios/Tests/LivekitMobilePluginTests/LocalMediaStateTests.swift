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
}
