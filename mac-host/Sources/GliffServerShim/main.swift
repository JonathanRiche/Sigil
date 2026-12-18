// gliff-server for macOS: the fixed command Sigil runs over SSH
// (`gliff-server --stdio --output auto --low-bandwidth`). macOS grants Screen
// Recording and Accessibility to an app, not to processes sshd spawns, so this
// command only relays its stdin/stdout to Sigil Host.app over a private Unix
// socket, starting the app first when it is not running. stdout carries the
// Gliff protocol only; diagnostics go to stderr (Sigil discards it).
import Darwin
import Foundation
import GliffProto

let version = "0.2.0 (Sigil macOS host)"

func warn(_ s: String) { FileHandle.standardError.write(("gliff-server: " + s + "\n").data(using: .utf8)!) }

func writeAll(_ fd: Int32, _ bytes: UnsafeRawBufferPointer) -> Bool {
    var off = 0
    while off < bytes.count {
        let n = write(fd, bytes.baseAddress! + off, bytes.count - off)
        if n < 0 {
            if errno == EINTR || errno == EAGAIN { continue }
            return false
        }
        off += n
    }
    return true
}

/// Tell the client why there is no session, in protocol, then exit.
func failInProtocol(_ message: String) -> Never {
    warn(message)
    let frame = ServerMessage.error(code: ErrorCode.setup, message: message).frame()
    _ = frame.withUnsafeBytes { writeAll(1, $0) }
    exit(1)
}

func connectSocket() -> Int32? {
    let path = HostIPC.socketPath
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    if fd < 0 { return nil }
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { close(fd); return nil }
    withUnsafeMutableBytes(of: &addr.sun_path) { p in
        p.copyBytes(from: bytes)
        p[bytes.count] = 0
    }
    let ok = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
        }
    }
    if !ok { close(fd); return nil }
    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    return fd
}

func launchApp() -> Bool {
    let app = HostIPC.appPath
    guard FileManager.default.fileExists(atPath: app) else {
        warn("\(app) is not installed")
        return false
    }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    // -g: do not bring it to the foreground; -j: launch hidden.
    p.arguments = ["-g", "-j", app]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return false }
    p.waitUntilExit()
    return p.terminationStatus == 0
}

func connectOrLaunch(launch: Bool) -> Int32? {
    if let fd = connectSocket() { return fd }
    guard launch, launchApp() else { return nil }
    let deadline = Date().addingTimeInterval(8)
    while Date() < deadline {
        usleep(100_000)
        if let fd = connectSocket() { return fd }
    }
    return nil
}

/// Same rule as the Sigil core: ASCII alphanumeric first, then [A-Za-z0-9._:-].
func validOutputName(_ s: String) -> Bool {
    let u = Array(s.utf8)
    func alnum(_ c: UInt8) -> Bool { (48...57).contains(c) || (65...90).contains(c) || (97...122).contains(c) }
    guard (1...128).contains(u.count), alnum(u[0]) else { return false }
    return u.allSatisfy { alnum($0) || $0 == 45 || $0 == 95 || $0 == 46 || $0 == 58 }
}

/// Copy both directions until the app closes the connection.
func relay(sock: Int32) -> Never {
    signal(SIGPIPE, SIG_IGN)
    var buf = [UInt8](repeating: 0, count: 256 * 1024)
    var stdinOpen = true
    var fds = [pollfd(fd: 0, events: Int16(POLLIN), revents: 0), pollfd(fd: sock, events: Int16(POLLIN), revents: 0)]
    while true {
        fds[0].fd = stdinOpen ? 0 : -1
        fds[0].revents = 0
        fds[1].revents = 0
        let r = poll(&fds, 2, -1)
        if r < 0 {
            if errno == EINTR { continue }
            exit(1)
        }
        if fds[1].revents != 0 {
            let n = buf.withUnsafeMutableBytes { read(sock, $0.baseAddress, $0.count) }
            if n <= 0 { exit(0) }  // the app ended the session
            let ok = buf.withUnsafeBytes { writeAll(1, UnsafeRawBufferPointer(rebasing: $0[0..<n])) }
            if !ok { exit(0) }  // sshd channel closed
        }
        if stdinOpen && fds[0].revents != 0 {
            let n = buf.withUnsafeMutableBytes { read(0, $0.baseAddress, $0.count) }
            if n <= 0 {
                // Client went away: let the app finish the session, then exit
                // when it closes its side.
                stdinOpen = false
                shutdown(sock, SHUT_WR)
                continue
            }
            let ok = buf.withUnsafeBytes { writeAll(sock, UnsafeRawBufferPointer(rebasing: $0[0..<n])) }
            if !ok { exit(0) }
        }
    }
}

