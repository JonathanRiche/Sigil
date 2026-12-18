import XCTest
@testable import GliffProto

/// The first lines of the Sigil core's fixed helpers (core/src/desktop.py,
/// core/src/audio_helper.py, core/src/input_helper.py), as sent over SSH.
let desktopScript = "# Fixed authenticated desktop integration. No client shell fragments.\nimport sys,json\n"
let audioScript = "# Fixed desktop-audio helper on one long-lived channel: captures the monitor of\n# the default sink\nimport os\n"
let inputScript = "# Fixed controller and relative-pointer helper on one long-lived channel.\nimport os\n"

final class SigilHelperTests: XCTestCase {
    func testDesktopActionsAreRecognised() {
        // `python3 -c '<script>' 17 ` reaches us as three arguments (the empty identity vanishes).
        XCTAssertEqual(SigilHelper.classify(["-c", desktopScript, "17"]), .action(kind: 17, identity: ""))
        XCTAssertEqual(SigilHelper.classify(["-c", desktopScript, "1"]), .action(kind: 1, identity: ""))
        XCTAssertEqual(SigilHelper.classify(["-c", desktopScript, "22"]), .action(kind: 22, identity: ""))
        XCTAssertEqual(SigilHelper.classify(["-c", desktopScript, "15"]), .action(kind: 15, identity: ""))
        XCTAssertEqual(SigilHelper.classify(["-c", desktopScript, "18", "com.apple.Safari"]),
                       .action(kind: 18, identity: "com.apple.Safari"))
        XCTAssertEqual(SigilHelper.classify(["-c", desktopScript, "2", "0x1a2b"]), .action(kind: 2, identity: "0x1a2b"))
        XCTAssertEqual(SigilHelper.classify(["-c", desktopScript, "16", "com.apple.finder"]),
                       .action(kind: 16, identity: "com.apple.finder"))
    }

    func testMalformedDesktopActionsAreRejected() {
        XCTAssertEqual(SigilHelper.classify(["-c", desktopScript]), .rejected)
        XCTAssertEqual(SigilHelper.classify(["-c", desktopScript, "18", "x; rm -rf ~"]), .rejected)
        XCTAssertEqual(SigilHelper.classify(["-c", desktopScript, "18", ""]), .rejected)
        XCTAssertEqual(SigilHelper.classify(["-c", desktopScript, "2", "1234"]), .rejected)
        XCTAssertEqual(SigilHelper.classify(["-c", desktopScript, "17", "extra"]), .rejected)
        XCTAssertEqual(SigilHelper.classify(["-c", desktopScript, "99"]), .rejected)
        XCTAssertEqual(SigilHelper.classify(["-c", desktopScript, "-1"]), .rejected)
        XCTAssertEqual(SigilHelper.classify(["-c", desktopScript, "15", "text as argument"]), .rejected)
        XCTAssertEqual(SigilHelper.classify(["-c", audioScript, "1"]), .rejected)
    }

    func testAudioIsRecognisedAndEverythingElsePassesThrough() {
        XCTAssertEqual(SigilHelper.classify(["-c", audioScript]), .audio)
        XCTAssertEqual(SigilHelper.classify(["-c", inputScript]), .passthrough)
        XCTAssertEqual(SigilHelper.classify([]), .passthrough)
        XCTAssertEqual(SigilHelper.classify(["-c", "print(1)"]), .passthrough)
        XCTAssertEqual(SigilHelper.classify(["script.py", "-c", desktopScript]), .passthrough)
        XCTAssertEqual(SigilHelper.classify(["-m", "venv", "x"]), .passthrough)
        XCTAssertEqual(SigilHelper.classify(["-c", " " + desktopScript, "1"]), .passthrough)
    }

    func testIdentityValidationMatchesTheCore() {
        XCTAssertTrue(DesktopAction.valid(kind: 2, identity: "0x" + String(repeating: "f", count: 16)))
        XCTAssertFalse(DesktopAction.valid(kind: 2, identity: "0x" + String(repeating: "f", count: 17)))
        XCTAssertFalse(DesktopAction.valid(kind: 2, identity: "0x"))
        XCTAssertTrue(DesktopAction.valid(kind: 5, identity: "123456789"))
        XCTAssertFalse(DesktopAction.valid(kind: 5, identity: "1234567890"))
        XCTAssertTrue(DesktopAction.valid(kind: 16, identity: "org.mozilla.firefox"))
        XCTAssertFalse(DesktopAction.valid(kind: 16, identity: ".hidden"))
        XCTAssertFalse(DesktopAction.valid(kind: 16, identity: String(repeating: "a", count: 129)))
        XCTAssertTrue(DesktopAction.valid(kind: 19, identity: "3/gliff-1234"))
        XCTAssertFalse(DesktopAction.valid(kind: 19, identity: "0/gliff-1234"))
        XCTAssertFalse(DesktopAction.valid(kind: 19, identity: "3/DP-1"))
        XCTAssertTrue(DesktopAction.valid(kind: 20, identity: "0xabc/gliff-1"))
        XCTAssertTrue(DesktopAction.valid(kind: 21, identity: "gliff-99"))
        XCTAssertFalse(DesktopAction.valid(kind: 1, identity: "x"))
    }

