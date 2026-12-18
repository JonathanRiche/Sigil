import AppKit
import Foundation
import GliffProto
import XCTest
@testable import SigilHost

final class OpusEncoderTests: XCTestCase {
    func tone(frame: Int) -> [Float] {
        (0..<480).flatMap { n -> [Float] in
            let v = 0.3 * sin(2 * Float.pi * 440 * Float(frame * 480 + n) / 48000)
            return [v, v]
        }
    }

    func testTenMillisecondCeltStereoPackets() throws {
        let enc = try XCTUnwrap(OpusEncoder())
        var packets: [[UInt8]] = []
        for i in 0..<50 {
            let pcm = i < 40 ? tone(frame: i) : [Float](repeating: 0, count: 960)
            packets.append(try XCTUnwrap(pcm.withUnsafeBufferPointer { enc.encode($0) }))
        }
        for p in packets {
            XCTAssertTrue((1...1275).contains(p.count))
            // TOC: config 30 = CELT-only fullband 10 ms; stereo; one frame per packet.
            XCTAssertEqual(p[0] >> 3, 30)
            XCTAssertEqual(p[0] & 0x04, 0x04)
            XCTAssertEqual(p[0] & 0x03, 0)
        }
        XCTAssertGreaterThan(packets[10].count, 40)
        XCTAssertLessThanOrEqual(packets[49].count, 8, "digital silence is a few bytes")
        try decodeWithLibopusIfPresent(packets)
    }

    func testRejectsWrongFrameSize() throws {
        let enc = try XCTUnwrap(OpusEncoder())
        XCTAssertNil([Float](repeating: 0, count: 100).withUnsafeBufferPointer { enc.encode($0) })
    }

    /// Cross-check with the reference decoder (Homebrew's libopus) when this Mac has it.
    func decodeWithLibopusIfPresent(_ packets: [[UInt8]]) throws {
        guard let lib = dlopen("/opt/homebrew/lib/libopus.0.dylib", RTLD_NOW) ?? dlopen("/usr/local/lib/libopus.0.dylib", RTLD_NOW)
        else { return }
        defer { dlclose(lib) }
        typealias Create = @convention(c) (Int32, Int32, UnsafeMutablePointer<Int32>) -> OpaquePointer?
        typealias Decode = @convention(c) (OpaquePointer, UnsafePointer<UInt8>, Int32, UnsafeMutablePointer<Int16>, Int32, Int32) -> Int32
        typealias Destroy = @convention(c) (OpaquePointer) -> Void
        let create = unsafeBitCast(dlsym(lib, "opus_decoder_create"), to: Create.self)
        let decode = unsafeBitCast(dlsym(lib, "opus_decode"), to: Decode.self)
        let destroy = unsafeBitCast(dlsym(lib, "opus_decoder_destroy"), to: Destroy.self)
        var err: Int32 = 0
        let dec = try XCTUnwrap(create(48000, 2, &err))
        defer { destroy(dec) }
        var pcm = [Int16](repeating: 0, count: 5760 * 2)
        var peak: Int16 = 0
        for (i, p) in packets.enumerated() {
            let n = p.withUnsafeBufferPointer { decode(dec, $0.baseAddress!, Int32(p.count), &pcm, 5760, 0) }
            XCTAssertEqual(n, 480, "packet \(i)")
            if i == 20 { peak = pcm.prefix(960).map { $0 == .min ? .max : abs($0) }.max() ?? 0 }
        }
        XCTAssertGreaterThan(peak, 6000)
    }
}

final class PCMTests: XCTestCase {
    func testPlanarFloatInterleaves() {
        let l: [Float] = [0.1, 0.2, 0.3], r: [Float] = [-0.1, -0.2, 2.0]
        let out = l.withUnsafeBytes { lb in
            r.withUnsafeBytes { rb in
                PCM.convert(buffers: [lb, rb], frames: 3, channels: 2, float: true, int16: false, planar: true)
            }
        }
        XCTAssertEqual(out, [0.1, -0.1, 0.2, -0.2, 0.3, 1.0])
    }

