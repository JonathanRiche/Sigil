import AVFoundation
import QuartzCore
import VideoToolbox
import XCTest

private func hex(_ s: String) -> [UInt8] {
    var out = [UInt8](); var i = s.startIndex
    while i < s.endIndex { let j = s.index(i, offsetBy: 2); out.append(UInt8(s[i..<j], radix: 16)!); i = j }
    return out
}

/// Ports of TouchGesturesTest.kt (slop in points).
final class TwoFingerGestureTests: XCTestCase {
    let slop = 10.0
    func gesture() -> TwoFingerGesture { let g = TwoFingerGesture(scrollSlop: slop); g.reset(0); return g }
    func drive(_ g: TwoFingerGesture, _ ax: Double, _ ay: Double, _ bx: Double, _ by: Double,
               _ adx: Double, _ ady: Double, _ bdx: Double, _ bdy: Double, _ samples: Int) -> [TwoFingerGesture.Step] {
        g.start(ax, ay, bx, by)
        return (1...samples).map { i in let t = Double(i); return g.move(ax + adx * t, ay + ady * t, bx + bdx * t, by + bdy * t) }
    }

    func testParallelVerticalDragScrolls() {
        let g = gesture()
        let steps = drive(g, 400, 800, 530, 800, 0, -5, 0, -5, 32)
        XCTAssertEqual(g.kind, .scroll)
        XCTAssertFalse(steps.contains { $0.kind == .zoom })
        XCTAssertEqual(steps.reduce(0) { $0 + $1.scrollY }, -160 + slop, accuracy: 5)
        XCTAssertEqual(steps.reduce(0) { $0 + $1.scrollX }, 0, accuracy: 0.001)
        XCTAssertTrue(steps.allSatisfy { $0.scale == 1 })
    }
    func testParallelHorizontalDragScrolls() {
        let g = gesture()
        let steps = drive(g, 400, 800, 400, 930, 5, 0, 5, 0, 30)
        XCTAssertEqual(g.kind, .scroll)
        XCTAssertEqual(steps.reduce(0) { $0 + $1.scrollX }, 150 - slop, accuracy: 6)
        XCTAssertEqual(steps.reduce(0) { $0 + $1.scrollY }, 0, accuracy: 0.001)
    }
    func testPinchOutZooms() {
        let g = gesture()
        let steps = drive(g, 500, 800, 600, 800, -4, 0, 4, 0, 20)
        XCTAssertEqual(g.kind, .zoom)
        XCTAssertFalse(steps.contains { $0.kind == .scroll })
        XCTAssertGreaterThan(steps.reduce(1) { $0 * $1.scale }, 1.5)
    }
    func testPinchInZooms() {
        let g = gesture()
        let steps = drive(g, 300, 800, 800, 800, 5, 0, -5, 0, 20)
        XCTAssertEqual(g.kind, .zoom)
        XCTAssertLessThan(steps.reduce(1) { $0 * $1.scale }, 0.8)
    }
    func testAnchoredThumbPinchZooms() {
        let g = gesture()
        _ = drive(g, 500, 800, 600, 800, 0, 0, 6, 0, 20)
        XCTAssertEqual(g.kind, .zoom)
    }
    func testSameDirectionUnequalSpeedIsNotAPinch() {
        let g = gesture()
        _ = drive(g, 400, 800, 530, 800, 0, -6, 0, -4, 20)
        XCTAssertEqual(g.kind, .scroll)
    }
    func testTwoFingerTap() {
        let g = gesture(); g.start(400, 800, 530, 800); _ = g.move(402, 801, 531, 799)
        XCTAssertEqual(g.kind, .undecided)
        XCTAssertTrue(g.tap(140))
        XCTAssertFalse(g.tap(TwoFingerGesture.tapTimeoutMs + 1))
        let moved = gesture(); _ = drive(moved, 400, 800, 530, 800, 0, -5, 0, -5, 10)
        XCTAssertFalse(moved.tap(150))
        XCTAssertFalse(gesture().tap(100))
    }
    func testScrollStaysLockedWhenFingersLaterPinch() {
        let g = gesture(); _ = drive(g, 400, 800, 530, 800, 0, -5, 0, -5, 10)
        XCTAssertEqual(g.kind, .scroll)
        var ax = 400.0, bx = 530.0
        for _ in 0..<30 { ax -= 5; bx += 5; let s = g.move(ax, 750, bx, 750); XCTAssertEqual(s.kind, .scroll); XCTAssertEqual(s.scale, 1) }
    }
    func testUndecidedWithinSlop() {
        let g = gesture(); g.start(400, 800, 530, 800); _ = g.move(403, 797, 533, 797)
        XCTAssertEqual(g.kind, .undecided)
    }
    func testAxisValueIsNatural() {
        XCTAssertGreaterThan(TwoFingerGesture.axisValue(-10), 0)
        XCTAssertLessThan(TwoFingerGesture.axisValue(10), 0)
        XCTAssertEqual(TwoFingerGesture.axisValue(100), -TwoFingerGesture.scrollUnitsPerPoint * 100, accuracy: 1e-9)
    }
}

