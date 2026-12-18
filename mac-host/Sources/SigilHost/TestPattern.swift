import CoreVideo
import Foundation

/// Synthetic NV12 frames (moving bar over a gradient) used in place of screen
/// capture for end-to-end protocol/encoder tests without Screen Recording
/// permission. Only reachable with `--output sigil-test-pattern` when the app
/// was started with SIGIL_ENABLE_TEST_PATTERN=1 in its environment, or for
/// every mirror session (including `--output auto`) with =auto, so an
/// unmodified Sigil client can be tested.
final class TestPattern {
    static let outputName = "sigil-test-pattern"
    private static let mode = ProcessInfo.processInfo.environment["SIGIL_ENABLE_TEST_PATTERN"]
    static var enabled: Bool { mode == "1" || mode == "auto" }
    static func applies(to output: String?) -> Bool {
        (mode == "1" && output == outputName) || mode == "auto"
    }

    private let queue = DispatchQueue(label: "testpattern")
    private var timer: DispatchSourceTimer?
    private var pool: CVPixelBufferPool?
    private var width: Int
    private var height: Int
    private var n = 0
    private let onFrame: (CVPixelBuffer) -> Void

    init(width: UInt32, height: UInt32, onFrame: @escaping (CVPixelBuffer) -> Void) {
        self.width = Int(width)
        self.height = Int(height)
        self.onFrame = onFrame
    }

    func start(fps: Int) {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: 1.0 / Double(fps))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    func update(width: UInt32, height: UInt32) {
        queue.async {
            self.width = Int(width)
            self.height = Int(height)
            self.pool = nil
        }
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    private func tick() {
        if pool == nil {
            let attrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            ]
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
        }
        guard let pool else { return }
        var pb: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb) == kCVReturnSuccess, let pb else { return }
        CVPixelBufferLockBaseAddress(pb, [])
        let yp = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
        let ys = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let cp = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!.assumingMemoryBound(to: UInt8.self)
        let cs = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
        let bar = (n * 8) % max(width, 1)
        for y in 0..<height {
            let row = yp + y * ys
            for x in 0..<width {
                row[x] = (x >= bar && x < bar + 64) ? 235 : UInt8(16 + (x * 200 / width + y * 19 / height) % 220)
            }
        }
        for y in 0..<(height / 2) {
            let row = cp + y * cs
            for x in 0..<(width / 2) {
                row[2 * x] = UInt8(64 + (y * 128 / max(height / 2, 1)))
                row[2 * x + 1] = UInt8(64 + (x * 128 / max(width / 2, 1)))
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        n += 1
        onFrame(pb)
    }
}
