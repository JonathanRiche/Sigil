import UIKit

/// What the control deck asks of the session (LaptopControls.kt constructor callbacks).
protocol DeckHost: AnyObject {
    var deckReady: Bool { get }
    var deckPresenter: UIViewController { get }
    func deckMove(dx: CGFloat, dy: CGFloat, width: CGFloat)
    func deckButton(_ code: Int, down: Bool, owner: String)
    func deckAxis(_ orientation: Int, value: Double, stop: Bool)
    func deckKey(_ code: Int, down: Bool, owner: String)
    func deckRelease()
    func deckTextInput()
    @discardableResult func deckRemote(_ kind: Int, _ identity: String) -> Bool
    func deckRefresh()
    func deckDisplays()
    func deckConnection()
    func deckViewport(factor: CGFloat, dx: CGFloat, dy: CGFloat)
    func deckNotice(_ text: String)
    func deckDisconnect()
    func deckZoom()
    func deckHide()
    func deckAppearanceChanged()
    var deckAudioOn: Bool { get }
    var deckAudioDetail: String { get }
    func deckToggleAudio()
    var deckDisplayDetail: String { get }
    func deckChooseDisplay()
    var deckQualityDetail: String { get }
    func deckChooseQuality()
    var deckPhoneScreen: String? { get }
}

/// Lower control deck: top strip (settings, display, app dock, battery, brightness, volume,
/// appearance), a trackpad or keyboard, and rails with zoom, overview, text and the mode switch.
final class DeckControls: UIView {
    weak var host: DeckHost?
    private(set) var theme: DeckTheme
    let keyboard: LaptopKeyboard
    private let pad = TrackpadView()
    private let strip = UIView()
    private let dock = UIScrollView()
    private let dockStack = UIStackView()
    private let battery = UILabel()
    private let shortcuts = UIStackView()
    private let keyboardArea = UIView()
    private let gapCluster = UIView()
    private var stripKeys: [KeyView] = []
    private var railKeys: [KeyView] = []
    private var shortcutKeys: [KeyView] = []
    private var settingsKey: KeyView!, displayKey: KeyView!, brightnessKey: KeyView!, volumeKey: KeyView!, appearanceKey: KeyView!
    private var zoomKey: KeyView!, overviewKey: KeyView!, modeKey: KeyView!, micKey: KeyView!, hideKey: KeyView!
    private(set) var keyboardSelected = false
    private var gap: CGRect?
    private var desktop: RemoteDesktopState?
    private var icons: [String: UIImage?] = [:]
    private var labels: [String: String] = [:]
    private var hostApps: [(String, String)] = []
    private weak var palette: PaletteController?
    var pinned = true

    init(theme: DeckTheme) {
        self.theme = theme
        keyboard = LaptopKeyboard(theme: theme)
        super.init(frame: .zero)
        layer.cornerRadius = 28
        layer.cornerCurve = .continuous
        isMultipleTouchEnabled = true
        addSubview(strip)
        dock.showsHorizontalScrollIndicator = false
        dockStack.axis = .horizontal; dockStack.spacing = 6; dockStack.alignment = .center
        dockStack.translatesAutoresizingMaskIntoConstraints = false
        dock.addSubview(dockStack)
        NSLayoutConstraint.activate([
            dockStack.leadingAnchor.constraint(equalTo: dock.contentLayoutGuide.leadingAnchor), dockStack.trailingAnchor.constraint(equalTo: dock.contentLayoutGuide.trailingAnchor),
            dockStack.topAnchor.constraint(equalTo: dock.contentLayoutGuide.topAnchor), dockStack.bottomAnchor.constraint(equalTo: dock.contentLayoutGuide.bottomAnchor),
            dockStack.heightAnchor.constraint(equalTo: dock.frameLayoutGuide.heightAnchor),
        ])
        strip.addSubview(dock)
        battery.font = .systemFont(ofSize: 12, weight: .medium); battery.textAlignment = .center
        strip.addSubview(battery)
        addSubview(pad)
        keyboardArea.isHidden = true
        keyboardArea.isMultipleTouchEnabled = true
        shortcuts.axis = .horizontal; shortcuts.distribution = .fillEqually; shortcuts.spacing = 0
        keyboardArea.addSubview(shortcuts)
        keyboardArea.addSubview(keyboard)
        keyboardArea.addSubview(gapCluster)
        addSubview(keyboardArea)
        pad.deck = self
        keyboard.ready = { [weak self] in self?.host?.deckReady ?? false }
        keyboard.key = { [weak self] code, down, owner in self?.host?.deckKey(code, down: down, owner: owner) }
        keyboard.release = { [weak self] in self?.host?.deckRelease() }
        keyboard.systemText = { [weak self] in self?.host?.deckTextInput() }
        keyboard.changed = { [weak self] _ in self?.buildRails() }
        keyboard.gapChanged = { [weak self] rect in
            guard let self, self.gap != rect else { return }
            self.gap = rect; self.setNeedsLayout()
        }
        buildAll()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func control(_ kind: KeyView.Kind, _ glyph: String?, _ description: String, _ label: String = "", run: @escaping () -> Void) -> KeyView {
        let key = KeyView(kind: kind, theme: theme)
        key.icon = glyph; key.label = label; key.textSize = 13
        key.accessibilityLabel = description
        key.action = run
        return key
    }

    private func buildAll() {
        backgroundColor = theme.deck
        battery.textColor = theme.onDeck
        pad.theme = theme
        keyboard.theme = theme
        stripKeys.forEach { $0.removeFromSuperview() }
        settingsKey = control(.rail, "settings", "Control settings") { [weak self] in self?.settings() }
        displayKey = control(.rail, "display", "Switch remote display") { [weak self] in self?.host?.deckDisplays() }
        brightnessKey = control(.rail, "brightness_up", "Remote brightness") { [weak self] in self?.brightness() }
        volumeKey = control(.rail, "volume", "Remote volume") { [weak self] in self?.volume() }
        appearanceKey = control(.rail, "appearance", "Deck appearance") { [weak self] in self?.appearanceMenu(self?.appearanceKey) }
        stripKeys = [settingsKey, displayKey, brightnessKey, volumeKey, appearanceKey]
        stripKeys.forEach { strip.addSubview($0) }
        rebuildShortcuts()
        buildRails()
        updateDock()
        setNeedsLayout()
    }

    func refreshTheme() {
        let next = DeckTheme.current(traitCollection)
        theme = next
        buildAll()
        host?.deckAppearanceChanged()
    }
    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        if previous?.userInterfaceStyle != traitCollection.userInterfaceStyle { refreshTheme() }
    }