final class KeyMapTests: XCTestCase {
    func testHidUsagesMapToEvdev() {
        XCTAssertEqual(KeyMap.evdev(hidUsage: 0x04), 30)   // A
        XCTAssertEqual(KeyMap.evdev(hidUsage: 0x1D), 44)   // Z
        XCTAssertEqual(KeyMap.evdev(hidUsage: 0x1E), 2)    // 1
        XCTAssertEqual(KeyMap.evdev(hidUsage: 0x27), 11)   // 0
        XCTAssertEqual(KeyMap.evdev(hidUsage: 0x28), 28)   // Return
        XCTAssertEqual(KeyMap.evdev(hidUsage: 0x29), 1)    // Escape
        XCTAssertEqual(KeyMap.evdev(hidUsage: 0x2A), 14)   // Backspace
        XCTAssertEqual(KeyMap.evdev(hidUsage: 0x2B), 15)   // Tab
        XCTAssertEqual(KeyMap.evdev(hidUsage: 0x2C), 57)   // Space
        XCTAssertEqual(KeyMap.evdev(hidUsage: 0x3A), 59)   // F1
        XCTAssertEqual(KeyMap.evdev(hidUsage: 0x45), 88)   // F12
        XCTAssertEqual(KeyMap.evdev(hidUsage: 0x4F), 106)  // Right
        XCTAssertEqual(KeyMap.evdev(hidUsage: 0x52), 103)  // Up
        XCTAssertEqual(KeyMap.evdev(hidUsage: 0xE0), 29)   // Left Ctrl
        XCTAssertEqual(KeyMap.evdev(hidUsage: 0xE1), 42)   // Left Shift
        XCTAssertEqual(KeyMap.evdev(hidUsage: 0xE2), 56)   // Left Alt
        XCTAssertEqual(KeyMap.evdev(hidUsage: 0xE3), 125)  // Left GUI (Super)
        XCTAssertEqual(KeyMap.evdev(hidUsage: 0xE7), 126)  // Right GUI
        XCTAssertNil(KeyMap.evdev(hidUsage: 0))
    }
    func testUsKeyTyping() {
        XCTAssertEqual(KeyMap.usKey(for: "a")?.0, 30); XCTAssertEqual(KeyMap.usKey(for: "a")?.1, false)
        XCTAssertEqual(KeyMap.usKey(for: "Q")?.0, 16); XCTAssertEqual(KeyMap.usKey(for: "Q")?.1, true)
        XCTAssertEqual(KeyMap.usKey(for: "!")?.0, 2); XCTAssertEqual(KeyMap.usKey(for: "!")?.1, true)
        XCTAssertEqual(KeyMap.usKey(for: "/")?.0, 53)
        XCTAssertNil(KeyMap.usKey(for: "é"))
    }
}

