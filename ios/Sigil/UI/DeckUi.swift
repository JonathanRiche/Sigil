import UIKit

/// Menus, lists and dialogs in the app's own style (DeckUi.kt): rounded dark panels, teal accent.
enum DeckUi {
    struct Item {
        var label: String
        var icon: String? = nil
        var detail: String = ""
        var checked = false
        var image: UIImage? = nil
        var monogram = false
        var danger = false
        var action: () -> Void
    }

    static func monogramColors(_ label: String) -> (UIColor, UIColor) {
        var hash: Int32 = 0
        for scalar in label.unicodeScalars { hash = hash &* 31 &+ Int32(truncatingIfNeeded: scalar.value) }
        let hue = CGFloat(((Int(hash) % 360) + 360) % 360) / 360
        return (UIColor(hue: hue, saturation: 0.5, brightness: 0.86, alpha: 1), UIColor(hue: hue, saturation: 0.62, brightness: 0.62, alpha: 1))
    }
    static func initials(_ label: String) -> String {
        let words = label.split(whereSeparator: { " ._-".contains($0) })
        let text = words.count > 1 ? words.prefix(2).map { String($0.prefix(1)) }.joined() : String(label.prefix(2))
        return text.uppercased()
    }

    /// A monogram tile: class initials on a hue derived from the name.
    final class Monogram: UIView {
        private let gradient = CAGradientLayer()
        private let text = UILabel()
        init(label: String, size: CGFloat = 26) {
            super.init(frame: CGRect(x: 0, y: 0, width: size, height: size))
            let colors = DeckUi.monogramColors(label)
            gradient.colors = [colors.0.cgColor, colors.1.cgColor]
            gradient.cornerRadius = size / 2
            layer.addSublayer(gradient)
            text.text = DeckUi.initials(label)
            text.font = .boldSystemFont(ofSize: size * 0.4)
            text.textColor = .white; text.textAlignment = .center
            addSubview(text)
            isAccessibilityElement = false
        }
        required init?(coder: NSCoder) { fatalError() }
        override func layoutSubviews() { super.layoutSubviews(); gradient.frame = bounds; gradient.cornerRadius = bounds.height / 2; text.frame = bounds }
    }

