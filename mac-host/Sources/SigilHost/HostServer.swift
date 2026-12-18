import CoreGraphics
import Darwin
import Foundation
import GliffProto

/// Unix stream socket at ~/Library/Application Support/dev.omarchy.sigil.host/host.sock
/// (directory 0700, socket 0600). Only processes of the same user may connect;
/// there is no TCP listener.
final class HostServer {
    private var listenFd: Int32 = -1

    /// Returns false when another instance already serves the socket.
    func start() -> Bool {
        let dir = HostIPC.supportDirectory
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        chmod(dir, 0o700)
        let path = HostIPC.socketPath
        if let fd = Self.connect(path) {
            Darwin.close(fd)
            return false  // a live instance owns it
        }
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        var addr = Self.address(path)
        let old = umask(0o177)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
        umask(old)
        guard bound, chmod(path, 0o600) == 0, listen(fd, 8) == 0 else {
            Log.info("cannot listen on \(path): \(String(cString: strerror(errno)))")
            Darwin.close(fd)
            return false
        }
        listenFd = fd
        let t = Thread { [weak self] in self?.acceptLoop() }
        t.name = "accept"
        t.start()
        Log.info("listening on \(path)")
        return true
    }

    static func address(_ path: String) -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { p in
            p.copyBytes(from: bytes.prefix(p.count - 1))
            p[min(bytes.count, p.count - 1)] = 0
        }
        return addr
    }

    static func connect(_ path: String) -> Int32? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var addr = address(path)
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
        if !ok {
            Darwin.close(fd)
            return nil
        }
        return fd
    }

    private func acceptLoop() {
        while true {
            let fd = accept(listenFd, nil, nil)
            if fd < 0 {
                if errno == EINTR || errno == ECONNABORTED { continue }
                Log.info("accept failed: \(String(cString: strerror(errno)))")
                return
            }
            var uid: uid_t = 0
            var gid: gid_t = 0
            guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else {
                Log.info("rejected connection from uid \(uid)")
                Darwin.close(fd)
                continue
            }
            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            DispatchQueue.global(qos: .userInitiated).async { self.serve(fd) }
        }
    }

    /// Read the one-line request byte by byte so no protocol bytes are consumed.
    private func readLine(_ fd: Int32) -> String? {
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        defer {
            var zero = timeval(tv_sec: 0, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &zero, socklen_t(MemoryLayout<timeval>.size))
        }
        var line = [UInt8]()
        var c: UInt8 = 0
        while line.count < 512 {
            let n = read(fd, &c, 1)
            if n <= 0 { return nil }
            if c == 10 { return String(bytes: line, encoding: .utf8) }
            line.append(c)
        }
        return nil
    }

    private func serve(_ fd: Int32) {
        guard let line = readLine(fd), let request = HostIPC.parse(line) else {
            Log.info("bad request line")
            Darwin.close(fd)
            return
        }
        switch request {
        case .status:
            let json = Self.statusJSON() + "\n"
            _ = json.withCString { write(fd, $0, strlen($0)) }
            Darwin.close(fd)
        case let .stream(output, headless):
            Session(fd: fd, output: output, headless: headless).start()
        case let .action(kind, identity):
            serveAction(fd, kind: kind, identity: identity)
        case .audio:
            AudioStreamer(fd: fd).start()
        }
    }

    /// One desktop action: [0][stdout bytes] or [1][reason], then close.
    private func serveAction(_ fd: Int32, kind: Int, identity: String) {
        defer { Darwin.close(fd) }
        var text = [UInt8]()
        if kind == DesktopAction.insertText {
            // The text follows the request line, ended by EOF.
            var tv = timeval(tv_sec: 3, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            var buf = [UInt8](repeating: 0, count: 4096)
            while text.count <= HostIPC.maxText {
                let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
                if n == 0 { break }
                if n < 0 {
                    if errno == EINTR { continue }
                    Log.info("action \(kind): text not received")
                    return
                }
                text += buf[0..<n]
            }
        }
        let started = Date()
        let reply: [UInt8]
        switch DesktopActions.run(kind: kind, identity: identity, text: text) {
        case let .success(out) where out.count < HostIPC.maxActionReply:
            reply = [HostIPC.actionOK] + out
            if kind != DesktopAction.query && kind != DesktopAction.appIcon {
                Log.info("action \(kind) ok (\(out.count) bytes, \(Int(Date().timeIntervalSince(started) * 1000)) ms)")
            }
        case .success:
            reply = [HostIPC.actionFailed] + Array("reply too large".utf8)
        case let .failure(f):
            Log.info("action \(kind) failed: \(f.message)")
            reply = [HostIPC.actionFailed] + Array(f.message.utf8)
        }
        reply.withUnsafeBytes { p in
            var off = 0
            while off < p.count {
                let n = write(fd, p.baseAddress! + off, p.count - off)
                if n < 0 { if errno == EINTR { continue }; return }
                off += n
            }
        }
    }

    static func statusJSON() -> String {
        let displays = Displays.all().map {
            ["name": $0.name, "width": $0.pixelWidth, "height": $0.pixelHeight, "scale": $0.scale,
             "main": $0.isMain, "asleep": CGDisplayIsAsleep($0.id) != 0] as [String: Any]
        }
        let info: [String: Any] = [
            "running": true,
            "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?",
            "pid": getpid(),
            "screenRecording": Permissions.screenRecording,
            "accessibility": Permissions.accessibility,
            "sessions": Hub.shared.all.count,
            "displays": displays,
        ]
        let data = (try? JSONSerialization.data(withJSONObject: info, options: [.sortedKeys])) ?? Data()
        return String(data: data, encoding: .utf8) ?? "{}"
    }
}
