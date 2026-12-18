import AppKit
import CoreVideo
import Darwin
import Foundation
import GliffProto

/// One Gliff protocol v1 session on a connection relayed by gliff-server.
///
/// Sequence (pinned server session.rs): read Hello; send HelloAck, Ping and
/// StreamConfig; then stream video while serving input, acks, keyframe
/// requests, resizes, pings, cursor and clipboard. Frames are encoded only
/// when the link has room (bytes and frames in flight, measured by the
/// client's FrameAcks); a newer capture replaces a waiting one.
final class Session {
    private let fd: Int32
    private let request: (output: String?, headless: Bool)
    private let q = DispatchQueue(label: "session", qos: .userInteractive)
    private let wq = DispatchQueue(label: "session.write", qos: .userInteractive)
    private let started = Date()
    private var closed = false  // guarded by q
    private let closeLock = NSLock()
    private var closing = false

    // Stream state (q)
    private var display: DisplayInfo?
    private var caps: ClientCaps?
    private var capture: ScreenCapture?
    private var testSource: TestPattern?
    private var encoder: VideoEncoder?
    private var generation = 0
    private var stream: (w: UInt32, h: UInt32) = (0, 0)
    private var clientBox: (w: UInt32, h: UInt32) = (0, 0)
    private var streaming = false
    private var pending: CVPixelBuffer?
    private var lastBuffer: CVPixelBuffer?
    private var encoding = false
    private var videoInWriter = 0
    private var wantKeyframe = true
    private var frameId: UInt64 = 0
    private var inflight: [(id: UInt64, bytes: Int, sent: TimeInterval)] = []
    private var inflightBytes = 0
    private var nextSendAt: TimeInterval = 0
    private var refinesLeft = 0
    private var refineAt: TimeInterval = 0
    private var timer: DispatchSourceTimer?
    private var timerDeadline: TimeInterval = .infinity
    private let fps = 60

    // Rate control (q)
    private var bitrate = 8_000_000
    private var minBitrate = 300_000
    private var maxBitrate = 20_000_000
    private var throttled = false
    private var sentInPeriod = 0
    private var srtt: Double = 0
    private var minRtt: Double = .infinity
    private var lastRateChange: TimeInterval = 0

    // Input (reader thread -> injector queue)
    private let injectorLock = NSLock()
    private var _injector: InputInjector?
    private var injector: InputInjector? {
        get { injectorLock.lock(); defer { injectorLock.unlock() }; return _injector }
        set { injectorLock.lock(); _injector = newValue; injectorLock.unlock() }
    }
    private var fdClosed = false  // wq only

    // Cursor/clipboard (q)
    private(set) var cursorScaleKey: Int?
    private var cursorShapeId: UInt32 = 0
    private var cursorPosQueued = false
    private var offerSerial: UInt32 = 0
    private var clipboardRequestId: UInt32 = 0
    private var incomingClip: (id: UInt32, data: [UInt8])?

    init(fd: Int32, output: String?, headless: Bool) {
        self.fd = fd
        self.request = (output, headless)
    }

    private func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    func start() {
        Hub.shared.add(self)
        Log.info("session start output=\(request.output ?? "auto") headless=\(request.headless)")
        let t = Thread { [weak self] in self?.readLoop() }
        t.name = "session.read"
        t.qualityOfService = .userInteractive
        t.start()
    }

    // MARK: - writing

    private func writeAll(_ bytes: [UInt8]) -> Bool {
        bytes.withUnsafeBytes { p in
            var off = 0
            while off < p.count {
                let n = Darwin.write(fd, p.baseAddress! + off, p.count - off)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                off += n
            }
            return true
        }
    }

    /// Queue a message; `completion` runs on q after it is written.
    private func send(_ msg: ServerMessage, payload: [UInt8] = [], completion: (() -> Void)? = nil) {
        let head = frameHeaderAndBody(body: msg.body, payloadLength: payload.count)
        wq.async { [self] in
            guard !fdClosed else { return }
            let ok = writeAll(head) && (payload.isEmpty || writeAll(payload))
            if !ok { close(reason: "write failed (client gone)") }
            if let completion { q.async(execute: completion) }
        }
    }