final class AvcTests: XCTestCase {
    let sps1080 = hex("67640028acd940780227e5c044000003000400000300f03c60c658")
    let sps768 = hex("67640020acd94056061e6f0110000003001000000303c0f1831960")
    let pps = hex("68ebe3cb22c0")

    func testParsesX264Sps() throws {
        let info = try AvcSps.parse(sps1080)
        XCTAssertEqual(info.profile, 100); XCTAssertEqual(info.level, 40)
        XCTAssertEqual(info.width, 1920); XCTAssertEqual(info.height, 1080)
        XCTAssertEqual(info.codedHeight, 1088)
        let odd = try AvcSps.parse(sps768)
        XCTAssertEqual(odd.width, 1366); XCTAssertEqual(odd.height, 768)
    }
    func testValidateRejectsMismatch() {
        XCTAssertNoThrow(try AvcSps.validate(sps1080, width: 1920, height: 1080))
        XCTAssertThrowsError(try AvcSps.validate(sps1080, width: 1280, height: 720))
    }
    func testRejectsGarbage() {
        XCTAssertThrowsError(try AvcSps.parse([0x67, 0x64]))
        XCTAssertThrowsError(try AvcSps.parse(pps))
        var truncated = sps1080; truncated.removeLast(8)
        XCTAssertThrowsError(try AvcSps.parse(truncated))
    }
    func testAnnexBSplitsParameterSets() throws {
        let idr: [UInt8] = [0x65, 0x88, 0x84, 0x00, 0x33]
        let long: [UInt8] = [0, 0, 0, 1], short: [UInt8] = [0, 0, 1], aud: [UInt8] = [0x09, 0xf0]
        var au: [UInt8] = long
        au += aud; au += long; au += sps1080; au += short; au += pps; au += short; au += idr
        let p = try AnnexB.parse(au)
        XCTAssertEqual(p.sps, sps1080); XCTAssertEqual(p.pps, pps)
        XCTAssertTrue(p.idr)
        XCTAssertEqual(p.nals.count, 4)
        XCTAssertEqual(Array(p.nals[3]), idr)
        XCTAssertThrowsError(try AnnexB.parse(au) { try AvcSps.validate($0, width: 640, height: 480) })
    }
}

final class ModelTests: XCTestCase {
    func testDestinationParsing() {
        XCTAssertEqual(ConnectionDestination.parse(" volt@lightning "), ConnectionDestination(user: "volt", host: "lightning"))
        XCTAssertEqual(ConnectionDestination.parse("a@[fd7a::1]")?.host, "fd7a::1")
        XCTAssertNil(ConnectionDestination.parse("lightning"))
        XCTAssertNil(ConnectionDestination.parse("a@b@c"))
        XCTAssertNil(ConnectionDestination.parse("a@host:22"))
        XCTAssertNil(ConnectionDestination.parse("@host"))
    }
    func testHostIdentity() {
        XCTAssertEqual(HostIdentity.key(host: "[FD7A::1]", port: 22), "7:fd7a::1:22")
        XCTAssertTrue(HostIdentity.validPin("SHA256:" + Data(repeating: 7, count: 32).base64EncodedString().replacingOccurrences(of: "=", with: "")))
        XCTAssertFalse(HostIdentity.validPin("SHA256:abc"))
        XCTAssertTrue(HostIdentity.approvalURL("https://login.tailscale.com/a/abc123"))
        XCTAssertFalse(HostIdentity.approvalURL("http://login.tailscale.com/a/abc123"))
        XCTAssertFalse(HostIdentity.approvalURL("https://login.tailscale.com.evil.example/a/x"))
        XCTAssertFalse(HostIdentity.approvalURL("https://user@login.tailscale.com/a/x"))
    }
    func testViewFit() {
        let fit = ViewFit.base(paneWidth: 1000, paneHeight: 1000, viewWidth: 1920, viewHeight: 1080, fill: false)
        XCTAssertEqual(fit.width, 1000, accuracy: 1e-9); XCTAssertEqual(fit.height, 562.5, accuracy: 1e-9); XCTAssertEqual(fit.top, 218.75, accuracy: 1e-9)
        let fill = ViewFit.base(paneWidth: 1000, paneHeight: 1000, viewWidth: 1920, viewHeight: 1080, fill: true)
        XCTAssertEqual(fill.height, 1000, accuracy: 1e-9); XCTAssertGreaterThan(fill.width, 1000)
        let local = ViewFit.toLocal(700, paneSize: 1000, baseSize: 1000, zoom: 2, pan: 50)
        XCTAssertEqual(ViewFit.toPane(local, paneSize: 1000, baseSize: 1000, zoom: 2, pan: 50), 700, accuracy: 1e-9)
        XCTAssertEqual(ViewFit.clampPan(900, 1000, 2, 1000), 500)
    }
    func testDestinationModes() {
        XCTAssertEqual(DisplayMode.parse("bogus"), .fit)
        XCTAssertEqual(StreamQuality.parse(nil), .auto)
        XCTAssertTrue(PhoneScreen.isOutput("gliff-12"))
        XCTAssertFalse(PhoneScreen.isOutput("DP-1"))
    }
}