    func testInterleavedInt16AndMono() {
        let s: [Int16] = [16384, -16384]
        let stereo = s.withUnsafeBytes { PCM.convert(buffers: [$0], frames: 1, channels: 2, float: false, int16: true, planar: false) }
        XCTAssertEqual(stereo, [0.5, -0.5])
        let mono = s.withUnsafeBytes { PCM.convert(buffers: [$0], frames: 2, channels: 1, float: false, int16: true, planar: false) }
        XCTAssertEqual(mono, [0.5, 0.5, -0.5, -0.5])
    }
}

/// Runs the real queries against this Mac (no events are posted).
final class DesktopActionsTests: XCTestCase {
    func testAppListHasSystemApps() throws {
        let data = try DesktopActions.run(kind: 17, identity: "", text: []).get()
        let list = try JSONSerialization.jsonObject(with: Data(data)) as! [[String]]
        let ids = Set(list.map { $0[0] })
        XCTAssertTrue(ids.contains("com.apple.finder"))
        XCTAssertTrue(ids.contains("com.apple.Safari") || ids.contains("com.apple.systempreferences"))
        XCTAssertTrue(list.allSatisfy { DesktopAction.appClass($0[0]) && !$0[1].isEmpty })
        XCTAssertLessThanOrEqual(data.count, 60000)
    }

    func testIconForFinder() throws {
        let data = try DesktopActions.run(kind: 16, identity: "com.apple.finder", text: []).get()
        let n = Int(data[0])
        XCTAssertEqual(String(bytes: data[1..<1 + n], encoding: .utf8), "Finder")
        XCTAssertEqual(Array(data[(1 + n)..<(1 + n + 4)]), [0x89, 0x50, 0x4e, 0x47])  // PNG
        let image = NSImage(data: Data(data[(1 + n)...]))
        XCTAssertEqual(image?.representations.first?.pixelsWide, 96)
        XCTAssertThrowsError(try DesktopActions.run(kind: 16, identity: "org.example.not-installed", text: []).get())
    }

    func testMetadataSchema() throws {
        let data = try DesktopActions.run(kind: 1, identity: "", text: []).get()
        let root = try JSONSerialization.jsonObject(with: Data(data)) as! [String: Any]
        let clients = try XCTUnwrap(root["clients"] as? [[String: Any]])
        let outputs = try XCTUnwrap(root["outputs"] as? [[String: Any]])
        XCTAssertNotNil(root["workspaces"] as? [Any])
        XCTAssertNotNil(root["capabilities"] as? [String: Bool])
        XCTAssertFalse(outputs.isEmpty)
        XCTAssertEqual(outputs.filter { $0["focused"] as? Bool == true }.count, 1)
        for c in clients {
            let address = try XCTUnwrap(c["address"] as? String)
            XCTAssertNotNil(MacAddress.parse(address), address)
            XCTAssertTrue(DesktopAction.appClass(try XCTUnwrap(c["class"] as? String)))
            XCTAssertNotNil(c["workspace"] as? Int)
            XCTAssertNotNil(c["monitor"] as? Int)
        }
        // Finder always runs, so the dock is never empty on a logged-in Mac.
        XCTAssertTrue(clients.contains { $0["class"] as? String == "com.apple.finder" })
    }

    func testUnsupportedAndInvalidActionsFail() {
        XCTAssertThrowsError(try DesktopActions.run(kind: 5, identity: "1", text: []).get())
        XCTAssertThrowsError(try DesktopActions.run(kind: 21, identity: "gliff-1", text: []).get())
        XCTAssertThrowsError(try DesktopActions.run(kind: 2, identity: "0x0", text: []).get())
        XCTAssertThrowsError(try DesktopActions.run(kind: 2, identity: "0xfffffff0", text: []).get())
        XCTAssertThrowsError(try DesktopActions.run(kind: 15, identity: "", text: [0x61, 0]).get())
        XCTAssertThrowsError(try DesktopActions.run(kind: 18, identity: "org.example.not-installed", text: []).get())
    }

