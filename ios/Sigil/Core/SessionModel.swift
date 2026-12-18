import Foundation

/// Small synchronized state model shared by the session worker and the main thread (SessionState.kt).
final class SessionState {
    struct Geometry: Equatable {
        let generation: Int, width: Int, height: Int, scale: Int, viewWidth: Int, viewHeight: Int
        var logicalWidth: Double { Double(width) * 1000 / Double(scale) }
        var logicalHeight: Double { Double(height) * 1000 / Double(scale) }
    }
    private let lock = NSLock()
    private var epoch: Int64 = 0
    private var active = false
    private var isReady = false
    private var generation = 0
    private var pendingGeometry: Geometry?
    private var displayedGeometry: Geometry?

    private func sync<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
    func begin() -> Int64 { sync { epoch += 1; active = true; isReady = false; pendingGeometry = nil; displayedGeometry = nil; return epoch } }
    func stop() { sync { epoch += 1; active = false; isReady = false; pendingGeometry = nil; displayedGeometry = nil } }
    func end(_ token: Int64) { sync { if epoch == token { active = false; isReady = false; displayedGeometry = nil; pendingGeometry = nil } } }
    func current(_ token: Int64) -> Bool { sync { active && epoch == token } }
    func token() -> Int64 { sync { epoch } }
    func ready(_ token: Int64) -> Bool { sync { active && epoch == token && isReady } }
    func connected(_ token: Int64) { sync { if active && epoch == token { isReady = true } } }
    func configure(_ token: Int64, w: Int, h: Int, scale: Int, viewW: Int, viewH: Int) -> Geometry? {
        sync {
            guard active && epoch == token, (2...4096).contains(w), (2...4096).contains(h), (1...16000).contains(scale),
                  (2...4096).contains(viewW), (2...4096).contains(viewH) else { return nil }
            generation += 1; displayedGeometry = nil
            let g = Geometry(generation: generation, width: w, height: h, scale: scale, viewWidth: viewW, viewHeight: viewH)
            pendingGeometry = g
            return g
        }
    }
    func pending(_ token: Int64, _ gen: Int) -> Bool { sync { active && epoch == token && pendingGeometry?.generation == gen } }
    func rendered(_ token: Int64, _ gen: Int) -> Geometry? {
        sync {
            guard active && epoch == token && isReady, pendingGeometry?.generation == gen else { return nil }
            displayedGeometry = pendingGeometry
            return displayedGeometry
        }
    }
    func displayed() -> Geometry? { sync { active && isReady ? displayedGeometry : nil } }
}

/// UI-owned input sources share a remote key/button without releasing each other (InputOwners).
final class InputOwners {
    private struct Key: Hashable { let kind: Int; let code: Int }
    private var owners: [Key: Set<String>] = [:]
    private let emit: (Int, Int, Int) -> Void
    init(emit: @escaping (Int, Int, Int) -> Void) { self.emit = emit }
    func set(kind: Int, code: Int, owner: String, down: Bool) {
        let key = Key(kind: kind, code: code)
        var held = owners[key] ?? []
        let before = !held.isEmpty
        if down { held.insert(owner) } else { held.remove(owner) }
        let after = !held.isEmpty
        if before != after { emit(kind, code, after ? 1 : 0) }
        owners[key] = after ? held : nil
    }
    func clear() { owners.removeAll() }
}

/// Stream config changes are independent from codec reference-chain changes.
struct StreamConfiguration: Equatable {
    let width: Int, height: Int, scale: Int, viewWidth: Int, viewHeight: Int, fps: Int
    func resetsDecoder(_ old: StreamConfiguration?) -> Bool { old == nil || width != old!.width || height != old!.height }
    func changesGeometry(_ old: StreamConfiguration?) -> Bool {
        guard let old else { return true }
        return resetsDecoder(old) || scale != old.scale || viewWidth != old.viewWidth || viewHeight != old.viewHeight
    }
}

enum PointerMapping {
    /// Picture-local point (in the unzoomed picture box of size boxW x boxH) to remote logical units.
    static func remote(x: Double, y: Double, boxWidth: Double, boxHeight: Double, geometry: SessionState.Geometry, clamp: Bool = false) -> (Double, Double)? {
        guard boxWidth > 0, boxHeight > 0, x.isFinite, y.isFinite else { return nil }
        var nx = x / boxWidth, ny = y / boxHeight
        if clamp { nx = min(max(nx, 0), 1); ny = min(max(ny, 0), 1) }
        guard (0...1).contains(nx), (0...1).contains(ny) else { return nil }
        let w = geometry.logicalWidth, h = geometry.logicalHeight
        return (min(nx * w, max(0, w - 1)), min(ny * h, max(0, h - 1)))
    }
}

