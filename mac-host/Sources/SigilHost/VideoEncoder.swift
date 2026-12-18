import CoreMedia
import CoreVideo
import Foundation
import GliffProto
import VideoToolbox

struct EncodedFrame {
    let annexB: [UInt8]
    let keyframe: Bool
    let ptsUs: UInt64
}

/// Hardware H.264 (VideoToolbox) in low-latency real-time mode: no B-frames,
/// 4:2:0 8-bit, Constrained High (profile_idc 100), SPS/PPS in-band on every
/// keyframe, Annex B output, as Sigil's MediaCodec path expects.
final class VideoEncoder {
    let width: UInt32
    let height: UInt32
    private var session: VTCompressionSession?
    private let start = CMClockGetTime(CMClockGetHostTimeClock())
    private(set) var lowLatency = false

    init?(width: UInt32, height: UInt32, fps: Int, bitrate: Int) {
        self.width = width
        self.height = height
        for useLowLatency in [true, false] {
            var spec: [CFString: Any] = [:]
            if useLowLatency { spec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = kCFBooleanTrue }
            var s: VTCompressionSession?
            let status = VTCompressionSessionCreate(
                allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264,
                encoderSpecification: spec as CFDictionary, imageBufferAttributes: nil,
                compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &s)
            guard status == noErr, let s else {
                Log.info("VTCompressionSessionCreate(lowLatency=\(useLowLatency)) failed: \(status)")
                continue
            }
            let profile = useLowLatency ? kVTProfileLevel_H264_ConstrainedHigh_AutoLevel : kVTProfileLevel_H264_High_AutoLevel
            let props: [(CFString, Any)] = [
                (kVTCompressionPropertyKey_RealTime, kCFBooleanTrue!),
                (kVTCompressionPropertyKey_ProfileLevel, profile),
                (kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse!),
                (kVTCompressionPropertyKey_ExpectedFrameRate, fps as CFNumber),
                (kVTCompressionPropertyKey_AverageBitRate, bitrate as CFNumber),
                (kVTCompressionPropertyKey_MaxKeyFrameInterval, 0x7fff_ffff as CFNumber),
                (kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2),
                (kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2),
                (kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2),
            ]
            for (k, v) in props {
                let st = VTSessionSetProperty(s, key: k, value: v as CFTypeRef)
                if st != noErr { Log.info("VT property \(k) failed: \(st)") }
            }
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanTrue)
            VTCompressionSessionPrepareToEncodeFrames(s)
            session = s
            lowLatency = useLowLatency
            setBitrate(bitrate)
            Log.info("encoder \(width)x\(height) lowLatency=\(useLowLatency) bitrate=\(bitrate)")
            return
        }
        return nil
    }

    deinit { invalidate() }

    func invalidate() {
        if let s = session {
            VTCompressionSessionInvalidate(s)
            session = nil
        }
    }

    func setBitrate(_ bps: Int) {
        guard let s = session else { return }
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: bps as CFNumber)
        // Bytes per second, over one second; bounds bursts on the link.
        let limits = [Double(bps) / 8 * 1.5, 1.0] as CFArray
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_DataRateLimits, value: limits)
    }

    /// Encode asynchronously; `done` runs on a VideoToolbox thread with nil
    /// when the frame was dropped or failed.
    func encode(_ pb: CVPixelBuffer, forceKeyframe: Bool, done: @escaping (EncodedFrame?) -> Void) -> Bool {
        guard let s = session else { return false }
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        let props: CFDictionary? =
            forceKeyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue!] as CFDictionary : nil
        let startTime = start
        let status = VTCompressionSessionEncodeFrame(
            s, imageBuffer: pb, presentationTimeStamp: now, duration: .invalid, frameProperties: props,
            infoFlagsOut: nil
        ) { status, flags, sb in
            guard status == noErr, !flags.contains(.frameDropped), let sb, let frame = VideoEncoder.convert(sb, startTime)
            else {
                if status != noErr { Log.info("encode failed: \(status)") }
                done(nil)
                return
            }
            done(frame)
        }
        if status != noErr {
            Log.info("VTCompressionSessionEncodeFrame failed: \(status)")
            return false
        }
        return true
    }

    static func convert(_ sb: CMSampleBuffer, _ start: CMTime) -> EncodedFrame? {
        guard let block = CMSampleBufferGetDataBuffer(sb) else { return nil }
        var keyframe = true
        if let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]],
           let first = atts.first, let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            keyframe = !notSync
        }
        var parameterSets: [[UInt8]] = []
        var nalLength: Int32 = 4
        if let fmt = CMSampleBufferGetFormatDescription(sb) {
            var count = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                fmt, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                parameterSetCountOut: &count, nalUnitHeaderLengthOut: &nalLength)
            if keyframe {
                for i in 0..<count {
                    var ptr: UnsafePointer<UInt8>?
                    var size = 0
                    if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                        fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size,
                        parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let ptr {
                        parameterSets.append(Array(UnsafeBufferPointer(start: ptr, count: size)))
                    }
                }
            }
        }
        let length = CMBlockBufferGetDataLength(block)
        var data = [UInt8](repeating: 0, count: length)
        guard CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: &data) == noErr,
              let annexB = AnnexB.fromAVCC(data, nalLengthSize: Int(nalLength), parameterSets: parameterSets),
              !annexB.isEmpty
        else { return nil }
        let pts = CMSampleBufferGetPresentationTimeStamp(sb)
        let us = max(0, CMTimeGetSeconds(CMTimeSubtract(pts, start)) * 1_000_000)
        return EncodedFrame(annexB: annexB, keyframe: keyframe, ptsUs: UInt64(us))
    }
}