final class PadPacketTests: XCTestCase {
    func testPadStateIsSixteenLittleEndianBytes() {
        let packet = InputPackets.padState(pad: 2, buttons: 0x4001, lx: -32768, ly: 32767, rx: 0x1234, ry: -2, lt: 7, rt: 255)
        XCTAssertEqual(packet, [0x01, 2, 0x01, 0x40, 0, 0, 0x00, 0x80, 0xff, 0x7f, 0x34, 0x12, 0xfe, 0xff, 7, 255])
    }
    func testClampsAndMasks() {
        let packet = InputPackets.padState(pad: 0, buttons: -1, lx: -40000, ly: 40000, rx: 0, ry: 0, lt: -3, rt: 900)
        XCTAssertEqual(packet.count, 16)
        XCTAssertEqual(Array(packet[2..<6]), [0xff, 0x7f, 0, 0])
        XCTAssertEqual(Array(packet[6..<10]), [0x00, 0x80, 0xff, 0x7f])
        XCTAssertEqual(packet[14], 0); XCTAssertEqual(packet[15], 255)
    }
    func testStickAndTrigger() {
        XCTAssertEqual(PadMath.stick(1, 0).0, 32767)
        XCTAssertEqual(PadMath.stick(0, 1).1, -32767) // up on GameController is -y on the wire
        XCTAssertEqual(PadMath.stick(0.05, 0.02).0, 0)
        XCTAssertEqual(PadMath.stick(.nan, 0).0, 0)
        XCTAssertEqual(PadMath.trigger(0.02), 0)
        XCTAssertEqual(PadMath.trigger(1), 255)
        XCTAssertEqual(PadMath.trigger(.nan), 0)
    }
}


