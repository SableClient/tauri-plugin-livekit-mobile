import CallKit
import LiveKit
import Tauri
import XCTest

@testable import tauri_plugin_livekit_mobile

@MainActor
final class CallKitControllerTests: XCTestCase {
  private let controller = CallKitController()
  private let room = RoomController()

  override func setUp() async throws {
    controller.roomController = room
    room.callKitController = controller
    controller.updateStorefront("FRA")
    try XCTSkipUnless(controller.isCallKitAvailable)
  }

  override func tearDown() async throws {
    await room.tearDown()
    controller.updateStorefront("CHN")
  }

  private func provider() throws -> CXProvider { try XCTUnwrap(controller.provider) }

  private func systemMute(_ uuid: UUID, _ muted: Bool) throws {
    controller.provider(
      try provider(), perform: CXSetMutedCallAction(call: uuid, muted: muted))
  }

  private func drainedMutes() -> [Bool?] {
    controller.drainPendingActions().filter { $0.action == .mute }.map(\.muted)
  }

  private func startConnecting(callId: String) async throws {
    let args = try JSONDecoder().decode(
      ConnectArgs.self,
      from: Data(
        #"{"callId":"\#(callId)","url":"ws://127.0.0.1:9","token":"t","microphoneEnabled":false}"#
          .utf8))
    let invoke = Invoke(
      command: "connect", callback: 1, error: 2, sendResponse: { _, _ in },
      sendChannelData: { _, _ in }, data: "{}")
    Task { await room.connect(args, invoke: invoke) }
    while room.snapshot().callId != callId { await Task.yield() }
  }

  func testCallKitNeedsAKnownStorefrontButNotANamedOne() {
    let fresh = CallKitController()
    fresh.refreshRegion()
    XCTAssertFalse(fresh.isCallKitAvailable)
    fresh.updateStorefront(nil)
    XCTAssertTrue(fresh.isCallKitAvailable)
    fresh.updateStorefront("CHN")
    XCTAssertFalse(fresh.isCallKitAvailable)
  }

  func testEverySystemMuteChangeIsReportedAndEchoesAreNot() throws {
    let uuid = UUID()
    controller.reportIncomingCall(uuid: uuid, callerName: "Caller")
    try systemMute(uuid, false)
    XCTAssertEqual(drainedMutes(), [])
    try systemMute(uuid, true)
    try systemMute(uuid, true)
    try systemMute(uuid, false)
    try systemMute(uuid, true)
    XCTAssertEqual(drainedMutes(), [true, false, true])
    XCTAssertTrue(controller.isMuted(callId: uuid.uuidString))
  }

  func testASystemMuteReachesTheRoom() async throws {
    try await startConnecting(callId: "call")
    let uuid = UUID()
    controller.answerCall(uuid: uuid, callId: "call")
    room.media.set(.microphone, true)
    try systemMute(uuid, true)
    XCTAssertFalse(room.media.requested.contains(.microphone))
    XCTAssertEqual(AudioManager.shared.mixer.micVolume, 0)
  }

  func testDecliningASecondCallKeepsTheAudioOfTheFirst() async throws {
    try await startConnecting(callId: "first")
    let second = UUID()
    controller.reportIncomingCall(uuid: second, callerName: "Caller")
    try AudioManager.shared.setEngineAvailability(.default)
    controller.provider(try provider(), perform: CXEndCallAction(call: second))
    XCTAssertTrue(AudioManager.shared.engineAvailability.isInputAvailable)
    XCTAssertTrue(AudioManager.shared.engineAvailability.isOutputAvailable)
    XCTAssertEqual(controller.drainPendingActions().map(\.uuid), [second.uuidString])
  }

  func testAResetSettlesCallsWaitingForCallKit() throws {
    var outcome: BridgeFailureCode??
    controller.startOutgoingCall(uuid: UUID(), callId: "call", callerName: "Room") {
      outcome = .some($0)
    }
    XCTAssertNil(outcome)
    controller.providerDidReset(try provider())
    XCTAssertEqual(outcome, .some(.unavailable))
    XCTAssertTrue(controller.drainPendingActions().isEmpty)
  }

  func testRepeatedResetsLeaveCallsToLiveKit() throws {
    while let provider = controller.provider { controller.providerDidReset(provider) }
    XCTAssertFalse(controller.isCallKitAvailable)
    XCTAssertTrue(AudioManager.shared.audioSession.isAutomaticConfigurationEnabled)
  }

  func testACallEndedByTheUserDoesNotRingAgain() throws {
    let uuid = UUID()
    controller.reportIncomingCall(uuid: uuid, callerName: "Caller")
    controller.provider(try provider(), perform: CXEndCallAction(call: uuid))
    XCTAssertFalse(controller.hasRegisteredCall())
    controller.reportIncomingCall(uuid: uuid, callerName: "Caller")
    XCTAssertFalse(controller.hasRegisteredCall())
  }

  func testAudioRoutesAreListedWithoutCallKit() {
    controller.updateStorefront("CHN")
    XCTAssertFalse(controller.isCallKitAvailable)
    XCTAssertTrue(controller.getAudioRoutes(callId: "call").contains { $0.id == "speaker" })
  }
}
