import AVFoundation
import GameController
import UIKit

/// The one screen: connect, session loop, desktop, control deck and status (MainActivity.kt).
final class SessionViewController: UIViewController, DeckHost {
    // MARK: State
    let state = SessionState()
    private let handleBox = Atomic<Int64>(0)
    private var handle: Int64 { get { handleBox.get() } set { handleBox.set(newValue) } }
    private var running = Atomic(false)
    private var worker: Thread?
    private let workerDone = Atomic(true)
    private lazy var held = InputOwners { [weak self] kind, code, down in self?.control(kind, c: code, d: down) }
    private var activeHost = "", activeUser = "", activePort = 22, activeUseKey = false, activePrivate = false
    private var activeOutput: String?, selectedOutput: String?
    private var activeLabel = "Sigil"
    private var lastFailure: String?
    private var autoReconnects = 0
    private var sessionCeiling: StreamCeiling?, streamCeiling: StreamCeiling?
    private var remoteDesktop: RemoteDesktopState?
    private var pendingActions = Set<Int>()
    private var iconClass = ""
    private var afterReturn: (() -> Void)?
    private var pointerGeometry: SessionState.Geometry?
    private var pointerKnown = false
    private var pointerX = 0.0, pointerY = 0.0
    private var lastPointerCommand: TimeInterval = 0
    private var mouseMask = 0
    private var wheelAxes = 0
    private var wheelStop: DispatchWorkItem?
    private var statusText = "Disconnected"
    private var approvalURL: String?
    private var approvalToken: Int64 = 0
    private var approvalDeadline: TimeInterval = 0
    private var approvalExcursion = false
    private var backgroundItem: DispatchWorkItem?
    private var reconnectOnReturn = false
    private var pillNotice: String?, pillNoticeUntil: TimeInterval = 0
    private let renderedFrames = Atomic(0)
    let stats = StreamStats()
    /// Geometry generation whose first picture the main thread has shown (cover lifted).
    private let shownGeneration = Atomic(-1)
    private var lastFrames = 0, lastFrameStamp: TimeInterval = 0
    private var pillTimer: Timer?
    private var desktopRefresh: Timer?
    private var statsTimer: Timer?
    private var lastStats = StreamStats.Snapshot()
    private var resizeItem: DispatchWorkItem?
    private var foreground = true
    private weak var connection: ConnectionViewController?
    private var deckVisible = Prefs.deckPinned
    lazy var audio = DesktopAudio(owner: self)
    lazy var controllers = ControllerBridge(owner: self)

    // MARK: Views
    private let topBar = UIView()
    private let chip = UIControl()
    private let statusDot = UIView()
    private let sessionLabel = UILabel()
    private let deckButton = UIButton(type: .system)
    private let display = UIView()
    let viewport = DesktopViewport()
    private let cover = UIView()
    private let idlePanel = UIStackView()
    private let idleLabel = UILabel()
    private let idleHint = UILabel()
    private let idleAction = UIButton(type: .system)
    private let livePill = UIButton(type: .custom)
    private let floatKeyboard = UIButton(type: .custom)
    private(set) var deck: DeckControls!
    private var desktopPane = CGRect.zero

