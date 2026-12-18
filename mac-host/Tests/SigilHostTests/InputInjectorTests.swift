import AppKit
import CoreGraphics
import XCTest
@testable import SigilHost

/// Builds the CGEvents the injector would post, without posting them.
final class InputInjectorTests: XCTestCase {
    var events: [CGEvent] = []
    var injector: InputInjector!

    override func setUp() {
        events = []
        injector = InputInjector(bounds: CGRect(x: 100, y: 50, width: 1920, height: 1080))
        injector.sink = { [unowned self] in self.events.append($0) }
    }

    func run(_ f: () -> Void) { injector.queue.sync(execute: f) }
    func vk(_ e: CGEvent) -> Int64 { e.getIntegerValueField(.keyboardEventKeycode) }

    func testSuperCIsCommandC() {
        run {
            injector.key(125, pressed: true)  // Super
            injector.key(46, pressed: true)  // C
            injector.key(46, pressed: false)
            injector.key(125, pressed: false)
        }
        XCTAssertEqual(events.count, 4)
        XCTAssertEqual(events[0].type, .flagsChanged)
        XCTAssertEqual(vk(events[0]), 0x37)
        XCTAssertTrue(events[0].flags.contains(.maskCommand))
        XCTAssertEqual(events[1].type, .keyDown)
        XCTAssertEqual(vk(events[1]), 0x08)  // kVK_ANSI_C
        XCTAssertTrue(events[1].flags.contains(.maskCommand))
        XCTAssertEqual(events[2].type, .keyUp)
        XCTAssertEqual(events[3].type, .flagsChanged)
        XCTAssertFalse(events[3].flags.contains(.maskCommand))
    }

    func testShiftAndArrowFlags() {
        run {
            injector.key(42, pressed: true)
            injector.key(30, pressed: true)
            injector.key(30, pressed: false)
            injector.key(103, pressed: true)
            injector.key(103, pressed: false)
            injector.key(42, pressed: false)
        }
        XCTAssertTrue(events[1].flags.contains(.maskShift))
        XCTAssertEqual(vk(events[1]), 0x00)
        XCTAssertEqual(vk(events[3]), 0x7E)
        XCTAssertTrue(events[3].flags.contains(.maskNumericPad))
        XCTAssertTrue(events[3].flags.contains(.maskSecondaryFn))
        XCTAssertTrue(events[3].flags.contains(.maskShift))
    }

    func testCapsLockToggles() {
        run {
            injector.key(58, pressed: true)
            injector.key(58, pressed: false)
            injector.key(30, pressed: true)
            injector.key(30, pressed: false)
        }
        XCTAssertTrue(events[2].flags.contains(.maskAlphaShift))
        run {
            injector.key(58, pressed: true)
            injector.key(58, pressed: false)
            injector.key(30, pressed: true)
        }
        XCTAssertFalse(events.last!.flags.contains(.maskAlphaShift))
    }

    func testHeldKeyAutorepeats() {
        run { injector.key(14, pressed: true) }  // Backspace
        Thread.sleep(forTimeInterval: max(0.15, NSEvent.keyRepeatDelay) + 0.2)
        run { injector.key(14, pressed: false) }
        let downs = events.filter { $0.type == .keyDown }
        XCTAssertGreaterThan(downs.count, 1)
        XCTAssertEqual(downs[0].getIntegerValueField(.keyboardEventAutorepeat), 0)
        XCTAssertEqual(downs[1].getIntegerValueField(.keyboardEventAutorepeat), 1)
        let count = events.count
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertEqual(events.count, count, "repeat stops on release")
    }

    func testPointerIsRelativeToDisplayAndClamped() {
        run {
            injector.motion(x: 10, y: 20)
            injector.motion(x: 5000, y: -5)
        }
        XCTAssertEqual(events[0].location, CGPoint(x: 110, y: 70))
        XCTAssertEqual(events[1].location.x, 100 + 1920 - 0.01, accuracy: 0.001)
        XCTAssertEqual(events[1].location.y, 50)
    }

    func testReleaseAllReleasesEverything() {
        run {
            injector.key(29, pressed: true)
            injector.key(30, pressed: true)
            injector.button(272, pressed: true)
            injector.releaseAll()
        }
        let types = events.suffix(3).map(\.type)
        XCTAssertTrue(types.contains(.keyUp))
        XCTAssertTrue(types.contains(.leftMouseUp))
        XCTAssertEqual(events.last!.type, .flagsChanged)
        XCTAssertFalse(events.last!.flags.contains(.maskControl))
    }
}