    // MARK: - reading

    private func readLoop() {
        var reader = FrameReader(maxPayload: 1 << 20)
        var buf = [UInt8](repeating: 0, count: 64 * 1024)
        var helloSeen = false
        loop: while true {
            let n = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { break }
            reader.feed(buf[0..<n])
            do {
                while let frame = try reader.next() {
                    let msg = try decodeClientMessage(frame)
                    if !helloSeen {
                        helloSeen = true
                        switch msg {
                        case let .hello(_, _, caps):
                            q.async { self.begin(caps: caps) }
                            continue
                        case let .helloOtherVersion(v):
                            let text = v < protocolVersion ? "Client version is too old" : "Server version is too old"
                            send(.error(code: ErrorCode.version, message: text)) { self.close(reason: "version \(v)") }
                            break loop
                        default:
                            Log.info("first message was not Hello")
                            break loop
                        }
                    }
                    if case .bye = msg { break loop }
                    handle(msg, payload: frame.payload)
                }
            } catch {
                Log.info("protocol error from client: \(error)")
                break
            }
        }
        close(reason: "client disconnected")
        // After close()'s teardown has shut the socket down, release the fd.
        q.async { self.wq.async { self.fdClosed = true; Darwin.close(self.fd) } }
    }

    /// Reader thread. Input goes straight to the injector's queue.
    private func handle(_ msg: ClientMessage, payload: [UInt8]) {
        switch msg {
        case let .key(code, pressed):
            if let i = injector { i.queue.async { i.key(code, pressed: pressed) } }
        case let .pointerMotion(x, y):
            if let i = injector { i.queue.async { i.motion(x: x, y: y) } }
        case let .pointerButton(button, pressed):
            if let i = injector { i.queue.async { i.button(button, pressed: pressed) } }
        case let .pointerAxis(horizontal, value, discrete, stop):
            if let i = injector { i.queue.async { i.axis(horizontal: horizontal, value: value, discrete: discrete, stop: stop) } }
        case let .ping(t):
            send(.pong(t: t, serverNowMs: UInt64(Date().timeIntervalSince1970 * 1000)))
        case .pong:
            break  // RTT is measured from frame acks
        case let .frameAck(id, _):
            q.async { self.onAck(id) }
        case .requestKeyframe:
            q.async {
                self.wantKeyframe = true
                self.pump()
            }
        case let .resize(w, h, scale):
            q.async { self.onResize(width: w, height: h, scale: scale) }
        case let .clipboardOffer(serial, mimes, _):
            q.async { self.onClientOffer(serial: serial, mimes: mimes) }
        case let .clipboardRequest(id, serial, item):
            q.async { self.onClientRequest(id: id, serial: serial, item: item) }
        case let .clipboardData(id, offset, _, done):
            q.async { self.onClientData(id: id, offset: offset, payload: payload, done: done) }
        case let .clipboardAbort(id):
            q.async { if self.incomingClip?.id == id { self.incomingClip = nil } }
        case .clipboardAck, .keymap, .unknown, .bye:
            break
        case .hello, .helloOtherVersion:
            q.async { self.close(reason: "unexpected second Hello") }
        }
    }

    // MARK: - setup

    private func fail(_ message: String) {
        Log.info("session setup failed: \(message)")
        send(.error(code: ErrorCode.setup, message: message)) { self.close(reason: message) }
    }