    private var wide: Bool { bounds.width >= 560 }
    private var inGap: Bool { wide && keyboardSelected && keyboard.split }

    private func buildRails() {
        railKeys.forEach { $0.removeFromSuperview() }
        zoomKey = control(.rail, "zoom", "Zoom the desktop; hold for display options") { [weak self] in
            guard let self else { return }
            if self.host?.deckReady == true { self.host?.deckZoom() } else { self.host?.deckNotice("Connect first") }
        }
        zoomKey.longAction = { [weak self] in self?.host?.deckChooseDisplay() }
        overviewKey = control(.rail, "overview", "Workspaces and open apps") { [weak self] in self?.overview() }
        modeKey = control(.rail, keyboardSelected ? "trackpad" : "keyboard", keyboardSelected ? "Switch to trackpad" : "Switch to keyboard",
                          inGap ? "" : (keyboardSelected ? "Trackpad" : "Keyboard")) { [weak self] in
            guard let self else { return }
            self.selectKeyboard(!self.keyboardSelected)
        }
        modeKey.textSize = 13.5
        modeKey.vertical = wide && !inGap
        micKey = control(.accent, "mic", "Type or dictate text into the remote app") { [weak self] in self?.host?.deckTextInput() }
        hideKey = control(.rail, "down", "Hide controls") { [weak self] in self?.host?.deckHide() }
        railKeys = [zoomKey, overviewKey, modeKey, micKey, hideKey]
        for key in railKeys { (inGap ? gapCluster : self).addSubview(key) }
        hideKey.isHidden = !pinned
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let inset = UIEdgeInsets(top: 10, left: 12, bottom: 12, right: 12)
        let content = bounds.inset(by: inset)
        guard content.width > 0, content.height > 0 else { return }
        // Strip: pills at both ends, dock in between.
        strip.frame = CGRect(x: content.minX, y: content.minY, width: content.width, height: 38)
        let pillW: CGFloat = 48, pillH: CGFloat = 34, py = (38 - pillH) / 2
        settingsKey.frame = CGRect(x: 0, y: py, width: pillW, height: pillH)
        displayKey.frame = CGRect(x: pillW + 6, y: py, width: pillW, height: pillH)
        var right = content.width
        for key in [appearanceKey!, volumeKey!, brightnessKey!] { right -= pillW; key.frame = CGRect(x: right, y: py, width: pillW, height: pillH); right -= 6 }
        let batteryWidth = battery.text?.isEmpty == false ? battery.intrinsicContentSize.width + 10 : 0
        battery.frame = CGRect(x: right - batteryWidth, y: 0, width: batteryWidth, height: 38)
        let dockLeft = 2 * pillW + 12
        dock.frame = CGRect(x: dockLeft, y: 0, width: max(0, right - batteryWidth - 6 - dockLeft), height: 38)
        // Body and rails.
        let bodyTop = strip.frame.maxY + 8
        var body = CGRect(x: content.minX, y: bodyTop, width: content.width, height: content.maxY - bodyTop)
        let central = inGap
        for key in railKeys { if key.superview !== (central ? gapCluster : self) { (central ? gapCluster : self).addSubview(key) } }
        modeKey.vertical = wide && !central
        modeKey.label = central ? "" : (keyboardSelected ? "Trackpad" : "Keyboard")
        if central {
            // Body takes everything; buttons sit in the split keyboard's centre gap.
        } else if wide {
            let leadingW: CGFloat = 48, trailingW: CGFloat = 54
            zoomKey.frame = CGRect(x: body.minX, y: body.minY, width: leadingW, height: 48)
            overviewKey.frame = CGRect(x: body.minX, y: body.minY + 56, width: leadingW, height: 48)
            let tx = body.maxX - trailingW
            micKey.frame = CGRect(x: tx, y: body.minY, width: trailingW, height: 54)
            modeKey.frame = CGRect(x: tx, y: body.minY + 62, width: trailingW, height: min(124, max(60, body.height - 62 - (pinned ? 52 : 0))))
            hideKey.frame = CGRect(x: tx, y: body.maxY - 44, width: trailingW, height: 44)
            body = CGRect(x: body.minX + leadingW + 8, y: body.minY, width: body.width - leadingW - trailingW - 16, height: body.height)
        } else {
            let barH: CGFloat = 50
            let barY = body.maxY - barH
            // Left: zoom, overview, hide; right: mic; the mode switch takes what is left (at most 136).
            let micW: CGFloat = 60, keyW: CGFloat = min(56, max(40, (body.width - micW - 120 - 30) / 3))
            var x = body.minX + 3
            for key in [zoomKey!, overviewKey!, hideKey!] where !key.isHidden {
                key.frame = CGRect(x: x, y: barY + 3, width: keyW, height: barH - 6); x += keyW + 6
            }
            micKey.frame = CGRect(x: body.maxX - micW - 3, y: barY + 3, width: micW, height: barH - 6)
            let modeW = min(136, micKey.frame.minX - 6 - x)
            modeKey.frame = CGRect(x: micKey.frame.minX - 6 - modeW, y: barY + 3, width: max(0, modeW), height: barH - 6)
            body.size.height -= barH + 8
        }
        pad.frame = body
        keyboardArea.frame = body
        shortcuts.frame = CGRect(x: 0, y: 0, width: body.width, height: 40)
        keyboard.frame = CGRect(x: 0, y: 40, width: body.width, height: max(0, body.height - 40))
        if central, let gap, gap.width > 0, gap.height > 0 {
            let needed: CGFloat = 162
            let height = max(gap.height, needed)
            gapCluster.isHidden = false
            gapCluster.transform = .identity
            gapCluster.frame = CGRect(x: gap.minX, y: keyboard.frame.minY + gap.minY - (height - gap.height) / 2, width: gap.width, height: height)
            let cx = gap.width / 2
            micKey.frame = CGRect(x: cx - 36, y: 0, width: 72, height: 48)
            zoomKey.frame = CGRect(x: cx - 57, y: 58, width: 52, height: 42)
            overviewKey.frame = CGRect(x: cx + 5, y: 58, width: 52, height: 42)
            if pinned {
                modeKey.frame = CGRect(x: cx - 57, y: 110, width: 52, height: 42)
                hideKey.frame = CGRect(x: cx + 5, y: 110, width: 52, height: 42)
            } else { modeKey.frame = CGRect(x: cx - 26, y: 110, width: 52, height: 42) }
            let fit = min(1, gap.height / needed, gap.width / 128)
            gapCluster.transform = CGAffineTransform(scaleX: fit, y: fit)
        } else { gapCluster.isHidden = true }
        bringSubviewToFront(keyboardArea.isHidden ? pad : keyboardArea)
    }

