import UIKit

/// One phone, as its real front or as a grid of large plain keys, with a place for its screen. All touches are handled here, by place, so
/// that fingers can press several keys and hold them; the key views only draw, and are what VoiceOver moves through in the double-tap mode.
final class KeypadView: UIView {
    let layout: KeypadLayout
    private let phone: Phone
    private let sender: KeySender
    private let tracker = TouchTracker()
    private let announcer: Announcer
    private var keyViews: [PhoneKey: KeyView] = [:]
    private let picture = FrontView()
    private var places: [(key: PhoneKey, frame: CGRect)] = []   // where a finger presses the keys
    private var areas: [DirectArea] = []
    private var touches: [ObjectIdentifier: Int] = [:], nextTouch = 0
    private let light = UIImpactFeedbackGenerator(style: .light), firm = UIImpactFeedbackGenerator(style: .rigid), slide = UISelectionFeedbackGenerator()

    private(set) var screenFrame = CGRect.zero
    var onLayout: (() -> Void)?
    var look = Settings.Look.phone { didSet { if look != oldValue { setNeedsLayout() } } }

    /// Whether the name of a key is said when a finger comes to it.
    var saysKeyNames = true
    var mode = KeypadMode.doubleTap { didSet { if mode != oldValue { updateMode() } } }

    init(phone: Phone, sender: KeySender, announcer: Announcer) {
        (self.phone, layout) = (phone, phone.layout)
        (self.sender, self.announcer) = (sender, announcer)
        super.init(frame: .zero)
        isMultipleTouchEnabled = true
        backgroundColor = .black
        addSubview(picture)
        for slot in layout.slots {
            let view = KeyView(key: slot.key, sender: sender, announcer: announcer)
            keyViews[slot.key] = view
            addSubview(view)
        }
        sender.onLatchChange = { [weak self] key, on in self?.keyViews[key]?.isLatched = on }
        NotificationCenter.default.addObserver(self, selector: #selector(updateMode), name: UIAccessibility.voiceOverStatusDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(updateContrast), name: UIAccessibility.darkerSystemColorsStatusDidChangeNotification, object: nil)
        updateMode()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }
        let old = places.map(\.frame)
        let parts: [(part: PhoneFront.Part, box: CGRect)]
        if look == .phone {
            let front = PhoneFront(phone, width: Double(bounds.width), height: Double(bounds.height), highContrast: UIAccessibility.isDarkerSystemColorsEnabled)
            picture.front = front
            places = front.keys.map { ($0.key, $0.touch.rect) }
            front.keys.forEach { keyViews[$0.key]?.outline = $0.outline }
            parts = front.parts.map { ($0.part, $0.box.rect) }
            screenFrame = front.screen.rect
        } else {
            // the keys take the larger part of the whole page, on which the buttons of the app have 48 points
            let height = min(bounds.height, (bounds.height + 48) * 0.62), top = bounds.height - height
            places = layout.slots.map { ($0.key, CGRect(x: $0.x * bounds.width, y: top + $0.y * height, width: $0.width * bounds.width, height: $0.height * height)) }
            keyViews.values.forEach { $0.outline = nil }
            parts = [(.keypad, CGRect(x: 0, y: top, width: bounds.width, height: height))]
            screenFrame = CGRect(x: 0, y: 0, width: bounds.width, height: top)
        }
        picture.isHidden = look != .phone
        picture.frame = bounds
        if places.map(\.frame) != old { releaseTouches() }        // the keys have moved away from under the fingers
        for (key, frame) in places { keyViews[key]?.frame = frame }
        if areas.map(\.part) != parts.map(\.part) {
            areas.forEach { $0.removeFromSuperview() }
            areas = parts.map { DirectArea($0.part) }
            areas.forEach(addSubview)
            updateMode()
        }
        for (area, part) in zip(areas, parts) { area.frame = part.box }
        onLayout?()
    }

    @objc private func updateContrast() {
        keyViews.values.forEach { $0.updateColor() }
        setNeedsLayout()
    }

