import Foundation

/// Explicit session bridge to the Rust core (core/src/ffi.rs). Same contract as the Android
/// NativeCore object; see INTERFACE.md.
enum NativeCore {
    static func openSession(host: String, port: Int, user: String, privateKey: String, fingerprint: String,
                            maxWidth: Int, maxHeight: Int, headless: Bool, output: String?) -> Int64 {
        host.withCString { h in user.withCString { u in privateKey.withCString { k in "".withCString { p in
            fingerprint.withCString { f in
                if let output {
                    return output.withCString { o in
                        sigil_open_session(h, Int32(port), u, k, p, f, Int32(maxWidth), Int32(maxHeight), headless ? 1 : 0, o)
                    }
                }
                return sigil_open_session(h, Int32(port), u, k, p, f, Int32(maxWidth), Int32(maxHeight), headless ? 1 : 0, nil)
            } } } } }
    }

    static func pollEvent(_ handle: Int64) -> Data? {
        var len = 0
        guard let pointer = sigil_poll_event(handle, &len) else { return nil }
        let data = Data(bytes: pointer, count: len)
        sigil_buffer_free(pointer, len)
        return data
    }

    @discardableResult
    static func sendControl(_ handle: Int64, kind: Int, a: Double = 0, b: Double = 0, c: Int = 0, d: Int = 0) -> Bool {
        sigil_send_control(handle, Int32(kind), a, b, Int32(truncatingIfNeeded: c), Int32(truncatingIfNeeded: d))
    }

    static func setClipboard(_ handle: Int64, text: String) -> Bool {
        text.withCString { sigil_set_clipboard(handle, $0) }
    }

    static func requestClipboard(_ handle: Int64) -> Bool { sigil_request_clipboard(handle) }

    static func remoteAction(_ handle: Int64, kind: Int, identity: String) -> Bool {
        identity.withCString { sigil_remote_action(handle, Int32(kind), $0) }
    }

    static func closeSession(_ handle: Int64) { sigil_close_session(handle) }

    static func openInput(_ handle: Int64) -> Bool { sigil_open_input(handle) }

    static func sendInput(_ handle: Int64, packet: [UInt8]) -> Int {
        Int(packet.withUnsafeBufferPointer { sigil_send_input(handle, $0.baseAddress, $0.count) })
    }

    @discardableResult
    static func setAudio(_ handle: Int64, on: Bool) -> Int { Int(sigil_set_audio(handle, on)) }

    static func pollAudio(_ handle: Int64) -> Data? {
        var len = 0
        guard let pointer = sigil_poll_audio(handle, &len) else { return nil }
        let data = Data(bytes: pointer, count: len)
        sigil_buffer_free(pointer, len)
        return data
    }
}

/// Little-endian reader for event payloads.
struct ByteReader {
    let data: [UInt8]
    var offset: Int
    init(_ data: [UInt8], offset: Int = 0) { self.data = data; self.offset = offset }
    var remaining: Int { data.count - offset }
    mutating func u8() -> UInt8 { defer { offset += 1 }; return data[offset] }
    mutating func u32() -> UInt32 {
        var v: UInt32 = 0
        for i in 0..<4 { v |= UInt32(data[offset + i]) << (8 * UInt32(i)) }
        offset += 4; return v
    }
    mutating func i32() -> Int32 { Int32(bitPattern: u32()) }
    mutating func u64() -> UInt64 {
        var v: UInt64 = 0
        for i in 0..<8 { v |= UInt64(data[offset + i]) << (8 * UInt64(i)) }
        offset += 8; return v
    }
    mutating func f64() -> Double { Double(bitPattern: u64()) }
    func string(from start: Int) -> String {
        guard start < data.count else { return "" }
        return String(decoding: data[start...], as: UTF8.self)
    }
}
