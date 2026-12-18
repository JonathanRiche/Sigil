import AudioToolbox
import CoreMedia
import Darwin
import Foundation
import GliffProto
@preconcurrency import ScreenCaptureKit

/// Opus through AudioToolbox: 48 kHz stereo, one 10 ms frame (480 samples)
/// per packet, 128 kbit/s VBR. Apple's encoder produces CELT-only fullband
/// packets at this frame size (TOC config 30) and 3-byte packets for digital
/// silence, the same stream shape the Linux helper gets from libopus.
final class OpusEncoder {
    private var converter: AudioConverterRef
    private let feed = Feed()
    private var out = [UInt8](repeating: 0, count: 1500)

    private final class Feed {
        var pcm: UnsafeMutableRawPointer?
        var bytes = 0
        var given = true
    }

    init?(bitrate: UInt32 = 128_000) {
        var input = AudioStreamBasicDescription(
            mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32,
            mReserved: 0)
        var output = AudioStreamBasicDescription(
            mSampleRate: 48000, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(AudioWire.frameSamples), mBytesPerFrame: 0, mChannelsPerFrame: 2,
            mBitsPerChannel: 0, mReserved: 0)
        var c: AudioConverterRef?
        guard AudioConverterNew(&input, &output, &c) == noErr, let c else { return nil }
        converter = c
        var rate = bitrate
        AudioConverterSetProperty(c, kAudioConverterEncodeBitRate, UInt32(MemoryLayout<UInt32>.size), &rate)
        var actual = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioConverterGetProperty(c, kAudioConverterCurrentOutputStreamDescription, &size, &actual) == noErr,
              actual.mFramesPerPacket == UInt32(AudioWire.frameSamples)
        else {
            AudioConverterDispose(c)
            return nil
        }
    }

    deinit { AudioConverterDispose(converter) }

    /// One frame: 480 interleaved stereo float samples (960 values). Returns one Opus packet.
    func encode(_ frame: UnsafeBufferPointer<Float>) -> [UInt8]? {
        guard frame.count == AudioWire.frameSamples * 2, let base = frame.baseAddress else { return nil }
        feed.pcm = UnsafeMutableRawPointer(mutating: base)
        feed.bytes = frame.count * 4
        feed.given = false
        var packets: UInt32 = 1
        var desc = AudioStreamPacketDescription()
        let status: OSStatus = out.withUnsafeMutableBytes { ob in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(ob.count), mData: ob.baseAddress))
            return AudioConverterFillComplexBuffer(
                converter,
                { _, ioPackets, ioData, _, user in
                    let f = Unmanaged<Feed>.fromOpaque(user!).takeUnretainedValue()
                    if f.given {
                        ioPackets.pointee = 0
                        return OpusEncoder.noMoreInput
                    }
                    f.given = true
                    ioPackets.pointee = UInt32(AudioWire.frameSamples)
                    ioData.pointee.mNumberBuffers = 1
                    ioData.pointee.mBuffers.mData = f.pcm
                    ioData.pointee.mBuffers.mDataByteSize = UInt32(f.bytes)
                    ioData.pointee.mBuffers.mNumberChannels = 2
                    return noErr
                }, Unmanaged.passUnretained(feed).toOpaque(), &packets, &list, &desc)
        }
        feed.pcm = nil
        guard status == noErr || status == Self.noMoreInput, packets == 1,
              (1...AudioWire.maxPacket).contains(Int(desc.mDataByteSize))
        else { return nil }
        return Array(out[Int(desc.mStartOffset)..<Int(desc.mStartOffset) + Int(desc.mDataByteSize)])
    }

    static let noMoreInput: OSStatus = 0x6e6f_6461  // 'noda'
}

/// Interleaved stereo float samples from one ScreenCaptureKit audio buffer
/// (float or int16, planar or interleaved, mono or stereo).
enum PCM {
    static func interleavedStereo(_ sb: CMSampleBuffer) -> [Float]? {
        guard let fmt = CMSampleBufferGetFormatDescription(sb),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM
        else { return nil }
        var needed = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sb, bufferListSizeNeededOut: &needed, bufferListOut: nil, bufferListSize: 0, blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil)
        guard needed > 0 else { return nil }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: needed, alignment: 16)
        defer { raw.deallocate() }
        let list = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        var block: CMBlockBuffer?
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sb, bufferListSizeNeededOut: nil, bufferListOut: list, bufferListSize: needed, blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil, flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &block) == noErr
        else { return nil }
        let frames = CMSampleBufferGetNumSamples(sb)
        let buffers = UnsafeMutableAudioBufferListPointer(list)
        return convert(
            buffers: buffers.map { UnsafeRawBufferPointer(start: $0.mData, count: Int($0.mDataByteSize)) },
            frames: frames, channels: Int(asbd.mChannelsPerFrame),
            float: asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0 && asbd.mBitsPerChannel == 32,
            int16: asbd.mFormatFlags & kAudioFormatFlagIsFloat == 0 && asbd.mBitsPerChannel == 16,
            planar: asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0)
    }

    /// Pure conversion, separate for tests. Extra channels beyond two are ignored.
    static func convert(buffers: [UnsafeRawBufferPointer], frames: Int, channels: Int, float: Bool, int16: Bool,
                        planar: Bool) -> [Float]? {
        guard frames > 0, channels >= 1, float || int16, !buffers.isEmpty else { return nil }
        let width = float ? 4 : 2
        func sample(_ buf: UnsafeRawBufferPointer, _ index: Int) -> Float {
            guard (index + 1) * width <= buf.count, let base = buf.baseAddress else { return 0 }
            if float { return base.loadUnaligned(fromByteOffset: index * 4, as: Float.self) }
            return Float(base.loadUnaligned(fromByteOffset: index * 2, as: Int16.self)) / 32768
        }
        var out = [Float](repeating: 0, count: frames * 2)
        for i in 0..<frames {
            let l: Float, r: Float
            if planar {
                l = sample(buffers[0], i)
                r = channels > 1 && buffers.count > 1 ? sample(buffers[1], i) : l
            } else {
                l = sample(buffers[0], i * channels)
                r = channels > 1 ? sample(buffers[0], i * channels + 1) : l
            }
            out[2 * i] = l.isFinite ? max(-1, min(1, l)) : 0
            out[2 * i + 1] = r.isFinite ? max(-1, min(1, r)) : 0
        }
        return out
    }
}

