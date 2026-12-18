// Gliff protocol v1 messages, server side. Field numbering follows
// gliff-proto/src/msg.rs at revision 32bb0622cf2feef69515bf8f75a836f657f06083
// (MIT, Copyright (c) 2026 Kevin McConnell): every message is
// `[variant, [field0, field1, ...]]`.
import Foundation

public let protocolVersion: UInt16 = 1
public let textMime = "text/plain;charset=utf-8"
public let textMimes = ["text/plain;charset=utf-8", "text/plain", "UTF8_STRING", "STRING", "TEXT"]

public enum ErrorCode {
    public static let version: UInt16 = 1
    public static let noChroma: UInt16 = 2
    public static let noCodec: UInt16 = 3
    public static let setup: UInt16 = 256
}

public enum Codec: UInt32 { case rawBgra = 0, h264 = 1, h265 = 2, av1 = 3 }
public enum ChromaMode: UInt32 { case native444 = 0, dual420 = 1, single420 = 2 }

public struct ClientCaps: Equatable {
    public var codecs: [UInt32]
    public var maxWidth: UInt32
    public var maxHeight: UInt32
    public var chroma: [UInt32]
    public var features: [String]
    public init(codecs: [UInt32], maxWidth: UInt32, maxHeight: UInt32, chroma: [UInt32], features: [String]) {
        self.codecs = codecs
        self.maxWidth = maxWidth
        self.maxHeight = maxHeight
        self.chroma = chroma
        self.features = features
    }
}

public enum ClipboardItem: Equatable {
    case mime(String)
    case file(UInt32)
}

public enum ClientMessage: Equatable {
    case hello(version: UInt16, keymap: String, caps: ClientCaps)
    /// A Hello from another protocol version: only the version is readable.
    case helloOtherVersion(UInt16)
    case resize(width: UInt32, height: UInt32, scale: Double)
    case key(code: UInt32, pressed: Bool)
    case pointerMotion(x: Double, y: Double)
    case pointerButton(button: UInt32, pressed: Bool)
    case pointerAxis(horizontal: Bool, value: Double, discrete: Int32?, stop: Bool)
    case frameAck(frameId: UInt64, decodedAtMs: UInt64)
    case requestKeyframe
    case clipboardOffer(serial: UInt32, mimeTypes: [String], fileCount: Int)
    case clipboardRequest(id: UInt32, serial: UInt32, item: ClipboardItem)
    case clipboardData(id: UInt32, offset: UInt64, dataLength: UInt32, done: Bool)
    case ping(t: UInt64)
    case bye
    case clipboardAck(id: UInt32, received: UInt64)
    case clipboardAbort(id: UInt32)
    case keymap(String)
    case pong(t: UInt64)
    case unknown(variant: UInt64)
}

public enum MessageError: Error, Equatable {
    case malformed(String)
    case payloadMismatch
}

private func field(_ f: [CBOR], _ i: Int) throws -> CBOR {
    guard i < f.count else { throw MessageError.malformed("missing field \(i)") }
    return f[i]
}
private func u32(_ f: [CBOR], _ i: Int) throws -> UInt32 {
    guard let v = try field(f, i).u32 else { throw MessageError.malformed("field \(i) not u32") }
    return v
}
private func u64(_ f: [CBOR], _ i: Int) throws -> UInt64 {
    guard let v = try field(f, i).uint else { throw MessageError.malformed("field \(i) not u64") }
    return v
}
private func bool(_ f: [CBOR], _ i: Int) throws -> Bool {
    guard let v = try field(f, i).boolValue else { throw MessageError.malformed("field \(i) not bool") }
    return v
}
private func f64(_ f: [CBOR], _ i: Int) throws -> Double {
    let v = try field(f, i)
    if let d = v.double { return d }
    // minicbor encodes f32/f64 as floats; tolerate integers anyway.
    if let n = v.int { return Double(n) }
    throw MessageError.malformed("field \(i) not float")
}
private func text(_ f: [CBOR], _ i: Int) throws -> String {
    guard let v = try field(f, i).string else { throw MessageError.malformed("field \(i) not text") }
    return v
}
private func list(_ f: [CBOR], _ i: Int) throws -> [CBOR] {
    guard let v = try field(f, i).array else { throw MessageError.malformed("field \(i) not array") }
    return v
}