    func resetInputs() { keyboard.resetInputs(); pad.reset() }

    func selectKeyboard(_ show: Bool) {
        guard keyboardSelected != show else { return }
        host?.deckRelease()
        keyboardSelected = show
        let entering: UIView = show ? keyboardArea : pad
        pad.isHidden = show; keyboardArea.isHidden = !show
        entering.alpha = 0; entering.transform = CGAffineTransform(scaleX: 0.97, y: 0.97)
        UIView.animate(withDuration: 0.18) { entering.alpha = 1; entering.transform = .identity }
        buildRails()
        host?.deckRefresh()
    }

    // MARK: Menus

    private func menu(_ anchor: UIView?, _ items: [DeckUi.Item]) {
        guard let host, let anchor else { return }
        DeckUi.menu(from: host.deckPresenter, anchor: anchor, items: items)
    }

    func appearanceMenu(_ anchor: UIView?) {
        let current = DeckTheme.mode
        func choice(_ title: String, _ mode: String, _ detail: String = "") -> DeckUi.Item {
            DeckUi.Item(label: title, icon: "appearance", detail: detail, checked: current == mode) { [weak self] in DeckTheme.setMode(mode); self?.refreshTheme() }
        }
        let name = DeckTheme.remoteName
        menu(anchor, [choice("Follow Omarchy theme", DeckTheme.omarchy, name.isEmpty ? "Uses the desktop's theme once connected" : name),
                      choice("Follow device", DeckTheme.auto, "Dark or light with the system"),
                      choice("Graphite", DeckTheme.dark), choice("Aluminium", DeckTheme.light)])
    }
    private func brightness() {
        menu(brightnessKey, [DeckUi.Item(label: "Brightness up", icon: "brightness_up") { [weak self] in self?.invoke(12, "brightness") },
                             DeckUi.Item(label: "Brightness down", icon: "brightness_down") { [weak self] in self?.invoke(13, "brightness") }])
    }
    private func volume() {
        menu(volumeKey, [DeckUi.Item(label: "Volume up", icon: "volume_up") { [weak self] in self?.invoke(6, "volume") },
                         DeckUi.Item(label: "Volume down", icon: "volume_down") { [weak self] in self?.invoke(7, "volume") },
                         DeckUi.Item(label: "Mute", icon: "mute") { [weak self] in self?.invoke(8, "volume") }])
    }
    private func keyboardMenu(_ anchor: UIView?) {
        menu(anchor, [("Split keyboard", true), ("Standard keyboard", false)].map { title, value in
            DeckUi.Item(label: title, icon: "keyboard", checked: keyboard.split == value) { [weak self] in self?.keyboard.setSplit(value) }
        })
    }
    func showKeyboardSettings(from anchor: UIView) { keyboardMenu(anchor) }
    private func feedbackSettings() {
        guard let host else { return }
        let names = ["Off", "Light", "Medium", "Strong"], sounds = ["Off", "Quiet", "Medium", "Loud"]
        DeckUi.choose(from: host.deckPresenter, title: "Typing feedback", items:
            names.enumerated().map { level, name in DeckUi.Item(label: "Vibration: \(name)", icon: "keyboard", checked: keyboard.hapticLevel == level) { [weak self] in self?.keyboard.hapticLevel = level; Haptics.key(level: level) } } +
            sounds.enumerated().map { level, name in DeckUi.Item(label: "Key sound: \(name)", icon: "volume", checked: keyboard.soundLevel == level) { [weak self] in self?.keyboard.soundLevel = level } })
    }
    private func displayItem() -> DeckUi.Item { DeckUi.Item(label: "Display", icon: "display", detail: host?.deckDisplayDetail ?? "") { [weak self] in self?.host?.deckChooseDisplay() } }
    private func qualityItem() -> DeckUi.Item { DeckUi.Item(label: "Stream quality", icon: "zoom", detail: host?.deckQualityDetail ?? "") { [weak self] in self?.host?.deckChooseQuality() } }
    private func audioItem() -> DeckUi.Item {
        DeckUi.Item(label: "Desktop audio", icon: "volume", detail: host?.deckAudioDetail ?? "", checked: host?.deckAudioOn ?? false) { [weak self] in self?.host?.deckToggleAudio() }
    }
    private func appearanceDetail() -> String {
        switch DeckTheme.mode { case DeckTheme.omarchy: "Omarchy theme"; case DeckTheme.dark: "Graphite"; case DeckTheme.light: "Aluminium"; default: "Follows device" }
    }
    private func settings() {
        menu(settingsKey, [
            DeckUi.Item(label: "Keyboard layout", icon: "keyboard", detail: keyboard.name) { [weak self] in self?.keyboardMenu(self?.settingsKey) },
            DeckUi.Item(label: "Typing feedback", icon: "volume") { [weak self] in self?.feedbackSettings() },
            DeckUi.Item(label: "Appearance", icon: "appearance", detail: appearanceDetail()) { [weak self] in self?.appearanceMenu(self?.settingsKey) },
            displayItem(), qualityItem(), audioItem(),
            DeckUi.Item(label: "Search apps and controls", icon: "search") { [weak self] in self?.overview() },
            DeckUi.Item(label: "Send and get clipboard text", icon: "paste") { [weak self] in self?.clipboardMenu() },
            DeckUi.Item(label: "Connections", icon: "display") { [weak self] in self?.host?.deckConnection() },
            DeckUi.Item(label: "Disconnect", icon: "close", danger: true) { [weak self] in self?.host?.deckDisconnect() },
        ])
    }
    var clipboardMenuHandler: (() -> Void)?
    private func clipboardMenu() { clipboardMenuHandler?() }