// MARK: - python3 mode
//
// Installed as `python3` on the PATH of non-interactive SSH commands only
// (build-app.sh). The Sigil core runs its desktop actions and desktop audio as
// `python3 -c '<fixed helper>' ...`; those two helpers are answered by Sigil
// Host.app, which holds the permissions they need. Every other invocation runs
// the real python3 with the same arguments.

func executablePath() -> String? {
    var size: UInt32 = 0
    _NSGetExecutablePath(nil, &size)
    var buf = [CChar](repeating: 0, count: Int(size) + 1)
    guard _NSGetExecutablePath(&buf, &size) == 0 else { return nil }
    return resolved(String(cString: buf))
}

func resolved(_ path: String) -> String? {
    guard let p = realpath(path, nil) else { return nil }
    defer { free(p) }
    return String(cString: p)
}

/// The first python3 on PATH that is not this program, else /usr/bin/python3.
func realPython() -> String? {
    let me = executablePath()
    let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
    for dir in path.split(separator: ":").map(String.init) where !dir.isEmpty {
        let candidate = dir + "/python3"
        guard access(candidate, X_OK) == 0, let target = resolved(candidate), target != me,
              !target.hasSuffix("/gliff-server")
        else { continue }
        return candidate
    }
    return access("/usr/bin/python3", X_OK) == 0 ? "/usr/bin/python3" : nil
}

func execRealPython(_ args: [String]) -> Never {
    guard let python = realPython() else {
        warn("python3: no python3 found on PATH")
        exit(127)
    }
    let argv = ([python] + args).map { strdup($0) } + [nil]
    execv(python, argv)
    warn("python3: cannot run \(python): \(String(cString: strerror(errno)))")
    exit(127)
}

func readAllStdin(limit: Int) -> [UInt8]? {
    var data = [UInt8]()
    var buf = [UInt8](repeating: 0, count: 4096)
    while data.count <= limit {
        let n = buf.withUnsafeMutableBytes { read(0, $0.baseAddress, $0.count) }
        if n == 0 { return data }
        if n < 0 {
            if errno == EINTR { continue }
            return nil
        }
        data += buf[0..<n]
    }
    return nil
}

/// A Sigil desktop action: stdout gets exactly the helper's output; failures exit 1.
func runAction(kind: Int, identity: String) -> Never {
    var text = [UInt8]()
    if kind == DesktopAction.insertText {
        guard let t = readAllStdin(limit: HostIPC.maxText), !t.isEmpty, t.count <= HostIPC.maxText, !t.contains(0) else {
            warn("invalid text input")
            exit(1)
        }
        text = t
    }
    guard let fd = connectOrLaunch(launch: true) else {
        warn("Sigil Host is not running and could not be started")
        exit(1)
    }
    let request = Array(HostIPC.encode(.action(kind: kind, identity: identity)).utf8) + text
    guard request.withUnsafeBytes({ writeAll(fd, $0) }) else { exit(1) }
    shutdown(fd, SHUT_WR)
    var reply = [UInt8]()
    var buf = [UInt8](repeating: 0, count: 65536)
    while reply.count <= HostIPC.maxActionReply {
        let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        if n == 0 { break }
        if n < 0 {
            if errno == EINTR { continue }
            exit(1)
        }
        reply += buf[0..<n]
    }
    guard let status = reply.first, reply.count <= HostIPC.maxActionReply else {
        warn("no reply from Sigil Host")
        exit(1)
    }
    let body = Array(reply.dropFirst())
    if status != HostIPC.actionOK {
        warn(String(decoding: body, as: UTF8.self))
        exit(1)
    }
    guard body.withUnsafeBytes({ writeAll(1, $0) }) else { exit(1) }
    exit(0)
}

