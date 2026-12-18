import AVFoundation
import UIKit

/// Event 16 states (AudioStatus in DesktopAudio.kt).
enum AudioState {
    static let stopped = 0, starting = 1, streaming = 2, unavailable = 3, failed = 4
    /// "Desktop audio needs libopus on the desktop" becomes "Needs libopus on the desktop".
    static func reason(_ message: String) -> String {
        var text = message.hasPrefix("Desktop audio ") ? String(message.dropFirst("Desktop audio ".count)) : message
        if let first = text.first { text = first.uppercased() + text.dropFirst() }
        return text
    }
}

/// Desktop audio: the host's default-sink monitor (Opus, 48 kHz stereo, 10 ms packets) played here.
/// Decoding uses the system Opus decoder (AVAudioConverter with kAudioFormatOpus, iOS 11+); playback
/// is an AVAudioEngine player node fed with a small cushion (60 ms, rebuilt after any starvation,
/// capped at 250 ms). This is much simpler than Android's media-time playout: no concealment, no
/// drift correction. Off by default; any failure only stops audio, never the session.
final class DesktopAudio {
    private weak var owner: SessionViewController?
    private var preferredSession: Int64 = 0
    private var run = 0
    private var state = -1
    private var reason = ""
    private var unavailableSession: Int64 = 0
    private var player: AudioPlayback?

    init(owner: SessionViewController) {
        self.owner = owner
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            guard let self, let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .began, self.player != nil else { return }
            self.stop()
            self.reason = "Paused: another app is playing audio"
            self.owner?.briefNotice("Desktop audio paused: another app is playing")
            self.owner?.refreshChrome()
        }
    }

    var streaming: Bool { state == AudioState.streaming && preferredSession != 0 }

    var detail: String {
        guard Prefs.desktopAudio else { return "Off · desktop speakers keep playing" }
        if !reason.isEmpty { return "On · \(reason)" }
        if owner?.liveHandle ?? 0 == 0 { return "On · desktop speakers keep playing" }
        if streaming { return "On · playing here and on the desktop" }
        return "On · starting; desktop keeps playing"
    }

    /// Starts audio for the live session when it is on and the app is in front. Idempotent.
    func start() {
        guard let owner, Prefs.desktopAudio, owner.isForeground else { return }
        let session = owner.liveHandle
        guard session != 0, unavailableSession != session else { return }
        if player == nil {
            do { player = try AudioPlayback(handle: session) { [weak self] message in self?.playbackFailed(message) } }
            catch {
                reason = "Stopped: \(error.localizedDescription)"
                owner.briefNotice("Desktop audio could not start on this device")
                return
            }
        }
        if preferredSession != session {
            let started = NativeCore.setAudio(session, on: true)
            guard started > 0 else { player?.stop(); player = nil; return }
            preferredSession = session; run = started; state = AudioState.starting; reason = ""
        }
    }

    private func stop() {
        player?.stop(); player = nil
        let session = preferredSession
        preferredSession = 0; run = 0
        if session != 0, session == owner?.liveHandle { NativeCore.setAudio(session, on: false) }
        if state == AudioState.starting || state == AudioState.streaming { state = AudioState.stopped }
    }

    /// The session ended: forget everything about it.
    func end() {
        player?.stop(); player = nil
        preferredSession = 0; run = 0; state = -1; reason = ""; unavailableSession = 0
    }

    func pause() { if player != nil || preferredSession != 0 { stop() } }
    func resume() { start() }

    private func playbackFailed(_ message: String) {
        stop()
        reason = "Stopped: playback error"
        owner?.briefNotice("Desktop audio stopped: \(message)")
        owner?.refreshChrome()
    }

    func status(state newState: Int, run statusRun: Int, text: String) {
        guard preferredSession != 0, preferredSession == owner?.liveHandle, statusRun == run, newState <= AudioState.failed else { return }
        state = newState
        switch newState {
        case AudioState.streaming:
            reason = ""; owner?.briefNotice(text)
        case AudioState.unavailable, AudioState.failed:
            // The core has turned this run off.
            player?.stop(); player = nil
            if newState == AudioState.unavailable { unavailableSession = preferredSession }
            preferredSession = 0; run = 0
            reason = AudioState.reason(text); owner?.briefNotice(text)
        default: break
        }
        owner?.refreshChrome()
    }

    func setPreferred(_ on: Bool) {
        Prefs.desktopAudio = on
        reason = ""
        if on { unavailableSession = 0 }
        let live = owner?.liveHandle ?? 0 != 0
        if on && live { start(); owner?.briefNotice("Desktop audio starting · desktop speakers keep playing") }
        else if on { owner?.briefNotice("Desktop audio plays once connected · desktop speakers keep playing") }
        else { stop(); owner?.briefNotice("Desktop audio off") }
        owner?.refreshChrome()
    }
}