    func testHostIPCActionAndAudioRoundTrip() {
        for r in [HostIPC.Request.action(kind: 17, identity: ""), .action(kind: 18, identity: "com.apple.Safari"),
                  .action(kind: 2, identity: "0x100000123"), .action(kind: 15, identity: ""), .audio] {
            XCTAssertEqual(HostIPC.parse(String(HostIPC.encode(r).dropLast())), r)
        }
        XCTAssertNil(HostIPC.parse("SIGIL-HOST 1 action 18 bad;name"))
        XCTAssertNil(HostIPC.parse("SIGIL-HOST 1 action 1 x"))
        XCTAssertNil(HostIPC.parse("SIGIL-HOST 1 action 1000 -"))
        XCTAssertNil(HostIPC.parse("SIGIL-HOST 1 action 18  com.apple.Safari"))
        XCTAssertNil(HostIPC.parse("SIGIL-HOST 1 audio extra"))
    }
}

final class MacAddressTests: XCTestCase {
    func testWindowsAndAppsRoundTrip() {
        XCTAssertEqual(MacAddress.window(0x1a2b).string, "0x1a2b")
        XCTAssertEqual(MacAddress.app(123).string, "0x10000007b")
        for a in [MacAddress.window(1), .window(UInt32.max), .app(1), .app(Int32.max)] {
            XCTAssertEqual(MacAddress.parse(a.string), a)
            XCTAssertTrue(DesktopAction.windowAddress(a.string))
        }
        XCTAssertNil(MacAddress.parse("0x0"))
        XCTAssertNil(MacAddress.parse("0x200000001"))
        XCTAssertNil(MacAddress.parse("0x100000000"))
        XCTAssertNil(MacAddress.parse("12"))
    }
}

final class DesktopPayloadTests: XCTestCase {
    func testAppListIsSortedUniqueAndBounded() throws {
        let json = DesktopAction.appListJSON([
            ("com.apple.Safari", "Safari"), ("com.apple.finder", "Finder"), ("com.apple.Safari", "Safari again"),
            ("bad id", "Nope"), ("org.example.blank", "  "), ("org.example.ctl", "Ter\u{7}minal"),
        ])
        let list = try JSONSerialization.jsonObject(with: Data(json)) as! [[String]]
        XCTAssertEqual(list, [["com.apple.finder", "Finder"], ["com.apple.Safari", "Safari"], ["org.example.ctl", "Terminal"]])
        let many = (0..<1000).map { ("org.example.app\($0)", String(repeating: "N", count: 60) + "\($0)") }
        let big = DesktopAction.appListJSON(many)
        XCTAssertLessThanOrEqual(big.count, 60000)
        XCTAssertLessThanOrEqual((try JSONSerialization.jsonObject(with: Data(big)) as! [[String]]).count, 400)
    }

    func testIconPayload() {
        XCTAssertEqual(DesktopAction.iconPayload(label: "Finder", png: [0x89, 0x50]), [6] + Array("Finder".utf8) + [0x89, 0x50])
        XCTAssertEqual(DesktopAction.iconPayload(label: "", png: [1]), [0, 1])
        XCTAssertNil(DesktopAction.iconPayload(label: "", png: nil))
        let long = DesktopAction.iconPayload(label: String(repeating: "é", count: 40), png: nil)!
        XCTAssertEqual(Int(long[0]), 64)
        XCTAssertNotNil(String(bytes: long[1...], encoding: .utf8))
        XCTAssertEqual(DesktopAction.iconPayload(label: "A", png: [UInt8](repeating: 0, count: 60001)), [1, 65])
    }

    func testSanitizedClass() {
        XCTAssertEqual(DesktopAction.sanitizedClass("My App"), "My-App")
        XCTAssertEqual(DesktopAction.sanitizedClass("--x"), "x")
        XCTAssertNil(DesktopAction.sanitizedClass("..."))
    }
}

final class AudioWireTests: XCTestCase {
    func testRecordsMatchTheCoreParser() {
        XCTAssertEqual(AudioWire.header, Array("SIGIL-AUDIO 1 opus 48000 2 480\n".utf8))
        XCTAssertEqual(AudioWire.status(1), [2, 1, 0, 1])
        XCTAssertEqual(AudioWire.audio(sequence: 0x0403_0201, flags: 2, packet: [0xf4, 0xff, 0xfe]),
                       [1, 8, 0, 1, 2, 3, 4, 2, 0xf4, 0xff, 0xfe])
    }

    func testQueueFlagsFirstThenGapsAndDropsOldest() {
        var q = AudioOutQueue(limit: 3)
        q.status(AudioWire.streaming)
        for s in 0..<5 { q.audio(sequence: UInt32(s), packet: [0xf4, UInt8(s)], gap: false) }
        XCTAssertEqual(q.dropped, 2)
        XCTAssertEqual(q.take(), [2, 1, 0, 1])
        // Records 0 and 1 were dropped; 2 is still the first audio record taken, so it says "first".
        XCTAssertEqual(q.take(), AudioWire.audio(sequence: 2, flags: AudioWire.flagFirst, packet: [0xf4, 2]))
        XCTAssertEqual(q.take(), AudioWire.audio(sequence: 3, flags: 0, packet: [0xf4, 3]))
        XCTAssertEqual(q.take(), AudioWire.audio(sequence: 4, flags: 0, packet: [0xf4, 4]))
        XCTAssertNil(q.take())
        for s in 5..<10 { q.audio(sequence: UInt32(s), packet: [0xf4], gap: false) }
        XCTAssertEqual(q.take(), AudioWire.audio(sequence: 7, flags: AudioWire.flagGap, packet: [0xf4]))
        XCTAssertEqual(q.take(), AudioWire.audio(sequence: 8, flags: 0, packet: [0xf4]))
        q.finish(AudioWire.captureFailed)
        XCTAssertEqual(q.take(), [2, 1, 0, 5])
        XCTAssertTrue(q.isEmpty)
    }
}
