// The Sigil desktop-audio helper stream, exactly as core/src/audio.rs parses it
// (INTERFACE.md "Desktop audio"):
//   one ASCII header line `SIGIL-AUDIO 1 opus 48000 2 480`, then records
//   [type u8][length u16 LE][payload]:
//     type 1 audio:  [sequence u32 LE][flags u8][one Opus packet, 1..1275 bytes]
//                    flags bit 0 = first packet of this helper, bit 1 = gap before it
//     type 2 status: [code u8] 1 streaming, 5 capture failed, 6 encoder failed
//                    (2..4 name Linux tools and are never sent from a Mac).
// Each packet is one 10 ms frame (480 samples) of 48 kHz stereo Opus. The
// sequence counts 10 ms of desktop time; silence is sent too.
import Foundation

public enum AudioWire {
    public static let header: [UInt8] = Array("SIGIL-AUDIO 1 opus 48000 2 480\n".utf8)
    public static let sampleRate = 48000
    public static let channels = 2
    public static let frameSamples = 480
    public static let maxPacket = 1275

    public static let streaming: UInt8 = 1
    public static let captureFailed: UInt8 = 5
    public static let encoderFailed: UInt8 = 6

    public static let flagFirst: UInt8 = 1
    public static let flagGap: UInt8 = 2

    public static func status(_ code: UInt8) -> [UInt8] { [2, 1, 0, code] }

    public static func audio(sequence: UInt32, flags: UInt8, packet: [UInt8]) -> [UInt8] {
        precondition((1...maxPacket).contains(packet.count))
        let length = UInt16(5 + packet.count)
        var r: [UInt8] = [1, UInt8(length & 0xff), UInt8(length >> 8)]
        r += [UInt8(sequence & 0xff), UInt8((sequence >> 8) & 0xff), UInt8((sequence >> 16) & 0xff), UInt8(sequence >> 24)]
        r.append(flags)
        r += packet
        return r
    }
}

/// Records waiting for the socket, as the Linux helper's `Out` keeps them: at
/// most `limit` audio records (100 ms). When the reader falls behind, the oldest
/// whole audio record is dropped and the next one carries the gap flag, so a
/// stalled link never builds a backlog on the host. Status records are kept.
/// Flags are decided when a record is taken: the first audio record taken
/// carries `first`; later ones carry `gap` if anything before them was lost.
public struct AudioOutQueue {
    private enum Item {
        case status(UInt8)
        case audio(sequence: UInt32, packet: [UInt8], gap: Bool)
    }

    private var items: [Item] = []
    private var first = true
    public let limit: Int
    public private(set) var dropped = 0

    public init(limit: Int = 10) { self.limit = limit }

    public var isEmpty: Bool { items.isEmpty }
    public var audioCount: Int { items.reduce(0) { if case .audio = $1 { return $0 + 1 }; return $0 } }

    public mutating func status(_ code: UInt8) { items.append(.status(code)) }

    public mutating func audio(sequence: UInt32, packet: [UInt8], gap: Bool) {
        items.append(.audio(sequence: sequence, packet: packet, gap: gap))
        guard audioCount > limit, let oldest = items.firstIndex(where: { if case .audio = $0 { return true }; return false })
        else { return }
        items.remove(at: oldest)
        dropped += 1
        if let nextIdx = items[oldest...].firstIndex(where: { if case .audio = $0 { return true }; return false }),
           case let .audio(s, p, _) = items[nextIdx] {
            items[nextIdx] = .audio(sequence: s, packet: p, gap: true)
        }
    }

    /// A terminal status replaces whatever audio is still queued.
    public mutating func finish(_ code: UInt8) {
        items.removeAll { if case .audio = $0 { return true }; return false }
        items.append(.status(code))
    }

    /// The next whole record to write, removed from the queue.
    public mutating func take() -> [UInt8]? {
        guard !items.isEmpty else { return nil }
        switch items.removeFirst() {
        case let .status(code):
            return AudioWire.status(code)
        case let .audio(sequence, packet, gap):
            let flags = first ? AudioWire.flagFirst : (gap ? AudioWire.flagGap : 0)
            first = false
            return AudioWire.audio(sequence: sequence, flags: flags, packet: packet)
        }
    }
}