/// Local picture placement: fit (letterbox) or fill (cover and crop), then zoom and pan (ViewFit).
enum ViewFit {
    struct Box: Equatable { var left: Double, top: Double, width: Double, height: Double }
    static func base(paneWidth: Double, paneHeight: Double, viewWidth: Double, viewHeight: Double, fill: Bool) -> Box {
        guard paneWidth > 0, paneHeight > 0, viewWidth > 0, viewHeight > 0 else { return Box(left: 0, top: 0, width: 0, height: 0) }
        let sx = paneWidth / viewWidth, sy = paneHeight / viewHeight
        let s = fill ? max(sx, sy) : min(sx, sy)
        let w = fill ? max(paneWidth, viewWidth * s) : viewWidth * s
        let h = fill ? max(paneHeight, viewHeight * s) : viewHeight * s
        return Box(left: (paneWidth - w) / 2, top: (paneHeight - h) / 2, width: w, height: h)
    }
    static func maxPan(_ baseSize: Double, _ zoom: Double, _ paneSize: Double) -> Double { max(0, (baseSize * zoom - paneSize) / 2) }
    static func clampPan(_ pan: Double, _ baseSize: Double, _ zoom: Double, _ paneSize: Double) -> Double {
        let limit = maxPan(baseSize, zoom, paneSize); return min(max(pan, -limit), limit)
    }
    static func overflows(_ base: Box, zoom: Double, paneWidth: Double, paneHeight: Double) -> Bool {
        base.width * zoom > paneWidth + 0.5 || base.height * zoom > paneHeight + 0.5
    }
    /// Pane coordinate to picture-local coordinate.
    static func toLocal(_ pane: Double, paneSize: Double, baseSize: Double, zoom: Double, pan: Double) -> Double {
        (pane - paneSize / 2 - pan) / zoom + baseSize / 2
    }
    static func toPane(_ local: Double, paneSize: Double, baseSize: Double, zoom: Double, pan: Double) -> Double {
        paneSize / 2 + pan + (local - baseSize / 2) * zoom
    }
}

enum DisplayMode: String, CaseIterable {
    case fit, fill, phone
    static let preference = "display_mode"
    var title: String { switch self { case .fit: "Mirror, fit"; case .fill: "Mirror, fill"; case .phone: "Device-sized screen" } }
    var detail: String {
        switch self {
        case .fit: "Whole desktop, letterboxed to fit this screen"
        case .fill: "Covers this screen and crops the edges; two fingers pan"
        case .phone: "A private desktop shaped like this screen; starts empty"
        }
    }
    var mirror: Bool { self != .phone }
    static func parse(_ value: String?) -> DisplayMode { DisplayMode(rawValue: value ?? "") ?? .fit }
}

enum StreamQuality: String, CaseIterable {
    case auto, hd = "1080p", max
    static let preference = "stream_quality"
    var title: String { switch self { case .auto: "Auto"; case .hd: "1080p"; case .max: "Maximum" } }
    var detail: String {
        switch self {
        case .auto: "Sharpest picture this device decodes smoothly"
        case .hd: "Lighter: for a weak link or a hot device"
        case .max: "Largest size the decoder accepts; frame rate may drop"
        }
    }
    static func parse(_ value: String?) -> StreamQuality { StreamQuality(rawValue: value ?? "") ?? .auto }
}

struct StreamCeiling: Equatable, CustomStringConvertible {
    let width: Int, height: Int, reason: String
    var pixels: Int { width * height }
    func contains(_ other: StreamCeiling) -> Bool { other.width <= width && other.height <= height }
    var description: String { "\(width)x\(height) (\(reason))" }
}

/// Stream-size boxes. VideoToolbox publishes no per-size rate table like MediaCodec, so Auto uses
/// the hardware class: every iPad and iPhone supported by this app decodes 4K H.264 at 60 fps in
/// hardware (A12 and later); 1080p keeps the old behaviour.
enum StreamCeilings {
    static let maxSide = 4096
    static let maxPixels = 3840 * 2160
    static let boxes: [(Int, Int)] = [(3840, 2160), (3440, 1440), (2560, 1600), (2560, 1440), (1920, 1200), (1920, 1080), (1280, 720), (640, 480)]
    static func select(_ quality: StreamQuality) -> StreamCeiling {
        switch quality {
        case .hd: return StreamCeiling(width: 1920, height: 1080, reason: "1080p setting")
        case .max: return StreamCeiling(width: 3840, height: 2160, reason: "largest size, VideoToolbox")
        case .auto: return StreamCeiling(width: 3840, height: 2160, reason: "hardware H.264, VideoToolbox")
        }
    }
    static func forPhone(_ quality: StreamQuality, longestSide: Int) -> StreamCeiling {
        let box = select(quality)
        if quality == .hd { return box }
        let side = min(longestSide, maxSide) & ~1
        if side < 2 || side * side > box.pixels || box.contains(StreamCeiling(width: side, height: side, reason: "")) { return box }
        return StreamCeiling(width: side, height: side, reason: "device screen, \(box.reason)")
    }
}