    func testMediaKeysAndTextBuildEvents() throws {
        guard Permissions.accessibility else { throw XCTSkip("needs Accessibility for the test runner") }
        var events: [CGEvent] = []
        let saved = DesktopActions.sink
        DesktopActions.sink = { events.append($0) }
        defer { DesktopActions.sink = saved }
        _ = try DesktopActions.run(kind: 9, identity: "", text: []).get()
        XCTAssertEqual(events.count, 2)
        events.removeAll()
        _ = try DesktopActions.run(kind: 15, identity: "", text: Array("hi\nthere".utf8)).get()
        XCTAssertEqual(events.count, 6)  // "hi" down/up, Return down/up, "there" down/up
    }
}

/// The whole audio path on this Mac: ScreenCaptureKit capture, Opus encoding and
/// the helper stream, read from the other end of a socket pair and parsed the
/// way core/src/audio.rs parses it. Without Screen Recording permission for the
/// test runner, the stream must instead be a well-formed "capture failed".
final class AudioStreamerTests: XCTestCase {
    struct Parsed {
        var header = false
        var statuses: [UInt8] = []
        var audio: [(seq: UInt32, flags: UInt8, packet: [UInt8])] = []
        var eof = false
    }

    func read(_ fd: Int32, for seconds: Double) -> [UInt8] {
        var data = [UInt8]()
        var buf = [UInt8](repeating: 0, count: 65536)
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&p, 1, 50) > 0 else { continue }
            let n = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if n <= 0 { break }
            data += buf[0..<n]
        }
        return data
    }

    func parse(_ d: [UInt8]) throws -> Parsed {
        var r = Parsed()
        guard let nl = d.firstIndex(of: 10) else { return r }
        r.header = Array(d[...nl]) == AudioWire.header
        var i = nl + 1
        while i + 3 <= d.count {
            let type = d[i], len = Int(d[i + 1]) | Int(d[i + 2]) << 8
            guard i + 3 + len <= d.count else { break }
            let body = Array(d[(i + 3)..<(i + 3 + len)])
            switch type {
            case 2:
                XCTAssertEqual(len, 1)
                r.statuses.append(body[0])
            case 1:
                XCTAssertTrue((6...1280).contains(len))
                let seq = UInt32(body[0]) | UInt32(body[1]) << 8 | UInt32(body[2]) << 16 | UInt32(body[3]) << 24
                r.audio.append((seq, body[4], Array(body[5...])))
            default:
                XCTFail("record type \(type)")
            }
            i += 3 + len
        }
        return r
    }

    func testStreamsOpusOrReportsCaptureFailure() throws {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let streamer = AudioStreamer(fd: fds[0])
        streamer.start()
        defer { Darwin.close(fds[1]) }
        let data = read(fds[1], for: Permissions.screenRecording ? 3.0 : 4.0)
        let r = try parse(data)
        XCTAssertTrue(r.header)
        guard Permissions.screenRecording else {
            XCTAssertEqual(r.statuses, [AudioWire.captureFailed])
            XCTAssertTrue(r.audio.isEmpty)
            return
        }
        XCTAssertEqual(r.statuses.first, AudioWire.streaming)
        // About 100 packets/s once capture runs (startup takes a moment).
        XCTAssertGreaterThan(r.audio.count, 150, "packets in 3 s")
        XCTAssertEqual(r.audio.first?.flags, AudioWire.flagFirst)
        for (a, b) in zip(r.audio, r.audio.dropFirst()) {
            XCTAssertTrue(b.seq == a.seq &+ 1 || b.flags == AudioWire.flagGap, "sequence \(a.seq) -> \(b.seq)")
            XCTAssertEqual(b.flags & AudioWire.flagFirst, 0)
        }
        for a in r.audio { XCTAssertEqual(a.packet[0] >> 3, 30) }
        print("audio: \(r.audio.count) packets, \(r.audio.filter { $0.packet.count > 8 }.count) non-silent")
    }
}
