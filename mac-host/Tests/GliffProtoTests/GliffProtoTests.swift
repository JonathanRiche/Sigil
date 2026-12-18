import XCTest
@testable import GliffProto

func unhex(_ s: String) -> [UInt8] {
    var out: [UInt8] = []
    var i = s.startIndex
    while i < s.endIndex {
        let j = s.index(i, offsetBy: 2)
        out.append(UInt8(s[i..<j], radix: 16)!)
        i = j
    }
    return out
}

func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined() }

final class CBORTests: XCTestCase {
    func testRoundTripAllTypes() throws {
        let v: CBOR = .array([
            .unsigned(0), .unsigned(23), .unsigned(24), .unsigned(255), .unsigned(256), .unsigned(65536),
            .unsigned(UInt64.max), .negative(-1), .negative(-1000), .bytes([1, 2, 3]), .text("héllo 🌱"),
            .bool(true), .bool(false), .null, .float(1.5), .array([]),
        ])
        XCTAssertEqual(try CBORDecoder.decode(CBOREncoder.encode(v)), v)
    }

    func testIntegerEncodingIsMinimal() {
        XCTAssertEqual(CBOREncoder.encode(.unsigned(23)), [0x17])
        XCTAssertEqual(CBOREncoder.encode(.unsigned(24)), [0x18, 24])
        XCTAssertEqual(CBOREncoder.encode(.unsigned(1920)), [0x19, 0x07, 0x80])
        XCTAssertEqual(CBOREncoder.encode(.unsigned(100_000)), [0x1a, 0x00, 0x01, 0x86, 0xa0])
        XCTAssertEqual(CBOREncoder.encode(.negative(-1)), [0x20])
        XCTAssertEqual(CBOREncoder.encode(.float(1.0)), [0xfb, 0x3f, 0xf0, 0, 0, 0, 0, 0, 0])
    }

    func testDecodesHalfAndSingleFloats() throws {
        XCTAssertEqual(try CBORDecoder.decode([0xf9, 0x3c, 0x00]), .float(1.0))
        XCTAssertEqual(try CBORDecoder.decode([0xfa, 0x40, 0x00, 0x00, 0x00]), .float(2.0))
    }

    func testRejectsHostileInput() {
        XCTAssertThrowsError(try CBORDecoder.decode(unhex("9bffffffffffffffff")))  // huge array
        XCTAssertThrowsError(try CBORDecoder.decode([0x9f, 0xff]))  // indefinite
        XCTAssertThrowsError(try CBORDecoder.decode([0x61, 0xff]))  // invalid UTF-8
        XCTAssertThrowsError(try CBORDecoder.decode([0, 0]))  // trailing
        XCTAssertThrowsError(try CBORDecoder.decode(Array(repeating: 0x81, count: 18) + [0]))  // depth
        XCTAssertThrowsError(try CBORDecoder.decode([0x19, 0x01]))  // truncated
    }
}

final class FrameTests: XCTestCase {
    func testEveryFragmentationYieldsTheSameFrames() throws {
        let a = encodeFrame(body: [0x80], payload: [])
        let b = encodeFrame(body: [0x82, 0x01, 0x80], payload: [9, 8, 7])
        let bytes = a + b + a
        for split in 0...bytes.count {
            var r = FrameReader()
            var frames: [Frame] = []
            r.feed(Array(bytes[..<split]))
            while let f = try r.next() { frames.append(f) }
            r.feed(Array(bytes[split...]))
            while let f = try r.next() { frames.append(f) }
            XCTAssertEqual(frames, [Frame(body: [0x80]), Frame(body: [0x82, 0x01, 0x80], payload: [9, 8, 7]),
                                    Frame(body: [0x80])])
            XCTAssertFalse(r.hasPartial)
        }
        var r = FrameReader()
        var count = 0
        for byte in bytes {
            r.feed([byte])
            while try r.next() != nil { count += 1 }
        }
        XCTAssertEqual(count, 3)
    }

