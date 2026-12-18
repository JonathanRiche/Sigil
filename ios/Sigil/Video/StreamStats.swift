import Foundation
import os
import QuartzCore

/// Per-second stream diagnostics (StreamDiagnostics.kt in spirit): what arrived, how long the
/// client held each frame before acking it, how long VideoToolbox took, and how long the
/// longest gap between arrivals was (a 300+ ms gap with a busy desktop points at the network,
/// a long hold or decode at the client). Written by the session worker and the decoder
/// callback, read once a second by the status pill, and logged every 2 s as
/// "SigilStats ..." (readable with `pymobiledevice3 syslog live` or Console).
final class StreamStats {
    struct Snapshot {
        var frames = 0, shown = 0, failed = 0, bytes = 0
        var holdSum = 0.0, holdMax = 0.0, decodeSum = 0.0, decodeMax = 0.0
        var gapMax = 0.0, pollSlow = 0
        var seconds = 0.0
        var fps: Int { seconds > 0 ? Int((Double(shown) / seconds).rounded()) : 0 }
        var mbps: Double { seconds > 0 ? Double(bytes) * 8 / seconds / 1_000_000 : 0 }
        var holdAvgMs: Double { frames > 0 ? holdSum / Double(frames) * 1000 : 0 }
        var decodeAvgMs: Double { shown > 0 ? decodeSum / Double(shown) * 1000 : 0 }
        var line: String {
            String(format: "%d fps · %.1f Mb/s · decode %.1f ms · gap %d ms", fps, mbps, decodeAvgMs, Int(gapMax * 1000))
        }
        var log: String {
            String(format: "SigilStats fps=%d recv=%d shown=%d failed=%d mbps=%.2f hold_avg_ms=%.2f hold_max_ms=%.1f decode_avg_ms=%.2f decode_max_ms=%.1f gap_max_ms=%.0f slow_polls=%d",
                   fps, frames, shown, failed, mbps, holdAvgMs, holdMax * 1000, decodeAvgMs, decodeMax * 1000, gapMax * 1000, pollSlow)
        }
    }

    private let lock = NSLock()
    private var current = Snapshot()
    private var since = CACurrentMediaTime()
    private var lastArrival = 0.0
    private var logged = Snapshot()
    private var loggedSince = CACurrentMediaTime()
    private let logger = Logger(subsystem: "dev.omarchy.sigil", category: "stats")

    func reset() {
        lock.lock(); current = Snapshot(); logged = Snapshot(); since = CACurrentMediaTime(); loggedSince = since; lastArrival = 0; lock.unlock()
    }
    /// A video event arrived at `at` (just polled) with `bytes` of access unit.
    func arrived(bytes: Int, at: Double) {
        lock.lock()
        current.frames += 1; current.bytes += bytes
        if lastArrival > 0 { current.gapMax = max(current.gapMax, at - lastArrival) }
        lastArrival = at
        lock.unlock()
    }
    /// Time from poll to flow ACK queued.
    func acked(hold: Double) { lock.lock(); current.holdSum += hold; current.holdMax = max(current.holdMax, hold); lock.unlock() }
    func decoded(_ seconds: Double) { lock.lock(); current.shown += 1; current.decodeSum += seconds; current.decodeMax = max(current.decodeMax, seconds); lock.unlock() }
    func failedFrame() { lock.lock(); current.failed += 1; lock.unlock() }
    /// The poll loop found nothing for longer than expected (sleep overshoot).
    func slowPoll() { lock.lock(); current.pollSlow += 1; lock.unlock() }

    /// The last interval's numbers; starts a new interval. Logs every ~2 s.
    func take() -> Snapshot {
        lock.lock()
        let now = CACurrentMediaTime()
        var out = current; out.seconds = now - since
        merge(&logged, out)
        current = Snapshot(); since = now
        var log: Snapshot?
        if now - loggedSince >= 2 { log = logged; log!.seconds = now - loggedSince; logged = Snapshot(); loggedSince = now }
        lock.unlock()
        if let log, log.frames > 0 { logger.notice("\(log.log, privacy: .public)") }
        return out
    }

    private func merge(_ into: inout Snapshot, _ s: Snapshot) {
        into.frames += s.frames; into.shown += s.shown; into.failed += s.failed; into.bytes += s.bytes
        into.holdSum += s.holdSum; into.holdMax = max(into.holdMax, s.holdMax)
        into.decodeSum += s.decodeSum; into.decodeMax = max(into.decodeMax, s.decodeMax)
        into.gapMax = max(into.gapMax, s.gapMax); into.pollSlow += s.pollSlow
    }
}
