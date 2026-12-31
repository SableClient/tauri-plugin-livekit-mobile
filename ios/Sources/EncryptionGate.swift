import CoreVideo
import Foundation
import LiveKit
import ObjectiveC

final class EncryptionGate: @unchecked Sendable {
  private let lock = NSLock()
  private var isPublished: @Sendable () -> Bool = { false }

  var isOpen: Bool { lock.withLock { isPublished }() }

  func update(_ state: E2EEState, isPublished: @escaping @Sendable () -> Bool) {
    guard state == .ok, isPublished() else { return }
    lock.withLock { self.isPublished = isPublished }
  }
}

final class EncryptedVideoProcessor: NSObject, VideoProcessor, @unchecked Sendable {
  let gate = EncryptionGate()

  private static let owner = UnsafeRawPointer(
    UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1))

  static func attach(to capturer: VideoCapturer) {
    let processor = EncryptedVideoProcessor()
    objc_setAssociatedObject(capturer, owner, processor, .OBJC_ASSOCIATION_RETAIN)
    capturer.processor = processor
  }

  func process(frame: VideoFrame) -> VideoFrame? {
    guard !gate.isOpen else { return frame }
    return Self.blackBuffer(frame.dimensions).map {
      VideoFrame(
        dimensions: frame.dimensions, rotation: frame.rotation, timeStampNs: frame.timeStampNs,
        buffer: CVPixelVideoBuffer(pixelBuffer: $0))
    }
  }

  private static func blackBuffer(_ dimensions: Dimensions) -> CVPixelBuffer? {
    var created: CVPixelBuffer?
    CVPixelBufferCreate(
      nil, Int(dimensions.width), Int(dimensions.height),
      kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
      [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &created)
    guard let buffer = created, CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess
    else { return nil }
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    for (plane, value) in [Int32(0), 128].enumerated() {
      guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else { return nil }
      memset(
        base, value,
        CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
          * CVPixelBufferGetHeightOfPlane(buffer, plane))
    }
    return buffer
  }
}
