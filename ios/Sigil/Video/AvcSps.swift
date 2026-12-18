import Foundation

struct VideoError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

@inline(__always) func require(_ condition: Bool, _ message: @autoclosure () -> String) throws {
    if !condition { throw VideoError(message()) }
}

/// Bounded Annex B scan: validates every SPS and keeps the first SPS/PPS (AnnexB.kt).
/// Also returns the NAL units (without start codes) for AVCC conversion.
enum AnnexB {
    struct Parameters { var sps: [UInt8]?; var pps: [UInt8]?; var idr: Bool; var nals: [ArraySlice<UInt8>] }
    /// SPS/PPS are returned without a start code.
    static func parse(_ data: [UInt8], validateSps: ([UInt8]) throws -> Void = { _ in }) throws -> Parameters {
        try require(data.count <= 8 * 1024 * 1024, "Video access unit too large")
        var result = Parameters(sps: nil, pps: nil, idr: false, nals: [])
        var start = -1, prefix = 0, count = 0, parameterCount = 0, i = 0
        func nal(_ end: Int) throws {
            if start < 0 || end <= start + prefix { return }
            let body = data[(start + prefix)..<end]
            let type = Int(body.first! & 31)
            if type == 5 { result.idr = true }
            try require(type != 15, "AVC subset SPS is unsupported")
            if type == 7 || type == 8 {
                parameterCount += 1
                try require(parameterCount <= 16, "Too many AVC parameter sets")
                try require(body.count <= 65536, "AVC parameter set too large")
                let bytes = Array(body)
                if type == 7 { try validateSps(bytes); if result.sps == nil { result.sps = bytes } }
                else if result.pps == nil { result.pps = bytes }
            }
            result.nals.append(body)
        }
        while i + 3 < data.count {
            var n = 0
            if data[i] == 0 && data[i + 1] == 0 {
                if data[i + 2] == 1 { n = 3 } else if data[i + 2] == 0 && data[i + 3] == 1 { n = 4 }
            }
            if n > 0 {
                count += 1
                try require(count <= 4096, "Too many AVC NAL units")
                try nal(i); start = i; prefix = n; i += n
            } else { i += 1 }
        }
        try nal(data.count)
        return result
    }
}