    /// One row of a menu or list.
    final class Row: UIControl {
        let item: Item
        init(item: Item, onTap: @escaping () -> Void) {
            self.item = item
            super.init(frame: .zero)
            layer.cornerRadius = 12
            let tint = item.danger ? Palette.danger : Palette.text
            var leading: UIView?
            if let image = item.image { let v = UIImageView(image: image); v.contentMode = .scaleAspectFit; leading = v }
            else if let icon = item.icon { let v = UIImageView(image: DeckIcon.image(icon, size: 22, color: item.danger ? tint : UIColor(argb: 0xffc9c9d1))); v.contentMode = .center; leading = v }
            else if item.monogram { leading = Monogram(label: item.label) }
            let title = UILabel(); title.text = item.label; title.font = .systemFont(ofSize: 16); title.textColor = tint; title.lineBreakMode = .byTruncatingTail
            let detail = UILabel(); detail.text = item.detail; detail.font = .systemFont(ofSize: 12.5); detail.textColor = Palette.dim; detail.lineBreakMode = .byTruncatingTail
            let texts = UIStackView(arrangedSubviews: item.detail.isEmpty ? [title] : [title, detail])
            texts.axis = .vertical; texts.spacing = 1
            var parts: [UIView] = []
            if let leading {
                leading.translatesAutoresizingMaskIntoConstraints = false
                NSLayoutConstraint.activate([leading.widthAnchor.constraint(equalToConstant: 26), leading.heightAnchor.constraint(equalToConstant: 26)])
                parts.append(leading)
            }
            parts.append(texts)
            if item.checked {
                let check = UIImageView(image: DeckIcon.image("check", size: 22, color: Palette.accent))
                check.setContentHuggingPriority(.required, for: .horizontal)
                parts.append(check)
            }
            let stack = UIStackView(arrangedSubviews: parts)
            stack.axis = .horizontal; stack.spacing = 12; stack.alignment = .center; stack.isUserInteractionEnabled = false
            stack.translatesAutoresizingMaskIntoConstraints = false
            addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12), stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
                stack.centerYAnchor.constraint(equalTo: centerYAnchor),
                heightAnchor.constraint(equalToConstant: item.detail.isEmpty ? 46 : 56),
            ])
            isAccessibilityElement = true
            accessibilityLabel = item.detail.isEmpty ? item.label : "\(item.label), \(item.detail)"
            accessibilityTraits = item.checked ? [.button, .selected] : .button
            addAction(UIAction { _ in onTap() }, for: .touchUpInside)
        }
        required init?(coder: NSCoder) { fatalError() }
        override var isHighlighted: Bool { didSet { backgroundColor = isHighlighted ? UIColor(argb: 0x24ffffff) : .clear } }
    }

    static func section(_ title: String) -> UILabel {
        let label = InsetLabel()
        label.text = title; label.font = .systemFont(ofSize: 12, weight: .medium); label.textColor = Palette.dim
        label.insets = UIEdgeInsets(top: 12, left: 14, bottom: 4, right: 14)
        return label
    }

    static func styledField(_ field: UITextField, placeholder: String) {
        field.backgroundColor = Palette.field; field.textColor = Palette.text; field.tintColor = Palette.accent
        field.font = .systemFont(ofSize: 16); field.layer.cornerRadius = 12
        field.attributedPlaceholder = NSAttributedString(string: placeholder, attributes: [.foregroundColor: UIColor(argb: 0xff777782)])
        field.leftView = UIView(frame: CGRect(x: 0, y: 0, width: 14, height: 1)); field.leftViewMode = .always
        field.rightView = UIView(frame: CGRect(x: 0, y: 0, width: 14, height: 1)); field.rightViewMode = .always
        field.autocorrectionType = .no; field.autocapitalizationType = .none; field.spellCheckingType = .no; field.smartQuotesType = .no
        field.heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
    }

    static func pill(_ title: String, primary: Bool, action: @escaping () -> Void) -> UIButton {
        var config = UIButton.Configuration.filled()
        config.title = title
        config.baseBackgroundColor = primary ? Palette.accent : Palette.field
        config.baseForegroundColor = primary ? Palette.onAccent : Palette.text
        config.cornerStyle = .capsule
        config.contentInsets = NSDirectionalEdgeInsets(top: 9, leading: 18, bottom: 9, trailing: 18)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { var a = $0; a.font = UIFont.systemFont(ofSize: 15, weight: .medium); return a }
        let button = UIButton(configuration: config, primaryAction: UIAction { _ in action() })
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 40).isActive = true
        return button
    }

    /// A floating menu anchored to a control; opens upward when the control sits in the lower half.
    static func menu(from presenter: UIViewController, anchor: UIView, items: [Item]) {
        let controller = MenuController(items: items, anchor: anchor)
        presenter.topMost.present(controller, animated: true)
    }

    /// A titled list to pick from, as a dialog in the app's style.
    static func choose(from presenter: UIViewController, title: String, items: [Item]) {
        let dialog = DialogController(title: title, message: nil)
        dialog.list = items
        dialog.addButton("Cancel", primary: false) {}
        presenter.topMost.present(dialog, animated: true)
    }

    /// Message dialog with buttons; the last primary button is the accent pill.
    @discardableResult
    static func alert(from presenter: UIViewController, title: String, message: String?, buttons: [(String, Bool, () -> Void)], onCancel: (() -> Void)? = nil) -> DialogController {
        let dialog = DialogController(title: title, message: message)
        for (title, primary, action) in buttons { dialog.addButton(title, primary: primary, action: action) }
        dialog.onCancel = onCancel
        presenter.topMost.present(dialog, animated: true)
        return dialog
    }

    /// Text entry dialog.
    static func prompt(from presenter: UIViewController, title: String, placeholder: String, multiline: Bool = false, action: String, done: @escaping (String) -> Bool) {
        let dialog = DialogController(title: title, message: nil)
        dialog.fieldPlaceholder = placeholder
        dialog.multiline = multiline
        dialog.addButton("Cancel", primary: false) {}
        dialog.addButton(action, primary: true, keepOpen: true) { [weak dialog] in
            if done(dialog?.enteredText ?? "") { dialog?.dismiss(animated: true) }
        }
        presenter.topMost.present(dialog, animated: true)
    }
}