/// One desktop-audio connection from gliff-server (`SIGIL-HOST 1 audio`):
/// captures what this Mac plays (ScreenCaptureKit; the speakers keep playing),
/// encodes 10 ms Opus frames and writes the Sigil helper stream to the socket.
///
/// Timing follows the Linux helper: frames are encoded as capture delivers
/// them; when capture delivers nothing (ScreenCaptureKit may go quiet while
/// nothing plays) silence frames keep the stream at 100 packets/s against the
/// host clock, so the sequence keeps counting desktop time. Output is
/// non-blocking behind `AudioOutQueue`; nothing written for 30 s, or EOF from
/// gliff-server (the client sent EOF), ends the connection.
final class AudioStreamer: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private static let lock = NSLock()
    private static var current: AudioStreamer?

    private let fd: Int32
    private let q = DispatchQueue(label: "audio", qos: .userInteractive)
    private var out = AudioOutQueue()
    private var head: [UInt8] = AudioWire.header
    private var stream: SCStream?
    private var encoder: OpusEncoder?
    private var fifo: [Float] = []
    private var sequence: UInt32 = 0
    private var streaming = false
    private var started = false
    private var anchor: TimeInterval = 0  // host time of sequence 0, from the latest captured audio
    private var lastCapture: TimeInterval = 0
    private var lastProgress: TimeInterval = 0
    private var timer: DispatchSourceTimer?
    private var reader: DispatchSourceRead?
    private var finished = false
    private var restarts: [TimeInterval] = []
    private var captured = 0
    private var silent = 0
    private static let silence = [Float](repeating: 0, count: AudioWire.frameSamples * 2)

    /// Capture quiet this long before silence fills in (longer than SCK's buffer period).
    static let quietBeforeFill = 0.06
    static let giveUp = 30.0

    init(fd: Int32) {
        self.fd = fd
    }

    private func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    func start() {
        Self.lock.lock()
        let previous = Self.current
        Self.current = self
        Self.lock.unlock()
        // One listener at a time: a reconnecting phone replaces its stale stream.
        previous?.stop(reason: "replaced by a new audio stream")

        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        // Small socket buffers keep what waits between here and sshd young (about
        // 0.25 s at most here); older audio is dropped by AudioOutQueue instead.
        var size: Int32 = 4096
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        Log.info("audio: start")
        q.async { [self] in
            lastProgress = now()
            flush()
            let r = DispatchSource.makeReadSource(fileDescriptor: fd, queue: q)
            r.setEventHandler { [weak self] in self?.readable() }
            let fd = self.fd
            r.setCancelHandler { Darwin.close(fd) }
            r.resume()
            reader = r
            let t = DispatchSource.makeTimerSource(flags: .strict, queue: q)
            t.schedule(deadline: .now() + 0.01, repeating: 0.01, leeway: .milliseconds(2))
            t.setEventHandler { [weak self] in self?.tick() }
            t.resume()
            timer = t
            guard let enc = OpusEncoder() else {
                fail(AudioWire.encoderFailed, "Opus encoder unavailable")
                return
            }
            encoder = enc
            guard Permissions.screenRecording else {
                fail(AudioWire.captureFailed, "Screen Recording permission is not granted")
                return
            }
            startCapture()
        }
    }

    private func startCapture() {
        Task { [weak self] in
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                let displays = content.displays
                guard let display = displays.first(where: { CGDisplayIsMain($0.displayID) != 0 }) ?? displays.first
                else { throw NSError(domain: "SigilHost", code: 2, userInfo: [NSLocalizedDescriptionKey: "no display to capture audio with"]) }
                guard let self else { return }
                let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
                let c = SCStreamConfiguration()
                c.capturesAudio = true
                c.sampleRate = AudioWire.sampleRate
                c.channelCount = AudioWire.channels
                c.excludesCurrentProcessAudio = true
                // Audio only; the smallest, slowest video ScreenCaptureKit allows.
                c.width = 2
                c.height = 2
                c.minimumFrameInterval = CMTime(value: 1, timescale: 1)
                c.queueDepth = 3
                c.showsCursor = false
                let s = SCStream(filter: filter, configuration: c, delegate: self)
                try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: self.q)
                try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.q)
                try await s.startCapture()
                self.q.async {
                    guard !self.finished else {
                        s.stopCapture { _ in }
                        return
                    }
                    self.stream = s
                    if !self.started {
                        self.started = true
                        let t = self.now()
                        self.anchor = t - Double(self.sequence) * 0.01
                        self.lastCapture = t
                    }
                    Log.info("audio: capture started")
                }
            } catch {
                self?.q.async { self?.captureFailed(error.localizedDescription) }
            }
        }
    }

    private func captureFailed(_ message: String) {
        guard !finished else { return }
        let t = now()
        restarts.removeAll { t - $0 > 60 }
        // A capture that never started is not retried (as on Linux); a running one is, 3 times a minute.
        if !started || restarts.count >= 3 {
            fail(AudioWire.captureFailed, "capture failed: \(message)")
            return
        }
        restarts.append(t)
        Log.info("audio: capture stopped (\(message)); restarting")
        stream = nil
        startCapture()
    }

    // MARK: SCStream

    func stream(_ s: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, !finished, CMSampleBufferIsValid(sb), let pcm = PCM.interleavedStereo(sb) else { return }
        lastCapture = now()
        fifo += pcm
        let frame = AudioWire.frameSamples * 2
        var offset = 0
        while fifo.count - offset >= frame {
            let packet = fifo.withUnsafeBufferPointer { encoder?.encode(UnsafeBufferPointer(rebasing: $0[offset..<offset + frame])) }
            offset += frame
            guard let packet else {
                fail(AudioWire.encoderFailed, "encoder failed")
                return
            }
            captured += 1
            emit(packet)
            anchor = lastCapture - Double(sequence) * 0.01
        }
        if offset > 0 { fifo.removeFirst(offset) }
    }

    func stream(_ s: SCStream, didStopWithError error: Error) {
        q.async { [weak self] in self?.captureFailed(error.localizedDescription) }
    }

    // MARK: output

    private func emit(_ packet: [UInt8]) {
        if !streaming {
            streaming = true
            out.status(AudioWire.streaming)
        }
        out.audio(sequence: sequence, packet: packet, gap: false)
        sequence &+= 1
        flush()
    }

    private func tick() {
        guard !finished else { return }
        let t = now()
        if started, t - lastCapture > Self.quietBeforeFill, let encoder {
            // Capture is quiet: keep 100 packets/s of silence, counting desktop time.
            fifo.removeAll()
            let due = Int((t - anchor) / 0.01)
            var n = 0
            while Int(sequence) < due - 1 && n < 50 {
                guard let packet = Self.silence.withUnsafeBufferPointer({ encoder.encode($0) }) else {
                    fail(AudioWire.encoderFailed, "encoder failed")
                    return
                }
                silent += 1
                emit(packet)
                n += 1
            }
            if n == 50 { anchor = t - Double(sequence) * 0.01 }  // after a host stall, do not burst
        }
        flush()
        if (!head.isEmpty || !out.isEmpty) && t - lastProgress > Self.giveUp {
            stop(reason: "client stopped reading for \(Int(Self.giveUp)) s")
        }
    }

    private func flush() {
        while !finished {
            if head.isEmpty {
                guard let record = out.take() else { lastProgress = now(); return }
                head = record
            }
            let n = head.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if n < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN { return }
                stop(reason: "socket closed")
                return
            }
            head.removeFirst(n)
            lastProgress = now()
        }
    }

    private func readable() {
        var buf = [UInt8](repeating: 0, count: 512)
        let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        if n == 0 || (n < 0 && errno != EAGAIN && errno != EINTR) {
            stop(reason: "client sent EOF")
        }
    }

    /// Terminal status (it replaces queued audio), a short chance to send it, then close.
    private func fail(_ code: UInt8, _ message: String) {
        guard !finished else { return }
        Log.info("audio: \(message)")
        out.finish(code)
        let deadline = now() + 2
        while (!head.isEmpty || !out.isEmpty) && now() < deadline && !finished {
            flush()
            if !head.isEmpty || !out.isEmpty {
                var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                _ = poll(&p, 1, 50)
            }
        }
        teardown(reason: message)
    }

    func stop(reason: String) {
        q.async { [self] in teardown(reason: reason) }
    }

    private func teardown(reason: String) {
        guard !finished else { return }
        finished = true
        timer?.cancel()
        timer = nil
        stream?.stopCapture { _ in }
        stream = nil
        // The read source owns the descriptor once it exists; it closes it when cancelled.
        if let r = reader { r.cancel() } else { Darwin.close(fd) }
        reader = nil
        Self.lock.lock()
        if Self.current === self { Self.current = nil }
        Self.lock.unlock()
        Log.info("audio: stop (\(reason)); \(captured) captured and \(silent) silence packets, \(out.dropped) dropped")
    }
}
