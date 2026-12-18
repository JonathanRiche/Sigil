import UIKit
import UniformTypeIdentifiers

/// The Connections dialog (MainActivity.showConnection): destination, recents, Display choice and,
/// under Advanced, stream quality, keyboard layout, SSH port, imported key and its import.
final class ConnectionViewController: UIViewController, UITextFieldDelegate, UIDocumentPickerDelegate {
    struct Actions {
        var connect: () -> Void
        var disconnect: () -> Void
        var chooseDisplay: (UIView) -> Void
        var chooseQuality: (UIView) -> Void
        var keyboardLayout: (UIView) -> Void
        var keyboardName: () -> String
        var busy: () -> Bool
        var connectRecent: (Prefs.Recent) -> Void
    }
    private let actions: Actions
    let destination = UITextField()
    let port = UITextField()
    private let useKey = UISwitch()
    private let keyButton = UIButton(type: .system)
    private let status = UILabel()
    private let advanced = UIStackView()
    private let recents = UIStackView()
    private let displayRow = UIStackView()
    private let qualityRow = UIStackView()
    private var keyboardRowButton: UIButton?
    private var advancedButton: UIButton!
    private var connectButton: UIButton!
    private var disconnectButton: UIButton!
    private let panel = UIView()

    init(actions: Actions) {
        self.actions = actions
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .overFullScreen; modalTransitionStyle = .crossDissolve
    }
    required init?(coder: NSCoder) { fatalError() }