    private func begin(caps: ClientCaps) {
        guard !closed else { return }
        self.caps = caps
        guard caps.codecs.contains(Codec.h264.rawValue) else {
            send(.error(code: ErrorCode.noCodec, message: "No video codec in common")) { self.close(reason: "codec") }
            return
        }
        guard caps.chroma.contains(ChromaMode.single420.rawValue) else {
            send(.error(code: ErrorCode.noChroma, message: "No chroma mode in common")) { self.close(reason: "chroma") }
            return
        }
        if request.headless {
            fail("A private (phone-sized) screen is not available on macOS; use Mirror")
            return
        }
        let testPattern = TestPattern.applies(to: request.output)
        guard let d = Displays.select(name: testPattern ? nil : request.output) else {
            fail(request.output.map { "No such display: \($0)" } ?? "No display available")
            return
        }
        guard testPattern || Permissions.screenRecording else {
            fail("Sigil Host needs Screen Recording permission: System Settings > Privacy & Security > Screen Recording")
            return
        }
        display = d
        clientBox = (min(caps.maxWidth, 4096), min(caps.maxHeight, 4096))
        stream = StreamGeometry.fit(outputWidth: d.pixelWidth, outputHeight: d.pixelHeight,
                                    boxWidth: clientBox.w, boxHeight: clientBox.h)
        let pixels = Double(stream.w) * Double(stream.h)
        bitrate = Int(min(Double(maxBitrate), max(2_000_000, pixels * Double(fps) * 0.07)))
        guard let enc = VideoEncoder(width: stream.w, height: stream.h, fps: fps, bitrate: bitrate) else {
            fail("Could not start the H.264 encoder")
            return
        }
        encoder = enc
        send(.helloAck(headless: false, output: d.name, outputs: [
            OutputInfo(name: d.name, width: d.pixelWidth, height: d.pixelHeight, scaleMilli: d.scaleMilli),
        ]))
        send(.ping(t: UInt64(Date().timeIntervalSince1970 * 1000)))
        sendConfig()
        Log.info("streaming \(d.name) \(d.pixelWidth)x\(d.pixelHeight)@\(d.scale) as \(stream.w)x\(stream.h), client max \(caps.maxWidth)x\(caps.maxHeight)")

        let injector = InputInjector(bounds: d.bounds)
        self.injector = injector
        cursorScaleKey = Int((d.scale * 1000).rounded())

        let gen = generation
        if testPattern {
            let tp = TestPattern(width: stream.w, height: stream.h) { [weak self] pb in
                self?.q.async { self?.onFrame(pb, generation: gen) }
            }
            testSource = tp
            tp.start(fps: 30)
            streaming = true
            Log.info("test pattern instead of screen capture")
        } else {
        let cap = ScreenCapture(
            onFrame: { [weak self] pb in self?.q.async { self?.onFrame(pb, generation: gen) } },
            onStop: { [weak self] reason in self?.q.async { self?.close(reason: "capture stopped: \(reason)") } })
        capture = cap
        let size = stream
        Task {
            do {
                try await cap.start(displayID: d.id, width: size.w, height: size.h, fps: self.fps)
                self.q.async { self.streaming = true }
            } catch {
                self.q.async { self.fail("Screen capture failed: \(error.localizedDescription)") }
            }
        }
        }
        DispatchQueue.main.async {
            if let shape = Hub.shared.cursor.shape(scale: d.scale) { self.sendCursorShape(shape) }
            self.sendCursorPosition(globalPoint: CGEvent(source: nil)?.location ?? .zero)
            if Hub.shared.clipboard.hasText { self.offerClipboard() }
        }
        startRateTimer()
    }

    private func sendConfig() {
        guard let d = display else { return }
        send(.streamConfig(StreamConfig(
            width: stream.w, height: stream.h,
            scaleMilli: StreamGeometry.scaleMilli(outputScale: d.scale, outputWidth: d.pixelWidth, streamWidth: stream.w),
            viewWidth: stream.w, viewHeight: stream.h, fpsCap: UInt32(fps))))
    }

