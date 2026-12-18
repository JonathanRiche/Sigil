import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

/// ScreenCaptureKit display capture, scaled by SCK to the stream size and
/// delivered as NV12 (video range, BT.709), ready for VideoToolbox. The
/// cursor is excluded: it is sent separately as CursorShape/CursorPos, as
/// Gliff does for mirrored outputs.
final class ScreenCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?
    private let sampleQueue = DispatchQueue(label: "capture.samples", qos: .userInteractive)
    private let onFrame: (CVPixelBuffer) -> Void
    private let onStop: (String) -> Void

    init(onFrame: @escaping (CVPixelBuffer) -> Void, onStop: @escaping (String) -> Void) {
        self.onFrame = onFrame
        self.onStop = onStop
    }

    static func configuration(width: UInt32, height: UInt32, fps: Int) -> SCStreamConfiguration {
        let c = SCStreamConfiguration()
        c.width = Int(width)
        c.height = Int(height)
        c.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        c.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        c.colorSpaceName = CGColorSpace.sRGB
        c.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        c.queueDepth = 6
        c.showsCursor = false
        c.capturesAudio = false
        return c
    }

    func start(displayID: CGDirectDisplayID, width: UInt32, height: UInt32, fps: Int) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw NSError(domain: "SigilHost", code: 1, userInfo: [NSLocalizedDescriptionKey: "display not shareable"])
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let s = SCStream(filter: filter, configuration: Self.configuration(width: width, height: height, fps: fps),
                         delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        try await s.startCapture()
        stream = s
    }

    func update(width: UInt32, height: UInt32, fps: Int) {
        stream?.updateConfiguration(Self.configuration(width: width, height: height, fps: fps)) { error in
            if let error { Log.info("capture reconfigure failed: \(error.localizedDescription)") }
        }
    }

    func stop() {
        let s = stream
        stream = nil
        s?.stopCapture { _ in }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, CMSampleBufferIsValid(sb),
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: raw) == .complete,
              let pb = CMSampleBufferGetImageBuffer(sb)
        else { return }
        onFrame(pb)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Log.info("capture stopped: \(error.localizedDescription)")
        onStop(error.localizedDescription)
    }
}