    private func invoke(_ kind: Int, _ capability: String? = nil) {
        guard let host, host.deckReady else { self.host?.deckNotice("Connect first"); return }
        if let capability, desktop?.capabilities.contains(capability) != true {
            host.deckNotice("\(capability.prefix(1).uppercased() + capability.dropFirst()) is unavailable on this host"); return
        }
        host.deckRemote(kind, "")
    }
    private func chord(_ code: Int) {
        guard let host, host.deckReady else { return }
        host.deckKey(29, down: true, owner: "laptop-shortcut"); host.deckKey(code, down: true, owner: "laptop-shortcut")
        host.deckKey(code, down: false, owner: "laptop-shortcut"); host.deckKey(29, down: false, owner: "laptop-shortcut")
    }

    private func rebuildShortcuts() {
        shortcuts.arrangedSubviews.forEach { $0.removeFromSuperview() }
        func shortcut(_ glyph: String?, _ description: String, _ label: String = "", run: @escaping () -> Void) {
            let key = control(.key, glyph, description, label, run: run)
            key.muted = true; key.textSize = 11.5; key.insetX = 3.5; key.insetY = 3.5
            shortcuts.addArrangedSubview(key)
        }
        shortcut(nil, "Escape", "esc") { [weak self] in
            guard let host = self?.host, host.deckReady else { return }
            host.deckKey(1, down: true, owner: "laptop-esc"); host.deckKey(1, down: false, owner: "laptop-esc")
        }
        shortcut("brightness_down", "Brightness down") { [weak self] in self?.invoke(13, "brightness") }
        shortcut("brightness_up", "Brightness up") { [weak self] in self?.invoke(12, "brightness") }
        shortcut("overview", "Workspace overview") { [weak self] in self?.overview() }
        shortcut("search", "Remote launcher") { [weak self] in self?.invoke(14, "launcher") }
        shortcut("undo", "Undo") { [weak self] in self?.chord(44) }
        shortcut("copy", "Copy") { [weak self] in self?.chord(46) }
        shortcut("paste", "Paste") { [weak self] in self?.chord(47) }
        shortcut("previous", "Previous media") { [weak self] in self?.invoke(11, "media") }
        shortcut("play", "Play or pause media") { [weak self] in self?.invoke(9, "media") }
        shortcut("next", "Next media") { [weak self] in self?.invoke(10, "media") }
        shortcut("mute", "Mute") { [weak self] in self?.invoke(8, "volume") }
        shortcut("volume_down", "Volume down") { [weak self] in self?.invoke(7, "volume") }
        shortcut("volume_up", "Volume up") { [weak self] in self?.invoke(6, "volume") }
    }

    // MARK: Remote state and dock