    override var prefersStatusBarHidden: Bool { state.ready(state.token()) }
    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }
    override var prefersHomeIndicatorAutoHidden: Bool { state.ready(state.token()) }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { state.ready(state.token()) ? .all : [] }
    override var canBecomeFirstResponder: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        deck = DeckControls(theme: DeckTheme.current(traitCollection))
        deck.host = self
        deck.pinned = true
        deck.clipboardMenuHandler = { [weak self] in self?.clipboardMenu() }

        topBar.backgroundColor = .black
        view.addSubview(topBar)
        chip.backgroundColor = UIColor(argb: 0xff18181b); chip.layer.cornerRadius = 14
        chip.accessibilityLabel = "Current session and connection setup"
        chip.addAction(UIAction { [weak self] _ in self?.showConnection() }, for: .touchUpInside)
        topBar.addSubview(chip)
        statusDot.layer.cornerRadius = 4; statusDot.isUserInteractionEnabled = false
        chip.addSubview(statusDot)
        sessionLabel.font = .systemFont(ofSize: 15, weight: .medium); sessionLabel.textColor = UIColor(argb: 0xffe6e6ea); sessionLabel.isUserInteractionEnabled = false
        chip.addSubview(sessionLabel)
        deckButton.setImage(DeckIcon.image("keyboard", size: 22, color: UIColor(argb: 0xffc4c4cc)), for: .normal)
        deckButton.tintColor = UIColor(argb: 0xffc4c4cc)
        deckButton.accessibilityLabel = "Show keyboard and trackpad"
        deckButton.addAction(UIAction { [weak self] _ in self?.setDeckVisible(!(self?.deckVisible ?? false)) }, for: .touchUpInside)
        topBar.addSubview(deckButton)

        view.addSubview(display)
        display.addSubview(viewport)
        cover.backgroundColor = .black; cover.isUserInteractionEnabled = false
        display.addSubview(cover)
        let mark = UIImageView(image: DeckIcon.image("sigil", size: 40, color: Palette.accent))
        mark.contentMode = .center
        idleLabel.font = .systemFont(ofSize: 18, weight: .medium); idleLabel.textColor = UIColor(argb: 0xffe6e6ea); idleLabel.textAlignment = .center
        idleHint.font = .systemFont(ofSize: 14); idleHint.textColor = UIColor(argb: 0xff8a8a94); idleHint.textAlignment = .center; idleHint.numberOfLines = 0
        var config = UIButton.Configuration.filled(); config.cornerStyle = .capsule
        config.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 26, bottom: 12, trailing: 26)
        idleAction.configuration = config
        idleAction.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            if self.running.get() { self.stopSession("Connection cancelled") } else { self.showConnection() }
        }, for: .touchUpInside)
        idlePanel.axis = .vertical; idlePanel.alignment = .center; idlePanel.spacing = 6
        [mark, idleLabel, idleHint].forEach { idlePanel.addArrangedSubview($0) }
        idlePanel.setCustomSpacing(10, after: mark)
        idlePanel.addArrangedSubview(idleAction)
        idlePanel.setCustomSpacing(18, after: idleHint)
        display.addSubview(idlePanel)

        livePill.backgroundColor = UIColor(argb: 0xb3101012); livePill.layer.cornerRadius = 14
        livePill.titleLabel?.font = .systemFont(ofSize: 12.5, weight: .medium)
        livePill.setTitleColor(UIColor(argb: 0xfff1f1f3), for: .normal)
        livePill.setImage(Self.dot(Palette.accent), for: .normal)
        livePill.imageEdgeInsets = UIEdgeInsets(top: 0, left: -4, bottom: 0, right: 4)
        livePill.contentEdgeInsets = UIEdgeInsets(top: 0, left: 14, bottom: 0, right: 12)
        livePill.accessibilityLabel = "Session status and connection"
        livePill.addAction(UIAction { [weak self] _ in self?.showConnection() }, for: .touchUpInside)
        display.addSubview(livePill)

        floatKeyboard.backgroundColor = UIColor(argb: 0xb3101012); floatKeyboard.layer.cornerRadius = 24
        floatKeyboard.setImage(DeckIcon.image("keyboard", size: 22, color: UIColor(argb: 0xfff1f1f3)), for: .normal)
        floatKeyboard.accessibilityLabel = "Show keyboard and trackpad"
        floatKeyboard.addAction(UIAction { [weak self] _ in Haptics.tap(.light); self?.setDeckVisible(true) }, for: .touchUpInside)
        display.addSubview(floatKeyboard)
        display.addSubview(deck)

        wireViewport()
        NotificationCenter.default.addObserver(self, selector: #selector(willResign), name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(didEnterBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(didBecomeActive), name: UIApplication.didBecomeActiveNotification, object: nil)
        controllers.start()
        refreshChrome()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        becomeFirstResponder()
        if ProcessInfo.processInfo.arguments.contains("-SigilShowDeck") { setDeckVisible(true) }
        if ProcessInfo.processInfo.arguments.contains("-SigilKeyboard") { setDeckVisible(true); deck.selectKeyboard(true) }
        if ProcessInfo.processInfo.arguments.contains("-SigilShowConnection") { showConnection() }
        if let auto = ProcessInfo.processInfo.environment["SIGIL_AUTOCONNECT"], ConnectionDestination.parse(auto) != nil, !running.get() {
            // Development hook (simulator testing): connect to user@host from the environment.
            Prefs.host = ConnectionDestination.parse(auto)!.host; Prefs.user = ConnectionDestination.parse(auto)!.user
            if let p = ProcessInfo.processInfo.environment["SIGIL_PORT"] { Prefs.port = p }
            connect(destinationText: auto, portText: Prefs.port, useKey: Self.testKey != nil || Prefs.useImportedKey)
        }
    }

    #if DEBUG || targetEnvironment(simulator)
    /// Development only (Debug builds and the simulator): a private key passed in memory (base64) by the
    /// simulator test harness; never stored. Not compiled into Release device builds.
    private static var testKey: String? {
        ProcessInfo.processInfo.environment["SIGIL_TEST_KEY_B64"].flatMap { Data(base64Encoded: $0) }.flatMap { String(data: $0, encoding: .utf8) }
    }
    #else
    private static var testKey: String? { nil }
    #endif

    private static func dot(_ color: UIColor) -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 7, height: 7)).image { _ in color.setFill(); UIBezierPath(ovalIn: CGRect(x: 0, y: 0, width: 7, height: 7)).fill() }
    }

    // MARK: Layout

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let safe = view.safeAreaInsets
        let immersive = state.ready(state.token())
        let topHeight: CGFloat = immersive ? 0 : 52
        topBar.isHidden = immersive
        topBar.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: safe.top + topHeight)
        chip.frame = CGRect(x: safe.left + 8, y: safe.top + 6, width: view.bounds.width - safe.left - safe.right - 8 - 56, height: 40)
        statusDot.frame = CGRect(x: 14, y: 16, width: 8, height: 8)
        sessionLabel.frame = CGRect(x: 32, y: 0, width: chip.bounds.width - 46, height: 40)
        deckButton.frame = CGRect(x: chip.frame.maxX + 4, y: safe.top + 2, width: 48, height: 48)
        let top = immersive ? safe.top : safe.top + topHeight
        let bottomInset = immersive ? max(safe.bottom - 12, 0) : safe.bottom
        display.frame = CGRect(x: safe.left, y: top, width: view.bounds.width - safe.left - safe.right, height: view.bounds.height - top - bottomInset)
        let bounds = display.bounds
        var upper = bounds
        if deckVisible {
            let compact = traitCollection.horizontalSizeClass == .compact && bounds.height > bounds.width
            let height = compact ? max(300, bounds.height * 0.5) : min(max(bounds.height * 0.44, 290), 450)
            let deckFrame = CGRect(x: 8, y: bounds.height - height, width: bounds.width - 16, height: height - 4)
            deck.frame = deckFrame
            upper = CGRect(x: 0, y: 0, width: bounds.width, height: deckFrame.minY - 8)
        }
        deck.isHidden = !deckVisible
        let changed = upper != desktopPane
        desktopPane = upper
        viewport.frame = upper
        cover.frame = upper
        let idleSize = idlePanel.systemLayoutSizeFitting(CGSize(width: min(upper.width - 48, 420), height: 0), withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel)
        idlePanel.frame = CGRect(x: upper.midX - idleSize.width / 2, y: upper.midY - idleSize.height / 2, width: idleSize.width, height: idleSize.height)
        let pillSize = livePill.sizeThatFits(CGSize(width: 400, height: 28))
        livePill.frame = CGRect(x: upper.maxX - pillSize.width - 10 - 8, y: upper.minY + 8, width: pillSize.width + 8, height: 28)
        floatKeyboard.frame = CGRect(x: upper.maxX - 58, y: upper.midY - 24, width: 48, height: 48)
        if changed {
            releaseAll()
            resizeItem?.cancel()
            let item = DispatchWorkItem { [weak self] in self?.sendResize() }
            resizeItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: item)
        }
    }

    private func setDeckVisible(_ visible: Bool) {
        guard visible != deckVisible else { return }
        releaseAll()
        deckVisible = visible
        Prefs.deckPinned = visible
        UIView.animate(withDuration: 0.2) { self.view.setNeedsLayout(); self.view.layoutIfNeeded() }
        refreshChrome()
    }

    func refreshChrome() {
        guard isViewLoaded else { return }
        let ready = state.ready(state.token()) && handle != 0
        let connecting = running.get()
        let destination = Prefs.user.isEmpty ? Prefs.host : "\(Prefs.user)@\(Prefs.host)"
        sessionLabel.text = connecting ? activeLabel : (Prefs.host.isEmpty ? "Sigil" : destination)
        statusDot.backgroundColor = ready ? Palette.accent : connecting ? Palette.amber : Palette.idleDot
        chip.accessibilityValue = ready ? "Connected" : "Not connected"
        let progress: String = (!ready && statusText.hasPrefix("Connecting")) ? statusText.replacingOccurrences(of: "Connecting…", with: "").replacingOccurrences(of: "Connecting...", with: "").trimmingCharacters(in: .whitespaces) : ""
        idleLabel.text = connecting ? (ready ? "Waiting for desktop…" : "Connecting…") : "Not connected"
        idleHint.text = !connecting ? (lastFailure ?? "Mirror and control your desktop over SSH") : (progress.isEmpty ? activeLabel : "\(activeLabel) · \(progress)")
        var config = idleAction.configuration ?? .filled()
        config.title = connecting ? "Cancel" : "Connect"
        config.baseBackgroundColor = connecting ? Palette.field : Palette.accent
        config.baseForegroundColor = connecting ? UIColor(argb: 0xffe2e2e8) : Palette.onAccent
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { var a = $0; a.font = UIFont.systemFont(ofSize: 15, weight: .medium); return a }
        idleAction.configuration = config
        idlePanel.isHidden = cover.isHidden
        let immersive = ready
        livePill.isHidden = !(immersive && cover.isHidden)
        floatKeyboard.isHidden = !(immersive && !deckVisible && cover.isHidden)
        deckButton.accessibilityLabel = deckVisible ? "Hide keyboard and trackpad" : "Show keyboard and trackpad"
        if !livePill.isHidden && pillTimer == nil {
            lastFrameStamp = 0
            updatePill()
            pillTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.updatePill() }
        } else if livePill.isHidden { pillTimer?.invalidate(); pillTimer = nil }
        setNeedsStatusBarAppearanceUpdate()
        setNeedsUpdateOfHomeIndicatorAutoHidden()
        setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
        view.setNeedsLayout()
        connection?.refresh()
    }

    private func updatePill() {
        let now = CACurrentMediaTime()
        // Shown fps, received Mbit/s, decode time and the longest arrival gap of the last second.
        var text = lastStats.frames > 0 || lastStats.shown > 0 ? "\(activeLabel)  ·  \(lastStats.line)" : activeLabel
        if audio.streaming { text += "  ·  audio" }
        if let notice = pillNotice, now < pillNoticeUntil { text = notice } else { pillNotice = nil }
        livePill.setTitle(text, for: .normal)
        view.setNeedsLayout()
    }

    /// Short notice: in the live pill when it is showing, otherwise a toast.
    func briefNotice(_ text: String) {
        guard foreground else { return }
        if !livePill.isHidden {
            pillNotice = text; pillNoticeUntil = CACurrentMediaTime() + 3
            livePill.setTitle(text, for: .normal); view.setNeedsLayout()
        } else { toast(text) }
    }
    private func toast(_ text: String) {
        let label = InsetLabel()
        label.insets = UIEdgeInsets(top: 10, left: 16, bottom: 10, right: 16)
        label.text = text; label.numberOfLines = 0; label.font = .systemFont(ofSize: 14); label.textColor = Palette.text
        label.backgroundColor = UIColor(argb: 0xf0202024); label.layer.cornerRadius = 16; label.layer.masksToBounds = true; label.textAlignment = .center
        let width = min(view.bounds.width - 48, 460)
        let size = label.sizeThatFits(CGSize(width: width, height: 200))
        let w = min(width, size.width + 32), h = size.height + 20
        label.frame = CGRect(x: view.bounds.midX - w / 2, y: view.bounds.height - view.safeAreaInsets.bottom - h - 24, width: w, height: h)
        label.alpha = 0
        view.addSubview(label)
        UIView.animate(withDuration: 0.2, animations: { label.alpha = 1 }) { _ in
            UIView.animate(withDuration: 0.3, delay: 2.6, options: [], animations: { label.alpha = 0 }) { _ in label.removeFromSuperview() }
        }
    }
    private func message(_ text: String, token: Int64? = nil) {
        let t = token ?? state.token()
        post(t) { [weak self] in
            guard let self else { return }
            NSLog("SigilSession: %@", text)
            self.statusText = text
            self.refreshChrome()
            if self.connection == nil && self.foreground && text != "Connected" && text != "Disconnected" && !text.hasPrefix("Connecting") { self.toast(text) }
            self.connection?.message(text)
        }
    }
    private func post(_ token: Int64, _ action: @escaping () -> Void) {
        DispatchQueue.main.async { [weak self] in if self?.state.token() == token { action() } }
    }

    // MARK: Connection dialog

    func showConnection() {
        guard connection == nil else { return }
        let controller = ConnectionViewController(actions: .init(
            connect: { [weak self] in self?.connectFromDialog() },
            disconnect: { [weak self] in self?.userDisconnect() },
            chooseDisplay: { [weak self] _ in self?.chooseDisplayMode() },
            chooseQuality: { [weak self] _ in self?.chooseStreamQuality() },
            keyboardLayout: { [weak self] anchor in self?.deck.showKeyboardSettings(from: anchor) },
            keyboardName: { [weak self] in self?.deck.keyboard.name ?? "Split" },
            busy: { [weak self] in self?.running.get() ?? false },
            connectRecent: { [weak self] recent in
                self?.selectedOutput = nil
                self?.connect(destinationText: "\(recent.user)@\(recent.host)", portText: "\(recent.port)", useKey: recent.key)
            }))
        connection = controller
        topMost.present(controller, animated: true)
    }

    private func connectFromDialog() {
        guard let dialog = connection else { return }
        connect(destinationText: dialog.destination.text ?? "", portText: dialog.port.text ?? "22", useKey: dialog.useImportedKey)
    }

    // MARK: Session

    private func connect(destinationText: String, portText: String, useKey: Bool, automatic: Bool = false, deadline: TimeInterval = CACurrentMediaTime() + 1.5) {
        if !workerDone.get() {
            if CACurrentMediaTime() < deadline {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { [weak self] in
                    if self?.running.get() == false { self?.connect(destinationText: destinationText, portText: portText, useKey: useKey, automatic: automatic, deadline: deadline) }
                }
            } else { message("Wait for previous session to stop") }
            return
        }
        guard let parsed = ConnectionDestination.parse(destinationText) else { connection?.message("Enter a destination as user@host"); if connection == nil { toast("Enter a destination as user@host") }; return }
        guard let number = Int(portText.trimmingCharacters(in: .whitespaces)), (1...65535).contains(number) else {
            connection?.setAdvanced(true); connection?.message("Enter a valid SSH port in Advanced"); return
        }
        if useKey && !ImportedKey.exists && Self.testKey == nil { connection?.setAdvanced(true); connection?.message("Import a key or turn off Use imported SSH key for Tailscale SSH."); return }
        let hostname = parsed.host, username = parsed.user
        Prefs.host = hostname; Prefs.user = username; Prefs.port = "\(number)"; Prefs.useImportedKey = useKey
        let fingerprint = Prefs.pin(host: hostname, port: number)
        let privateMode = Prefs.displayMode == .phone
        let quality = Prefs.streamQuality
        let screen = view.window?.screen ?? UIScreen.main
        let longestSide = Int(max(screen.nativeBounds.width, screen.nativeBounds.height))
        let outputName = selectedOutput
        activeLabel = "\(username)@\(hostname)"
        lastFailure = nil; if !automatic { autoReconnects = 0 }
        activeOutput = outputName; activePrivate = privateMode
        activeHost = hostname; activeUser = username; activePort = number; activeUseKey = useKey
        pendingActions.removeAll(); remoteDesktop = nil; deck.clearRemoteState(); viewport.reset(); afterReturn = nil
        endHardwareInput()
        let active = Atomic(true); running = active
        let token = state.begin()
        applyViewMode()
        connection?.dismiss(animated: true)
        cover.isHidden = false; viewport.cursor.reset(); pointerKnown = false; lastPointerCommand = 0
        renderedFrames.set(0); stats.reset(); lastStats = StreamStats.Snapshot()
        refreshChrome()
        message(automatic ? "Connecting… again while the desktop display wakes" : "Connecting…", token: token)
        let caps = privateMode ? StreamCeilings.forPhone(quality, longestSide: longestSide) : StreamCeilings.select(quality)
        sessionCeiling = caps; streamCeiling = caps
        let key = useKey ? (Self.testKey ?? ImportedKey.read() ?? "") : ""
        let layer = viewport.video.displayLayer
        workerDone.set(false)
        let thread = Thread { [weak self] in
            self?.runSession(token: token, active: active, hostname: hostname, port: number, username: username, key: key, fingerprint: fingerprint,
                             caps: caps, privateMode: privateMode, outputName: outputName, useKey: useKey, layer: layer)
        }
        thread.name = "sigil-session"
        thread.qualityOfService = .userInteractive
        worker = thread
        thread.start()
    }

    private func runSession(token: Int64, active: Atomic<Bool>, hostname: String, port: Int, username: String, key: String, fingerprint: String,
                            caps: StreamCeiling, privateMode: Bool, outputName: String?, useKey: Bool, layer: AVSampleBufferDisplayLayer) {
        var session: Int64 = 0
        var decoder: VideoDecoder?
        var config: StreamConfiguration?
        var geometry: SessionState.Geometry?
        var discoveredPin: String?
        var connectedAt: TimeInterval = 0
        let pictured = Atomic(false)
        var wakeRetry: String?
        var failure: String?
        defer {
            state.end(token); active.set(false)
            decoder?.close()
            if handle == session { handle = 0 }
            if session != 0 { NativeCore.closeSession(session) }
            workerDone.set(true)
            let pin = discoveredPin, retry = wakeRetry, fail = failure
            post(token) { [weak self] in self?.sessionEnded(token: token, pin: pin, wakeRetry: retry, failure: fail, username: username, hostname: hostname, port: port, useKey: useKey, privateMode: privateMode, outputName: outputName) }
        }
        let openDeadline = CACurrentMediaTime() + 1.5
        repeat {
            session = NativeCore.openSession(host: hostname, port: port, user: username, privateKey: key, fingerprint: fingerprint,
                                             maxWidth: caps.width, maxHeight: caps.height, headless: privateMode, output: privateMode ? nil : outputName)
            if session != 0 || CACurrentMediaTime() >= openDeadline { break }
            Thread.sleep(forTimeInterval: 0.025)
        } while active.get() && state.current(token)
        guard session > 0 else { failure = "Session could not start"; message(failure!, token: token); return }
        guard state.current(token) else { return }
        handle = session
        func requestKeyframe() { NativeCore.sendControl(session, kind: 7) }
        DispatchQueue.main.async { [weak self] in self?.sendResize() }
        do {
            while active.get() && state.current(token) {
                if connectedAt != 0 && !pictured.get() && CACurrentMediaTime() - connectedAt > 12 {
                    wakeRetry = "The desktop sent no picture"; failure = "The desktop display did not wake. Wake it, then tap Connect."
                    active.set(false); state.end(token); break
                }
                guard let data = NativeCore.pollEvent(session) else {
                    // Same cadence as Android (5 ms); events are drained back to back when present.
                    let slept = CACurrentMediaTime()
                    Thread.sleep(forTimeInterval: 0.004)
                    if CACurrentMediaTime() - slept > 0.012 { stats.slowPoll() }
                    continue
                }
                let polledAt = CACurrentMediaTime()
                let event = [UInt8](data)
                guard let type = event.first else { continue }
                switch type {
                case 1:
                    let text = String(decoding: event[1...], as: UTF8.self)
                    if text == "Connected" {
                        connectedAt = CACurrentMediaTime()
                        state.connected(token)
                        post(token) { [weak self] in self?.sessionConnected(username: username, hostname: hostname, port: port, useKey: useKey, privateMode: privateMode) }
                    }
                    message(text, token: token)
                case 2:
                    try require(event.count == 25, "Invalid stream configuration")
                    var r = ByteReader(event, offset: 1)
                    let next = StreamConfiguration(width: Int(r.u32()), height: Int(r.u32()), scale: Int(r.u32()), viewWidth: Int(r.u32()), viewHeight: Int(r.u32()), fps: Int(r.u32()))
                    if next.changesGeometry(config) {
                        guard let replacement = state.configure(token, w: next.width, h: next.height, scale: next.scale, viewW: next.viewWidth, viewH: next.viewHeight) else {
                            throw VideoError("Unsupported stream configuration")
                        }
                        geometry = replacement
                        let prepared = DispatchSemaphore(value: 0)
                        DispatchQueue.main.async { [weak self] in
                            if let self, self.state.pending(token, replacement.generation) { self.releaseAll(); self.cover.isHidden = false; self.refreshChrome() }
                            prepared.signal()
                        }
                        try require(prepared.wait(timeout: .now() + 2) == .success, "Display transition timed out")
                    }
                    if next.resetsDecoder(config) || decoder == nil {
                        decoder?.close()
                        let fresh = VideoDecoder(layer: layer)
                        fresh.onShown = { [weak self] generation, decodeSeconds in
                            guard let self else { return }
                            self.stats.decoded(decodeSeconds)
                            self.renderedFrames.update { $0 + 1 }
                            pictured.set(true)
                            if self.shownGeneration.get() != generation {
                                DispatchQueue.main.async { [weak self] in self?.frameShown(token: token, generation: generation) }
                            }
                        }
                        fresh.onFailed = { [weak self] in self?.stats.failedFrame() }
                        try fresh.configure(width: next.width, height: next.height)
                        decoder = fresh
                        requestKeyframe()
                    }
                    config = next
                case 3:
                    try require(event.count > 18, "Invalid video event")
                    var r = ByteReader(event, offset: 1)
                    let id = r.u64()
                    guard let g = geometry, let decoder else { throw VideoError("Video before stream configuration") }
                    stats.arrived(bytes: event.count - 18, at: polledAt)
                    let admitted = try decoder.frame(Array(event[18...]), generation: g.generation)
                    // Exactly one flow ACK per access unit, after decoder admission or a recovery discard
                    // (Android: after bounded codec admission, never from output callbacks).
                    if state.current(token) {
                        _ = NativeCore.sendControl(session, kind: 6, c: Int(Int32(truncatingIfNeeded: id & 0xffff_ffff)), d: Int(Int32(truncatingIfNeeded: id >> 32)))
                        stats.acked(hold: CACurrentMediaTime() - polledAt)
                    }
                    if !admitted || decoder.takeFailure() { requestKeyframe() }
                case 4:
                    let text = String(decoding: event[1...], as: UTF8.self)
                    post(token) { [weak self] in
                        guard let self, self.foreground, self.state.ready(token) else { return }
                        UIPasteboard.general.string = text
                        self.briefNotice("Desktop text copied to this device's clipboard")
                    }
                case 5:
                    let text = String(decoding: event[1...], as: UTF8.self)
                    message(text, token: token); failure = text; active.set(false); state.end(token)
                    if connectedAt != 0 && (!pictured.get() || CACurrentMediaTime() - connectedAt < 20) { wakeRetry = "The desktop display changed while waking" }
                case 6:
                    message("Remote session closed", token: token); failure = failure ?? "Remote session closed"; active.set(false); state.end(token)
                    if connectedAt != 0 && (!pictured.get() || CACurrentMediaTime() - connectedAt < 20) { wakeRetry = "The desktop display changed while waking" }
                case 7:
                    let url = String(decoding: event[1...], as: UTF8.self)
                    try require(HostIdentity.approvalURL(url), "Unsupported Tailscale approval link")
                    post(token) { [weak self] in
                        guard let self, self.foreground, self.state.current(token), !self.state.ready(token) else { return }
                        self.showApproval(token: token, url: url)
                    }
                case 8:
                    try require(fingerprint.isEmpty, "Unexpected host identity replacement")
                    let pin = String(decoding: event[1...], as: UTF8.self)
                    try require(HostIdentity.validPin(pin), "Invalid host fingerprint")
                    discoveredPin = pin; active.set(false); state.end(token)
                case 9:
                    try require(event.count >= 25, "Invalid cursor shape")
                    var r = ByteReader(event, offset: 1)
                    let id = r.u32(), w = Int(r.u32()), h = Int(r.u32()), hx = Int(r.i32()), hy = Int(r.i32()), scale = Int(r.u32())
                    try require((1...1024).contains(w) && (1...1024).contains(h) && (0..<w).contains(hx) && (0..<h).contains(hy) && (1...16000).contains(scale) && 25 + w * h * 4 == event.count, "Invalid cursor shape")
                    let image = CursorOverlay.makeImage(event, offset: 25, width: w, height: h)
                    post(token) { [weak self] in self?.viewport.cursor.shape(id: id, image: image, hotX: hx, hotY: hy, logicalPerPixel: 1000.0 / Double(scale)) }
                case 10:
                    try require(event.count == 26, "Invalid cursor position")
                    var r = ByteReader(event, offset: 1)
                    let x = r.f64(), y = r.f64(), id = r.u32(), visible = r.u8(), scale = r.u32()
                    try require(x.isFinite && y.isFinite && abs(x) <= Double(Int32.max) && abs(y) <= Double(Int32.max) && visible <= 1 && (1...16000).contains(scale), "Invalid cursor position")
                    post(token) { [weak self] in self?.cursorMoved(id: id, x: x, y: y, visible: visible == 1) }
                case 11:
                    let snapshot = RemoteDesktopState.parse(String(decoding: event[1...], as: UTF8.self))
                    post(token) { [weak self] in
                        guard let self, let snapshot, self.state.ready(token) else { return }
                        self.remoteDesktop = snapshot; self.deck.applyRemoteState(snapshot); self.requestIcon()
                    }
                case 12:
                    if event.count >= 6 {
                        var r = ByteReader(event, offset: 1)
                        let kind = Int(r.u32()), success = r.u8() == 1
                        let error = event.count > 6 ? String(decoding: event[6...], as: UTF8.self) : nil
                        post(token) { [weak self] in self?.remoteCompleted(kind: kind, success: success, error: error) }
                    }
                case 13:
                    let length = event.count >= 2 ? Int(event[1]) : 0
                    let nameAt = 2 + length
                    let nameLength = (1...128).contains(length) && event.count > nameAt ? Int(event[nameAt]) : -1
                    let imageAt = nameAt + 1 + nameLength
                    if (0...64).contains(nameLength) && event.count >= imageAt && event.count <= imageAt + 60000 {
                        let name = String(decoding: event[2..<nameAt], as: UTF8.self)
                        let label = String(String(decoding: event[(nameAt + 1)..<imageAt], as: UTF8.self).unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }).trimmingCharacters(in: .whitespaces)
                        var image: UIImage?
                        if event.count > imageAt, let decoded = UIImage(data: Data(event[imageAt...])), decoded.size.width <= 256, decoded.size.height <= 256 { image = decoded }
                        post(token) { [weak self] in if self?.state.ready(token) == true { self?.deck.setIcon(name, image: image, label: label) } }
                    }
                case 14:
                    let json = Data(event[1...])
                    var apps: [(String, String)] = []
                    if let list = try? JSONSerialization.jsonObject(with: json) as? [Any] {
                        for entry in list.prefix(400) {
                            guard let pair = entry as? [Any], pair.count >= 2, let id = pair[0] as? String, let rawName = pair[1] as? String else { continue }
                            let name = String(String(rawName.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }).prefix(64))
                            if id.range(of: "^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$", options: .regularExpression) != nil && !name.trimmingCharacters(in: .whitespaces).isEmpty { apps.append((id, name)) }
                        }
                    }
                    post(token) { [weak self] in if self?.state.ready(token) == true { self?.deck.setHostApps(apps) } }
                case 15:
                    if event.count >= 2 {
                        let ready = event[1] == 1
                        let text = String(decoding: event[2...], as: UTF8.self)
                        post(token) { [weak self] in if self?.state.ready(token) == true { self?.controllers.hostStatus(ready: ready, text: text) } }
                    }
                case 16:
                    if event.count >= 6 {
                        var r = ByteReader(event, offset: 1)
                        let audioState = Int(r.u8()), run = Int(r.u32())
                        let text = String(decoding: event[6...], as: UTF8.self)
                        post(token) { [weak self] in if self?.state.ready(token) == true { self?.audio.status(state: audioState, run: run, text: text) } }
                    }
                default: break
                }
            }
        } catch {
            failure = "Session stopped: \(error)"
            message(failure!, token: token)
        }
    }

    private func frameShown(token: Int64, generation: Int) {
        guard foreground, state.current(token) else { return }
        if shownGeneration.get() == generation { return }
        if let g = state.rendered(token, generation) {
            shownGeneration.set(generation)
            viewport.fit(g)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.state.displayed() == g else { return }
                self.cover.isHidden = true; self.refreshChrome()
            }
        }
    }

    private func sessionConnected(username: String, hostname: String, port: Int, useKey: Bool, privateMode: Bool) {
        clearApproval()
        Prefs.remember(.init(user: username, host: hostname, port: port, key: useKey))
        queryDesktop()
        statsTimer?.invalidate()
        statsTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.lastStats = self.stats.take()
            if !self.livePill.isHidden { self.updatePill() }
        }
        desktopRefresh?.invalidate()
        desktopRefresh = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            guard let self, self.foreground, self.state.ready(self.state.token()) else { return }
            self.queryDesktop()
        }
        controllers.sessionReady()
        audio.start()
        if privateMode {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                if let self, self.state.ready(self.state.token()) { self.briefNotice("Device-sized screen · search to bring a workspace or window here") }
            }
        }
        refreshChrome()
    }

    private func sessionEnded(token: Int64, pin: String?, wakeRetry: String?, failure: String?, username: String, hostname: String, port: Int, useKey: Bool, privateMode: Bool, outputName: String?) {
        desktopRefresh?.invalidate(); desktopRefresh = nil; statsTimer?.invalidate(); statsTimer = nil
        pendingActions.removeAll(); deck.clearRemoteState()
        held.clear(); endHardwareInput(); audio.end()
        cover.isHidden = false; viewport.clearPicture(); clearApproval()
        running.set(false)
        lastFailure = wakeRetry != nil && failure?.hasPrefix("The desktop") != true ? "The desktop display changed while waking. Tap Connect to try again." : failure
        refreshChrome()
        if let pin, foreground { showHostTrust(token: token, username: username, hostname: hostname, port: port, fingerprint: pin, useKey: useKey, outputName: outputName) }
        if wakeRetry != nil && pin == nil && foreground && autoReconnects < 1 {
            autoReconnects += 1
            NSLog("SigilSession: %@; reconnecting once", wakeRetry!)
            selectedOutput = outputName
            connect(destinationText: "\(username)@\(hostname)", portText: "\(port)", useKey: useKey, automatic: true, deadline: CACurrentMediaTime() + 2)
        }
    }

    private func showHostTrust(token: Int64, username: String, hostname: String, port: Int, fingerprint: String, useKey: Bool, outputName: String?) {
        guard state.token() == token else { return }
        DeckUi.alert(from: self, title: "Trust this host?", message: "\(hostname):\(port)\n\n\(fingerprint)\n\nRemember this host identity for future connections?", buttons: [
            ("Cancel", false, { [weak self] in self?.stopSession("Connection cancelled") }),
            ("Trust and connect", true, { [weak self] in
                guard let self, self.state.token() == token else { return }
                Prefs.trust(host: hostname, port: port, fingerprint: fingerprint)
                self.selectedOutput = outputName
                self.connect(destinationText: "\(username)@\(hostname)", portText: "\(port)", useKey: useKey, deadline: CACurrentMediaTime() + 2)
            }),
        ], onCancel: { [weak self] in self?.stopSession("Connection cancelled") })
    }

    private func showApproval(token: Int64, url: String) {
        guard state.current(token), !state.ready(token), HostIdentity.approvalURL(url) else { return }
        approvalURL = url
        DeckUi.alert(from: self, title: "Approve Tailscale SSH", message: "Your tailnet requires approval. Continue in your browser, then return here.", buttons: [
            ("Cancel", false, { [weak self] in self?.stopSession("Connection cancelled") }),
            ("Open browser", true, { [weak self] in
                guard let self, self.state.current(token), !self.state.ready(token), let link = URL(string: url) else { return }
                self.approvalToken = token; self.approvalExcursion = true
                self.approvalDeadline = CACurrentMediaTime() + 120
                DispatchQueue.main.asyncAfter(deadline: .now() + 120) { [weak self] in
                    if let self, self.approvalToken == token, self.state.current(token), !self.state.ready(token) { self.stopSession("Tailscale approval timed out") }
                }
                UIApplication.shared.open(link) { [weak self] ok in if !ok { self?.approvalExcursion = false; self?.stopSession("Could not open approval browser") } }
            }),
        ], onCancel: { [weak self] in self?.stopSession("Connection cancelled") })
    }
    private func clearApproval() { approvalToken = 0; approvalExcursion = false; approvalDeadline = 0; approvalURL = nil }

    func stopSession(_ reason: String) {
        state.stop()
        running.set(false)
        lastFailure = reason == "Disconnected" || reason == "Connection cancelled" ? nil : reason
        let h = handle; handle = 0
        if h != 0 { NativeCore.sendControl(h, kind: 8); NativeCore.closeSession(h) }
        desktopRefresh?.invalidate(); desktopRefresh = nil; statsTimer?.invalidate(); statsTimer = nil
        pendingActions.removeAll(); deck.clearRemoteState(); clearApproval()
        held.clear(); endHardwareInput(); audio.end()
        cover.isHidden = false; viewport.cursor.reset()
        statusText = reason
        refreshChrome()
    }

    private func userDisconnect() { leaveSession("Disconnected") }

    /// A device-sized session first moves its workspaces back to a real monitor (at most 5 s).
    private func leaveSession(_ reason: String, then: @escaping () -> Void = {}) {
        if let pending = afterReturn { afterReturn = nil; pending(); return }
        if let output = phoneOutput(), activePrivate, inputReady, !PhoneScreen.workspacesOn(remoteDesktop, output).isEmpty, performRemote(PhoneScreen.returnAll, output) {
            let token = state.token()
            var fired = false
            let finish: () -> Void = { [weak self] in
                guard !fired, let self else { return }
                fired = true
                if self.state.token() == token { self.stopSession(reason); then() }
            }
            afterReturn = finish
            briefNotice("Moving this screen's workspaces back to your monitor…")
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in if self?.afterReturn != nil { self?.afterReturn = nil; finish() } }
            return
        }
        stopSession(reason); then()
    }

    private func reconnect(_ reason: String) {
        let user = activeUser, host = activeHost, port = activePort, key = activeUseKey
        leaveSession(reason) { [weak self] in
            self?.connect(destinationText: "\(user)@\(host)", portText: "\(port)", useKey: key, deadline: CACurrentMediaTime() + 2)
        }
    }

    private func phoneOutput() -> String? {
        guard activePrivate, state.ready(state.token()), let g = state.displayed() else { return nil }
        return PhoneScreen.sessionOutput(remoteDesktop?.outputs ?? [], streamWidth: g.width, streamHeight: g.height)
    }

    private func sendResize() {
        guard handle != 0, let ceiling = streamCeiling, desktopPane.width > 0 else { return }
        let scale = view.window?.screen.scale ?? UIScreen.main.scale
        let mode: DisplayMode = activePrivate ? .phone : .fit
        guard let request = StreamRequest.of(mode: mode, quality: Prefs.streamQuality, paneWidth: Int(desktopPane.width * scale), paneHeight: Int(desktopPane.height * scale),
                                             ceiling: ceiling, screenScale: Double(scale)) else { return }
        control(1, a: Double(request.width), b: Double(request.height), c: request.scaleMilli)
    }

    @discardableResult
    private func control(_ kind: Int, a: Double = 0, b: Double = 0, c: Int = 0, d: Int = 0) -> Bool {
        if (2...5).contains(kind) && !state.ready(state.token()) { return false }
        let h = handle
        guard h != 0 else { return false }
        let queued = NativeCore.sendControl(h, kind: kind, a: a, b: b, c: c, d: d)
        if !queued { stopSession("Control queue rejected input; disconnected to release held keys") }
        return queued
    }

    func releaseAll() {
        deck?.resetInputs()
        mouseMask = 0; wheelStop?.cancel(); wheelAxes = 0
        control(5, c: 0, d: 1); control(5, c: 1, d: 1)
        held.clear(); control(8)
    }

    var inputReady: Bool { foreground && state.ready(state.token()) && state.displayed() != nil && cover.isHidden }

    // MARK: Remote actions

    private static let quiet: Set<Int> = [1, 16, 17]
    @discardableResult
    func performRemote(_ kind: Int, _ identity: String) -> Bool {
        guard foreground, state.ready(state.token()), handle != 0 else { return false }
        if pendingActions.contains(kind) { if !Self.quiet.contains(kind) { briefNotice("Previous action is still running") }; return false }
        if kind == 15 && (identity.contains("\u{0}") || identity.utf8.count > 16384) { briefNotice("Text exceeds the remote input limit"); return false }
        let accepted = NativeCore.remoteAction(handle, kind: kind, identity: identity)
        if accepted { pendingActions.insert(kind) } else if !Self.quiet.contains(kind) { briefNotice("Remote action unavailable or busy") }
        return accepted
    }
    private func queryDesktop() { performRemote(1, "") }
    private func requestIcon() {
        guard !pendingActions.contains(16), let name = deck.missingIcon() else { return }
        iconClass = name
        if !performRemote(16, name) { deck.setIcon(name, image: nil) }
    }
    private func remoteCompleted(kind: Int, success: Bool, error: String?) {
        guard pendingActions.remove(kind) != nil else { return }
        if kind == PhoneScreen.returnAll, let finish = afterReturn {
            afterReturn = nil
            if !success { toast("Workspaces were not moved back (\(error?.prefix(120) ?? "failed")); Hyprland moves them when the screen closes") }
            finish(); return
        }
        if kind == 16 { deck.iconResolved(iconClass); requestIcon(); return }
        if !success && !Self.quiet.contains(kind) { briefNotice(String((error ?? "Remote action failed").prefix(256))) }
        if success && ((2...5).contains(kind) || (PhoneScreen.moveWorkspace...PhoneScreen.returnAll).contains(kind)) { queryDesktop() }
    }

    private func selectDisplay() {
        guard inputReady else { return }
        if activePrivate { briefNotice("Display selection is available when mirroring"); return }
        let outputs = remoteDesktop?.outputs ?? []
        if outputs.isEmpty { queryDesktop(); briefNotice("No remote displays reported yet"); return }
        DeckUi.choose(from: self, title: "Mirror which monitor", items: outputs.map { output in
            DeckUi.Item(label: output.name, icon: "display", detail: "\(output.width) × \(output.height)", checked: activeOutput != nil ? output.name == activeOutput : output.focused) { [weak self] in
                self?.selectedOutput = output.name; self?.reconnect("Switching display")
            }
        })
    }

    private func applyViewMode() {
        let phoneLive = running.get() && activePrivate
        viewport.setFill(Prefs.displayMode == .fill && !phoneLive)
    }

    private func chooseDisplayMode() {
        let current = Prefs.displayMode
        let icons: [DisplayMode: String] = [.fit: "display", .fill: "fullscreen", .phone: "overview"]
        DeckUi.choose(from: self, title: "Display", items: DisplayMode.allCases.map { mode in
            DeckUi.Item(label: mode.title, icon: icons[mode], detail: mode.detail, checked: mode == current) { [weak self] in self?.setDisplayMode(mode) }
        })
    }
    private func setDisplayMode(_ mode: DisplayMode) {
        guard mode != Prefs.displayMode else { return }
        let save = { [weak self] in Prefs.displayMode = mode; self?.applyViewMode(); self?.connection?.refresh() }
        let live = running.get()
        if !live || mode.mirror == !activePrivate {
            save(); briefNotice(live ? "Display: \(mode.title)" : "Display: \(mode.title) · used when you connect"); return
        }
        let why = mode == .phone ? "Sigil has to disconnect and reconnect to create a device-sized screen. It is a separate, empty desktop; use search to bring a workspace or window onto it."
            : "Sigil has to disconnect and reconnect to mirror your monitor. The device-sized screen closes; its workspaces are moved back to your monitor first."
        DeckUi.alert(from: self, title: "Reconnect for \(mode.title)?", message: why, buttons: [("Cancel", false, {}), ("Reconnect", true, { [weak self] in save(); self?.reconnect("Changing display") })])
    }
    private func chooseStreamQuality() {
        let current = Prefs.streamQuality
        DeckUi.choose(from: self, title: "Stream quality", items: StreamQuality.allCases.map { quality in
            DeckUi.Item(label: quality.title, icon: "zoom", detail: quality.detail, checked: quality == current) { [weak self] in self?.setStreamQuality(quality) }
        })
    }
    private func setStreamQuality(_ quality: StreamQuality) {
        guard quality != Prefs.streamQuality else { return }
        let save = { [weak self] in Prefs.streamQuality = quality; self?.connection?.refresh() }
        guard running.get(), let session = sessionCeiling, handle != 0 else { save(); briefNotice("Stream quality: \(quality.title) · used when you connect"); return }
        let screen = view.window?.screen ?? UIScreen.main
        let next = activePrivate ? StreamCeilings.forPhone(quality, longestSide: Int(max(screen.nativeBounds.width, screen.nativeBounds.height))) : StreamCeilings.select(quality)
        if session.contains(next) { save(); streamCeiling = next; releaseAll(); sendResize(); briefNotice("Stream quality: \(quality.title)"); return }
        DeckUi.alert(from: self, title: "Reconnect for \(quality.title)?", message: "This connection agreed a smaller video size when it started (\(session.width) × \(session.height)). Sigil has to disconnect and reconnect to stream up to \(next.width) × \(next.height).",
                     buttons: [("Cancel", false, {}), ("Reconnect", true, { [weak self] in save(); self?.reconnect("Changing stream quality") })])
    }

    // MARK: Text and clipboard

    private func textInput() {
        guard inputReady else { return }
        let token = state.token()
        DeckUi.prompt(from: self, title: "Type remote text", placeholder: "Text to type in the focused remote app (the keyboard's dictation works here)", multiline: true, action: "Insert") { [weak self] text in
            guard let self, self.state.current(token), !text.isEmpty else { return false }
            if self.remoteDesktop?.capabilities.contains("text") == true { return self.performRemote(15, text) }
            // No host text helper: type it as US key presses, skipping characters that have no key.
            for character in text { if let (code, shift) = KeyMap.usKey(for: character) { self.tapKey(code, shift: shift) } }
            return true
        }
    }
    private func tapKey(_ code: Int, shift: Bool) {
        if shift { held.set(kind: 2, code: 42, owner: "text-typing", down: true) }
        held.set(kind: 2, code: code, owner: "text-typing", down: true)
        held.set(kind: 2, code: code, owner: "text-typing", down: false)
        if shift { held.set(kind: 2, code: 42, owner: "text-typing", down: false) }
    }

    private func clipboardMenu() {
        DeckUi.choose(from: self, title: "Clipboard text", items: [
            DeckUi.Item(label: "Offer text to the desktop", icon: "copy", detail: "Then use the remote app's paste shortcut") { [weak self] in self?.offerText() },
            DeckUi.Item(label: "Copy desktop text here", icon: "paste", detail: "The desktop's latest copied text") { [weak self] in
                guard let self, self.state.ready(self.state.token()) else { self?.briefNotice("Wait for Connected before requesting text"); return }
                if !NativeCore.requestClipboard(self.handle) { self.stopSession("Clipboard request rejected") }
            },
        ])
    }
    private func offerText() {
        let token = state.token(), session = handle
        guard state.ready(token) else { briefNotice("Wait for Connected before offering text"); return }
        // A text field the user pastes into avoids iOS's "allow paste" prompt for a programmatic read.
        DeckUi.prompt(from: self, title: "Offer text to remote clipboard", placeholder: "Paste or type text (maximum 256 KiB)", multiline: true, action: "Offer") { [weak self] text in
            guard let self, self.state.ready(token), self.handle == session else { return true }
            if !NativeCore.setClipboard(session, text: text) { self.toast("Text offer rejected (maximum 256 KiB)") }
            else { self.briefNotice("Text offered. Use the remote app's paste shortcut.") }
            return true
        }
    }

    // MARK: Pointer

    private func wireViewport() {
        viewport.ready = { [weak self] in self?.inputReady ?? false }
        viewport.tap = { [weak self] p in self?.remoteTap(p, code: 272) }
        viewport.secondary = { [weak self] p in self?.remoteTap(p, code: 273) }
        viewport.scroll = { [weak self] p, orientation, value, stop in self?.remoteScroll(p, orientation, value, stop) }
        viewport.workspace = { [weak self] direction in self?.performRemote(direction > 0 ? 4 : 3, "") ?? false }
        viewport.cancelInput = { [weak self] in self?.releaseAll() }
        viewport.mouseMove = { [weak self] p in self?.mouseMoved(p) }
        viewport.mouseButtons = { [weak self] mask in self?.mouseButtonState(mask) }
        viewport.wheel = { [weak self] dy, dx, stop in self?.wheel(dy, dx, stop) }
    }

    private func remote(_ p: CGPoint, clamp: Bool = false) -> (Double, Double)? {
        guard let g = state.displayed() else { return nil }
        let box = viewport.picture.bounds.size
        return PointerMapping.remote(x: Double(p.x), y: Double(p.y), boxWidth: Double(box.width), boxHeight: Double(box.height), geometry: g, clamp: clamp)
    }
    private func setPointer(_ x: Double, _ y: Double) {
        pointerGeometry = state.displayed(); pointerX = x; pointerY = y; pointerKnown = true
        lastPointerCommand = CACurrentMediaTime()
        if control(3, a: x, b: y) { viewport.cursor.predict(x: x, y: y) }
    }
    private func remoteTap(_ p: CGPoint, code: Int) {
        guard inputReady, let (x, y) = remote(p) else { return }
        setPointer(x, y)
        held.set(kind: 4, code: code, owner: "desktop-tap", down: true); held.set(kind: 4, code: code, owner: "desktop-tap", down: false)
    }
    private func remoteScroll(_ p: CGPoint, _ orientation: Int, _ value: Double, _ stop: Bool) {
        if stop { control(5, c: orientation, d: 1); return }
        guard inputReady, let (x, y) = remote(p) else { return }
        if !pointerKnown || pointerGeometry != state.displayed() || x != pointerX || y != pointerY { setPointer(x, y) }
        control(5, a: min(max(value, -10000), 10000), c: orientation)
    }
    private func mouseMoved(_ p: CGPoint) {
        guard inputReady, let (x, y) = remote(p, clamp: true) else { return }
        if !pointerKnown || pointerGeometry != state.displayed() || x != pointerX || y != pointerY { setPointer(x, y) }
    }
    private func mouseButtonState(_ mask: Int) {
        guard state.ready(state.token()) else { return }
        let changed = mask ^ mouseMask
        mouseMask = mask
        for (bit, code) in [(1, 272), (2, 273), (4, 274)] where changed & bit != 0 {
            held.set(kind: 4, code: code, owner: "mouse", down: mask & bit != 0)
        }
    }
    private func wheel(_ vertical: Double, _ horizontal: Double, _ stop: Bool) {
        if stop {
            if wheelAxes & 1 != 0 { control(5, c: 0, d: 1) }
            if wheelAxes & 2 != 0 { control(5, c: 1, d: 1) }
            wheelAxes = 0; return
        }
        guard inputReady else { return }
        if vertical != 0 && vertical.isFinite { control(5, a: min(max(vertical, -10000), 10000), c: 0); wheelAxes |= 1 }
        if horizontal != 0 && horizontal.isFinite { control(5, a: min(max(horizontal, -10000), 10000), c: 1); wheelAxes |= 2 }
    }
    private func cursorMoved(id: UInt32, x: Double, y: Double, visible: Bool) {
        viewport.cursor.position(id: id, x: x, y: y, visible: visible)
        if visible && CACurrentMediaTime() - lastPointerCommand > 0.15 {
            pointerGeometry = state.displayed(); pointerX = x; pointerY = y; pointerKnown = true
        }
    }
    /// Trackpad deck: relative finger motion moves the absolute remote pointer.
    private func relativeMotion(_ dx: CGFloat, _ dy: CGFloat, _ width: CGFloat) {
        guard let g = state.displayed(), inputReady, width > 0 else { return }
        if pointerGeometry != g {
            pointerGeometry = g
            if !pointerKnown { pointerX = g.logicalWidth / 2; pointerY = g.logicalHeight / 2; pointerKnown = true }
        }
        let gain = g.logicalWidth / Double(width)
        pointerX = min(max(pointerX + Double(dx) * gain, 0), max(0, g.logicalWidth - 1))
        pointerY = min(max(pointerY + Double(dy) * gain, 0), max(0, g.logicalHeight - 1))
        lastPointerCommand = CACurrentMediaTime()
        if control(3, a: pointerX, b: pointerY) { viewport.cursor.predict(x: pointerX, y: pointerY) }
    }

    private func endHardwareInput() {
        mouseMask = 0; wheelAxes = 0
        controllers.sessionEnded()
    }

    // MARK: Hardware keyboard

    private func handlesKeys() -> Bool {
        state.ready(state.token()) && state.displayed() != nil && cover.isHidden && presentedViewController == nil
    }
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var unhandled = Set<UIPress>()
        for press in presses {
            guard handlesKeys(), let key = press.key, let code = KeyMap.evdev(hidUsage: key.keyCode.rawValue) else { unhandled.insert(press); continue }
            held.set(kind: 2, code: code, owner: "physical:\(key.keyCode.rawValue)", down: true)
        }
        if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
    }
    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) { keyUp(presses, event, cancelled: false) }
    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) { keyUp(presses, event, cancelled: true) }
    private func keyUp(_ presses: Set<UIPress>, _ event: UIPressesEvent?, cancelled: Bool) {
        var unhandled = Set<UIPress>()
        for press in presses {
            guard let key = press.key, let code = KeyMap.evdev(hidUsage: key.keyCode.rawValue), state.ready(state.token()) else { unhandled.insert(press); continue }
            held.set(kind: 2, code: code, owner: "physical:\(key.keyCode.rawValue)", down: false)
        }
        if !unhandled.isEmpty { if cancelled { super.pressesCancelled(unhandled, with: event) } else { super.pressesEnded(unhandled, with: event) } }
    }

    // MARK: Lifecycle

    @objc private func willResign() {
        controllers.releaseAll()
        releaseAll()
    }
    @objc private func didEnterBackground() {
        foreground = false
        audio.pause()
        let token = state.token()
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.foreground else { return }
            if self.approvalExcursion && self.state.current(self.approvalToken) && !self.state.ready(self.approvalToken) { return }
            if self.running.get() && self.state.token() == token {
                self.reconnectOnReturn = self.state.ready(token)
                self.stopSession("Disconnected while app is in background")
            }
        }
        backgroundItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: item)
    }
    @objc private func didBecomeActive() {
        let wasBackground = !foreground
        foreground = true
        backgroundItem?.cancel()
        becomeFirstResponder()
        if approvalToken != 0 && CACurrentMediaTime() >= approvalDeadline && approvalDeadline > 0 { stopSession("Tailscale approval timed out"); return }
        if approvalExcursion, let url = approvalURL {
            approvalExcursion = false
            let token = approvalToken
            if state.current(token) && !state.ready(token) { showApproval(token: token, url: url) }
        }
        if wasBackground { audio.resume() }
        if reconnectOnReturn && !running.get() {
            reconnectOnReturn = false
            briefNotice("Reconnecting…")
            connect(destinationText: "\(activeUser)@\(activeHost)", portText: "\(activePort)", useKey: activeUseKey, deadline: CACurrentMediaTime() + 2)
        }
    }

    // MARK: DeckHost

    var deckReady: Bool { deckVisible && inputReady }
    var deckPresenter: UIViewController { self }
    func deckMove(dx: CGFloat, dy: CGFloat, width: CGFloat) { relativeMotion(dx, dy, width) }
    func deckButton(_ code: Int, down: Bool, owner: String) { if inputReady { held.set(kind: 4, code: code, owner: owner, down: down) } }
    func deckAxis(_ orientation: Int, value: Double, stop: Bool) { control(5, a: value, c: orientation, d: stop ? 1 : 0) }
    func deckKey(_ code: Int, down: Bool, owner: String) { if inputReady { held.set(kind: 2, code: code, owner: owner, down: down) } }
    func deckRelease() { releaseAll() }
    func deckTextInput() { textInput() }
    @discardableResult func deckRemote(_ kind: Int, _ identity: String) -> Bool { performRemote(kind, identity) }
    func deckRefresh() { queryDesktop() }
    func deckDisplays() { selectDisplay() }
    func deckConnection() { showConnection() }
    func deckViewport(factor: CGFloat, dx: CGFloat, dy: CGFloat) { viewport.transform(factor: factor, dx: dx, dy: dy) }
    func deckNotice(_ text: String) { briefNotice(text) }
    func deckDisconnect() { userDisconnect() }
    func deckZoom() { viewport.toggleZoom() }
    func deckHide() { setDeckVisible(false) }
    func deckAppearanceChanged() {}
    var deckAudioOn: Bool { Prefs.desktopAudio }
    var deckAudioDetail: String { audio.detail }
    func deckToggleAudio() { audio.setPreferred(!Prefs.desktopAudio) }
    var deckDisplayDetail: String { Prefs.displayMode.title }
    func deckChooseDisplay() { chooseDisplayMode() }
    var deckQualityDetail: String { Prefs.streamQuality.title }
    func deckChooseQuality() { chooseStreamQuality() }
    var deckPhoneScreen: String? { phoneOutput() }

    // For the audio and controller bridges.
    var liveHandle: Int64 { state.ready(state.token()) ? handle : 0 }
    var isForeground: Bool { foreground }
}
