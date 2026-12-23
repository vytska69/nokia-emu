import UIKit

/// The running phone: buttons of the app on top, below them the phone with its screen and keys.
final class RunViewController: UIViewController {
    private let session: PhoneSession
    private let keypad: KeypadView
    private let close = UIButton(type: .system), pause = UIButton(type: .system), mode = UIButton(type: .system), settings = UIButton(type: .system)
    private var typed: [Int: PhoneKey] = [:]    // keys of the external keyboard that are down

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
        view.accessibilityElements = [session.screen, keypad, close, pause, mode, settings]
        session.onStateChange = { [weak self] in self?.stateChanged() }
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
        if case .stopped(let error) = session.state, view.window != nil {
            let show = { self.showEnd(error) }
            if presentedViewController is UINavigationController { dismiss(animated: false, completion: show) } else if presentedViewController == nil { show() }
        }
    }

    /// The emulator cannot start twice in one process, so the app has to be opened again.
    private func showEnd(_ error: String?) {
        let alert = UIAlertController(title: L(error == nil ? "end.title" : "end.error"), message: [error, L("end.text")].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n"), preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: L("end.close"), style: .default) { _ in exit(0) })
        present(alert, animated: true)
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
        for press in presses {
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