    private static let generic: Set<String> = ["native", "desktop", "app", "client", "gui", "main"]
    func displayName(_ windowClass: String) -> String {
        let name = windowClass.isEmpty ? "Window" : windowClass
        let parts = name.split(separator: ".").map(String.init).filter { !$0.isEmpty }
        let guessed = (parts.count > 1 && Self.generic.contains(parts.last!.lowercased()) ? parts[parts.count - 2] : parts.last) ?? name
        return labels[name] ?? guessed
    }
    func applyRemoteState(_ state: RemoteDesktopState) {
        if DeckTheme.acceptRemote(state.theme) && DeckTheme.mode == DeckTheme.omarchy { refreshTheme() }
        desktop = state
        battery.text = state.battery ?? ""
        battery.accessibilityLabel = state.battery.map { "Remote battery \($0)" } ?? "Remote battery unavailable"
        updateDock(); setNeedsLayout()
        palette?.reload()
    }
    func clearRemoteState() { desktop = nil; battery.text = ""; updateDock(); setNeedsLayout(); palette?.dismiss(animated: false) }
    func missingIcon() -> String? {
        desktop?.apps.map(\.app).first { icons[$0] == nil && $0.range(of: "^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$", options: .regularExpression) != nil }
    }
    func setIcon(_ name: String, image: UIImage?, label: String = "") {
        guard icons.count < 96 || icons[name] != nil else { return }
        icons[name] = .some(image)
        if !label.trimmingCharacters(in: .whitespaces).isEmpty { labels[name] = label }
        if image != nil || !label.isEmpty { updateDock() }
    }
    func iconResolved(_ name: String) { if icons[name] == nil { setIcon(name, image: nil) } }
    func setHostApps(_ apps: [(String, String)]) { hostApps = apps; palette?.reload() }

    private func updateDock() {
        dockStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let apps = desktop?.apps ?? []
        if apps.isEmpty {
            let label = UILabel()
            label.text = desktop == nil ? "Open apps appear here once connected" : "No open windows"
            label.font = .systemFont(ofSize: 13); label.textColor = theme.onDeck.withAlphaComponent(0.75)
            dockStack.addArrangedSubview(label)
            return
        }
        for app in apps {
            let name = app.app.isEmpty ? "Window" : app.app
            let short = displayName(app.app)
            let chip = UIControl()
            chip.backgroundColor = theme.rail; chip.layer.cornerRadius = 17
            chip.accessibilityLabel = app.title.isEmpty ? name : "\(name): \(app.title)"
            chip.isAccessibilityElement = true
            let tile: UIView
            if let artwork = icons[name] ?? nil { let v = UIImageView(image: artwork); v.contentMode = .scaleAspectFit; tile = v }
            else { tile = DeckUi.Monogram(label: short) }
            tile.isUserInteractionEnabled = false
            let text = UILabel(); text.text = short; text.font = .systemFont(ofSize: 13, weight: .medium); text.textColor = theme.railIcon
            text.isUserInteractionEnabled = false
            let stack = UIStackView(arrangedSubviews: [tile, text]); stack.spacing = 8; stack.alignment = .center; stack.isUserInteractionEnabled = false
            stack.translatesAutoresizingMaskIntoConstraints = false
            chip.addSubview(stack)
            NSLayoutConstraint.activate([
                tile.widthAnchor.constraint(equalToConstant: 26), tile.heightAnchor.constraint(equalToConstant: 26),
                text.widthAnchor.constraint(lessThanOrEqualToConstant: 112),
                stack.leadingAnchor.constraint(equalTo: chip.leadingAnchor, constant: 4), stack.trailingAnchor.constraint(equalTo: chip.trailingAnchor, constant: -12),
                stack.centerYAnchor.constraint(equalTo: chip.centerYAnchor), chip.heightAnchor.constraint(equalToConstant: 34),
            ])
            let address = app.address
            chip.addAction(UIAction { [weak self] _ in
                Haptics.tap(.light)
                if self?.host?.deckReady == true { self?.host?.deckRemote(2, address) }
            }, for: .touchUpInside)
            dockStack.addArrangedSubview(chip)
        }
    }

    // MARK: Search palette

    func overview() {
        guard let host, host.deckReady else { self.host?.deckNotice("Connect first"); return }
        host.deckRefresh()
        if hostApps.isEmpty { host.deckRemote(17, "") }
        let controller = PaletteController { [weak self] query in self?.paletteGroups(query) ?? [] }
        palette = controller
        host.deckPresenter.topMost.present(controller, animated: true)
    }

    private func controlItems() -> [DeckUi.Item] {
        [DeckUi.Item(label: "Volume up", icon: "volume_up") { [weak self] in self?.invoke(6, "volume") },
         DeckUi.Item(label: "Volume down", icon: "volume_down") { [weak self] in self?.invoke(7, "volume") },
         DeckUi.Item(label: "Mute", icon: "mute") { [weak self] in self?.invoke(8, "volume") },
         DeckUi.Item(label: "Brightness up", icon: "brightness_up") { [weak self] in self?.invoke(12, "brightness") },
         DeckUi.Item(label: "Brightness down", icon: "brightness_down") { [weak self] in self?.invoke(13, "brightness") },
         DeckUi.Item(label: "Play or pause", icon: "play") { [weak self] in self?.invoke(9, "media") },
         DeckUi.Item(label: "Next track", icon: "next") { [weak self] in self?.invoke(10, "media") },
         DeckUi.Item(label: "Previous track", icon: "previous") { [weak self] in self?.invoke(11, "media") },
         DeckUi.Item(label: "Desktop launcher", icon: "search") { [weak self] in self?.invoke(14, "launcher") },
         displayItem(), qualityItem(),
         DeckUi.Item(label: "Switch monitor", icon: "display") { [weak self] in self?.host?.deckDisplays() },
         DeckUi.Item(label: "Zoom desktop", icon: "zoom") { [weak self] in if self?.host?.deckReady == true { self?.host?.deckZoom() } },
         audioItem(),
         DeckUi.Item(label: "Keyboard layout", icon: "keyboard", detail: keyboard.name) { [weak self] in self?.keyboardMenu(self?.settingsKey) },
         DeckUi.Item(label: "Typing feedback", icon: "volume") { [weak self] in self?.feedbackSettings() },
         DeckUi.Item(label: "Deck appearance", icon: "appearance") { [weak self] in self?.appearanceMenu(self?.settingsKey) },
         DeckUi.Item(label: "Connections", icon: "display") { [weak self] in self?.host?.deckConnection() },
         DeckUi.Item(label: "Disconnect", icon: "close", danger: true) { [weak self] in self?.host?.deckDisconnect() }]
    }