    private func label(_ text: String) -> UILabel {
        let l = InsetLabel(); l.text = text; l.font = .systemFont(ofSize: 13); l.textColor = Palette.dim
        l.insets = UIEdgeInsets(top: 8, left: 2, bottom: 2, right: 0); return l
    }
    private func quiet(_ title: String, action: @escaping () -> Void) -> UIButton {
        var config = UIButton.Configuration.filled()
        config.title = title; config.baseBackgroundColor = Palette.field; config.baseForegroundColor = UIColor(argb: 0xffe2e2e8)
        config.background.cornerRadius = 12
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { var a = $0; a.font = UIFont.systemFont(ofSize: 15, weight: .medium); return a }
        let b = UIButton(configuration: config, primaryAction: UIAction { _ in action() })
        b.heightAnchor.constraint(equalToConstant: 44).isActive = true
        return b
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(white: 0, alpha: 0.5)
        let background = UIControl(frame: view.bounds); background.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        background.addAction(UIAction { [weak self] _ in self?.view.endEditing(true) }, for: .touchUpInside)
        view.addSubview(background)
        panel.backgroundColor = Palette.panel; panel.layer.cornerRadius = 26; panel.layer.borderWidth = 0.5; panel.layer.borderColor = Palette.stroke.cgColor
        panel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(panel)
        let title = UILabel(); title.text = "Connections"; title.font = .systemFont(ofSize: 20, weight: .medium); title.textColor = Palette.text
        let scroll = UIScrollView(); scroll.keyboardDismissMode = .interactive; scroll.alwaysBounceVertical = false
        let form = UIStackView(); form.axis = .vertical; form.spacing = 6
        form.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(form)

        DeckUi.styledField(destination, placeholder: "user@host")
        destination.text = Prefs.host.isEmpty || Prefs.user.isEmpty ? "" : "\(Prefs.user)@\(Prefs.host)"
        destination.keyboardType = .URL; destination.returnKeyType = .go; destination.delegate = self
        destination.textContentType = .none
        form.addArrangedSubview(label("Destination")); form.addArrangedSubview(destination)
        recents.axis = .vertical; form.addArrangedSubview(recents)
        displayRow.axis = .vertical; form.addArrangedSubview(displayRow)
        advancedButton = quiet("Advanced") { [weak self] in self?.toggleAdvanced() }
        form.addArrangedSubview(advancedButton)
        advanced.axis = .vertical; advanced.spacing = 6; advanced.isHidden = true
        form.addArrangedSubview(advanced)
        qualityRow.axis = .vertical; advanced.addArrangedSubview(qualityRow)
        let keyboardButton = quiet("Keyboard: \(actions.keyboardName())") { }
        keyboardButton.addAction(UIAction { [weak self, weak keyboardButton] _ in if let b = keyboardButton { self?.actions.keyboardLayout(b) } }, for: .touchUpInside)
        keyboardRowButton = keyboardButton
        advanced.addArrangedSubview(keyboardButton)
        DeckUi.styledField(port, placeholder: "22"); port.text = Prefs.port; port.keyboardType = .numberPad
        advanced.addArrangedSubview(label("SSH port")); advanced.addArrangedSubview(port)
        let keyLine = UIStackView(); keyLine.spacing = 12; keyLine.alignment = .center
        let keyLabel = UILabel(); keyLabel.text = "Use imported SSH key (optional)"; keyLabel.font = .systemFont(ofSize: 15); keyLabel.textColor = UIColor(argb: 0xffcccccc); keyLabel.numberOfLines = 0
        useKey.isOn = Prefs.useImportedKey; useKey.onTintColor = Palette.accent
        keyLine.addArrangedSubview(keyLabel); keyLine.addArrangedSubview(useKey)
        keyLine.heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
        advanced.addArrangedSubview(keyLine)
        let importButton = quiet(ImportedKey.exists ? "Replace imported key" : "Import private key") { [weak self] in self?.importKey() }
        advanced.addArrangedSubview(importButton)
        let note = UILabel()
        note.text = "Tailscale SSH does not need a private key. Enable an imported key only for a server that requires it. Imported unencrypted OpenSSH/PEM keys are stored in the iOS Keychain on this device only. Host identity is remembered after your first approval."
        note.font = .systemFont(ofSize: 13); note.textColor = UIColor(argb: 0xff999999); note.numberOfLines = 0
        advanced.addArrangedSubview(note)
        status.font = .systemFont(ofSize: 13); status.textColor = UIColor(argb: 0xffaaaaaa); status.numberOfLines = 0; status.isHidden = true
        form.addArrangedSubview(status)

        let buttons = UIStackView(); buttons.spacing = 8; buttons.alignment = .center
        buttons.addArrangedSubview(UIView())
        disconnectButton = DeckUi.pill("Disconnect", primary: false) { [weak self] in self?.dismiss(animated: true) { self?.actions.disconnect() } }
        buttons.addArrangedSubview(disconnectButton)
        buttons.addArrangedSubview(DeckUi.pill("Close", primary: false) { [weak self] in self?.dismiss(animated: true) })
        connectButton = DeckUi.pill("Connect", primary: true) { [weak self] in self?.actions.connect() }
        buttons.addArrangedSubview(connectButton)

        let outer = UIStackView(arrangedSubviews: [title, scroll, buttons]); outer.axis = .vertical; outer.spacing = 12
        outer.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(outer)
        let fitHeight = scroll.heightAnchor.constraint(equalTo: form.heightAnchor); fitHeight.priority = .defaultHigh
        let centered = panel.centerYAnchor.constraint(equalTo: view.centerYAnchor); centered.priority = .defaultLow
        NSLayoutConstraint.activate([
            panel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            panel.widthAnchor.constraint(equalToConstant: min(480, UIScreen.main.bounds.width - 24)),
            centered,
            panel.topAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            panel.bottomAnchor.constraint(lessThanOrEqualTo: view.keyboardLayoutGuide.topAnchor, constant: -12),
            outer.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 22), outer.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -22),
            outer.topAnchor.constraint(equalTo: panel.topAnchor, constant: 22), outer.bottomAnchor.constraint(equalTo: panel.bottomAnchor, constant: -18),
            form.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor), form.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            form.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor), form.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            form.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor), fitHeight,
        ])
        refresh()
    }

    /// Rebuild rows that depend on settings or session state.
    func refresh() {
        guard isViewLoaded else { return }
        recents.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let list = Prefs.recents
        if !list.isEmpty {
            recents.addArrangedSubview(DeckUi.section("Recent"))
            for recent in list {
                let detail = [recent.port != 22 ? "port \(recent.port)" : nil, recent.key ? "SSH key" : nil].compactMap { $0 }.joined(separator: " · ")
                let row = DeckUi.Row(item: DeckUi.Item(label: "\(recent.user)@\(recent.host)", icon: "display", detail: detail) {}) { [weak self] in
                    guard let self else { return }
                    if self.actions.busy() { self.message("Disconnect before switching desktops"); return }
                    self.destination.text = "\(recent.user)@\(recent.host)"; self.port.text = "\(recent.port)"; self.useKey.isOn = recent.key
                    self.actions.connectRecent(recent)
                }
                let forget = UIButton(type: .system)
                forget.setImage(DeckIcon.image("close", size: 20, color: UIColor(argb: 0xff8a8a94)), for: .normal)
                forget.accessibilityLabel = "Forget \(recent.user)@\(recent.host)"
                forget.addAction(UIAction { [weak self] _ in Prefs.recents = Prefs.recents.filter { $0 != recent }; self?.refresh() }, for: .touchUpInside)
                forget.widthAnchor.constraint(equalToConstant: 44).isActive = true
                let line = UIStackView(arrangedSubviews: [row, forget]); line.alignment = .center
                recents.addArrangedSubview(line)
            }
        }
        displayRow.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let mode = Prefs.displayMode
        let dRow = DeckUi.Row(item: DeckUi.Item(label: "Display: \(mode.title)", icon: "display", detail: mode.detail) {}) {}
        dRow.addAction(UIAction { [weak self, weak dRow] _ in if let dRow { self?.actions.chooseDisplay(dRow) } }, for: .touchUpInside)
        displayRow.addArrangedSubview(dRow)
        qualityRow.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let quality = Prefs.streamQuality
        let qRow = DeckUi.Row(item: DeckUi.Item(label: "Stream quality: \(quality.title)", icon: "zoom", detail: quality.detail) {}) {}
        qRow.addAction(UIAction { [weak self, weak qRow] _ in if let qRow { self?.actions.chooseQuality(qRow) } }, for: .touchUpInside)
        qualityRow.addArrangedSubview(qRow)
        keyboardRowButton?.configuration?.title = "Keyboard: \(actions.keyboardName())"
        let busy = actions.busy()
        connectButton.isEnabled = !busy
        disconnectButton.isHidden = !busy
        destination.isEnabled = !busy; port.isEnabled = !busy; useKey.isEnabled = !busy
    }

    var useImportedKey: Bool { useKey.isOn }
    func setAdvanced(_ show: Bool) { advanced.isHidden = !show; advancedButton.configuration?.title = show ? "Hide advanced" : "Advanced" }
    private func toggleAdvanced() { setAdvanced(advanced.isHidden) }
    func message(_ text: String) { status.text = text; status.isHidden = false }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool { actions.connect(); return true }

    private func importKey() {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        present(picker, animated: true)
    }
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else { return }
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard size <= 65536 else { throw VideoError("Key import failed (maximum 64 KiB)") }
            var data = try Data(contentsOf: url)
            defer { data.resetBytes(in: 0..<data.count) }
            try ImportedKey.save(data)
            message("Key imported into the iOS Keychain")
            useKey.isOn = true
        } catch {
            message("\(error)")
        }
    }
}