/// The poll, decode and play pipeline for one session.
private final class AudioPlayback {
    struct Failure: LocalizedError { let errorDescription: String? }
    static let cushion = 6, cap = 25

    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    /// Created on the worker: loading the system codec can take a while the first time.
    private var decoder: OpusDecoder!
    private let handle: Int64
    private let failed: (String) -> Void
    private let stopFlag = Atomic(false)
    private let queued = Atomic(0)
    private var thread: Thread?

    init(handle: Int64, failed: @escaping (String) -> Void) throws {
        self.handle = handle
        self.failed = failed
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try? session.setPreferredIOBufferDuration(0.005)
            try session.setActive(true)
            engine.attach(node)
            guard let format = AVAudioFormat(standardFormatWithSampleRate: OpusDecoder.rate, channels: 2) else { throw Failure(errorDescription: "no PCM format") }
            engine.connect(node, to: engine.mainMixerNode, format: format)
            try engine.start()
        } catch { throw Failure(errorDescription: "audio output unavailable") }
        let worker = Thread { [weak self] in self?.loop() }
        worker.name = "sigil-audio"
        worker.qualityOfService = .userInteractive
        thread = worker
        worker.start()
    }

    func stop() {
        stopFlag.set(true)
        node.stop()
        engine.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    private func schedule(_ buffer: AVAudioPCMBuffer) {
        queued.update { $0 + 1 }
        node.scheduleBuffer(buffer) { [queued] in queued.update { $0 - 1 } }
    }

    /// Failures of a player that has been stopped meanwhile are dropped.
    private func report(_ message: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.stopFlag.get() else { return }
            self.failed(message)
        }
    }

    private func loop() {
        var pending: [AVAudioPCMBuffer] = []
        var errors: [CFTimeInterval] = []
        var started = false
        guard let created = OpusDecoder() else {
            report("this device has no Opus decoder")
            return
        }
        decoder = created
        while !stopFlag.get() {
            guard let data = NativeCore.pollAudio(handle) else { usleep(2_500); continue }
            guard let packet = AudioPacket.parse(data) else { continue }
            if packet.flags & AudioPacket.restart != 0 { decoder.reset() }
            guard let pcmBuffer = decoder.decode(packet.opus) else {
                let now = CACurrentMediaTime()
                errors = errors.filter { now - $0 < 10 } + [now]
                decoder.reset()
                if errors.count >= 3 {
                    report("playback error")
                    return
                }
                continue
            }
            let inFlight = queued.get()
            if inFlight >= Self.cap { continue } // too far behind: drop to keep latency bounded
            if inFlight == 0 && pending.isEmpty && started {
                // Starved: rebuild the cushion before playing again.
                pending.append(pcmBuffer)
                continue
            }
            if !pending.isEmpty || !started {
                pending.append(pcmBuffer)
                if pending.count < Self.cushion { continue }
                pending.forEach(schedule)
                pending.removeAll()
                if !started { started = true; node.play() }
                continue
            }
            schedule(pcmBuffer)
        }
    }
}
