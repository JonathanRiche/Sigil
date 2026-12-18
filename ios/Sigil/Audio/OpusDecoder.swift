import AVFoundation

/// One Opus stream (48 kHz stereo, 10 ms packets) decoded by the system codec
/// (AVAudioConverter with kAudioFormatOpus) to standard Float32 PCM.
final class OpusDecoder {
    static let rate = 48_000.0, frame: AVAudioFrameCount = 480, maxPacket = 1275
    let pcm: AVAudioFormat
    private let opus: AVAudioFormat
    private let converter: AVAudioConverter

    init?() {
        var description = AudioStreamBasicDescription(mSampleRate: Self.rate, mFormatID: kAudioFormatOpus, mFormatFlags: 0,
                                                      mBytesPerPacket: 0, mFramesPerPacket: Self.frame, mBytesPerFrame: 0,
                                                      mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
        guard let opus = AVAudioFormat(streamDescription: &description),
              let pcm = AVAudioFormat(standardFormatWithSampleRate: Self.rate, channels: 2),
              let converter = AVAudioConverter(from: opus, to: pcm) else { return nil }
        self.opus = opus; self.pcm = pcm; self.converter = converter
    }

    func reset() { converter.reset() }

    /// One packet to PCM, or nil when the codec rejects it.
    func decode(_ packet: Data) -> AVAudioPCMBuffer? {
        guard !packet.isEmpty, packet.count <= Self.maxPacket else { return nil }
        let compressed = AVAudioCompressedBuffer(format: opus, packetCapacity: 1, maximumPacketSize: Self.maxPacket)
        packet.withUnsafeBytes { raw in compressed.data.copyMemory(from: raw.baseAddress!, byteCount: raw.count) }
        compressed.byteLength = UInt32(packet.count)
        compressed.packetCount = 1
        compressed.packetDescriptions?[0] = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0,
                                                                          mDataByteSize: UInt32(packet.count))
        guard let out = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: Self.frame * 2) else { return nil }
        var given = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, outStatus in
            if given { outStatus.pointee = .noDataNow; return nil }
            given = true
            outStatus.pointee = .haveData
            return compressed
        }
        guard status != .error, error == nil, out.frameLength > 0 else { return nil }
        return out
    }
}

/// One core audio packet: `[sequence u32 LE][flags u8][one Opus packet]`.
struct AudioPacket {
    static let header = 5, maxOpus = 1275, discontinuity: UInt8 = 1, restart: UInt8 = 2
    let sequence: UInt32
    let flags: UInt8
    let opus: Data
    static func parse(_ data: Data) -> AudioPacket? {
        guard data.count > header, data.count <= header + maxOpus else { return nil }
        let b = [UInt8](data.prefix(header))
        let sequence = UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24
        return AudioPacket(sequence: sequence, flags: b[4], opus: Data(data.dropFirst(header)))
    }
}