/// Decode one client frame. Payload length must match what the message declares.
public func decodeClientMessage(_ frame: Frame) throws -> ClientMessage {
    let value: CBOR
    do { value = try CBORDecoder.decode(frame.body) } catch {
        throw MessageError.malformed("CBOR: \(error)")
    }
    guard let top = value.array, top.count == 2, let variant = top[0].uint, let f = top[1].array else {
        throw MessageError.malformed("envelope")
    }
    var expectedPayload = 0
    let msg: ClientMessage
    switch variant {
    case 0:
        let version = try field(f, 0).u16 ?? 0
        if version != protocolVersion {
            return .helloOtherVersion(version)
        }
        let keymap = try text(f, 1)
        let c = try list(f, 2)
        let caps = ClientCaps(
            codecs: try list(c, 0).compactMap { $0.u32 },
            maxWidth: try u32(c, 1),
            maxHeight: try u32(c, 2),
            chroma: try list(c, 3).compactMap { $0.u32 },
            features: try list(c, 4).compactMap { $0.string })
        msg = .hello(version: version, keymap: keymap, caps: caps)
    case 1: msg = .resize(width: try u32(f, 0), height: try u32(f, 1), scale: try f64(f, 2))
    case 2: msg = .key(code: try u32(f, 0), pressed: try bool(f, 1))
    case 3: msg = .pointerMotion(x: try f64(f, 0), y: try f64(f, 1))
    case 4: msg = .pointerButton(button: try u32(f, 0), pressed: try bool(f, 1))
    case 5:
        let axis = try u32(f, 0)
        guard axis <= 1 else { throw MessageError.malformed("axis") }
        let d = try field(f, 2)
        let discrete: Int32? = d.isNull ? nil : d.int.flatMap { Int32(exactly: $0) }
        msg = .pointerAxis(horizontal: axis == 1, value: try f64(f, 1), discrete: discrete, stop: try bool(f, 3))
    case 6: msg = .frameAck(frameId: try u64(f, 0), decodedAtMs: try u64(f, 1))
    case 7: msg = .requestKeyframe
    case 8:
        msg = .clipboardOffer(
            serial: try u32(f, 0), mimeTypes: try list(f, 1).compactMap { $0.string },
            fileCount: try list(f, 2).count)
    case 9:
        let item = try list(f, 2)
        guard item.count == 2, let kind = item[0].u32, let args = item[1].array, let arg = args.first else {
            throw MessageError.malformed("clipboard item")
        }
        let parsed: ClipboardItem
        if kind == 0, let s = arg.string {
            parsed = .mime(s)
        } else if kind == 1, let i = arg.u32 {
            parsed = .file(i)
        } else {
            throw MessageError.malformed("clipboard item kind")
        }
        msg = .clipboardRequest(id: try u32(f, 0), serial: try u32(f, 1), item: parsed)
    case 10:
        let len = try u32(f, 2)
        expectedPayload = Int(len)
        msg = .clipboardData(id: try u32(f, 0), offset: try u64(f, 1), dataLength: len, done: try bool(f, 3))
    case 11: msg = .ping(t: try u64(f, 0))
    case 12: msg = .bye
    case 13: msg = .clipboardAck(id: try u32(f, 0), received: try u64(f, 1))
    case 14: msg = .clipboardAbort(id: try u32(f, 0))
    case 15: msg = .keymap(try text(f, 0))
    case 16: msg = .pong(t: try u64(f, 0))
    default:
        return .unknown(variant: variant)  // skipped, payload length is in the header
    }
    if expectedPayload != frame.payload.count { throw MessageError.payloadMismatch }
    return msg
}

public struct OutputInfo: Equatable {
    public var name: String
    public var width: UInt32
    public var height: UInt32
    public var scaleMilli: UInt32
    public init(name: String, width: UInt32, height: UInt32, scaleMilli: UInt32) {
        self.name = name
        self.width = width
        self.height = height
        self.scaleMilli = scaleMilli
    }
}