final class InsetLabel: UILabel {
    var insets = UIEdgeInsets.zero
    override func drawText(in rect: CGRect) { super.drawText(in: rect.inset(by: insets)) }
    override var intrinsicContentSize: CGSize {
        let s = super.intrinsicContentSize
        return CGSize(width: s.width + insets.left + insets.right, height: s.height + insets.top + insets.bottom)
    }
}

extension UIViewController {
    var topMost: UIViewController {
        var top: UIViewController = self
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }
}

/// Floating anchored menu.
final class MenuController: UIViewController {
    private let items: [DeckUi.Item]
    private weak var anchor: UIView?
    private let panel = UIView()
    private let scroll = UIScrollView()
    private let stack = UIStackView()

    init(items: [DeckUi.Item], anchor: UIView) {
        self.items = items; self.anchor = anchor
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .overFullScreen
        modalTransitionStyle = .crossDissolve
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(white: 0, alpha: 0.15)
        view.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(close)))
        panel.backgroundColor = Palette.panel
        panel.layer.cornerRadius = 18; panel.layer.borderWidth = 0.5; panel.layer.borderColor = Palette.stroke.cgColor
        panel.layer.shadowColor = UIColor.black.cgColor; panel.layer.shadowOpacity = 0.45; panel.layer.shadowRadius = 18
        view.addSubview(panel)
        scroll.showsVerticalScrollIndicator = false
        panel.addSubview(scroll)
        stack.axis = .vertical
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -6),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -6),
            stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -12),
        ])
        for item in items {
            stack.addArrangedSubview(DeckUi.Row(item: item) { [weak self] in
                self?.dismiss(animated: true) { item.action() }
            })
        }
    }
    @objc private func close() { dismiss(animated: true) }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let width = min(340, max(240, view.bounds.width - 16))
        let content = stack.systemLayoutSizeFitting(CGSize(width: width - 12, height: UIView.layoutFittingCompressedSize.height)).height + 12
        let height = min(content, view.bounds.height * 0.6)
        let gap: CGFloat = 8
        var x: CGFloat = 16, y: CGFloat = 80
        if let anchor, anchor.window != nil {
            let frame = anchor.convert(anchor.bounds, to: view)
            x = min(max(gap, frame.minX), view.bounds.width - width - gap)
            let above = frame.minY - height - gap
            y = frame.midY > view.bounds.height / 2 && above >= gap ? above : min(frame.maxY + gap, view.bounds.height - height - gap)
        }
        panel.frame = CGRect(x: x, y: max(gap, y), width: width, height: height)
        scroll.frame = panel.bounds
    }
}

/// Centered dialog panel: title, optional message, optional text field or list, pill buttons.
final class DialogController: UIViewController, UITextFieldDelegate {
    private let titleText: String
    private let message: String?
    var list: [DeckUi.Item] = []
    var fieldPlaceholder: String?
    var multiline = false
    var onCancel: (() -> Void)?
    var customContent: UIView?
    private var buttons: [(String, Bool, Bool, () -> Void)] = []
    private var field: UITextField?
    private var textView: UITextView?
    var enteredText: String { field?.text ?? textView?.text ?? "" }
    private let panel = UIView()
    private var bottomConstraint: NSLayoutConstraint?

    init(title: String, message: String?) {
        titleText = title; self.message = message
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .overFullScreen
        modalTransitionStyle = .crossDissolve
    }
    required init?(coder: NSCoder) { fatalError() }

