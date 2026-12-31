import CoreVideo
import LiveKit
import Tauri
import XCTest

@testable import tauri_plugin_livekit_mobile

private final class Publication: @unchecked Sendable {
  var isPublished = true
}

private final class FrameRecorder: NSObject, VideoRenderer, @unchecked Sendable {
  private let lock = NSLock()
  private var received: [VideoFrame] = []

  var frames: [VideoFrame] { lock.withLock { received } }

  @MainActor var isAdaptiveStreamEnabled: Bool { false }
  @MainActor var adaptiveStreamSize: CGSize { .zero }

  func render(frame: VideoFrame) {
    lock.withLock { received.append(frame) }
  }
}

final class EncryptionGateTests: XCTestCase {
  private func report(_ state: E2EEState, of publication: Publication, to gate: EncryptionGate) {
    gate.update(state) { [weak publication] in publication?.isPublished ?? false }
  }

  func testOnlyAnEncryptedFrameOpensTheGate() {
    let gate = EncryptionGate()
    let publication = Publication()
    let unproven: [E2EEState] = [.new, .missing_key, .encryption_failed, .internal_error]
    for state in unproven {
      report(state, of: publication, to: gate)
      XCTAssertFalse(gate.isOpen, "\(state.toString())")
    }
    report(.ok, of: publication, to: gate)
    XCTAssertTrue(gate.isOpen)
    report(.missing_key, of: publication, to: gate)
    XCTAssertTrue(gate.isOpen)
  }

  func testGateClosesWithItsPublication() {
    let gate = EncryptionGate()
    let publication = Publication()
    report(.ok, of: publication, to: gate)
    publication.isPublished = false
    XCTAssertFalse(gate.isOpen)

    var released: Publication? = Publication()
    report(.ok, of: released!, to: gate)
    XCTAssertTrue(gate.isOpen)
    released = nil
    XCTAssertFalse(gate.isOpen)
  }

  func testLateReportFromAnOldPublicationChangesNothing() {
    let gate = EncryptionGate()
    let old = Publication()
    let current = Publication()
    report(.ok, of: old, to: gate)
    old.isPublished = false
    report(.ok, of: old, to: gate)
    XCTAssertFalse(gate.isOpen)

    report(.ok, of: current, to: gate)
    report(.ok, of: old, to: gate)
    XCTAssertTrue(gate.isOpen)
  }

  func testMicrophoneStaysSilentUntilItsGateOpens() {
    let processor = MicrophoneGainProcessor()
    XCTAssertFalse(processor.isNeeded)
    XCTAssertEqual(processor.appliedGain, 1)

    let gate = EncryptionGate()
    let publication = Publication()
    processor.gate = gate
    XCTAssertTrue(processor.isNeeded)
    XCTAssertEqual(processor.appliedGain, 0)
    processor.gain = 2
    XCTAssertEqual(processor.appliedGain, 0)

    report(.ok, of: publication, to: gate)
    XCTAssertEqual(processor.appliedGain, 2)
    publication.isPublished = false
    XCTAssertEqual(processor.appliedGain, 0)
  }

  @MainActor
  func testOnlyEncryptedCallsGateTheMicrophone() async throws {
    let room = RoomController()
    try await connect(room, encryptionKeys: #"[{"identity":"me","keyIndex":0,"key":"AQID"}]"#)
    let processor = try XCTUnwrap(
      AudioManager.shared.capturePostProcessingDelegate as? MicrophoneGainProcessor)
    XCTAssertEqual(processor.appliedGain, 0)

    try await connect(room, encryptionKeys: "[]")
    XCTAssertNil(AudioManager.shared.capturePostProcessingDelegate)
  }

  @MainActor
  private func connect(_ room: RoomController, encryptionKeys: String) async throws {
    let args = try JSONDecoder().decode(
      ConnectArgs.self,
      from: Data(
        #"""
        {"callId":"call-1","url":"ws://127.0.0.1:9","token":"t","microphoneEnabled":false,
         "encryptionKeys":\#(encryptionKeys)}
        """#.utf8))
    await room.connect(
      args,
      invoke: Invoke(
        command: "connect", callback: 1, error: 2, sendResponse: { _, _ in },
        sendChannelData: { _, _ in }, data: "{}"))
  }

  func testCapturedVideoIsBlackUntilItsGateOpens() async throws {
    let track = await LocalVideoTrack.createBufferTrack()
    let capturer = try XCTUnwrap(track.capturer as? BufferCapturer)
    EncryptedVideoProcessor.attach(to: capturer)
    let recorder = FrameRecorder()
    track.add(videoRenderer: recorder)

    let source = try pixelBuffer(width: 64, height: 32, luma: 200)
    let blank = try await capture(source, by: capturer, into: recorder)
    XCTAssertEqual(capturer.dimensions, Dimensions(width: 32, height: 64))
    XCTAssertEqual(blank.dimensions, Dimensions(width: 64, height: 32))
    XCTAssertEqual(blank.rotation, ._90)
    let planes = try XCTUnwrap(blank.toI420())
    planes.withUnsafePlanes { planes in
      for row in 0..<Int(planes.height) {
        for column in 0..<Int(planes.width) {
          XCTAssertEqual(planes.dataY[row * Int(planes.strideY) + column], 0)
        }
      }
      for row in 0..<Int(planes.chromaHeight) {
        for column in 0..<Int(planes.chromaWidth) {
          XCTAssertEqual(planes.dataU[row * Int(planes.strideU) + column], 128)
          XCTAssertEqual(planes.dataV[row * Int(planes.strideV) + column], 128)
        }
      }
    }

    let publication = Publication()
    let processor = try XCTUnwrap(capturer.processor as? EncryptedVideoProcessor)
    report(.ok, of: publication, to: processor.gate)
    let clear = try await capture(source, by: capturer, into: recorder)
    XCTAssertTrue(clear.toCVPixelBuffer() === source)
  }

  private func capture(
    _ buffer: CVPixelBuffer, by capturer: BufferCapturer, into recorder: FrameRecorder
  ) async throws -> VideoFrame {
    let count = recorder.frames.count
    capturer.capture(buffer, rotation: ._90)
    for _ in 0..<200 where recorder.frames.count == count {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    return try XCTUnwrap(recorder.frames.dropFirst(count).first)
  }

  private func pixelBuffer(width: Int, height: Int, luma: Int32) throws -> CVPixelBuffer {
    var created: CVPixelBuffer?
    CVPixelBufferCreate(
      nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, nil, &created)
    let buffer = try XCTUnwrap(created)
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    for plane in 0..<2 {
      memset(
        CVPixelBufferGetBaseAddressOfPlane(buffer, plane), luma,
        CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
          * CVPixelBufferGetHeightOfPlane(buffer, plane))
    }
    return buffer
  }
}