    func testBadHeadersAreRejected() {
        var r = FrameReader()
        r.feed(le32(0) + le32(0))
        XCTAssertThrowsError(try r.next())
        var r2 = FrameReader(maxPayload: 16)
        r2.feed(le32(1) + le32(17))
        XCTAssertThrowsError(try r2.next())
        var r3 = FrameReader()
        r3.feed(le32(UInt32(FrameLimits.maxBody + 1)) + le32(0))
        XCTAssertThrowsError(try r3.next())
    }

    func testPartialFrameIsReported() throws {
        var r = FrameReader()
        r.feed(Array(encodeFrame(body: [0x80], payload: [1, 2]).dropLast()))
        XCTAssertNil(try r.next())
        XCTAssertTrue(r.hasPartial)
    }
}

final class MessageTests: XCTestCase {
    func decode(_ h: String, payload: [UInt8] = []) throws -> ClientMessage {
        try decodeClientMessage(Frame(body: unhex(h), payload: payload))
    }

    /// Golden client encodings, from Sigil's core/src/protocol.rs tests (which
    /// match upstream gliff-proto).
    func testSigilClientGoldens() throws {
        XCTAssertEqual(try decode("820282181ef5"), .key(code: 30, pressed: true))
        XCTAssertEqual(try decode("820780"), .requestKeyframe)
        XCTAssertEqual(try decode("820682182a1903e8"), .frameAck(frameId: 42, decodedAtMs: 1000))
        XCTAssertEqual(
            try decode("8200830160858101190780190438810280"),
            .hello(version: 1, keymap: "", caps: ClientCaps(codecs: [1], maxWidth: 1920, maxHeight: 1080,
                                                           chroma: [2], features: [])))
        XCTAssertEqual(try decode("820c80"), .bye)
    }

    func testOtherVersionHelloIsRecognised() throws {
        // [0, [2, ...anything]]
        XCTAssertEqual(try decode("8200820263787878"), .helloOtherVersion(2))
    }

    func testClientMessagesAsSigilEncodesThem() throws {
        // Resize [w, h, f32 scale]
        XCTAssertEqual(try decode("8201831907801904" + "38" + "fa40000000"),
                       .resize(width: 1920, height: 1080, scale: 2.0))
        // Motion [f64, f64]
        let motion = CBOREncoder.encode(.array([.unsigned(3), .array([.float(10.5), .float(-2)])]))
        XCTAssertEqual(try decodeClientMessage(Frame(body: motion)), .pointerMotion(x: 10.5, y: -2))
        // Axis [axis, value, null, stop]
        let axis = CBOREncoder.encode(.array([.unsigned(5), .array([.unsigned(0), .float(-3.25), .null, .bool(false)])]))
        XCTAssertEqual(try decodeClientMessage(Frame(body: axis)),
                       .pointerAxis(horizontal: false, value: -3.25, discrete: nil, stop: false))
        // Clipboard offer [serial, [mime], []]
        let offer = CBOREncoder.encode(.array([.unsigned(8), .array([.unsigned(7), .array([.text(textMime)]), .array([])])]))
        XCTAssertEqual(try decodeClientMessage(Frame(body: offer)),
                       .clipboardOffer(serial: 7, mimeTypes: [textMime], fileCount: 0))
        // Clipboard request [id, serial, [0, [mime]]]
        let req = CBOREncoder.encode(.array([.unsigned(9), .array([
            .unsigned(3), .unsigned(4), .array([.unsigned(0), .array([.text("text/plain")])]),
        ])]))
        XCTAssertEqual(try decodeClientMessage(Frame(body: req)),
                       .clipboardRequest(id: 3, serial: 4, item: .mime("text/plain")))
        // Clipboard data [id, 0, len, true] + payload
        let data = CBOREncoder.encode(.array([.unsigned(10), .array([.unsigned(3), .unsigned(0), .unsigned(4), .bool(true)])]))
        XCTAssertEqual(try decodeClientMessage(Frame(body: data, payload: Array("text".utf8))),
                       .clipboardData(id: 3, offset: 0, dataLength: 4, done: true))
        XCTAssertThrowsError(try decodeClientMessage(Frame(body: data, payload: [1])))
        XCTAssertEqual(try decode("8210811903e8"), .pong(t: 1000))
        XCTAssertEqual(try decode("820b8105"), .ping(t: 5))
    }

