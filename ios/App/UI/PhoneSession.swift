import UIKit

/// The one phone that runs in this process: engine, sound, keys, battery and the way to the background and back.
final class PhoneSession {
    enum State { case running, paused, stopping, stopped(error: String?) }

    /// The engine starts once per process, so a session never goes away again.
    private(set) static var current: PhoneSession?

    let phone: Phone, store: PhoneStore
    let audio = AudioOutput(), announcer = Announcer()
    let screen = ScreenView()
    private(set) lazy var keys = KeySender(now: { CACurrentMediaTime() }, after: { delay, work in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }, send: { [weak self] key, down in self?.send(key, down) })
    private(set) var state = State.running { didSet { onStateChange?() } }
    var onStateChange: (() -> Void)?

    private let engine: PhoneEngine
    private let control = DispatchQueue(label: "engine control", qos: .userInteractive)     // engine calls may wait for the phone
    private var isPausedByUser = false
    private var text: ScreenTextSource?
    private var observers: [NSObjectProtocol] = []

    static func start(_ phone: Phone, store: PhoneStore) throws -> PhoneSession {
        #if NOKIA_FAKE_ENGINE
        let engine = FakeEngine()
        #else
        let engine = QemuEngine.shared
        #endif
        let session = PhoneSession(phone, store, engine)
        try session.start()
        return session
    }

    private init(_ phone: Phone, _ store: PhoneStore, _ engine: PhoneEngine) {
        (self.phone, self.store, self.engine) = (phone, store, engine)
    }

    private func start() throws {
        try store.prepareForStart()
        PhoneSession.current = self
        let screen = self.screen, audio = self.audio
        let text = ScreenTextSource(flash: store.flash) { [weak self] rows in self?.screenRead(rows) }
        self.text = text
        engine.onFrame = { pixels, width, height, stride in
            screen.show(pixels, width: width, height: height, strideBytes: stride)
            text.frame(pixels, width: width, height: height, strideBytes: stride)
        }
        engine.onAudio = { pcm, frames, rate, channels in audio.write(pcm, frames: frames, rate: rate, channels: channels) }
        engine.onExit = { [weak self] status, message in DispatchQueue.main.async { self?.ended(status, message) } }
        announcer.quietTime = { audio.quietTime }
        screen.onKey = { [weak self] in self?.keys.tap($0) }
        screen.onReadAgain = { [weak self] in
            guard let self = self else { return }
            self.announcer.status(self.screen.text ?? "")
        }
        UIDevice.current.isBatteryMonitoringEnabled = true
        for name in [UIDevice.batteryLevelDidChangeNotification, UIDevice.batteryStateDidChangeNotification, Settings.changed] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.settingsChanged() })
        }
        settingsChanged()
        audio.start()
        let battery = Self.battery()
        if !engine.start(store.arguments(battery: battery.percent, charging: battery.charging)) {
            ended(-1, engine.lastError)
        }
        UIApplication.shared.isIdleTimerDisabled = true
    }

    // MARK: keys, battery, text

    private func send(_ key: PhoneKey, _ down: Bool) {
        let engine = self.engine
        control.async { engine.key(key.qcode, down: down) }
    }

    private static func battery() -> (percent: Int, charging: Bool) {
        let device = UIDevice.current
        guard Settings.useDeviceBattery, device.batteryLevel >= 0 else { return (100, false) }
        // never 0: the phone would switch itself off
        return (max(1, Int((device.batteryLevel * 100).rounded())), device.batteryState == .charging || device.batteryState == .full)
    }

    private func settingsChanged() {
        let battery = Self.battery(), engine = self.engine
        control.async { engine.setBattery(percent: battery.percent, charging: battery.charging) }
        let reads = Settings.readsScreen(phone)
        if let text = text, text.isOn != reads {
            text.isOn = reads
            screen.withPicture { text.frame($0, width: $1, height: $2, strideBytes: $1 * 4) }
        }
        if !reads {
            screen.text = nil
            announcer.forgetScreen()
        } else if screen.text == nil {
            screen.text = ""
        }
        screen.accessibilityLabel = L("screen", phone.name)
        screen.accessibilityHint = L("screen.hint")
    }

    private lazy var narrator = ScreenNarrator { L("screen.selected", $0) }

    private func screenRead(_ rows: [ScreenNarrator.Row]) {
        guard Settings.readsScreen(phone) else { return }
        let news = narrator.update(rows)
        screen.text = narrator.everything
        if let news = news { announcer.screen(news) }
    }

    // MARK: pause, background, end

    private var isRunning: Bool { if case .running = state { return true } else { return false } }
    private var isPaused: Bool { if case .paused = state { return true } else { return false } }

    func togglePause() {
        isPausedByUser = isRunning
        if isRunning { pause {} } else { resume() }
    }

    /// `done` comes on the main thread when the flash and the card are written.
    private func pause(_ done: @escaping () -> Void) {
        guard isRunning else { return done() }
        keys.releaseAll()
        state = .paused
        audio.stop()
        let engine = self.engine
        control.async {
            engine.pause(true)
            DispatchQueue.main.async {
                if self.isPaused { self.store.markSaved() }
                done()
            }
        }
    }

    private func resume() {
        guard isPaused else { return }
        try? store.markRunning()
        state = .running
        audio.start()
        settingsChanged()
        let engine = self.engine
        control.async { engine.pause(false) }
    }

    func enterBackground() {
        var task = UIBackgroundTaskIdentifier.invalid
        let end = {
            if task != .invalid { UIApplication.shared.endBackgroundTask(task) }
            task = .invalid
        }
        task = UIApplication.shared.beginBackgroundTask(withName: "save phone", expirationHandler: end)
        if case .stopping = state {
            control.async { DispatchQueue.main.async(execute: end) }     // behind the quit that is under way
        } else {
            pause(end)
        }
    }

    func enterForeground() {
        if !isPausedByUser { resume() }
    }

    func stop() {
        guard isRunning || isPaused else { return }
        keys.releaseAll()
        state = .stopping
        audio.stop()
        let engine = self.engine
        control.async {
            engine.quit()
            DispatchQueue.main.async { self.ended(0, "") }
        }
    }

    /// After `stop`, or when the phone was switched off with its power key. Comes twice when both the call and the callback tell it.
    private func ended(_ status: Int, _ message: String) {
        if case .stopped = state { return }
        if status == 0 { store.markSaved() }
        audio.stop()
        announcer.forgetScreen()
        UIApplication.shared.isIdleTimerDisabled = false
        state = .stopped(error: status == 0 ? nil : message)
    }
}
