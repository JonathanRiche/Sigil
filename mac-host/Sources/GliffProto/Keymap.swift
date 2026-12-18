// Linux evdev key codes (what Sigil sends in Gliff Key messages, as the
// Wayland virtual keyboard does) to macOS virtual key codes (HIToolbox
// Events.h kVK_*). Both are positional: the Mac's selected input source
// decides which character a position produces, exactly as with a physical
// keyboard. Super/Meta acts as Command, Alt as Option.
import Foundation

public enum ModifierKey: Equatable {
    case shift, control, option, command, capsLock, function
}

public enum MappedKey: Equatable {
    /// An ordinary key: macOS virtual keycode plus the extra event flags a
    /// real Apple keyboard sets on it (numeric pad / secondary fn).
    case key(UInt16, numericPad: Bool, function: Bool)
    /// A modifier: virtual keycode, which modifier, and the device-dependent
    /// left/right flag bit (NX_DEVICE*KEYMASK) a real keyboard sets.
    case modifier(UInt16, ModifierKey, deviceBit: UInt64)
    /// A media/system key posted as an NX_SYSDEFINED event (NX_KEYTYPE_*).
    case media(Int32)
}

public enum Keymap {
    // NX_KEYTYPE_* (IOKit/hidsystem/ev_keymap.h)
    public static let nxSoundUp: Int32 = 0
    public static let nxSoundDown: Int32 = 1
    public static let nxBrightnessUp: Int32 = 2
    public static let nxBrightnessDown: Int32 = 3
    public static let nxMute: Int32 = 7
    public static let nxPlay: Int32 = 16
    public static let nxNext: Int32 = 17
    public static let nxPrevious: Int32 = 18

    // NX_DEVICE*KEYMASK
    static let devLCtl: UInt64 = 0x0000_0001
    static let devLShift: UInt64 = 0x0000_0002
    static let devRShift: UInt64 = 0x0000_0004
    static let devLCmd: UInt64 = 0x0000_0008
    static let devRCmd: UInt64 = 0x0000_0010
    static let devLAlt: UInt64 = 0x0000_0020
    static let devRAlt: UInt64 = 0x0000_0040
    static let devRCtl: UInt64 = 0x0000_2000

    /// evdev code -> macOS virtual keycode for ordinary keys.
    static let plain: [UInt32: UInt16] = [
        1: 0x35,  // ESC -> kVK_Escape
        2: 0x12, 3: 0x13, 4: 0x14, 5: 0x15, 6: 0x17, 7: 0x16, 8: 0x1A, 9: 0x1C, 10: 0x19, 11: 0x1D,  // 1..0
        12: 0x1B,  // MINUS
        13: 0x18,  // EQUAL
        14: 0x33,  // BACKSPACE -> kVK_Delete
        15: 0x30,  // TAB
        16: 0x0C, 17: 0x0D, 18: 0x0E, 19: 0x0F, 20: 0x11, 21: 0x10, 22: 0x20, 23: 0x22, 24: 0x1F, 25: 0x23,  // Q..P
        26: 0x21,  // LEFTBRACE
        27: 0x1E,  // RIGHTBRACE
        28: 0x24,  // ENTER -> kVK_Return
        30: 0x00, 31: 0x01, 32: 0x02, 33: 0x03, 34: 0x05, 35: 0x04, 36: 0x26, 37: 0x28, 38: 0x25,  // A..L
        39: 0x29,  // SEMICOLON
        40: 0x27,  // APOSTROPHE
        41: 0x32,  // GRAVE
        43: 0x2A,  // BACKSLASH
        44: 0x06, 45: 0x07, 46: 0x08, 47: 0x09, 48: 0x0B, 49: 0x2D, 50: 0x2E,  // Z..M
        51: 0x2B,  // COMMA
        52: 0x2F,  // DOT
        53: 0x2C,  // SLASH
        57: 0x31,  // SPACE
        86: 0x0A,  // 102ND -> kVK_ISO_Section
        89: 0x5E,  // RO -> kVK_JIS_Underscore
        124: 0x5D,  // YEN -> kVK_JIS_Yen
        127: 0x6E,  // COMPOSE (menu key) -> kVK_ContextualMenu
        85: 0x66,  // ZENKAKUHANKAKU -> kVK_JIS_Eisu
        92: 0x68,  // HENKAN -> kVK_JIS_Kana
        93: 0x68,  // KATAKANAHIRAGANA -> kVK_JIS_Kana
        94: 0x66,  // MUHENKAN -> kVK_JIS_Eisu
    ]

