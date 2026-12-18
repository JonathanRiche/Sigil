import AVFoundation
import UIKit
import VideoToolbox

/// The video picture: an AVSampleBufferDisplayLayer showing decoded frames immediately.
final class VideoView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
    override init(frame: CGRect) {
        super.init(frame: frame)
        displayLayer.videoGravity = .resize
        backgroundColor = .black
        isUserInteractionEnabled = false
    }
    required init?(coder: NSCoder) { fatalError() }
}

/// Owned by the session worker. Annex B access units, H.264 4:2:0 only (AvcDecoder.kt).
///
/// VideoToolbox decodes asynchronously (real-time mode) and outputs in decode order (no temporal
/// processing, so no reorder wait; the stream has no B-frames). `frame` only admits the access
/// unit, so the worker can send the flow ACK at once, as Android does after codec admission,
/// instead of after a decode round trip. The output handler hands each picture to an
/// AVSampleBufferDisplayLayer marked "display immediately" (no timebase, no presentation
/// queue). A failed decode is reported through `takeFailure()`; the worker then requests a
/// keyframe. At most `maxPending` frames are in the decoder; beyond that the worker waits.
final class VideoDecoder {
    private let layer: AVSampleBufferDisplayLayer
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private var width = 0, height = 0
    private var sps: [UInt8]?, pps: [UInt8]?
    private var sequence: AvcSps.Info?
    private(set) var codecDescription = ""
    private let failure = Atomic(false)
    private let pending = Atomic(0)
    private static let maxPending = 3
    /// Called on a VideoToolbox thread for each picture handed to the layer: (generation, decode seconds).
    var onShown: ((Int, Double) -> Void)?
    var onFailed: (() -> Void)?

    init(layer: AVSampleBufferDisplayLayer) { self.layer = layer }

    func configure(width w: Int, height h: Int) throws {
        try require((2...StreamCeilings.maxSide).contains(w) && (2...StreamCeilings.maxSide).contains(h) && w * h <= StreamCeilings.maxPixels,
                    "Unsupported video dimensions")
        close()
        width = w; height = h; sps = nil; pps = nil; sequence = nil
        layer.flush()
    }

    /// A decode failure reported by the output handler since the last call.
    func takeFailure() -> Bool {
        if failure.get() { failure.set(false); return true }
        return false
    }

    /// Returns true when the frame was admitted to the decoder; false for a deliberate recovery
    /// discard (no decoder yet and not an IDR, or a rejected submission), after which a keyframe
    /// is requested. `generation` comes back through `onShown`.
    func frame(_ data: [UInt8], generation: Int = 0) throws -> Bool {
        let w = width, h = height
        var sequenceInfo = sequence
        let parameters = try AnnexB.parse(data) { nal in
            let parsed = try AvcSps.validate(nal, width: w, height: h)
            if let old = sequenceInfo {
                try require(parsed.profile == old.profile && parsed.level <= old.level, "AVC profile/level changed without decoder reset")
            } else { sequenceInfo = parsed }
        }
        sequence = sequenceInfo
        var parametersChanged = false
        if let s = parameters.sps, s != sps { sps = s; parametersChanged = true }
        if let p = parameters.pps, p != pps { pps = p; parametersChanged = true }
        if session == nil || parametersChanged {
            // A decoder starts (or changes parameter sets) only on an IDR carrying them.
            guard let s = sps, let p = pps, parameters.idr else { return false }
            try makeSession(sps: s, pps: p)
        }
        return try decode(parameters, generation: generation)
    }

    private func makeSession(sps: [UInt8], pps: [UInt8]) throws {
        var description: CMFormatDescription?
        let status = sps.withUnsafeBufferPointer { s in
            pps.withUnsafeBufferPointer { p in
                let pointers = [s.baseAddress!, p.baseAddress!]
                let sizes = [s.count, p.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: 2,
                    parameterSetPointers: pointers, parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &description)
            }
        }
        try require(status == noErr && description != nil, "Invalid H.264 parameter sets (\(status))")
        if let existing = session, VTDecompressionSessionCanAcceptFormatDescription(existing, formatDescription: description!) {
            format = description; return
        }
        invalidateSession()
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
        ]
        var created: VTDecompressionSession?
        let result = VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: description!, decoderSpecification: nil,
            imageBufferAttributes: attributes as CFDictionary, outputCallback: nil, decompressionSessionOut: &created)
        try require(result == noErr && created != nil, "No H.264 decoder supports this stream (\(result))")
        VTSessionSetProperty(created!, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        session = created; format = description
        if let info = sequence { codecDescription = "VideoToolbox,profile=\(info.profile),level=\(info.level)" }
    }

    private func decode(_ parameters: AnnexB.Parameters, generation: Int) throws -> Bool {
        guard let session, let format else { return false }
        // AVCC: 4-byte big-endian lengths; parameter sets travel in the format description, and
        // access-unit delimiters are dropped.
        var avcc = [UInt8](); avcc.reserveCapacity(parameters.nals.reduce(0) { $0 + $1.count + 4 })
        for nal in parameters.nals {
            let type = nal.first! & 31
            if type == 7 || type == 8 || type == 9 { continue }
            let n = UInt32(nal.count)
            avcc.append(contentsOf: [UInt8(n >> 24), UInt8((n >> 16) & 255), UInt8((n >> 8) & 255), UInt8(n & 255)])
            avcc.append(contentsOf: nal)
        }
        if avcc.isEmpty { return true }
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: avcc.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0, dataLength: avcc.count, flags: 0, blockBufferOut: &block)
        try require(status == noErr && block != nil, "Video buffer allocation failed")
        status = avcc.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block!, offsetIntoDestination: 0, dataLength: avcc.count) }
        try require(status == noErr, "Video buffer copy failed")
        var sample: CMSampleBuffer?
        var size = avcc.count
        status = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1,
            sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        try require(status == noErr && sample != nil, "Video sample creation failed")
        // Bounded admission: never more than a few frames inside VideoToolbox.
        if pending.get() >= Self.maxPending { VTDecompressionSessionWaitForAsynchronousFrames(session) }
        var info = VTDecodeInfoFlags()
        let submitted = CACurrentMediaTime()
        pending.update { $0 + 1 }
        let result = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample!, flags: [._EnableAsynchronousDecompression],
                                                       infoFlagsOut: &info) { [weak self] status, flags, image, _, _ in
            guard let self else { return }
            self.pending.update { $0 - 1 }
            if status == noErr, let image {
                self.show(image)
                self.onShown?(generation, CACurrentMediaTime() - submitted)
            } else if !flags.contains(.frameDropped) || status != noErr {
                self.failure.set(true)
                self.onFailed?()
            }
        }
        if result != noErr {
            // The handler is not called for a rejected submission.
            pending.update { $0 - 1 }
            if result == kVTInvalidSessionErr { invalidateSession() }
            return false
        }
        return true
    }

    private func show(_ image: CVImageBuffer) {
        var description: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image, formatDescriptionOut: &description) == noErr,
              let description else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image, formatDescription: description,
              sampleTiming: &timing, sampleBufferOut: &sample) == noErr, let sample else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(attachments) > 0 {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        if layer.status == .failed { layer.flush() }
        if #available(iOS 14.0, *), layer.requiresFlushToResumeDecoding { layer.flush() }
        layer.enqueue(sample)
    }

    private func invalidateSession() {
        if let session {
            VTDecompressionSessionWaitForAsynchronousFrames(session)
            VTDecompressionSessionInvalidate(session)
        }
        session = nil; format = nil; pending.set(0)
    }

    func close() { invalidateSession() }
}