struct StreamRequest: Equatable {
    let width: Int, height: Int, scaleMilli: Int
    static func of(mode: DisplayMode, quality: StreamQuality, paneWidth: Int, paneHeight: Int, ceiling: StreamCeiling, screenScale: Double) -> StreamRequest? {
        guard paneWidth > 0, paneHeight > 0 else { return nil }
        if mode.mirror && quality != .hd { return StreamRequest(width: ceiling.width, height: ceiling.height, scaleMilli: 1000) }
        let fitted = Viewport.fit(width: paneWidth, height: paneHeight, maxWidth: ceiling.width, maxHeight: ceiling.height, pixelBudget: ceiling.pixels)
        return StreamRequest(width: fitted.0, height: fitted.1, scaleMilli: mode.mirror ? 1000 : PhoneScreen.scaleMilli(screenScale))
    }
}

enum Viewport {
    static func fit(width: Int, height: Int, maxWidth: Int, maxHeight: Int, pixelBudget: Int) -> (Int, Int) {
        let scale = min(1.0, Double(maxWidth) / Double(width), Double(maxHeight) / Double(height),
                        (Double(pixelBudget) / (Double(width) * Double(height))).squareRoot())
        let w = max(2, (Int(Double(width) * scale) / 2) * 2)
        let h = max(2, (Int(Double(height) * scale) / 2) * 2)
        return (w, h)
    }
}

enum PhoneScreen {
    static let moveWorkspace = 19, moveWindow = 20, returnAll = 21
    static func isOutput(_ name: String) -> Bool { name.range(of: "^gliff-[0-9]{1,10}$", options: .regularExpression) != nil }
    /// Desktop scale for the private output, from the screen scale as Android uses its density
    /// (Android 3.0 gives 2.0; a 2x iPad gives 1.25, a 3x iPhone 2.0), in quarter steps.
    static func scaleMilli(_ screenScale: Double) -> Int {
        guard screenScale.isFinite, screenScale > 0 else { return 1000 }
        let quarter = min(max(Int((screenScale / 1.5 * 4).rounded()), 4), 12)
        return quarter * 250
    }
    static func sessionOutput(_ outputs: [RemoteOutput], streamWidth: Int, streamHeight: Int) -> String? {
        let headless = outputs.filter { isOutput($0.name) }
        if headless.count == 1 { return headless[0].name }
        let matching = headless.filter { $0.width == streamWidth && $0.height == streamHeight }
        return matching.count == 1 ? matching[0].name : nil
    }
    static func workspaceIdentity(_ id: Int, _ output: String) -> String? { (1...999_999_999).contains(id) && isOutput(output) ? "\(id)/\(output)" : nil }
    static func windowIdentity(_ address: String, _ output: String) -> String? {
        address.range(of: "^0x[0-9a-fA-F]{1,16}$", options: .regularExpression) != nil && isOutput(output) ? "\(address)/\(output)" : nil
    }
    static func workspacesOn(_ state: RemoteDesktopState?, _ output: String) -> [RemoteWorkspace] {
        (state?.workspaces ?? []).filter { $0.id > 0 && $0.monitor == output }
    }
}

enum HostIdentity {
    static func key(host: String, port: Int) -> String {
        var canonical = host
        if canonical.hasPrefix("[") { canonical.removeFirst() }
        if canonical.hasSuffix("]") { canonical.removeLast() }
        canonical = canonical.lowercased()
        return "\(canonical.count):\(canonical):\(port)"
    }
    static func validPin(_ value: String) -> Bool {
        guard value.hasPrefix("SHA256:"), value.count == 50 else { return false }
        let body = String(value.dropFirst(7))
        var padded = body
        while padded.count % 4 != 0 { padded += "=" }
        guard let bytes = Data(base64Encoded: padded), bytes.count == 32 else { return false }
        return bytes.base64EncodedString().replacingOccurrences(of: "=", with: "") == body
    }
    static func approvalURL(_ value: String) -> Bool {
        guard value.count <= 4096, let c = URLComponents(string: value) else { return false }
        return c.scheme == "https" && c.host == "login.tailscale.com" && c.user == nil && c.password == nil &&
            (c.port == nil || c.port == 443) && c.path.hasPrefix("/a/") && c.fragment == nil
    }
}

/// Explicit destination only: no ambient SSH config, user, port, or credentials.
struct ConnectionDestination: Equatable {
    let user: String, host: String
    static func parse(_ value: String) -> ConnectionDestination? {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let at = text.firstIndex(of: "@"), at == text.lastIndex(of: "@"), at != text.startIndex,
              text.index(after: at) != text.endIndex else { return nil }
        let user = String(text[..<at]); var host = String(text[text.index(after: at)...])
        if user.contains(where: { $0.isWhitespace || $0 == "/" || $0 == "\\" }) { return nil }
        if host.hasPrefix("[") && host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        if host.isEmpty || host.contains(where: { $0.isWhitespace || "/\\[]".contains($0) }) { return nil }
        if host.filter({ $0 == ":" }).count == 1 { return nil }
        return ConnectionDestination(user: user, host: host)
    }
}
