import Foundation

/// USB HID keyboard usages (UIKeyboardHIDUsage raw values) to Linux evdev KEY_* codes, the same
/// codes Android sends for the same physical keys (MainActivity.keyMap). Pure, unit-tested.
enum KeyMap {
    static func evdev(hidUsage usage: Int) -> Int? { table[usage] }

    static let table: [Int: Int] = {
        var map = [Int: Int]()
        // Letters a..z are HID 0x04..0x1D.
        let letters = [30, 48, 46, 32, 18, 33, 34, 35, 23, 36, 37, 38, 50, 49, 24, 25, 16, 19, 31, 20, 22, 47, 17, 45, 21, 44]
        for (i, code) in letters.enumerated() { map[0x04 + i] = code }
        // 1..9 are 0x1E..0x26, 0 is 0x27.
        for i in 0..<9 { map[0x1E + i] = 2 + i }
        map[0x27] = 11
        let named: [Int: Int] = [
            0x28: 28,   // Return
            0x29: 1,    // Escape
            0x2A: 14,   // Backspace
            0x2B: 15,   // Tab
            0x2C: 57,   // Space
            0x2D: 12, 0x2E: 13, 0x2F: 26, 0x30: 27, 0x31: 43, // - = [ ] backslash
            0x32: 43,   // Non-US # (ISO, same position as backslash)
            0x33: 39, 0x34: 40, 0x35: 41, 0x36: 51, 0x37: 52, 0x38: 53, // ; ' ` , . /
            0x39: 58,   // Caps Lock
            0x44: 87, 0x45: 88, // F11 F12
            0x46: 99,   // Print Screen (SysRq)
            0x47: 70,   // Scroll Lock
            0x48: 119,  // Pause
            0x49: 110, 0x4A: 102, 0x4B: 104, 0x4C: 111, 0x4D: 107, 0x4E: 109, // Insert Home PgUp Delete End PgDn
            0x4F: 106, 0x50: 105, 0x51: 108, 0x52: 103, // Right Left Down Up
            0x53: 69,   // Num Lock
            0x54: 98, 0x55: 55, 0x56: 74, 0x57: 78, 0x58: 96, // KP / * - + Enter
            0x63: 83,   // KP .
            0x64: 86,   // Non-US backslash (ISO 102nd key)
            0x65: 127,  // Application (context menu) -> KEY_COMPOSE
            0x67: 117,  // KP =
            0x85: 121,  // KP ,
            0x87: 89,   // International1 (Ro)
            0x88: 93,   // International2 (Katakana/Hiragana)
            0x89: 124,  // International3 (Yen)
            0x8A: 92,   // International4 (Henkan)
            0x8B: 94,   // International5 (Muhenkan)
            0xE0: 29, 0xE1: 42, 0xE2: 56, 0xE3: 125, // Left Ctrl Shift Alt(Option) GUI(Command)
            0xE4: 97, 0xE5: 54, 0xE6: 100, 0xE7: 126, // Right Ctrl Shift Alt GUI
        ]
        map.merge(named) { _, new in new }
        // F1..F10 are 0x3A..0x43 -> 59..68.
        for i in 0..<10 { map[0x3A + i] = 59 + i }
        // Keypad 1..9 are 0x59..0x61, 0 is 0x62: KP1 79 KP2 80 KP3 81 KP4 75 KP5 76 KP6 77 KP7 71 KP8 72 KP9 73 KP0 82.
        let keypad = [79, 80, 81, 75, 76, 77, 71, 72, 73]
        for (i, code) in keypad.enumerated() { map[0x59 + i] = code }
        map[0x62] = 82
        return map
    }()

    /// Characters the on-screen and text paths can type with US key codes: (evdev code, needs shift).
    static func usKey(for character: Character) -> (Int, Bool)? {
        if let lower = character.lowercased().first, lower.isLetter, lower.isASCII, let index = "abcdefghijklmnopqrstuvwxyz".firstIndex(of: lower) {
            let offset = "abcdefghijklmnopqrstuvwxyz".distance(from: "abcdefghijklmnopqrstuvwxyz".startIndex, to: index)
            return (table[0x04 + offset]!, character.isUppercase)
        }
        let plain: [Character: Int] = ["1": 2, "2": 3, "3": 4, "4": 5, "5": 6, "6": 7, "7": 8, "8": 9, "9": 10, "0": 11,
            "-": 12, "=": 13, "[": 26, "]": 27, "\\": 43, ";": 39, "'": 40, "`": 41, ",": 51, ".": 52, "/": 53, " ": 57, "\n": 28, "\t": 15]
        if let code = plain[character] { return (code, false) }
        let shifted: [Character: Int] = ["!": 2, "@": 3, "#": 4, "$": 5, "%": 6, "^": 7, "&": 8, "*": 9, "(": 10, ")": 11,
            "_": 12, "+": 13, "{": 26, "}": 27, "|": 43, ":": 39, "\"": 40, "~": 41, "<": 51, ">": 52, "?": 53]
        if let code = shifted[character] { return (code, true) }
        return nil
    }
}