    @objc func updateMode() {
        releaseTouches()
        let isDirect = UIAccessibility.isVoiceOverRunning && mode != .doubleTap
        tracker.mode = isDirect ? mode : .press
        for area in areas {
            area.isAccessibilityElement = isDirect
            area.accessibilityTraits = isDirect ? .allowsDirectInteraction : .none
            area.accessibilityLabel = area.part == .top ? PhoneKey.power.name : L(area.part == .side ? "keypad.side" : "keypad")
            area.accessibilityHint = isDirect ? L(mode == .explore ? "keypad.explore.hint" : "keypad.press.hint") : nil
            if #available(iOS 17.0, *) { area.accessibilityDirectTouchOptions = isDirect ? .silentOnTouch : [] }
        }
        accessibilityElements = isDirect ? areas : layout.keys.compactMap { keyViews[$0] }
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
        let p = touch.location(in: self)
        return places.first { $0.frame.contains(p) }?.key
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

private extension Area {
    var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

private extension Spot {
    var cg: CGPoint { CGPoint(x: x, y: y) }
}

private extension Ink {
    var color: UIColor { UIColor(red: CGFloat(red), green: CGFloat(green), blue: CGFloat(blue), alpha: CGFloat(alpha)) }
}

private extension Shape {
    var path: UIBezierPath {
        let path = UIBezierPath()
        for step in steps {
            switch step {
            case .move(let p): path.move(to: p.cg)
            case .line(let p): path.addLine(to: p.cg)
            case .curve(let a, let b, let p): path.addCurve(to: p.cg, controlPoint1: a.cg, controlPoint2: b.cg)
            case .close: path.close()
            }
        }
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        return path
    }
}

/// A part of the phone that VoiceOver leaves to the fingers in the direct touch modes. The touches go on to the KeypadView.
private final class DirectArea: UIView {
    let part: PhoneFront.Part

    init(_ part: PhoneFront.Part) {
        self.part = part
        super.init(frame: .zero)
        isMultipleTouchEnabled = true
    }

    required init?(coder: NSCoder) { fatalError("not used") }
}

/// Draws the body of the phone and all its keys.
private final class FrontView: UIView {
    var front: PhoneFront? { didSet { setNeedsDisplay() } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        isUserInteractionEnabled = false
        contentMode = .redraw
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func draw(_ rect: CGRect) {
        guard let front = front, let context = UIGraphicsGetCurrentContext() else { return }
        for mark in front.marks {
            switch mark {
            case .fill(let outline, let paint):
                let colors = paint.inks.map(\.color.cgColor), box = outline.bounds.rect
                guard colors.count > 1, let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: nil) else {
                    paint.inks[0].color.setFill()
                    outline.path.fill()
                    continue
                }
                context.saveGState()
                outline.path.addClip()
                context.drawLinearGradient(gradient, start: box.origin, end: paint.isAcross ? CGPoint(x: box.maxX, y: box.minY) : CGPoint(x: box.minX, y: box.maxY), options: [])
                context.restoreGState()
            case .line(let outline, let ink, let width):
                let path = outline.path
                path.lineWidth = CGFloat(width)
                ink.color.setStroke()
                path.stroke()
            case .text(let text, let center, let size, let isBold, let ink):
                let font = UIFont.systemFont(ofSize: CGFloat(size), weight: isBold ? .bold : .medium)
                let string = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: ink.color])
                // the middle of the capital letters is what stands on the point
                string.draw(at: CGPoint(x: center.cg.x - string.size().width / 2, y: center.cg.y + font.capHeight / 2 - font.ascender))
            }
        }
    }
}

/// One key: its plain picture or, on the front of the phone, only what lights up when it is pressed; and a VoiceOver button with the actions for long presses.
private final class KeyView: UIView {
    private let key: PhoneKey, sender: KeySender, announcer: Announcer
    private let face = UIView(), title = UILabel(), subtitle = UILabel(), image = UIImageView(), glow = CAShapeLayer()

    /// Of the key on the front of the phone, in the coordinates of the KeypadView; nil for the plain key.
    var outline: Shape? {
        didSet {
            face.isHidden = outline != nil
            setNeedsLayout()
            updateColor()
        }
    }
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
        glow.fillColor = UIColor.systemBlue.withAlphaComponent(0.5).cgColor
        glow.strokeColor = UIColor.white.cgColor
        glow.lineWidth = 2
        glow.actions = ["hidden": NSNull()]     // at once, without fading
        layer.addSublayer(glow)
        addSubview(face)
        [title, subtitle, image].forEach(face.addSubview)
        updateColor()
        updateTexts()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        if let path = outline?.path {
            path.apply(CGAffineTransform(translationX: -frame.minX, y: -frame.minY))
            glow.path = path.cgPath
        }
        face.frame = bounds.insetBy(dx: 2, dy: 2)
        let b = face.bounds.insetBy(dx: 2, dy: 1), hasSubtitle = !(subtitle.text ?? "").isEmpty
        title.frame = hasSubtitle ? CGRect(x: b.minX, y: b.minY, width: b.width, height: b.height * 0.62) : b
        subtitle.frame = CGRect(x: b.minX, y: b.minY + b.height * 0.62, width: b.width, height: b.height * 0.38)
        let side = min(b.width, b.height, 60) * 0.6
        image.frame = CGRect(x: b.midX - side / 2, y: b.midY - side / 2, width: side, height: side)
    }

    func updateColor() {
        glow.isHidden = outline == nil || !(isPressed || isLatched)
        let isContrast = UIAccessibility.isDarkerSystemColorsEnabled
        face.layer.borderColor = UIColor.white.cgColor
        face.layer.borderWidth = isContrast ? 2 : 0
        switch key {
        case _ where isPressed || isLatched: face.backgroundColor = .systemBlue
        case .call: face.backgroundColor = UIColor(red: 0, green: 0.42, blue: 0.15, alpha: 1)
        case .end, .endPower: face.backgroundColor = UIColor(red: 0.65, green: 0.05, blue: 0.05, alpha: 1)
        default: face.backgroundColor = UIColor(white: isContrast ? 0 : 0.2, alpha: 1)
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