    static let keypad: [UInt32: UInt16] = [
        55: 0x43,  // KPASTERISK
        69: 0x47,  // NUMLOCK -> kVK_ANSI_KeypadClear
        71: 0x59, 72: 0x5B, 73: 0x5C,  // KP7 KP8 KP9
        74: 0x4E,  // KPMINUS
        75: 0x56, 76: 0x57, 77: 0x58,  // KP4 KP5 KP6
        78: 0x45,  // KPPLUS
        79: 0x53, 80: 0x54, 81: 0x55,  // KP1 KP2 KP3
        82: 0x52,  // KP0
        83: 0x41,  // KPDOT
        96: 0x4C,  // KPENTER
        98: 0x4B,  // KPSLASH
        117: 0x51,  // KPEQUAL
        121: 0x5F,  // KPCOMMA -> kVK_JIS_KeypadComma
    ]

    /// Keys a real Apple keyboard reports with the secondary-fn flag;
    /// arrows additionally carry the numeric-pad flag.
    static let navigation: [UInt32: (UInt16, Bool)] = [
        102: (0x73, false),  // HOME
        103: (0x7E, true),  // UP
        104: (0x74, false),  // PAGEUP
        105: (0x7B, true),  // LEFT
        106: (0x7C, true),  // RIGHT
        107: (0x77, false),  // END
        108: (0x7D, true),  // DOWN
        109: (0x79, false),  // PAGEDOWN
        110: (0x72, false),  // INSERT -> kVK_Help
        111: (0x75, false),  // DELETE -> kVK_ForwardDelete
    ]

    static let functionKeys: [UInt32: UInt16] = [
        59: 0x7A, 60: 0x78, 61: 0x63, 62: 0x76, 63: 0x60, 64: 0x61,  // F1..F6
        65: 0x62, 66: 0x64, 67: 0x65, 68: 0x6D, 87: 0x67, 88: 0x6F,  // F7..F12
        183: 0x69, 184: 0x6B, 185: 0x71, 186: 0x6A, 187: 0x40, 188: 0x4F,  // F13..F18
        189: 0x50, 190: 0x5A,  // F19 F20
        99: 0x69,  // SYSRQ/PrintScreen -> F13 (Apple extended keyboard position)
        70: 0x6B,  // SCROLLLOCK -> F14
        119: 0x71,  // PAUSE -> F15
    ]

    static let modifiers: [UInt32: (UInt16, ModifierKey, UInt64)] = [
        29: (0x3B, .control, devLCtl),  // LEFTCTRL
        97: (0x3E, .control, devRCtl),  // RIGHTCTRL
        42: (0x38, .shift, devLShift),  // LEFTSHIFT
        54: (0x3C, .shift, devRShift),  // RIGHTSHIFT
        56: (0x3A, .option, devLAlt),  // LEFTALT
        100: (0x3D, .option, devRAlt),  // RIGHTALT
        125: (0x37, .command, devLCmd),  // LEFTMETA (Super)
        126: (0x36, .command, devRCmd),  // RIGHTMETA
        58: (0x39, .capsLock, 0),  // CAPSLOCK
        464: (0x3F, .function, 0),  // KEY_FN
    ]

    static let media: [UInt32: Int32] = [
        113: nxMute,  // MUTE
        114: nxSoundDown,  // VOLUMEDOWN
        115: nxSoundUp,  // VOLUMEUP
        163: nxNext,  // NEXTSONG
        164: nxPlay,  // PLAYPAUSE
        165: nxPrevious,  // PREVIOUSSONG
        224: nxBrightnessDown,  // BRIGHTNESSDOWN
        225: nxBrightnessUp,  // BRIGHTNESSUP
    ]

    public static func map(evdev code: UInt32) -> MappedKey? {
        if let m = modifiers[code] { return .modifier(m.0, m.1, deviceBit: m.2) }
        if let k = plain[code] { return .key(k, numericPad: false, function: false) }
        if let k = keypad[code] { return .key(k, numericPad: true, function: false) }
        if let k = navigation[code] { return .key(k.0, numericPad: k.1, function: true) }
        if let k = functionKeys[code] { return .key(k, numericPad: false, function: true) }
        if let m = media[code] { return .media(m) }
        return nil
    }
}