    private func paletteGroups(_ rawQuery: String) -> [(String, [DeckUi.Item])] {
        let query = rawQuery.trimmingCharacters(in: .whitespaces).lowercased()
        let searching = !query.isEmpty
        var groups: [(String, [DeckUi.Item])] = []
        func group(_ title: String, _ items: [DeckUi.Item], _ limit: Int) {
            let matches = items.filter { query.isEmpty || $0.label.lowercased().contains(query) || $0.detail.lowercased().contains(query) }.prefix(limit)
            if !matches.isEmpty { groups.append((title, Array(matches))) }
        }
        let snapshot = desktop
        group("Open windows", (snapshot?.apps ?? []).map { app in
            DeckUi.Item(label: displayName(app.app), detail: app.title, image: icons[app.app.isEmpty ? "Window" : app.app] ?? nil, monogram: true) { [weak self] in self?.host?.deckRemote(2, app.address) }
        }, searching ? 20 : 10)
        let here = host?.deckPhoneScreen
        func whereLabel(_ monitor: String) -> String { here == nil || monitor.isEmpty ? "" : monitor == here ? "On this screen" : "On \(monitor)" }
        group("Workspaces", (snapshot?.workspaces ?? []).filter { $0.id > 0 }.sorted { $0.id < $1.id }.map { space in
            DeckUi.Item(label: "Workspace \(space.name.isEmpty ? "\(space.id)" : space.name)", icon: "overview", detail: whereLabel(space.monitor)) { [weak self] in self?.host?.deckRemote(5, "\(space.id)") }
        }, searching ? 12 : 6)
        if let here, let snapshot { group("Bring to this screen", bringItems(snapshot, here), searching ? 20 : 6) }
        group("Controls", controlItems(), searching ? 20 : 5)
        group("Launch on desktop", hostApps.map { id, name in DeckUi.Item(label: name, monogram: true) { [weak self] in if self?.host?.deckReady == true { self?.host?.deckRemote(18, id) } } }, searching ? 30 : 8)
        return groups
    }

    private func bringItems(_ snapshot: RemoteDesktopState, _ output: String) -> [DeckUi.Item] {
        var monitorOf: [Int: String] = [:]
        for w in snapshot.workspaces { monitorOf[w.id] = w.monitor }
        var items: [DeckUi.Item] = []
        for space in snapshot.workspaces.filter({ $0.id > 0 && !$0.monitor.isEmpty && $0.monitor != output }).sorted(by: { $0.id < $1.id }) {
            guard let identity = PhoneScreen.workspaceIdentity(space.id, output) else { continue }
            items.append(DeckUi.Item(label: "Workspace \(space.name.isEmpty ? "\(space.id)" : space.name) to this screen", icon: "overview", detail: "Moves the whole workspace from \(space.monitor)") { [weak self] in
                if self?.host?.deckReady == true { self?.host?.deckRemote(PhoneScreen.moveWorkspace, identity) }
            })
        }
        for app in snapshot.apps where (monitorOf[app.workspace] ?? "") != output {
            guard let identity = PhoneScreen.windowIdentity(app.address, output) else { continue }
            items.append(DeckUi.Item(label: "\(displayName(app.app)) to this screen", detail: app.title.isEmpty ? "Window" : app.title, image: icons[app.app.isEmpty ? "Window" : app.app] ?? nil, monogram: true) { [weak self] in
                if self?.host?.deckReady == true { self?.host?.deckRemote(PhoneScreen.moveWindow, identity) }
            })
        }
        if !PhoneScreen.workspacesOn(snapshot, output).isEmpty {
            items.append(DeckUi.Item(label: "Return this screen's workspaces", icon: "undo", detail: "Back to your monitor; also done on Disconnect") { [weak self] in
                if self?.host?.deckReady == true { self?.host?.deckRemote(PhoneScreen.returnAll, output) }
            })
        }
        return items
    }

    // MARK: Trackpad callbacks

    fileprivate var ready: Bool { host?.deckReady ?? false }
    fileprivate func padMove(_ dx: CGFloat, _ dy: CGFloat, _ width: CGFloat) { host?.deckMove(dx: dx, dy: dy, width: width) }
    fileprivate func padButton(_ code: Int, _ down: Bool, _ owner: String) { host?.deckButton(code, down: down, owner: owner) }
    fileprivate func padAxis(_ orientation: Int, _ value: Double, _ stop: Bool) { host?.deckAxis(orientation, value: value, stop: stop) }
    fileprivate func padZoom(_ factor: CGFloat, _ dx: CGFloat, _ dy: CGFloat) { host?.deckViewport(factor: factor, dx: dx, dy: dy) }
    fileprivate func padRelease() { host?.deckRelease() }
}

