// Gliff wire framing (gliff-proto/src/frame.rs at 32bb062):
//   u32 LE body_len | u32 LE payload_len | CBOR body | payload bytes
import Foundation

public enum FrameLimits {
    public static let headerLength = 8
    /// Largest CBOR body either end sends or accepts.
    public static let maxBody = 1 << 20
    /// Largest payload a message may declare.
    public static let maxPayload = 64 * 1024 * 1024
}

public struct Frame: Equatable {
    public var body: [UInt8]
    public var payload: [UInt8]
    public init(body: [UInt8], payload: [UInt8] = []) {
        self.body = body
        self.payload = payload
    }
}

public enum FrameError: Error, Equatable {
    case invalidHeader(String)
    case truncated
}

public func le32(_ v: UInt32) -> [UInt8] {
    [UInt8(v & 0xff), UInt8((v >> 8) & 0xff), UInt8((v >> 16) & 0xff), UInt8(v >> 24)]
}

/// Header + body; the payload is written separately to avoid copying video.
public func frameHeaderAndBody(body: [UInt8], payloadLength: Int) -> [UInt8] {
    var out: [UInt8] = []
    out.reserveCapacity(8 + body.count)
    out += le32(UInt32(body.count))
    out += le32(UInt32(payloadLength))
    out += body
    return out
}

public func encodeFrame(body: [UInt8], payload: [UInt8] = []) -> [UInt8] {
    frameHeaderAndBody(body: body, payloadLength: payload.count) + payload
}

/// Incremental reader: feed arbitrary byte chunks, pop complete frames.
public struct FrameReader {
    private var buffer: [UInt8] = []
    private var start = 0
    public let maxPayload: Int

    public init(maxPayload: Int = 1 << 20) { self.maxPayload = maxPayload }

    public mutating func feed(_ bytes: ArraySlice<UInt8>) { buffer += bytes }
    public mutating func feed(_ bytes: [UInt8]) { buffer += bytes }

    /// Next complete frame, nil if more bytes are needed. Throws on a bad header;
    /// the stream is then unusable.
    public mutating func next() throws -> Frame? {
        let avail = buffer.count - start
        guard avail >= 8 else { compact(); return nil }
        func u32(_ o: Int) -> Int {
            Int(buffer[start + o]) | Int(buffer[start + o + 1]) << 8 | Int(buffer[start + o + 2]) << 16
                | Int(buffer[start + o + 3]) << 24
        }
        let bodyLen = u32(0)
        let payloadLen = u32(4)
        guard bodyLen > 0, bodyLen <= FrameLimits.maxBody else {
            throw FrameError.invalidHeader("body length \(bodyLen)")
        }
        guard payloadLen <= min(maxPayload, FrameLimits.maxPayload) else {
            throw FrameError.invalidHeader("payload length \(payloadLen)")
        }
        guard avail >= 8 + bodyLen + payloadLen else { compact(); return nil }
        let b = start + 8
        let frame = Frame(
            body: Array(buffer[b..<b + bodyLen]),
            payload: Array(buffer[b + bodyLen..<b + bodyLen + payloadLen]))
        start += 8 + bodyLen + payloadLen
        return frame
    }

    /// True when a partial frame is buffered (EOF now would truncate it).
    public var hasPartial: Bool { buffer.count > start }

    private mutating func compact() {
        if start > 0 && (start > 65536 || start == buffer.count) {
            buffer.removeFirst(start)
            start = 0
        }
    }
}