    func addButton(_ title: String, primary: Bool, keepOpen: Bool = false, action: @escaping () -> Void) { buttons.append((title, primary, keepOpen, action)) }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(white: 0, alpha: 0.5)
        let background = UIControl(frame: view.bounds)
        background.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        background.addAction(UIAction { [weak self] _ in self?.cancelTapped() }, for: .touchUpInside)
        view.addSubview(background)
        panel.backgroundColor = Palette.panel
        panel.layer.cornerRadius = 26; panel.layer.borderWidth = 0.5; panel.layer.borderColor = Palette.stroke.cgColor
        panel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(panel)
        let stack = UIStackView(); stack.axis = .vertical; stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(stack)
        let title = UILabel(); title.text = titleText; title.font = .systemFont(ofSize: 20, weight: .medium); title.textColor = Palette.text; title.numberOfLines = 0
        stack.addArrangedSubview(title)
        if let message {
            let body = UILabel(); body.text = message; body.font = .systemFont(ofSize: 15); body.textColor = UIColor(argb: 0xffd2d2d8); body.numberOfLines = 0
            stack.addArrangedSubview(body)
        }
        if let customContent { stack.addArrangedSubview(customContent) }
        if let placeholder = fieldPlaceholder {
            if multiline {
                let tv = UITextView(); tv.backgroundColor = Palette.field; tv.textColor = Palette.text; tv.font = .systemFont(ofSize: 16)
                tv.layer.cornerRadius = 12; tv.textContainerInset = UIEdgeInsets(top: 12, left: 10, bottom: 12, right: 10); tv.tintColor = Palette.accent
                tv.autocorrectionType = .default
                tv.accessibilityLabel = placeholder
                tv.heightAnchor.constraint(equalToConstant: 120).isActive = true
                stack.addArrangedSubview(tv); textView = tv
            } else {
                let f = UITextField(); DeckUi.styledField(f, placeholder: placeholder); f.delegate = self; f.returnKeyType = .done
                stack.addArrangedSubview(f); field = f
            }
        }
        if !list.isEmpty {
            let scroll = UIScrollView(); let rows = UIStackView(); rows.axis = .vertical
            rows.translatesAutoresizingMaskIntoConstraints = false
            scroll.addSubview(rows)
            for item in list { rows.addArrangedSubview(DeckUi.Row(item: item) { [weak self] in self?.dismiss(animated: true) { item.action() } }) }
            NSLayoutConstraint.activate([
                rows.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor), rows.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
                rows.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor), rows.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
                rows.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
            ])
            let height = scroll.heightAnchor.constraint(equalTo: rows.heightAnchor); height.priority = .defaultHigh; height.isActive = true
            scroll.heightAnchor.constraint(lessThanOrEqualToConstant: 420).isActive = true
            stack.addArrangedSubview(scroll)
        }
        if !buttons.isEmpty {
            let row = UIStackView(); row.axis = .horizontal; row.spacing = 8; row.alignment = .center
            row.addArrangedSubview(UIView())
            for (title, primary, keepOpen, action) in buttons {
                row.addArrangedSubview(DeckUi.pill(title, primary: primary) { [weak self] in
                    if keepOpen { action() } else { self?.dismiss(animated: true) { action() } }
                })
            }
            stack.setCustomSpacing(18, after: stack.arrangedSubviews.last!)
            stack.addArrangedSubview(row)
        }
        let bottom = panel.bottomAnchor.constraint(lessThanOrEqualTo: view.keyboardLayoutGuide.topAnchor, constant: -16)
        bottomConstraint = bottom
        let centered = panel.centerYAnchor.constraint(equalTo: view.centerYAnchor); centered.priority = .defaultLow
        NSLayoutConstraint.activate([
            panel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            panel.widthAnchor.constraint(equalToConstant: min(480, UIScreen.main.bounds.width - 24)),
            centered, bottom,
            panel.topAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            stack.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 22), stack.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -22),
            stack.topAnchor.constraint(equalTo: panel.topAnchor, constant: 22), stack.bottomAnchor.constraint(equalTo: panel.bottomAnchor, constant: -18),
        ])
    }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        field?.becomeFirstResponder(); textView?.becomeFirstResponder()
    }
    private func cancelTapped() { dismiss(animated: true) { [onCancel] in onCancel?() } }
    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        if let primary = buttons.last(where: { $0.1 }) { if primary.2 { primary.3() } else { dismiss(animated: true) { primary.3() } } }
        return true
    }
}