    func testUnknownVariantIsSkipped() throws {
        XCTAssertEqual(try decode("82186380", payload: [1, 2]), .unknown(variant: 99))
    }

    /// Server goldens, as decoded by Sigil's core/src/protocol.rs tests.
    func testServerGoldens() {
        XCTAssertEqual(
            hex(ServerMessage.helloAck(headless: true, output: "o",
                                       outputs: [OutputInfo(name: "o", width: 1920, height: 1080, scaleMilli: 1000)]).body),
            "8200840182f5616f8184616f1907801904381903e880")
        XCTAssertEqual(hex(ServerMessage.error(code: 1, message: "m").body), "82098301616d01")
        XCTAssertEqual(hex(ServerMessage.videoFrame(frameId: 1, ptsUs: 2, keyframe: true, dataLength: 3).body),
                       "8202860102f5800300")
        XCTAssertEqual(hex(ServerMessage.ping(t: 7).body), "820c8107")
        XCTAssertEqual(hex(ServerMessage.pong(t: 7, serverNowMs: 8).body), "8208820708")
    }

    func testStreamConfigLayout() throws {
        let body = ServerMessage.streamConfig(StreamConfig(width: 1920, height: 1080, scaleMilli: 1000,
                                                           viewWidth: 1920, viewHeight: 1080, fpsCap: 60)).body
        let v = try CBORDecoder.decode(body)
        XCTAssertEqual(v, .array([.unsigned(1), .array([
            .unsigned(1), .unsigned(2), .unsigned(0), .unsigned(1920), .unsigned(1080), .unsigned(1000),
            .bytes([]), .null, .unsigned(1920), .unsigned(1080), .unsigned(60),
        ])]))
    }

    func testCursorMessages() throws {
        let shape = try CBORDecoder.decode(ServerMessage.cursorShape(id: 1, width: 32, height: 32, hotX: 4, hotY: 5,
                                                                     argbLength: 4096).body)
        XCTAssertEqual(shape, .array([.unsigned(3), .array([.unsigned(1), .unsigned(32), .unsigned(32), .unsigned(4),
                                                             .unsigned(5), .unsigned(4096)])]))
        let pos = try CBORDecoder.decode(ServerMessage.cursorPos(x: 1.5, y: -2, shapeId: 1, visible: true).body)
        XCTAssertEqual(pos, .array([.unsigned(4), .array([.float(1.5), .float(-2), .unsigned(1), .bool(true)])]))
    }

    func testClipboardServerMessages() throws {
        XCTAssertEqual(try CBORDecoder.decode(ServerMessage.clipboardOffer(serial: 2, mimeTypes: [textMime]).body),
                       .array([.unsigned(5), .array([.unsigned(2), .array([.text(textMime)]), .array([])])]))
        XCTAssertEqual(try CBORDecoder.decode(ServerMessage.clipboardRequest(id: 1, serial: 2, mime: textMime).body),
                       .array([.unsigned(6), .array([.unsigned(1), .unsigned(2),
                                                     .array([.unsigned(0), .array([.text(textMime)])])])]))
        XCTAssertEqual(try CBORDecoder.decode(ServerMessage.clipboardData(id: 1, offset: 0, dataLength: 3, done: true).body),
                       .array([.unsigned(7), .array([.unsigned(1), .unsigned(0), .unsigned(3), .bool(true)])]))
    }