/// Remote trackpad: tap to click, hold and drag, two fingers scroll / pinch zoom / tap for right
/// click, three fingers up for the search palette (LaptopControls.Pad).
final class TrackpadView: UIView {
    weak var deck: DeckControls?
    var theme = DeckTheme(dark: true, palette: nil) { didSet { setNeedsDisplay() } }
    private var touches: [UITouch] = []
    private var x0 = CGPoint.zero, last = CGPoint.zero
    private var distance: CGFloat = 0
    private var fingers = 1
    private var hold = false, active = false, used = false
    private var firstY: CGFloat = 0, lastThreeY: CGFloat = 0
    private var downTime: TimeInterval = 0
    private var longPress: DispatchWorkItem?
    private let two = TwoFingerGesture(scrollSlop: 8)
    private var scrolled = 0
    private let slop: CGFloat = 8
    private var ring: CGFloat = 1, ringCenter = CGPoint.zero
    private var link: CADisplayLink?, ringStart: CFTimeInterval = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true; isOpaque = false; backgroundColor = .clear; contentMode = .redraw
        isAccessibilityElement = true
        accessibilityLabel = "Remote trackpad: tap to click, hold and drag, two fingers scroll, two-finger tap to right click, pinch to zoom, three fingers up for open apps"
        accessibilityTraits = .allowsDirectInteraction
    }
    required init?(coder: NSCoder) { fatalError() }

    func reset() { longPress?.cancel(); endScroll(); active = false; hold = false; fingers = 1; distance = 0 }
    private func endScroll() {
        if scrolled & 1 != 0 { deck?.padAxis(0, 0, true) }
        if scrolled & 2 != 0 { deck?.padAxis(1, 0, true) }
        scrolled = 0
    }
    private func center() -> CGPoint {
        guard !touches.isEmpty else { return last }
        var x: CGFloat = 0, y: CGFloat = 0
        for t in touches { let p = t.location(in: self); x += p.x; y += p.y }
        return CGPoint(x: x / CGFloat(touches.count), y: y / CGFloat(touches.count))
    }
    private func pulse(_ p: CGPoint) {
        ringCenter = p; ring = 0; ringStart = CACurrentMediaTime(); Haptics.tap(.light)
        link?.invalidate(); let l = CADisplayLink(target: self, selector: #selector(stepRing)); l.add(to: .main, forMode: .common); link = l
    }
    @objc private func stepRing() { ring = min(1, CGFloat((CACurrentMediaTime() - ringStart) / 0.28)); setNeedsDisplay(); if ring >= 1 { link?.invalidate(); link = nil } }

    override func draw(_ rect: CGRect) {
        let path = UIBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 22)
        theme.pad.setFill(); path.fill()
        theme.padLine.setStroke(); path.lineWidth = 1; path.stroke()
        if !used && bounds.height > 90 {
            let hint = bounds.width > 420 ? "Tap to click  ·  Hold to drag  ·  Two fingers to scroll  ·  Pinch to zoom" : "Tap · Hold to drag · Two-finger scroll"
            let style = NSMutableParagraphStyle(); style.alignment = .center
            (hint as NSString).draw(in: CGRect(x: 8, y: bounds.height - 34, width: bounds.width - 16, height: 20),
                                    withAttributes: [.font: UIFont.systemFont(ofSize: 13), .foregroundColor: theme.hint, .paragraphStyle: style])
        }
        if ring < 1 {
            let circle = UIBezierPath(arcCenter: ringCenter, radius: 10 + 22 * ring, startAngle: 0, endAngle: .pi * 2, clockwise: true)
            theme.accent.withAlphaComponent((1 - ring) * 0.9).setStroke(); circle.lineWidth = 2; circle.stroke()
        }
    }

    override func touchesBegan(_ set: Set<UITouch>, with event: UIEvent?) {
        let wasEmpty = touches.isEmpty
        touches.append(contentsOf: set)
        guard let deck, deck.ready else { return }
        if wasEmpty {
            if !used { used = true; setNeedsDisplay() }
            active = true; fingers = touches.count; hold = false; distance = 0; scrolled = 0
            downTime = set.first!.timestamp; x0 = center(); last = x0
            two.reset(Int64(downTime * 1000))
            if touches.count == 1 {
                let item = DispatchWorkItem { [weak self] in
                    guard let self, self.active, self.fingers == 1, self.distance < self.slop, self.deck?.ready == true else { return }
                    self.hold = true; self.deck?.padButton(272, true, "laptop-hold"); Haptics.tap(.medium)
                }
                longPress = item
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: item)
            }
        } else if active {
            fingers = max(fingers, touches.count); longPress?.cancel()
            if hold { deck.padButton(272, false, "laptop-hold"); hold = false }
            endScroll()
            last = center()
            if touches.count == 3 { firstY = last.y; lastThreeY = last.y }
        }
        if active && touches.count == 2 {
            let a = touches[0].location(in: self), b = touches[1].location(in: self)
            two.start(a.x, a.y, b.x, b.y)
        }
    }

    override func touchesMoved(_ set: Set<UITouch>, with event: UIEvent?) {
        guard active, let deck, deck.ready else { return }
        let c = center()
        let dx = c.x - last.x, dy = c.y - last.y
        if fingers == 1 {
            distance += hypot(dx, dy)
            if distance > slop { longPress?.cancel() }
            deck.padMove(dx, dy, bounds.width)
        } else if touches.count >= 3 { lastThreeY = c.y }
        else if fingers == 2 && touches.count == 2 {
            let a = touches[0].location(in: self), b = touches[1].location(in: self)
            let step = two.move(a.x, a.y, b.x, b.y)
            switch step.kind {
            case .scroll:
                if step.scrollY != 0 { deck.padAxis(0, TwoFingerGesture.axisValue(step.scrollY), false); scrolled |= 1 }
                if step.scrollX != 0 { deck.padAxis(1, TwoFingerGesture.axisValue(step.scrollX), false); scrolled |= 2 }
            case .zoom:
                if step.scale != 1 || step.dx != 0 || step.dy != 0 { deck.padZoom(CGFloat(step.scale), step.dx, step.dy) }
            case .undecided: break
            }
        }
        last = c
    }

    override func touchesEnded(_ set: Set<UITouch>, with event: UIEvent?) { finish(set, cancelled: false) }
    override func touchesCancelled(_ set: Set<UITouch>, with event: UIEvent?) { finish(set, cancelled: true) }

    private func finish(_ set: Set<UITouch>, cancelled: Bool) {
        let count = touches.count
        let lastPoint = set.first?.location(in: self) ?? last
        let time = set.first?.timestamp ?? 0
        touches.removeAll { set.contains($0) }
        guard active, let deck else { if touches.isEmpty { reset() }; return }
        if cancelled { endScroll(); deck.padRelease(); if touches.isEmpty { reset() }; return }
        if !touches.isEmpty {
            endScroll()
            if count == 3 && firstY - lastThreeY > 60 { deck.overview() }
            last = center()
            if touches.count == 2 { let a = touches[0].location(in: self), b = touches[1].location(in: self); two.start(a.x, a.y, b.x, b.y) }
            return
        }
        longPress?.cancel()
        if count == 3 && firstY - lastThreeY > 60 { deck.overview() }
        if hold { deck.padButton(272, false, "laptop-hold") }
        else if fingers == 1 && distance <= slop && deck.ready { deck.padButton(272, true, "laptop-tap"); deck.padButton(272, false, "laptop-tap"); pulse(lastPoint) }
        else if fingers == 2 && distance <= slop && two.tap(Int64(time * 1000)) && deck.ready { deck.padButton(273, true, "laptop-tap"); deck.padButton(273, false, "laptop-tap"); pulse(lastPoint) }
        endScroll()
        reset()
    }

    override func accessibilityActivate() -> Bool {
        guard let deck, deck.ready else { return false }
        deck.padButton(272, true, "laptop-accessibility"); deck.padButton(272, false, "laptop-accessibility"); return true
    }
}