public struct StreamConfig: Equatable {
    public var width: UInt32
    public var height: UInt32
    public var scaleMilli: UInt32
    public var viewWidth: UInt32
    public var viewHeight: UInt32
    public var fpsCap: UInt32
    public init(width: UInt32, height: UInt32, scaleMilli: UInt32, viewWidth: UInt32, viewHeight: UInt32, fpsCap: UInt32) {
        self.width = width
        self.height = height
        self.scaleMilli = scaleMilli
        self.viewWidth = viewWidth
        self.viewHeight = viewHeight
        self.fpsCap = fpsCap
    }
}

public enum ServerMessage: Equatable {
    case helloAck(headless: Bool, output: String, outputs: [OutputInfo])
    case streamConfig(StreamConfig)
    case videoFrame(frameId: UInt64, ptsUs: UInt64, keyframe: Bool, dataLength: UInt32)
    case cursorShape(id: UInt32, width: UInt32, height: UInt32, hotX: Int32, hotY: Int32, argbLength: UInt32)
    case cursorPos(x: Double, y: Double, shapeId: UInt32, visible: Bool)
    case clipboardOffer(serial: UInt32, mimeTypes: [String])
    case clipboardRequest(id: UInt32, serial: UInt32, mime: String)
    case clipboardData(id: UInt32, offset: UInt64, dataLength: UInt32, done: Bool)
    case pong(t: UInt64, serverNowMs: UInt64)
    case error(code: UInt16, message: String)
    case clipboardAck(id: UInt32, received: UInt64)
    case clipboardAbort(id: UInt32)
    case ping(t: UInt64)

    var variantAndFields: (UInt64, [CBOR]) {
        func u<T: BinaryInteger>(_ v: T) -> CBOR { .unsigned(UInt64(v)) }
        func i(_ v: Int32) -> CBOR { v >= 0 ? .unsigned(UInt64(v)) : .negative(Int64(v)) }
        switch self {
        case let .helloAck(headless, output, outputs):
            return (0, [
                u(protocolVersion),
                .array([.bool(headless), .text(output)]),
                .array(outputs.map { .array([.text($0.name), u($0.width), u($0.height), u($0.scaleMilli)]) }),
                .array([]),
            ])
        case let .streamConfig(c):
            return (1, [
                u(Codec.h264.rawValue), u(ChromaMode.single420.rawValue),
                u(UInt32(0)),  // VideoPipeline::Gpu (VideoToolbox hardware encoder)
                u(c.width), u(c.height), u(c.scaleMilli),
                .bytes([]),  // extradata: parameter sets ride in-band on keyframes
                .null,  // aux_extradata: none (Single420)
                u(c.viewWidth), u(c.viewHeight), u(c.fpsCap),
            ])
        case let .videoFrame(id, pts, key, len):
            return (2, [u(id), u(pts), .bool(key), .array([]), u(len), u(UInt32(0))])
        case let .cursorShape(id, w, h, hx, hy, len):
            return (3, [u(id), u(w), u(h), i(hx), i(hy), u(len)])
        case let .cursorPos(x, y, shape, visible):
            return (4, [.float(x), .float(y), u(shape), .bool(visible)])
        case let .clipboardOffer(serial, mimes):
            return (5, [u(serial), .array(mimes.map { .text($0) }), .array([])])
        case let .clipboardRequest(id, serial, mime):
            return (6, [u(id), u(serial), .array([u(UInt32(0)), .array([.text(mime)])])])
        case let .clipboardData(id, offset, len, done):
            return (7, [u(id), u(offset), u(len), .bool(done)])
        case let .pong(t, now):
            return (8, [u(t), u(now)])
        case let .error(code, message):
            return (9, [u(code), .text(message), u(protocolVersion)])
        case let .clipboardAck(id, received):
            return (10, [u(id), u(received)])
        case let .clipboardAbort(id):
            return (11, [u(id)])
        case let .ping(t):
            return (12, [u(t)])
        }
    }

    public var body: [UInt8] {
        let (variant, fields) = variantAndFields
        return CBOREncoder.encode(.array([.unsigned(variant), .array(fields)]))
    }

    /// Complete frame; the payload must have the length the message declares.
    public func frame(payload: [UInt8] = []) -> [UInt8] {
        encodeFrame(body: body, payload: payload)
    }
}