    func testHostIPCRoundTrip() {
        for r in [HostIPC.Request.stream(output: nil, headless: false), .stream(output: "display-1", headless: true), .status] {
            let line = HostIPC.encode(r)
            XCTAssertEqual(HostIPC.parse(String(line.dropLast())), r)
        }
        XCTAssertNil(HostIPC.parse("nonsense"))
    }
}

final class KeymapTests: XCTestCase {
    func testLettersDigitsAndCommonKeys() {
        XCTAssertEqual(Keymap.map(evdev: 30), .key(0x00, numericPad: false, function: false))  // A
        XCTAssertEqual(Keymap.map(evdev: 44), .key(0x06, numericPad: false, function: false))  // Z
        XCTAssertEqual(Keymap.map(evdev: 16), .key(0x0C, numericPad: false, function: false))  // Q
        XCTAssertEqual(Keymap.map(evdev: 2), .key(0x12, numericPad: false, function: false))  // 1
        XCTAssertEqual(Keymap.map(evdev: 11), .key(0x1D, numericPad: false, function: false))  // 0
        XCTAssertEqual(Keymap.map(evdev: 28), .key(0x24, numericPad: false, function: false))  // Return
        XCTAssertEqual(Keymap.map(evdev: 14), .key(0x33, numericPad: false, function: false))  // Backspace
        XCTAssertEqual(Keymap.map(evdev: 111), .key(0x75, numericPad: false, function: true))  // Forward delete
        XCTAssertEqual(Keymap.map(evdev: 1), .key(0x35, numericPad: false, function: false))  // Esc
        XCTAssertEqual(Keymap.map(evdev: 57), .key(0x31, numericPad: false, function: false))  // Space
        XCTAssertEqual(Keymap.map(evdev: 103), .key(0x7E, numericPad: true, function: true))  // Up
        XCTAssertEqual(Keymap.map(evdev: 59), .key(0x7A, numericPad: false, function: true))  // F1
        XCTAssertEqual(Keymap.map(evdev: 88), .key(0x6F, numericPad: false, function: true))  // F12
        XCTAssertEqual(Keymap.map(evdev: 96), .key(0x4C, numericPad: true, function: false))  // KP Enter
    }

    func testModifiersSuperIsCommand() {
        XCTAssertEqual(Keymap.map(evdev: 125), .modifier(0x37, .command, deviceBit: 0x08))
        XCTAssertEqual(Keymap.map(evdev: 126), .modifier(0x36, .command, deviceBit: 0x10))
        XCTAssertEqual(Keymap.map(evdev: 56), .modifier(0x3A, .option, deviceBit: 0x20))
        XCTAssertEqual(Keymap.map(evdev: 100), .modifier(0x3D, .option, deviceBit: 0x40))
        XCTAssertEqual(Keymap.map(evdev: 29), .modifier(0x3B, .control, deviceBit: 0x01))
        XCTAssertEqual(Keymap.map(evdev: 97), .modifier(0x3E, .control, deviceBit: 0x2000))
        XCTAssertEqual(Keymap.map(evdev: 42), .modifier(0x38, .shift, deviceBit: 0x02))
        XCTAssertEqual(Keymap.map(evdev: 54), .modifier(0x3C, .shift, deviceBit: 0x04))
        XCTAssertEqual(Keymap.map(evdev: 58), .modifier(0x39, .capsLock, deviceBit: 0))
    }

    func testMediaKeys() {
        XCTAssertEqual(Keymap.map(evdev: 115), .media(Keymap.nxSoundUp))
        XCTAssertEqual(Keymap.map(evdev: 164), .media(Keymap.nxPlay))
    }