/// Minimal bounded AVC SPS reader for progressive 8-bit 4:2:0 (AvcSps.kt). Input has no start code.
enum AvcSps {
    struct Info: Equatable { let profile, level, codedWidth, codedHeight, width, height, referenceFrames: Int }
    private struct Bits {
        let bytes: [UInt8]; var bit = 0
        mutating func read(_ n: Int) throws -> Int {
            try require(n >= 0 && n <= 24 && bit + n <= bytes.count * 8, "Truncated AVC SPS")
            var value = 0
            for _ in 0..<n { value = (value << 1) | Int((bytes[bit / 8] >> (7 - UInt8(bit % 8))) & 1); bit += 1 }
            return value
        }
        mutating func ue(_ max: Int) throws -> Int {
            var zeros = 0
            while try read(1) == 0 { zeros += 1; try require(zeros <= 16, "Oversized AVC SPS integer") }
            let value = (1 << zeros) - 1 + (try read(zeros))
            try require(value <= max, "AVC SPS value exceeds supported limit")
            return value
        }
        mutating func se(_ max: Int) throws -> Int { let code = try ue(max * 2); return code & 1 != 0 ? (code + 1) / 2 : -code / 2 }
    }
    static func parse(_ nal: [UInt8]) throws -> Info {
        try require((4...65536).contains(nal.count) && nal[0] & 31 == 7 && nal[0] & 128 == 0, "Invalid AVC SPS")
        var rbsp = [UInt8](); rbsp.reserveCapacity(nal.count)
        var zeros = 0, i = 1
        while i < nal.count {
            let value = nal[i]
            if zeros >= 2 && value == 3 {
                try require(i + 1 < nal.count && nal[i + 1] <= 3, "Invalid AVC SPS emulation prevention")
                zeros = 0; i += 1; continue
            }
            rbsp.append(value); zeros = value == 0 ? zeros + 1 : 0; i += 1
        }
        var b = Bits(bytes: rbsp)
        let profile = try b.read(8), constraints = try b.read(8), level = try b.read(8)
        try require(constraints & 3 == 0, "Invalid AVC SPS constraints")
        try require([66, 77, 88, 100].contains(profile), "Unsupported AVC profile")
        try require([10, 11, 12, 13, 20, 21, 22, 30, 31, 32, 40, 41, 42, 50, 51, 52].contains(level), "Unsupported AVC level")
        _ = try b.ue(31)
        if profile == 100 {
            try require(try b.ue(3) == 1, "Only AVC 4:2:0 is supported")
            try require(try b.ue(6) == 0 && (try b.ue(6)) == 0, "Only 8-bit AVC is supported")
            _ = try b.read(1)
            if try b.read(1) != 0 {
                for index in 0..<8 {
                    if try b.read(1) == 0 { continue }
                    var last = 8, next = 8
                    for _ in 0..<(index < 6 ? 16 : 64) {
                        if next != 0 { next = (last + (try b.se(128)) + 256) % 256 }
                        if next != 0 { last = next }
                    }
                }
            }
        }
        _ = try b.ue(12)
        switch try b.ue(2) {
        case 0: _ = try b.ue(12)
        case 1:
            _ = try b.read(1); _ = try b.se(32767); _ = try b.se(32767)
            for _ in 0..<(try b.ue(255)) { _ = try b.se(32767) }
        default: break
        }
        let references = try b.ue(16); _ = try b.read(1)
        let codedWidth = (try b.ue(255) + 1) * 16
        let mapHeight = try b.ue(255) + 1
        try require(try b.read(1) == 1, "Interlaced AVC is unsupported")
        let codedHeight = mapHeight * 16
        _ = try b.read(1)
        var cropLeft = 0, cropRight = 0, cropTop = 0, cropBottom = 0
        if try b.read(1) != 0 { cropLeft = try b.ue(2048); cropRight = try b.ue(2048); cropTop = try b.ue(2048); cropBottom = try b.ue(2048) }
        let width = codedWidth - 2 * (cropLeft + cropRight)
        let height = codedHeight - 2 * (cropTop + cropBottom)
        try require(width >= 2 && height >= 2 && codedWidth * codedHeight <= 3840 * 2160, "AVC SPS dimensions exceed limits")
        let frameMbs = (codedWidth / 16) * mapHeight
        let levelFrames = maxDpbMbs(level) / frameMbs
        var buffers = levelFrames >= 1 ? max(references, min(16, levelFrames)) : 16
        if try b.read(1) != 0 {
            if try b.read(1) != 0 && (try b.read(8)) == 255 { try require(try b.read(16) > 0 && (try b.read(16)) > 0, "Invalid AVC aspect ratio") }
            if try b.read(1) != 0 { _ = try b.read(1) }
            if try b.read(1) != 0 { _ = try b.read(3); _ = try b.read(1); if try b.read(1) != 0 { _ = try b.read(24) } }
            if try b.read(1) != 0 { _ = try b.ue(5); _ = try b.ue(5) }
            if try b.read(1) != 0 { for _ in 0..<4 { _ = try b.read(16) }; _ = try b.read(1) }
            func hrd() throws {
                let count = try b.ue(31) + 1; _ = try b.read(8)
                for _ in 0..<count { _ = try b.ue(65535); _ = try b.ue(65535); _ = try b.read(1) }
                _ = try b.read(20)
            }
            let nalHrd = try b.read(1) != 0; if nalHrd { try hrd() }
            let vclHrd = try b.read(1) != 0; if vclHrd { try hrd() }
            if nalHrd || vclHrd { _ = try b.read(1) }
            _ = try b.read(1)
            if try b.read(1) != 0 {
                _ = try b.read(1); for _ in 0..<4 { _ = try b.ue(16) }
                let reorder = try b.ue(16); buffers = try b.ue(16)
                try require(buffers >= references && reorder <= buffers, "Invalid AVC decoded-buffer limits")
            }
        }
        try require(codedWidth * codedHeight * (buffers + 4) * 3 / 2 <= 128 * 1024 * 1024, "AVC decoded-buffer budget exceeded")
        return Info(profile: profile, level: level, codedWidth: codedWidth, codedHeight: codedHeight, width: width, height: height, referenceFrames: references)
    }
    static func maxDpbMbs(_ level: Int) -> Int {
        switch level {
        case 10: 396; case 11: 900; case 12, 13, 20: 2376; case 21: 4752; case 22, 30: 8100; case 31: 18000; case 32: 20480
        case 40, 41: 32768; case 42: 34816; case 50: 110400; default: 184320
        }
    }
    static func validate(_ nal: [UInt8], width: Int, height: Int) throws -> Info {
        let info = try parse(nal)
        try require(info.width == width && info.height == height, "AVC SPS dimensions do not match stream configuration")
        return info
    }
}
