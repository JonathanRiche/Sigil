// The local link between `gliff-server` (run by sshd) and Sigil Host.app.
//
// gliff-server connects to a Unix stream socket owned by the app and sends
// one request line; for a stream the rest of the connection is the raw
// Gliff byte stream in both directions.
//   SIGIL-HOST 1 stream <output|-> <headless 0|1>\n
//   SIGIL-HOST 1 status\n     -> one line of JSON, then close
//   SIGIL-HOST 1 action <kind> <identity|->\n [text for kind 15, then EOF]
//                             -> [0 ok | 1 failed][payload or UTF-8 reason], then close
//   SIGIL-HOST 1 audio\n      -> the Sigil desktop-audio helper stream (AudioWire)
//                                until either side closes
import Foundation

public enum HostIPC {
    public static let bundleIdentifier = "dev.omarchy.sigil.host"
    public static let magic = "SIGIL-HOST 1"

    public static var supportDirectory: String {
        NSHomeDirectory() + "/Library/Application Support/" + bundleIdentifier
    }
    public static var socketPath: String { supportDirectory + "/host.sock" }
    public static var logDirectory: String { NSHomeDirectory() + "/Library/Logs/Sigil Host" }
    public static var appPath: String { NSHomeDirectory() + "/Applications/Sigil Host.app" }

    /// First byte of an action reply.
    public static let actionOK: UInt8 = 0
    public static let actionFailed: UInt8 = 1
    /// Kind 15 text arrives after the request line; at most this many bytes.
    public static let maxText = 16384
    /// The Sigil core accepts at most 64 KiB of action output.
    public static let maxActionReply = 65536

    public enum Request: Equatable {
        case stream(output: String?, headless: Bool)
        case status
        case action(kind: Int, identity: String)
        case audio
    }

    public static func encode(_ r: Request) -> String {
        switch r {
        case let .stream(output, headless):
            return "\(magic) stream \(output ?? "-") \(headless ? 1 : 0)\n"
        case .status:
            return "\(magic) status\n"
        case let .action(kind, identity):
            return "\(magic) action \(kind) \(identity.isEmpty ? "-" : identity)\n"
        case .audio:
            return "\(magic) audio\n"
        }
    }

    public static func parse(_ line: String) -> Request? {
        guard line.hasPrefix(magic + " ") else { return nil }
        let parts = line.dropFirst(magic.count + 1).split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        switch parts.first {
        case "stream" where parts.count == 3:
            let output = parts[1] == "-" ? nil : parts[1]
            return .stream(output: output, headless: parts[2] == "1")
        case "status" where parts.count == 1:
            return .status
        case "action" where parts.count == 3:
            guard parts[1].count <= 3, parts[1].allSatisfy({ $0.isASCII && $0.isNumber }), let kind = Int(parts[1])
            else { return nil }
            let identity = parts[2] == "-" ? "" : parts[2]
            guard DesktopAction.valid(kind: kind, identity: identity) else { return nil }
            return .action(kind: kind, identity: identity)
        case "audio" where parts.count == 1:
            return .audio
        default:
            return nil
        }
    }
}