/// Real libopus packets (ffmpeg, 440 Hz sine, 48 kHz stereo, 10 ms CELT frames) through the system decoder.
final class OpusDecoderTests: XCTestCase {
    static let packets = [
        "f4b5297e5cf410ef92321313d01ce3b77084240c8d62ae1ba7bccc42cd48e823e7373864dea978635f4874ce19c80392a99a5396a00e33ae812cf5fecabb01b1142de520044178d0e0c205e8178ba548ab517707735300e1900b21a38c85f0a7b1dd9417dec3d9410653f34569d567a64181f89739b89df2db2c3f94cf7218b84e6144f9be02b076b39b7990a70a4b120fc65cf3cb33eec975bafb72d56b1efb043860785dd6242d7de7cbbd432e8fc3670142763300f87da1f7891532453e6fb1e64682c8ba3b02ae2e3dac026c4088c682643b6bfb78aa149fc9b004b6db75e0a12788a27e1f2c",
        "f4b38687d8eb4315643f782ef6afb03602034bb2a3bfef849f0c51c598b84e66106c89cb55db375f720f2c36d8e1188a481fee18851d7dce9a0e73333945ac9606c07f048b883c17e629418153e4d7b955b09781a64232ca3fa70d0847d86b237bbac76008801f5e7f9f80b6e67f81ee",
        "f4ad257c3355d05cf307addad0381a378d777d9ddb687e7a35e36b67275165006dd70c2189bf2f4fe4bdc6f938006e51790dc4d148dd10ad3d0a5c6ac99a929126ff15c5d09b4a945d335c7e86538ba17a85f6775fcc62db4701f77207d07d607e1f44999981ee",
        "f4ad7729842e122f7387749f1702d9266e336c5b409a06df63306b4bdc34ef9673900a2ddff309c064a57ef0493ed5981ce984db6032ad4de602feaeb0234cfe202809e6398caa5d1463589521f8597d2bd0fc52778717d328f8b9df9140f19345aaa2f61992e382e1739b153d18461ba4491a9d53f5e24552aa807feb86655225d8898dee",
        "f4ad257c2eb155326ad4024d56e4da074077fc3e6a78af4a6e0a693779af76292d4bb10a124cdbd1f8d1498ea42f813369f2f3fdb5cf92bddc9f1c5b41a5db56b06cb2f23c22fff2fabcfe6921c200e56ce27d8c0cdb0e8756b30099910d241e81e4a991d4ca2da72cd05fef4415d9060f1124584a0de7d287d5001e57feee6446639dee",
        "f4ad25e0dec507e70d8cd915ebf563d525fd611ad0eaca7a84ecd186b23595cbae6c7594194a857496372c4a15aae2ee1fd683317467f7d900e1ce0a1702385136b84e3a9325c70876a98148eb9a587afc9b393cf4a13dfc5d177a0bd038544514639992d556f06b90025454bafeb2c664d1bd214d307f0b467e27f0da56101e3c5db48379b52855507d29fddbbff326335bee",
        "f4ad25e0aa8dd2bd02a7cc780f5f004e2c3cfd56635019b966781252a165d546872bf44f9bca5dd9f049012321459004d684d2cd086165a6383347cce58b33ff53173a349337142f0c713360e1594b6b0d6aece93de5df1dcae1e49d51cda3bac5bfbeffa023529b92a11e67d678c71cac0058a61e48a34708bb3ca0615c1e6eca92b33c91fd07fafffd7ea2201dd10a50c7ee",
        "f4ad772864abf4ede4a51dff68e864bc81237e0a9d164697f820c6c19b4c2de4fc5ce100f9673dce2d3f85385f6b7a1dee8275fc2e0bb70987c5551af7bd8ab2e10954cbd747d6740827b9db35b5133e0c8024c54a17cc24c09df2e8c7a91d1b4dfe04b35d5f0af1767429bd33c4ae38e04ecb7c46bfb2f07e7d8b34f7f5486b5a853c81b52855287d06a45dd779894843ee",
        "f4ad7729848d9533f35c4be2bc0315a915ab0dc1f732939174dd6b29c2fde9e41910451aafe5b7fa7f9fb6a98a5840fcc8478ad475ad83117bd931cef30d93a45db5e28f686dd77b9c0370b6059ea865b1e838b579c8b8a645dbe46faf4ecd512bd19c1491d4ab73e63ecfbe20b24aa46d079aaf07683f9593659cb507a31577424d78916d502807fd51f99548976319cfee",
        "f4ad257c2eb155326ad4378784f0d19d979cd951a99290a4a6e9e057595a8e7bf4b543c7ab313365f2b85647f798e62221e00313851ae4c8511d03db74db72cffab9d3067435fb6b70b1c5b00a10a4a54124130b7551391ef5486f77f5ed49d80077a1f8826dfc008fc140626d61ddcec3ea0d7eaa8137aacd8887181567c549b0aeea7988a0de6d2287d500a1e7ffeee64218c3dfee",
        "f47e84458e55f1873544be801bd1c2edf2d3611d811856d4652c8fcdb14e76df77ec28c6a08b6f951a8e0037773f84ba80001532264061e1493ba01c54d7780aa1fec000f68f07930d719950a5af67f32034ba28479c7ee48ac89713cfed98a3348c32d48f17c758f2e31aa3a91534c523200000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000001f998679fe7ce50b8aa67de32a01d89947fcf0aae1b836bc0a26476458bc88ea20136600000bd1ed93f9360094924aabc3d2668422042f55",
    ]