/// Sigil desktop audio: relay the app's helper stream; without the app, say so in-stream.
func runAudio() -> Never {
    let fd = connectOrLaunch(launch: true)
    if let fd {
        var size: Int32 = 4096
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
    }
    guard let fd, Array(HostIPC.encode(.audio).utf8).withUnsafeBytes({ writeAll(fd, $0) })
    else {
        warn("Sigil Host is not running and could not be started")
        let failed = AudioWire.header + AudioWire.status(AudioWire.captureFailed)
        _ = failed.withUnsafeBytes { writeAll(1, $0) }
        exit(1)
    }
    relay(sock: fd)
}

func pythonMode(_ args: [String]) -> Never {
    switch SigilHelper.classify(args) {
    case .passthrough: execRealPython(args)
    case let .action(kind, identity): runAction(kind: kind, identity: identity)
    case .audio: runAudio()
    case .rejected:
        warn("unexpected Sigil helper arguments")
        exit(1)
    }
}

// MARK: - main

if (CommandLine.arguments.first.map { ($0 as NSString).lastPathComponent } ?? "").hasPrefix("python") {
    pythonMode(Array(CommandLine.arguments.dropFirst()))
}

var args = Array(CommandLine.arguments.dropFirst())
var output: String? = nil
var headless = false
var stdio = false
var status = false
while !args.isEmpty {
    let a = args.removeFirst()
    switch a {
    case "--stdio": stdio = true
    case "--headless": headless = true
    case "--low-bandwidth": break  // Single 4:2:0 H.264 is the only mode this host produces
    case "--output":
        guard !args.isEmpty else { warn("--output needs a name"); exit(2) }
        output = args.removeFirst()
    case "--version", "-V":
        print("gliff-server \(version)")
        exit(0)
    case "--sigil-status":
        status = true
    case "--help", "-h":
        print("""
            gliff-server \(version)
            Usage: gliff-server --stdio [--output auto|NAME] [--headless] [--low-bandwidth]
                   gliff-server --sigil-status   (report Sigil Host permissions as JSON)
            Speaks Gliff protocol v1 on stdin/stdout via Sigil Host.app.
            """)
        exit(0)
    default:
        warn("unknown argument \(a)")
        exit(2)
    }
}

if status {
    guard let fd = connectOrLaunch(launch: true) else {
        print("{\"running\":false}")
        exit(1)
    }
    let line = HostIPC.encode(.status)
    _ = Array(line.utf8).withUnsafeBytes { writeAll(fd, $0) }
    var data = [UInt8]()
    var buf = [UInt8](repeating: 0, count: 4096)
    while true {
        let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        if n <= 0 { break }
        data += buf[0..<n]
    }
    FileHandle.standardOutput.write(Data(data))
    exit(0)
}

guard stdio else {
    warn("only --stdio is supported on macOS")
    exit(2)
}
if output == "auto" { output = nil }
if let o = output, !validOutputName(o) {
    failInProtocol("invalid output name")
}
guard let sock = connectOrLaunch(launch: true) else {
    failInProtocol("Sigil Host is not running and could not be started (is someone logged in at the Mac?)")
}
let request = HostIPC.encode(.stream(output: output, headless: headless))
guard Array(request.utf8).withUnsafeBytes({ writeAll(sock, $0) }) else {
    failInProtocol("could not reach Sigil Host")
}
relay(sock: sock)