    private func onResize(width: UInt32, height: UInt32, scale: Double) {
        guard let caps, let d = display, !closed else { return }
        let w = min(width, caps.maxWidth) & ~1, h = min(height, caps.maxHeight) & ~1
        guard w >= 320, h >= 240 else { return }
        clientBox = (w, h)
        let fit = StreamGeometry.fit(outputWidth: d.pixelWidth, outputHeight: d.pixelHeight, boxWidth: w, boxHeight: h)
        guard fit != stream else { return }
        Log.info("resize: stream \(stream.w)x\(stream.h) -> \(fit.0)x\(fit.1) for window \(w)x\(h)")
        if restream(fit) { sendConfig() }
    }

    /// The display was reconfigured (resolution, scaling, arrangement) or removed.
    func displayChanged() {
        q.async { [self] in
            guard !closed, let old = display, !TestPattern.applies(to: request.output) else { return }
            guard let new = Displays.info(old.id) else {
                fail("The display was disconnected")
                return
            }
            guard new.bounds != old.bounds || new.pixelWidth != old.pixelWidth || new.pixelHeight != old.pixelHeight
            else { return }
            Log.info("display reconfigured: \(old.pixelWidth)x\(old.pixelHeight)@\(old.scale) -> \(new.pixelWidth)x\(new.pixelHeight)@\(new.scale)")
            display = new
            injector?.setBounds(new.bounds)
            cursorScaleKey = Int((new.scale * 1000).rounded())
            let fit = StreamGeometry.fit(outputWidth: new.pixelWidth, outputHeight: new.pixelHeight,
                                         boxWidth: clientBox.w, boxHeight: clientBox.h)
            if fit != stream { _ = restream(fit) }
            wantKeyframe = true
            sendConfig()
            pump()
        }
    }

    /// Switch encoder and capture to a new stream size; false keeps the old one.
    private func restream(_ fit: (UInt32, UInt32)) -> Bool {
        guard let enc = VideoEncoder(width: fit.0, height: fit.1, fps: fps, bitrate: bitrate) else {
            Log.info("encoder for \(fit.0)x\(fit.1) failed; keeping current size")
            return false
        }
        generation += 1
        encoder?.invalidate()
        encoder = enc
        encoding = false
        stream = fit
        pending = nil
        lastBuffer = nil
        wantKeyframe = true
        // SCK keeps its frame callback; frames of the old size are dropped by size.
        capture?.update(width: fit.0, height: fit.1, fps: fps)
        testSource?.update(width: fit.0, height: fit.1)
        return true
    }

    // MARK: - video

    private func onFrame(_ pb: CVPixelBuffer, generation gen: Int) {
        guard !closed, CVPixelBufferGetWidth(pb) == Int(stream.w), CVPixelBufferGetHeight(pb) == Int(stream.h) else {
            return
        }
        pending = pb
        pump()
    }

    /// Bytes in flight are capped near what the current bitrate delivers in
    /// one base round trip plus 150 ms, so queueing delay stays bounded; the
    /// AIMD below moves the bitrate toward what the link carries. One frame
    /// may always be in flight (stop-and-wait on very slow links).
    private var linkHasRoom: Bool {
        let base = minRtt.isFinite ? minRtt : 0.05
        let cap = max(16 * 1024, Int(Double(bitrate) / 8 * (base + 0.15)))
        let estimate = inflight.isEmpty ? 0 : inflightBytes / inflight.count
        return inflight.isEmpty || (inflight.count < 10 && inflightBytes + estimate <= cap)
    }

    private func pump() {
        guard !closed, let enc = encoder, !encoding, videoInWriter == 0 else { return }
        let t = now()
        guard linkHasRoom else {
            if pending != nil { throttled = true }
            return
        }
        if let pb = pending {
            if t < nextSendAt {
                arm(nextSendAt)
                return
            }
            pending = nil
            lastBuffer = pb
            encode(enc, pb, refine: false)
        } else if wantKeyframe, let pb = lastBuffer {
            encode(enc, pb, refine: false)
        } else if refinesLeft > 0, let pb = lastBuffer {
            if t < refineAt {
                arm(refineAt)
                return
            }
            refinesLeft -= 1
            refineAt = t + 0.25
            encode(enc, pb, refine: true)
        }
    }