    func testDecodesLibopusPackets() throws {
        let decoder = try XCTUnwrap(OpusDecoder(), "system Opus decoder unavailable")
        var frames = 0, peak: Float = 0
        for packet in Self.packets {
            let pcm = try XCTUnwrap(decoder.decode(Data(hex(packet))))
            XCTAssertLessThanOrEqual(pcm.frameLength, 480) // the first packet loses the codec's pre-skip
            frames += Int(pcm.frameLength)
            let left = pcm.floatChannelData![0]
            for i in 0..<Int(pcm.frameLength) { peak = max(peak, abs(left[i])) }
        }
        XCTAssertGreaterThanOrEqual(frames, 480 * (Self.packets.count - 1))
        XCTAssertGreaterThan(peak, 0.05, "decoded audio is silent")
        XCTAssertNil(decoder.decode(Data()))
    }

    func testAudioPacketHeader() {
        let raw = Data([7, 0, 0, 0, 2] + hex(Self.packets[0]))
        let packet = AudioPacket.parse(raw)
        XCTAssertEqual(packet?.sequence, 7); XCTAssertEqual(packet?.flags, 2)
        XCTAssertEqual(packet?.opus.count, raw.count - 5)
        XCTAssertNil(AudioPacket.parse(Data([1, 2, 3, 4, 5])))
    }
}

/// Feeds a real 2560x1080 H.264 stream (x264, no B-frames, 30 access units, ~10 Mbit/s) through
/// VideoDecoder and measures where the flow ACK can go: at admission (build 8) versus after the
/// picture is out (build 6 acked after a synchronous decode plus WaitForAsynchronousFrames).
final class VideoPipelineBenchmark: XCTestCase {
    static func accessUnits(_ bytes: [UInt8]) -> [[UInt8]] {
        var starts: [Int] = []
        var i = 0
        while i + 4 < bytes.count {
            let three = bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 1 && bytes[i + 3] & 31 == 9
            let four = bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 0 && bytes[i + 3] == 1 && bytes[i + 4] & 31 == 9
            if three || four { starts.append(i); i += 4 } else { i += 1 }
        }
        let ends = Array(starts.dropFirst()) + [bytes.count]
        return zip(starts, ends).map { Array(bytes[$0..<$1]) }
    }

