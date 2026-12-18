// Pure helpers for the video path, kept here so they can be unit tested.
import Foundation

public enum AnnexB {
    static let startCode: [UInt8] = [0, 0, 0, 1]

    /// Convert length-prefixed (AVCC) NAL units to Annex B with 4-byte start
    /// codes, optionally preceded by parameter sets (SPS, PPS) for keyframes.
    /// Returns nil if a length runs past the buffer.
    public static func fromAVCC(_ data: UnsafeRawBufferPointer, nalLengthSize: Int = 4,
                                parameterSets: [[UInt8]] = []) -> [UInt8]? {
        var out: [UInt8] = []
        out.reserveCapacity(data.count + 64 + parameterSets.reduce(0) { $0 + $1.count + 4 })
        for ps in parameterSets {
            out += startCode
            out += ps
        }
        var i = 0
        while i < data.count {
            guard i + nalLengthSize <= data.count else { return nil }
            var len = 0
            for k in 0..<nalLengthSize { len = (len << 8) | Int(data[i + k]) }
            i += nalLengthSize
            guard len > 0, i + len <= data.count else { return len == 0 ? out : nil }
            let nalType = data[i] & 0x1f
            // Parameter sets are written once, from the format description.
            if !(parameterSets.count > 0 && (nalType == 7 || nalType == 8)) {
                out += startCode
                out += UnsafeRawBufferPointer(rebasing: data[i..<i + len])
            }
            i += len
        }
        return out
    }

    public static func fromAVCC(_ data: [UInt8], nalLengthSize: Int = 4, parameterSets: [[UInt8]] = []) -> [UInt8]? {
        data.withUnsafeBytes { fromAVCC($0, nalLengthSize: nalLengthSize, parameterSets: parameterSets) }
    }

    /// NAL unit types in an Annex B buffer (4- or 3-byte start codes).
    public static func nalTypes(_ data: [UInt8]) -> [UInt8] {
        var types: [UInt8] = []
        var i = 0
        while i + 3 < data.count {
            if data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1 {
                types.append(data[i + 3] & 0x1f)
                i += 3
            } else {
                i += 1
            }
        }
        return types
    }
}

public enum StreamGeometry {
    /// Gliff's fit_mirror: scale the output down to fit the client's window
    /// (never up), even sides, within the encoder and pixel limits.
    public static func fit(outputWidth: UInt32, outputHeight: UInt32, boxWidth: UInt32, boxHeight: UInt32,
                           maxSide: UInt32 = 4096, maxPixels: UInt64 = 3840 * 2160) -> (UInt32, UInt32) {
        let ow = Double(max(outputWidth, 2)), oh = Double(max(outputHeight, 2))
        var f = min(Double(boxWidth) / ow, Double(boxHeight) / oh, 1.0)
        f = min(f, Double(maxSide) / ow, Double(maxSide) / oh)
        let pixels = ow * oh * f * f
        if pixels > Double(maxPixels) { f *= (Double(maxPixels) / pixels).squareRoot() }
        var w = UInt32(max((ow * f).rounded(.down), 2)) & ~1
        var h = UInt32(max((oh * f).rounded(.down), 2)) & ~1
        w = max(w, 2)
        h = max(h, 2)
        return (w, h)
    }

    /// The effective scale x1000 the client divides stream pixels by to reach
    /// logical (point) coordinates: output scale times any downscale.
    public static func scaleMilli(outputScale: Double, outputWidth: UInt32, streamWidth: UInt32) -> UInt32 {
        let s = outputScale * Double(streamWidth) / Double(max(outputWidth, 1))
        return UInt32(max(1, min(16000, (s * 1000).rounded())))
    }
}
