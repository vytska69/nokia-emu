import UIKit

/// The running phone: buttons of the app on top, below them the phone with its screen and keys.
final class RunViewController: UIViewController {
    private let session: PhoneSession
    private let keypad: KeypadView
    private let close = UIButton(type: .system), pause = UIButton(type: .system), mode = UIButton(type: .system), settings = UIButton(type: .system)
    private let panel = PreparationPanel()
    private var typed: [Int: PhoneKey] = [:]    // keys of the external keyboard that are down
    private var hasShownEnd = false

    init(_ session: PhoneSession) {
        self.session = session
        keypad = KeypadView(phone: session.phone, sender: session.keys, announcer: session.announcer)
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .portrait }
    override var prefersStatusBarHidden: Bool { true }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }
    override var prefersHomeIndicatorAutoHidden: Bool { false }
    override var canBecomeFirstResponder: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        view.accessibilityViewIsModal = true
        for (button, symbol, action) in [(close, "xmark", #selector(stopTapped)), (pause, "pause.fill", #selector(pauseTapped)),
                                         (mode, "hand.tap", #selector(modeTapped)), (settings, "gearshape", #selector(settingsTapped))] {
            button.setImage(UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 22)), for: .normal)
            button.tintColor = .white
            button.addTarget(self, action: action, for: .touchUpInside)
        }
        let bar = UIStackView(arrangedSubviews: [close, pause, mode, settings])
        bar.distribution = .fillEqually
        for v in [bar, keypad] {
            v.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(v)
        }
        view.addSubview(session.screen)         // placed on the keypad view, which knows where the screen of the phone is
        keypad.onLayout = { [weak self] in self?.placeScreen() }
        let safe = view.safeAreaLayoutGuide
        var constraints = [bar.topAnchor.constraint(equalTo: safe.topAnchor), bar.heightAnchor.constraint(equalToConstant: 48),
                           keypad.topAnchor.constraint(equalTo: bar.bottomAnchor), keypad.bottomAnchor.constraint(equalTo: safe.bottomAnchor)]
        for v in [bar, keypad] {
            constraints += [v.leadingAnchor.constraint(equalTo: safe.leadingAnchor), v.trailingAnchor.constraint(equalTo: safe.trailingAnchor)]
        }
        NSLayoutConstraint.activate(constraints)
        panel.translatesAutoresizingMaskIntoConstraints = false
        panel.onCancel = { [session] in session.preparation?.cancel() }
        view.addSubview(panel)                  // over the keys
        NSLayoutConstraint.activate([panel.leadingAnchor.constraint(equalTo: view.leadingAnchor), panel.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                                     panel.bottomAnchor.constraint(equalTo: view.bottomAnchor), panel.heightAnchor.constraint(equalTo: view.heightAnchor, multiplier: 0.5)])
        session.onStateChange = { [weak self] in self?.stateChanged() }
        preparationChanged()
        NotificationCenter.default.addObserver(self, selector: #selector(update), name: Settings.changed, object: nil)
        update()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        placeScreen()
    }

    private func placeScreen() { session.screen.frame = keypad.screenFrame.offsetBy(dx: keypad.frame.minX, dy: keypad.frame.minY) }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        becomeFirstResponder()
        // iOS holds back touches near the edges to see whether they become a gesture; keys must go down at once
        view.window?.gestureRecognizers?.forEach { $0.delaysTouchesBegan = false }
        stateChanged()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        letGo()
    }

    private func letGo() {
        typed = [:]
        keypad.releaseTouches()
        session.keys.releaseAll()
    }

    @objc private func update() {
        keypad.saysKeyNames = Settings.keyNames == .always || (Settings.keyNames == .automatic && (Settings.keypadMode == .explore || Settings.readsScreen(session.phone)))
        keypad.look = Settings.look
        keypad.mode = Settings.keypadMode
        keypad.updateMode()
        close.accessibilityLabel = L("run.stop")
        mode.accessibilityLabel = L("mode")
        mode.accessibilityValue = L("mode." + Settings.keypadMode.rawValue)
        mode.accessibilityHint = L("mode.hint")
        settings.accessibilityLabel = L("settings")
        updatePause()
    }

    private func updatePause() {
        var isPaused = false
        if case .paused = session.state { isPaused = true }
        pause.accessibilityLabel = L(isPaused ? "run.continue" : "run.pause")
        pause.setImage(UIImage(systemName: isPaused ? "play.fill" : "pause.fill"), for: .normal)
    }

    private func stateChanged() {
        updatePause()
        if case .stopped(let error) = session.state, view.window != nil, !hasShownEnd {
            hasShownEnd = true
            let show = { self.showEnd(error) }
            // also in place of another message, or the user would stay on a phone that no longer answers
            if presentedViewController != nil { dismiss(animated: false, completion: show) } else { show() }
        }
    }

    /// The emulator cannot start twice in one process, so the app has to be opened again.
    private func showEnd(_ error: String?) {
        let alert = UIAlertController(title: L(error == nil ? "end.title" : "end.error"), message: [error, L("end.text")].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n"), preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: L("end.close"), style: .default) { _ in exit(0) })
        present(alert, animated: true)
    }

    // MARK: preparation

    func prepare(_ plan: PhoneSetup.Plan) {
        session.prepare(plan)
        preparationChanged()
    }

    /// While the app presses the keys the user cannot; he hears what is going on and can stop it.
    private func preparationChanged() {
        guard isViewLoaded else { return }
        session.preparation?.onChange = { [weak self] in self?.preparationChanged() }
        let isWorking = session.preparation?.isWorking == true, wasShown = !panel.isHidden
        panel.isHidden = !isWorking
        keypad.isUserInteractionEnabled = !isWorking
        if isWorking { panel.show(session.preparation!.step) }
        if isWorking != wasShown || view.accessibilityElements == nil {
            view.accessibilityElements = isWorking ? [panel, close, pause] : [session.screen, keypad, close, pause, mode, settings]
            [mode, settings].forEach { $0.isEnabled = !isWorking }
            UIAccessibility.post(notification: .screenChanged, argument: isWorking ? panel.text : session.screen)
        }
        guard !isWorking, wasShown, let preparation = session.preparation else { return }
        session.preparationEnded()
        guard case .stopped = session.state else {
            switch preparation.state {
            case .done(let readerTalks): tell(L("prepare.done"), L(readerTalks ? "prepare.done.reader" : "prepare.done.phone"))
            case .stuck(let why):
                let alert = UIAlertController(title: L("prepare.stuck"), message: why, preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: L("prepare.again"), style: .default) { [weak self] _ in self?.prepare(preparation.plan) })
                alert.addAction(UIAlertAction(title: L("prepare.myself"), style: .cancel))
                present(alert, animated: true)
            default: session.announcer.status(L("cancelled"))
            }
            return
        }
    }

    // MARK: buttons

    @objc private func stopTapped() {
        letGo()
        ask(L("run.stop"), L("run.stop.text"), L("run.stop")) { [session] in session.stop() }
    }

    @objc private func pauseTapped() {
        letGo()
        session.togglePause()
        if case .paused = session.state { session.announcer.status(L("run.paused")) } else { session.announcer.status(L("run.running")) }
    }

    @objc private func modeTapped() {
        let all = KeypadMode.allCases
        Settings.keypadMode = all[(all.firstIndex(of: Settings.keypadMode)! + 1) % all.count]
        session.announcer.status(L("mode." + Settings.keypadMode.rawValue))
    }

    @objc private func settingsTapped() {
        let page = UINavigationController(rootViewController: SettingsViewController(phone: session.phone))
        page.modalPresentationStyle = .fullScreen
        present(page, animated: true)
    }

    // MARK: external keyboard

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var rest = Set<UIPress>()
        for press in presses where session.preparation?.isWorking != true {
            guard let key = press.key, key.modifierFlags.isDisjoint(with: [.command, .control, .alternate]),
                  let phoneKey = KeyboardMap.key(usage: key.keyCode.rawValue, shift: key.modifierFlags.contains(.shift), phone: session.phone) else {
                rest.insert(press)
                continue
            }
            if typed.updateValue(phoneKey, forKey: key.keyCode.rawValue) == nil { session.keys.down(phoneKey, by: .keyboard) }
        }
        if !rest.isEmpty { super.pressesBegan(rest, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = releaseKeys(presses)
        if !rest.isEmpty { super.pressesEnded(rest, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = releaseKeys(presses)
        if !rest.isEmpty { super.pressesCancelled(rest, with: event) }
    }

    private func releaseKeys(_ presses: Set<UIPress>) -> Set<UIPress> {
        presses.filter { press in
            guard let code = press.key?.keyCode.rawValue, let phoneKey = typed.removeValue(forKey: code) else { return true }
            session.keys.up(phoneKey, by: .keyboard)
            return false
        }
    }
}

/// Covers the keys while the app prepares the phone.
private final class PreparationPanel: UIView {
    let text = UILabel()
    var onCancel: (() -> Void)?

    init() {
        super.init(frame: .zero)
        isHidden = true
        backgroundColor = .black
        text.font = .preferredFont(forTextStyle: .title3)
        text.adjustsFontForContentSizeCategory = true
        text.textColor = .white
        text.numberOfLines = 0
        text.accessibilityTraits = [.staticText, .updatesFrequently]
        text.accessibilityIdentifier = "prepare.step"
        let button = UIButton(type: .system)
        button.setTitle(L("prepare.stop"), for: .normal)
        button.setTitleColor(.white, for: .normal)
        button.titleLabel?.font = .preferredFont(forTextStyle: .title3)
        button.titleLabel?.adjustsFontForContentSizeCategory = true
        button.addAction(UIAction { [weak self] _ in self?.onCancel?() }, for: .touchUpInside)
        button.accessibilityIdentifier = "prepare.stop"
        let stack = UIStackView(arrangedSubviews: [text, button])
        (stack.axis, stack.spacing) = (.vertical, 24)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 24), stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -24),
                                     stack.centerYAnchor.constraint(equalTo: centerYAnchor), button.heightAnchor.constraint(greaterThanOrEqualToConstant: 60)])
        accessibilityElements = [text, button]
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ step: String) { text.text = step }
}