    private func arm(_ deadline: TimeInterval) {
        if timer != nil && timerDeadline <= deadline { return }
        timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + max(0, deadline - now()))
        t.setEventHandler { [weak self] in
            self?.timer = nil
            self?.timerDeadline = .infinity
            self?.pump()
        }
        timerDeadline = deadline
        timer = t
        t.resume()
    }

    private func encode(_ enc: VideoEncoder, _ pb: CVPixelBuffer, refine: Bool) {
        let key = wantKeyframe
        let gen = generation
        encoding = true
        let ok = enc.encode(pb, forceKeyframe: key) { [weak self] frame in
            self?.q.async { self?.encoded(frame, generation: gen, refine: refine) }
        }
        if !ok { encoding = false }
    }

    private func encoded(_ frame: EncodedFrame?, generation gen: Int, refine: Bool) {
        guard gen == generation else { return }  // stale: encoder replaced by a resize
        encoding = false
        guard !closed else { return }
        guard let frame else {
            pump()
            return
        }
        if wantKeyframe && !frame.keyframe {
            pump()  // a keyframe is owed; this frame cannot start a reference chain
            return
        }
        if frame.keyframe { wantKeyframe = false }
        frameId += 1
        let id = frameId
        let t = now()
        inflight.append((id, frame.annexB.count, t))
        inflightBytes += frame.annexB.count
        sentInPeriod += 1
        nextSendAt = t + 1.0 / Double(fps)
        if !refine {
            refinesLeft = 2
            refineAt = t + 0.3
        }
        videoInWriter += 1
        send(.videoFrame(frameId: id, ptsUs: frame.ptsUs, keyframe: frame.keyframe, dataLength: UInt32(frame.annexB.count)),
             payload: frame.annexB) { [weak self] in
            guard let self else { return }
            self.videoInWriter -= 1
            self.pump()
        }
    }

    private func onAck(_ id: UInt64) {
        let t = now()
        while let first = inflight.first, first.id <= id {
            inflight.removeFirst()
            inflightBytes -= first.bytes
            if first.id == id {
                let rtt = t - first.sent
                srtt = srtt == 0 ? rtt : srtt * 0.875 + rtt * 0.125
                minRtt = min(minRtt, rtt)
            }
        }
        pump()
    }

    /// Simple AIMD on the encoder bitrate: back off when frames wait for the
    /// link or acks slow down, creep up while the link keeps pace.
    private func startRateTimer() {
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 0.5, repeating: 0.5)
        t.setEventHandler { [weak self] in self?.adjustRate() }
        t.resume()
        rateTimer = t
    }
    private var rateTimer: DispatchSourceTimer?

    private func adjustRate() {
        guard !closed, let enc = encoder else { return }
        let congested = throttled || (minRtt.isFinite && srtt > minRtt + 0.15)
        let old = bitrate
        if congested {
            bitrate = max(minBitrate, Int(Double(bitrate) * 0.8))
        } else if sentInPeriod > 5 {
            bitrate = min(maxBitrate, Int(Double(bitrate) * 1.08))
        }
        throttled = false
        sentInPeriod = 0
        if bitrate != old {
            enc.setBitrate(bitrate)
            if abs(bitrate - old) > old / 10 || bitrate == minBitrate {
                Log.info("bitrate \(old / 1000) -> \(bitrate / 1000) kbit/s (srtt \(Int(srtt * 1000)) ms, min \(minRtt.isFinite ? Int(minRtt * 1000) : -1) ms)")
            }
        }
    }

    // MARK: - cursor (called from the main thread)

    func sendCursorShape(_ c: CursorImage) {
        q.async { [self] in
            guard !closed, display != nil else { return }
            cursorShapeId = c.id
            send(.cursorShape(id: c.id, width: c.width, height: c.height, hotX: c.hotX, hotY: c.hotY,
                              argbLength: UInt32(c.bgra.count)), payload: c.bgra)
        }
    }

    func sendCursorPosition(globalPoint p: CGPoint) {
        q.async { [self] in
            guard !closed, let d = display, !cursorPosQueued, cursorShapeId != 0 else { return }
            // Position in captured-buffer pixels of the output, as Gliff sends it.
            let x = (Double(p.x) - Double(d.bounds.minX)) * d.scale
            let y = (Double(p.y) - Double(d.bounds.minY)) * d.scale
            let visible = d.bounds.contains(p)
            cursorPosQueued = true
            send(.cursorPos(x: x, y: y, shapeId: cursorShapeId, visible: visible)) { [weak self] in
                self?.cursorPosQueued = false
            }
        }
    }

    // MARK: - clipboard

    /// Host pasteboard has new text: advertise it (contents sent on request only).
    func offerClipboard() {
        q.async { [self] in
            guard !closed, display != nil else { return }
            offerSerial &+= 1
            send(.clipboardOffer(serial: offerSerial, mimeTypes: [textMime]))
        }
    }

    private func onClientRequest(id: UInt32, serial: UInt32, item: ClipboardItem) {
        guard serial == offerSerial, case let .mime(m) = item, textMimes.contains(m) else {
            send(.clipboardAbort(id: id))
            return
        }
        DispatchQueue.main.async { [self] in
            let bytes = Array((ClipboardMonitor.readText() ?? "").utf8)
            q.async { [self] in
                guard !bytes.isEmpty, bytes.count <= 256 * 1024 else {
                    send(.clipboardAbort(id: id))
                    return
                }
                send(.clipboardData(id: id, offset: 0, dataLength: UInt32(bytes.count), done: true), payload: bytes)
            }
        }
    }

    private func onClientOffer(serial: UInt32, mimes: [String]) {
        incomingClip = nil
        guard let mime = mimes.first(where: { textMimes.contains($0) }) else { return }
        clipboardRequestId &+= 1
        incomingClip = (clipboardRequestId, [])
        send(.clipboardRequest(id: clipboardRequestId, serial: serial, mime: mime))
    }

    private func onClientData(id: UInt32, offset: UInt64, payload: [UInt8], done: Bool) {
        guard var clip = incomingClip, clip.id == id, offset == UInt64(clip.data.count),
              clip.data.count + payload.count <= 32 << 20
        else {
            send(.clipboardAbort(id: id))
            if incomingClip?.id == id { incomingClip = nil }
            return
        }
        clip.data += payload
        incomingClip = clip
        send(.clipboardAck(id: id, received: UInt64(clip.data.count)))
        if done {
            incomingClip = nil
            if let text = String(bytes: clip.data, encoding: .utf8) {
                ClipboardMonitor.writeText(text)
                Log.info("clipboard: received \(clip.data.count) bytes of text from the client")
            }
        }
    }

    // MARK: - teardown

    /// Idempotent; callable from any thread.
    func close(reason: String) {
        closeLock.lock()
        if closing {
            closeLock.unlock()
            return
        }
        closing = true
        closeLock.unlock()
        q.async { [self] in
            closed = true
            Log.info("session end: \(reason) (frames sent \(frameId))")
            timer?.cancel()
            rateTimer?.cancel()
            capture?.stop()
            capture = nil
            testSource?.stop()
            testSource = nil
            encoder?.invalidate()
            encoder = nil
            pending = nil
            lastBuffer = nil
            if let i = injector { i.queue.async { i.releaseAll() } }
            Hub.shared.remove(self)
            // Let queued writes (an Error message) drain, then shut the socket
            // down; the reader thread then sees EOF and releases the fd.
            wq.async { [self] in
                if !fdClosed { shutdown(fd, SHUT_RDWR) }
            }
        }
    }
}

// Synchronisation is explicit: state lives on `q`, writes on `wq`.
extension Session: @unchecked Sendable {}
