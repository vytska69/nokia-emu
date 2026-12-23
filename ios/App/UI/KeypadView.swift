import UIKit

/// The keys of one phone. All touches are handled here, by place, so that fingers can press several keys and hold them; the key views
/// only draw, and are what VoiceOver moves through in the double-tap mode.
final class KeypadView: UIView {
    let layout: KeypadLayout
    private let sender: KeySender
    private let tracker = TouchTracker()
    private let announcer: Announcer
    private var keyViews: [PhoneKey: KeyView] = [:]
    private var touches: [ObjectIdentifier: Int] = [:], nextTouch = 0
    private let light = UIImpactFeedbackGenerator(style: .light), firm = UIImpactFeedbackGenerator(style: .rigid), slide = UISelectionFeedbackGenerator()

    /// Whether the name of a key is said when a finger comes to it.
    var saysKeyNames = true
    var mode = KeypadMode.doubleTap { didSet { if mode != oldValue { updateMode() } } }

    init(phone: Phone, sender: KeySender, announcer: Announcer) {
        layout = phone.layout
        (self.sender, self.announcer) = (sender, announcer)
        super.init(frame: .zero)
        isMultipleTouchEnabled = true
        backgroundColor = .black
        for slot in layout.slots {
            let view = KeyView(key: slot.key, sender: sender, announcer: announcer)
            keyViews[slot.key] = view
            addSubview(view)
        }
        sender.onLatchChange = { [weak self] key, on in self?.keyViews[key]?.isLatched = on }
        NotificationCenter.default.addObserver(self, selector: #selector(updateMode), name: UIAccessibility.voiceOverStatusDidChangeNotification, object: nil)
        updateMode()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        for slot in layout.slots {
            keyViews[slot.key]?.frame = CGRect(x: slot.x * bounds.width, y: slot.y * bounds.height, width: slot.width * bounds.width, height: slot.height * bounds.height)
        }
    }

    @objc func updateMode() {
        releaseTouches()
        let isDirect = UIAccessibility.isVoiceOverRunning && mode != .doubleTap
        tracker.mode = isDirect ? mode : .press
        isAccessibilityElement = isDirect
        accessibilityTraits = isDirect ? .allowsDirectInteraction : .none
        accessibilityLabel = L("keypad")
        accessibilityHint = isDirect ? L(mode == .explore ? "keypad.explore.hint" : "keypad.press.hint") : nil
        if #available(iOS 17.0, *) { accessibilityDirectTouchOptions = isDirect ? .silentOnTouch : [] }
        accessibilityElements = isDirect ? nil : layout.keys.compactMap { keyViews[$0] }
        keyViews.values.forEach { $0.updateTexts() }
        UIAccessibility.post(notification: .layoutChanged, argument: nil)
    }

    func releaseTouches() {
        perform(tracker.cancelAll())
        touches = [:]
    }

    // MARK: touches

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            nextTouch += 1
            self.touches[ObjectIdentifier(touch)] = nextTouch
            perform(tracker.began(nextTouch, on: key(at: touch)))
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches { if let id = self.touches[ObjectIdentifier(touch)] { perform(tracker.moved(id, to: key(at: touch))) } }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { end(touches, cancelled: false) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { end(touches, cancelled: true) }

    private func end(_ touches: Set<UITouch>, cancelled: Bool) {
        for touch in touches { if let id = self.touches.removeValue(forKey: ObjectIdentifier(touch)) { perform(tracker.ended(id, cancelled: cancelled)) } }
    }

    private func key(at touch: UITouch) -> PhoneKey? {
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let p = touch.location(in: self)
        return layout.key(x: Double(p.x / bounds.width), y: Double(p.y / bounds.height))
    }

    private func perform(_ events: [TouchTracker.Event]) {
        for event in events {
            switch event {
            case .found(let key):
                if tracker.mode == .explore && Settings.haptics { slide.selectionChanged() }
                if mode != .doubleTap && saysKeyNames { announcer.key(key.name) }
            case .down(let key, let touch):
                feel(key)
                keyViews[key]?.isPressed = true
                sender.down(key, by: .touch(touch))
            case .up(let key, let touch):
                keyViews[key]?.isPressed = false
                sender.up(key, by: .touch(touch))
            case .tap(let key):
                feel(key)
                sender.tap(key)
            }
        }
    }

    /// The 5 feels different, as its dot does on the phone.
    private func feel(_ key: PhoneKey) { if Settings.haptics { (key == .d5 ? firm : light).impactOccurred() } }
}

/// One key: its picture, and a VoiceOver button with the actions for long presses.
private final class KeyView: UIView {
    private let key: PhoneKey, sender: KeySender, announcer: Announcer
    private let face = UIView(), title = UILabel(), subtitle = UILabel(), image = UIImageView()

    var isPressed = false { didSet { updateColor() } }
    var isLatched = false {
        didSet {
            updateColor()
            updateTexts()
        }
    }

    init(key: PhoneKey, sender: KeySender, announcer: Announcer) {
        (self.key, self.sender, self.announcer) = (key, sender, announcer)
        super.init(frame: .zero)
        isUserInteractionEnabled = false        // KeypadView handles the touches
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityIdentifier = "key." + key.rawValue
        face.layer.cornerRadius = 8
        title.font = UIFontMetrics(forTextStyle: .title2).scaledFont(for: .systemFont(ofSize: 24, weight: .semibold), maximumPointSize: 44)
        subtitle.font = UIFontMetrics(forTextStyle: .caption1).scaledFont(for: .systemFont(ofSize: 13), maximumPointSize: 20)
        for label in [title, subtitle] {
            label.textColor = .white
            label.textAlignment = .center
            label.adjustsFontForContentSizeCategory = true
            label.adjustsFontSizeToFitWidth = true
            label.minimumScaleFactor = 0.4
        }
        image.tintColor = .white
        image.contentMode = .scaleAspectFit
        if let (big, small) = key.caption { (title.text, subtitle.text) = (big, small) }
        if let symbol = key.symbol { image.image = UIImage(systemName: symbol) }
        addSubview(face)
        [title, subtitle, image].forEach(face.addSubview)
        updateColor()
        updateTexts()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        face.frame = bounds.insetBy(dx: 2, dy: 2)
        let b = face.bounds.insetBy(dx: 2, dy: 1), hasSubtitle = !(subtitle.text ?? "").isEmpty
        title.frame = hasSubtitle ? CGRect(x: b.minX, y: b.minY, width: b.width, height: b.height * 0.62) : b
        subtitle.frame = CGRect(x: b.minX, y: b.minY + b.height * 0.62, width: b.width, height: b.height * 0.38)
        let side = min(b.width, b.height, 60) * 0.6
        image.frame = CGRect(x: b.midX - side / 2, y: b.midY - side / 2, width: side, height: side)
    }

    private func updateColor() {
        switch key {
        case _ where isPressed || isLatched: face.backgroundColor = .systemBlue
        case .call: face.backgroundColor = UIColor(red: 0, green: 0.42, blue: 0.15, alpha: 1)
        case .end, .endPower: face.backgroundColor = UIColor(red: 0.65, green: 0.05, blue: 0.05, alpha: 1)
        default: face.backgroundColor = UIColor(white: 0.2, alpha: 1)
        }
    }

    func updateTexts() {
        accessibilityLabel = key.name
        accessibilityValue = isLatched ? L("key.held") : nil
    }

    // MARK: VoiceOver

    override func accessibilityActivate() -> Bool {
        if isLatched { setLatch(false) } else { sender.tap(key) }
        return true
    }

    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
        get {
            let long = UIAccessibilityCustomAction(name: L("key.long")) { [weak self] _ in
                guard let self = self else { return false }
                self.sender.longPress(self.key)
                return true
            }
            let hold = UIAccessibilityCustomAction(name: L(isLatched ? "key.release" : "key.hold")) { [weak self] _ in
                guard let self = self else { return false }
                self.setLatch(!self.isLatched)
                return true
            }
            return [long, hold]
        }
        set {}
    }

    private func setLatch(_ on: Bool) {
        sender.setLatch(key, on)
        announcer.status(L(on ? "key.held" : "key.released"))
    }
}