    /// Every key Sigil's on-screen keyboards and physical-key table can send.
    func testEverySigilKeyIsMapped() {
        let sent: [UInt32] = Array(1...58) + [63, 69, 70, 74, 78, 83, 87, 88, 96, 97, 98, 99, 100] + Array(102...111)
            + [117, 119, 121, 125, 126, 127]
        for code in sent {
            XCTAssertNotNil(Keymap.map(evdev: code), "evdev \(code) unmapped")
        }
    }

    func testNoTwoUSKeysShareAMacKeycode() {
        var seen: [UInt16: UInt32] = [:]
        for code in UInt32(1)...UInt32(127) {
            guard case let .key(vk, _, _)? = Keymap.map(evdev: code) else { continue }
            if [92, 93, 94, 85, 99, 70, 119].contains(code) { continue }  // intentional aliases
            XCTAssertNil(seen[vk], "evdev \(code) and \(seen[vk] ?? 0) both map to \(vk)")
            seen[vk] = code
        }
    }
}

final class VideoTests: XCTestCase {
    func testAVCCToAnnexBWithParameterSets() {
        let sps: [UInt8] = [0x67, 0x64, 0x00, 0x28]
        let pps: [UInt8] = [0x68, 0xee]
        let avcc: [UInt8] = [0, 0, 0, 3, 0x06, 0x05, 0x01, 0, 0, 0, 2, 0x65, 0x88]
        let out = AnnexB.fromAVCC(avcc, parameterSets: [sps, pps])!
        XCTAssertEqual(out, [0, 0, 0, 1] + sps + [0, 0, 0, 1] + pps + [0, 0, 0, 1, 0x06, 0x05, 0x01, 0, 0, 0, 1, 0x65, 0x88])
        XCTAssertEqual(AnnexB.nalTypes(out), [7, 8, 6, 5])
    }

    func testInBandParameterSetsAreNotDuplicated() {
        let avcc: [UInt8] = [0, 0, 0, 2, 0x67, 0x42, 0, 0, 0, 1, 0x65]
        XCTAssertEqual(AnnexB.nalTypes(AnnexB.fromAVCC(avcc, parameterSets: [[0x67, 0x64], [0x68]])!), [7, 8, 5])
        XCTAssertEqual(AnnexB.nalTypes(AnnexB.fromAVCC(avcc)!), [7, 5])
    }

    func testTruncatedAVCCIsRejected() {
        XCTAssertNil(AnnexB.fromAVCC([0, 0, 0, 9, 0x65]))
        XCTAssertNil(AnnexB.fromAVCC([0, 0]))
    }

    func testFitNeverUpscalesAndKeepsEvenSides() {
        XCTAssert(StreamGeometry.fit(outputWidth: 1920, outputHeight: 1080, boxWidth: 3840, boxHeight: 2160) == (1920, 1080))
        XCTAssert(StreamGeometry.fit(outputWidth: 3840, outputHeight: 2160, boxWidth: 1920, boxHeight: 1200) == (1920, 1080))
        XCTAssert(StreamGeometry.fit(outputWidth: 2560, outputHeight: 1440, boxWidth: 1000, boxHeight: 1000) == (1000, 562))
        XCTAssert(StreamGeometry.fit(outputWidth: 5120, outputHeight: 2880, boxWidth: 5120, boxHeight: 2880) == (3840, 2160))
        let odd = StreamGeometry.fit(outputWidth: 1366, outputHeight: 769, boxWidth: 4000, boxHeight: 4000)
        XCTAssertEqual(odd.0 % 2, 0)
        XCTAssertEqual(odd.1 % 2, 0)
    }

    func testEffectiveScale() {
        XCTAssertEqual(StreamGeometry.scaleMilli(outputScale: 2, outputWidth: 3840, streamWidth: 1920), 1000)
        XCTAssertEqual(StreamGeometry.scaleMilli(outputScale: 1, outputWidth: 1920, streamWidth: 1920), 1000)
        XCTAssertEqual(StreamGeometry.scaleMilli(outputScale: 2, outputWidth: 2880, streamWidth: 2880), 2000)
    }
}
