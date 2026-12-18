import Foundation

/// Packets for the host input-helper channel (InputPackets in HardwareInput.kt). Little endian.
enum InputPackets {
    static let pads = 4
    static func padState(pad: Int, buttons: Int, lx: Int, ly: Int, rx: Int, ry: Int, lt: Int, rt: Int) -> [UInt8] {
        var out: [UInt8] = [0x01, UInt8(pad)]
        let b = UInt32(buttons & 0x7fff)
        out += [UInt8(b & 255), UInt8((b >> 8) & 255), UInt8((b >> 16) & 255), UInt8(b >> 24)]
        for axis in [lx, ly, rx, ry] {
            let v = UInt16(bitPattern: Int16(min(max(axis, -32768), 32767)))
            out += [UInt8(v & 255), UInt8(v >> 8)]
        }
        out += [UInt8(min(max(lt, 0), 255)), UInt8(min(max(rt, 0), 255))]
        return out
    }
    static func padDisconnect(_ pad: Int) -> [UInt8] { [0x02, UInt8(pad)] }
    static let releaseAll: [UInt8] = [0x04]
}

/// Pad button bits (PadButtons): A B X Y LB RB Back Start Guide L3 R3 Up Down Left Right.
enum PadButtons {
    static let a = 1 << 0, b = 1 << 1, x = 1 << 2, y = 1 << 3, lb = 1 << 4, rb = 1 << 5, back = 1 << 6, start = 1 << 7
    static let guide = 1 << 8, l3 = 1 << 9, r3 = 1 << 10, up = 1 << 11, down = 1 << 12, left = 1 << 13, right = 1 << 14
}

enum PadMath {
    static let deadZone: Float = 0.08
    static func axis(_ v: Float) -> Int { v.isFinite ? Int((min(max(v, -1), 1) * 32767).rounded()) : 0 }
    /// Radial dead zone; y is +down on the wire, GameController reports +up.
    static func stick(_ x: Float, _ yUp: Float) -> (Int, Int) {
        guard x.isFinite, yUp.isFinite else { return (0, 0) }
        let y = -yUp
        let magnitude = hypot(x, y)
        guard magnitude > deadZone, magnitude.isFinite else { return (0, 0) }
        let factor = (magnitude - deadZone) / (1 - deadZone) / magnitude
        return (axis(x * factor), axis(y * factor))
    }
    static func trigger(_ v: Float) -> Int {
        guard v.isFinite else { return 0 }
        let t = min(max(v, 0), 1)
        return t <= 0.03 ? 0 : Int(((t - 0.03) / 0.97 * 255).rounded()).clamped(0, 255)
    }
}
extension Int { func clamped(_ lo: Int, _ hi: Int) -> Int { Swift.min(Swift.max(self, lo), hi) } }