    func testAdmissionVersusDecodeLatency() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "bench-2560x1080", withExtension: "h264"))
        let units = Self.accessUnits([UInt8](try Data(contentsOf: url)))
        XCTAssertEqual(units.count, 30)
        // Warm VideoToolbox up first so neither path pays the cold start.
        let warm = LegacySyncDecoder()
        for unit in units { _ = try warm.frame(unit) }
        warm.close()
        let decoder = VideoDecoder(layer: AVSampleBufferDisplayLayer())
        try decoder.configure(width: 2560, height: 1080)
        let lock = NSLock()
        var shownAt: [Int: Double] = [:]
        var decodeTimes: [Double] = []
        decoder.onShown = { n, seconds in lock.lock(); shownAt[n] = CACurrentMediaTime(); decodeTimes.append(seconds); lock.unlock() }
        var admit: [Double] = [], submitted: [Double] = []
        for (n, unit) in units.enumerated() {
            let t0 = CACurrentMediaTime()
            XCTAssertTrue(try decoder.frame(unit, generation: n), "frame \(n) not admitted")
            admit.append(CACurrentMediaTime() - t0); submitted.append(t0)
            Thread.sleep(forTimeInterval: 1.0 / 60)
        }
        decoder.close()
        XCTAssertFalse(decoder.takeFailure())
        lock.lock(); let out = shownAt; let decodes = decodeTimes; lock.unlock()
        XCTAssertEqual(out.count, units.count, "every access unit produces a picture")
        let pictureOut = (0..<units.count).compactMap { n in out[n].map { $0 - submitted[n] } }
        func ms(_ v: [Double]) -> String {
            let s = v.sorted(); guard !s.isEmpty else { return "n/a" }
            return String(format: "median %.2f ms, p90 %.2f ms, max %.2f ms", s[s.count / 2] * 1000, s[min(s.count - 1, s.count * 9 / 10)] * 1000, s.last! * 1000)
        }
        #if DEBUG
        let configuration = "Debug"
        #else
        let configuration = "Release"
        #endif
        let legacy = LegacySyncDecoder()
        var legacyAck: [Double] = []
        for unit in units {
            let t0 = CACurrentMediaTime()
            XCTAssertTrue(try legacy.frame(unit))
            legacyAck.append(CACurrentMediaTime() - t0)
            Thread.sleep(forTimeInterval: 1.0 / 60)
        }
        legacy.close()
        print("BENCH [\(configuration)] ack at admission (build 8): \(ms(admit))")
        print("BENCH [\(configuration)] ack after synchronous decode (build 6 path): \(ms(legacyAck))")
        print("BENCH [\(configuration)] picture out after submission (build 8): \(ms(pictureOut))")
        print("BENCH [\(configuration)] VideoToolbox decode: \(ms(decodes))")
    }
}


/// The build 6 decode path, kept only to measure it: synchronous VTDecompressionSessionDecodeFrame
/// plus WaitForAsynchronousFrames per frame; the flow ACK was sent after this returned.
final class LegacySyncDecoder {
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private let layer = AVSampleBufferDisplayLayer()
    func frame(_ data: [UInt8]) throws -> Bool {
        let p = try AnnexB.parse(data)
        if session == nil, let sps = p.sps, let pps = p.pps {
            var description: CMFormatDescription?
            _ = sps.withUnsafeBufferPointer { s in pps.withUnsafeBufferPointer { q in
                CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: 2,
                    parameterSetPointers: [s.baseAddress!, q.baseAddress!], parameterSetSizes: [s.count, q.count], nalUnitHeaderLength: 4, formatDescriptionOut: &description) } }
            let attributes: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any]()]
            VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: description!, decoderSpecification: nil,
                imageBufferAttributes: attributes as CFDictionary, outputCallback: nil, decompressionSessionOut: &session)
            VTSessionSetProperty(session!, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
            format = description
        }
        guard let session, let format else { return false }
        var avcc = [UInt8]()
        for nal in p.nals where ![7, 8, 9].contains(nal.first! & 31) {
            let n = UInt32(nal.count)
            avcc.append(contentsOf: [UInt8(n >> 24), UInt8((n >> 16) & 255), UInt8((n >> 8) & 255), UInt8(n & 255)]); avcc.append(contentsOf: nal)
        }
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: avcc.count, blockAllocator: kCFAllocatorDefault,
                                           customBlockSource: nil, offsetToData: 0, dataLength: avcc.count, flags: 0, blockBufferOut: &block)
        _ = avcc.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block!, offsetIntoDestination: 0, dataLength: avcc.count) }
        var sample: CMSampleBuffer?; var size = avcc.count
        CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 0,
                                  sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        var produced = false
        var info = VTDecodeInfoFlags()
        let result = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample!, flags: [], infoFlagsOut: &info) { [layer] status, _, image, _, _ in
            guard status == noErr, let image else { return }
            var d: CMVideoFormatDescription?; CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image, formatDescriptionOut: &d)
            var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
            var out: CMSampleBuffer?
            CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image, formatDescription: d!, sampleTiming: &timing, sampleBufferOut: &out)
            layer.enqueue(out!); produced = true
        }
        guard result == noErr else { return false }
        VTDecompressionSessionWaitForAsynchronousFrames(session)
        return produced
    }
    func close() { if let session { VTDecompressionSessionInvalidate(session) }; session = nil }
}