/// One search box over open windows, workspaces, deck controls and the desktop's installed apps.
final class PaletteController: UIViewController, UITextFieldDelegate {
    private let source: (String) -> [(String, [DeckUi.Item])]
    private let field = UITextField()
    private let scroll = UIScrollView()
    private let stack = UIStackView()
    private let panel = UIView()
    private var first: DeckUi.Item?

    init(source: @escaping (String) -> [(String, [DeckUi.Item])]) {
        self.source = source
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .overFullScreen; modalTransitionStyle = .crossDissolve
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(white: 0, alpha: 0.4)
        let background = UIControl(frame: view.bounds); background.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        background.addAction(UIAction { [weak self] _ in self?.dismiss(animated: true) }, for: .touchUpInside)
        view.addSubview(background)
        panel.backgroundColor = Palette.panel; panel.layer.cornerRadius = 22; panel.layer.borderWidth = 0.5; panel.layer.borderColor = Palette.stroke.cgColor
        panel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(panel)
        DeckUi.styledField(field, placeholder: "Search apps, windows and controls")
        field.returnKeyType = .go; field.delegate = self; field.clearButtonMode = .whileEditing
        field.addAction(UIAction { [weak self] _ in self?.reload() }, for: .editingChanged)
        field.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(field)
        scroll.translatesAutoresizingMaskIntoConstraints = false; scroll.keyboardDismissMode = .onDrag
        panel.addSubview(scroll)
        stack.axis = .vertical; stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            panel.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 20),
            panel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            panel.widthAnchor.constraint(equalToConstant: min(540, UIScreen.main.bounds.width - 32)),
            panel.bottomAnchor.constraint(lessThanOrEqualTo: view.keyboardLayoutGuide.topAnchor, constant: -12),
            panel.heightAnchor.constraint(equalToConstant: 520).withPriority(.defaultHigh),
            field.topAnchor.constraint(equalTo: panel.topAnchor, constant: 14), field.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 14),
            field.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -14),
            scroll.topAnchor.constraint(equalTo: field.bottomAnchor, constant: 6), scroll.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 8),
            scroll.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -8), scroll.bottomAnchor.constraint(equalTo: panel.bottomAnchor, constant: -8),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor), stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor), stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
        ])
        reload()
    }
    override func viewDidAppear(_ animated: Bool) { super.viewDidAppear(animated); field.becomeFirstResponder() }

    func reload() {
        guard isViewLoaded else { return }
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        first = nil
        let groups = source(field.text ?? "")
        for (title, items) in groups {
            stack.addArrangedSubview(DeckUi.section(title))
            for item in items {
                if first == nil { first = item }
                stack.addArrangedSubview(DeckUi.Row(item: item) { [weak self] in self?.dismiss(animated: true) { item.action() } })
            }
        }
        if groups.isEmpty { stack.addArrangedSubview(DeckUi.section("No matches yet. Desktop apps may still be loading.")) }
    }
    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        if let first { dismiss(animated: true) { first.action() } }
        return true
    }
}

extension NSLayoutConstraint {
    func withPriority(_ priority: UILayoutPriority) -> NSLayoutConstraint { self.priority = priority; return self }
}
