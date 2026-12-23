import NokiaImport
import UIKit
import UniformTypeIdentifiers

/// Documents/Phones: visible in the Files app, so that the user can keep copies of his phones. Not in iCloud backups, as each is 300 MB.
let phonesFolder: URL = {
    var url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Phones", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? url.setResourceValues(values)
    return url
}()

final class PhoneListViewController: FormViewController {
    override var pageTitle: String { L("app.title") }

    override func makeSections() -> [Section] {
        [Section(nil, footer: L("list.footer"), Phone.allCases.map { phone in
            let store = PhoneStore(phone: phone, in: phonesFolder)
            let state = PhoneSession.current?.phone == phone ? L("state.started") : L(store.isReady ? "state.ready" : "state.empty")
            return .link(phone.name, state) { [weak self] in self?.navigationController?.pushViewController(PhoneViewController(phone, store), animated: true) }
        }), Section(nil, [
            .link(L("settings")) { [weak self] in self?.navigationController?.pushViewController(SettingsViewController(phone: nil), animated: true) },
            .link(L("help")) { [weak self] in self?.navigationController?.pushViewController(HelpViewController(), animated: true) },
            .link(L("licences")) { [weak self] in self?.navigationController?.pushViewController(LicencesViewController(), animated: true) },
        ])]
    }
}

final class PhoneViewController: FormViewController, UIDocumentPickerDelegate {
    private enum Pick { case firmware, applications }

    private let phone: Phone, store: PhoneStore
    private var pick = Pick.firmware
    private let announcer = Announcer()

    init(_ phone: Phone, _ store: PhoneStore) {
        (self.phone, self.store) = (phone, store)
        super.init()
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override var pageTitle: String { phone.name }

    private var isStarted: Bool { PhoneSession.current?.phone == phone }

    override func viewDidLoad() {
        super.viewDidLoad()
        // JIT is switched on from another app
        NotificationCenter.default.addObserver(self, selector: #selector(cameBack), name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    private var isShown: Bool { viewIfLoaded?.window != nil && presentedViewController == nil }

    @objc private func cameBack() {
        guard isShown else { return }
        reload()
        #if !NOKIA_FAKE_ENGINE
        if askedForJIT { waitForJIT(20) }
        #endif
    }

    #if !NOKIA_FAKE_ENGINE
    private var askedForJIT = false

    /// StikDebug has to run its script universal.js for this app: from iOS 26 on code only runs in memory that the script prepares. By
    /// itself it chooses scripts for apps it knows. The address is the one of its HomeView.swift (github.com/StephenDev0/StikDebug).
    private func askForJIT() {
        var address = URLComponents()
        (address.scheme, address.host) = ("stikdebug", "enable-jit")
        address.queryItems = [URLQueryItem(name: "bundle-id", value: Bundle.main.bundleIdentifier),
                              URLQueryItem(name: "pid", value: String(getpid())), URLQueryItem(name: "script-name", value: "universal.js")]
        guard let url = address.url else { return }
        UIApplication.shared.open(url) { [weak self] opened in
            self?.askedForJIT = opened
            if !opened { self?.tell(L("jit.noStikDebug"), L("jit.noStikDebug.text")) }
        }
    }

    /// The debugger may come some seconds after the app is back on the screen.
    private func waitForJIT(_ seconds: Int) {
        guard askedForJIT, isShown, !isStarted, seconds > 0 else { return }
        if QemuEngine.shared.isJITAvailable {
            askedForJIT = false
            reload()
            announcer.status(L("jit.isOn"))
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.waitForJIT(seconds - 1) }
        }
    }

    private var jitSection: Section {
        if QemuEngine.shared.isJITAvailable { return Section(nil, footer: L("jit.on.footer"), [.text(L("jit"), L("jit.on"))]) }
        let why = QemuEngine.shared.lastError
        let footer = why.contains("universal.js") ? L("jit.off.script") : L("jit.off.footer") + (why.isEmpty ? "" : "\n\(why)")
        return Section(nil, footer: footer, [.text(L("jit"), L("jit.off")), .action(L("jit.ask")) { [weak self] in self?.askForJIT() }])
    }
    #endif

    override func makeSections() -> [Section] {
        let ready = store.isReady, started = isStarted
        var sections = [Section(nil, footer: ready ? nil : L("phone.needsFirmware"), [
            .action(L(started ? "phone.return" : "phone.start"), enabled: ready) { [weak self] in self?.start() },
        ]), Section(nil, footer: L("prepare.footer"), [
            .action(L("prepare"), enabled: ready) { [weak self] in self?.choosePreparation() },
        ])]
        #if !NOKIA_FAKE_ENGINE
        if !started { sections.append(jitSection) }
        #endif
        let version = Importer(folder: store.folder).prepared?.version
        sections.append(Section(L("firmware"), footer: L("firmware.footer"), [
            .text(L(ready ? "firmware.present" : "firmware.missing"), version),
            .action(L("firmware.fromFolder"), enabled: !started) { [weak self] in self?.chooseFirmware([.folder]) },
            .action(L("firmware.fromFile"), enabled: !started) { [weak self] in self?.chooseFirmware([.zip, .data]) },
        ]))
        // The phone writes to the card while it runs.
        let items = started ? [] : store.cardItems.filter { !$0.isFolder }
        sections.append(Section(L("card"), footer: L(started ? "card.busy" : "card.footer"), [
            .action(L("card.add"), enabled: !started) { [weak self] in self?.open(.applications, [.item], several: true) },
        ] + items.map { item in
            .removable(item.name, ByteCountFormatter.string(fromByteCount: Int64(item.size), countStyle: .file)) { [weak self] in self?.remove(item.name) }
        }))
        if ready && !started {
            sections.append(Section(L("safety"), footer: L(store.wasInterrupted ? "backup.interrupted" : "backup.footer"), [
                .action(L("backup.restore"), enabled: store.hasBackup) { [weak self] in
                    self?.ask(L("backup.restore"), L("backup.restore.question"), L("backup.restore"), destructive: true) { self?.restore() }
                },
                .action(L("phone.delete"), destructive: true) { [weak self] in
                    self?.ask(L("phone.delete"), L("phone.delete.question"), L("delete"), destructive: true) { self?.erase() }
                },
            ]))
        }
        return sections
    }

    // MARK: start

    private func start() {
        do {
            if let session = PhoneSession.current {
                guard session.phone == phone else { return tell(L("start.other"), L("start.other.text", session.phone.name)) }
                show(session)
                return
            }
            show(try PhoneSession.start(phone, store: store))
        } catch { tell(L("start.failed"), describe(error)) }
    }

    @discardableResult
    private func show(_ session: PhoneSession) -> RunViewController {
        let page = RunViewController(session)
        page.modalPresentationStyle = .fullScreen
        present(page, animated: true)
        return page
    }

    private func choosePreparation() {
        if let session = PhoneSession.current, session.phone == phone, session.preparation?.isWorking == true {
            show(session)
            return
        }
        let names = store.cardItems.filter { !$0.isFolder && ReaderPackages.isPackage($0.name) }.map(\.name)
        navigationController?.pushViewController(PrepareViewController(packages: names) { [weak self] plan in
            guard let self = self else { return }
            self.navigationController?.popViewController(animated: false)
            do {
                if let session = PhoneSession.current, session.phone != self.phone {
                    return self.tell(L("start.other"), L("start.other.text", session.phone.name))
                }
                let page = self.show(try PhoneSession.current ?? PhoneSession.start(self.phone, store: self.store))
                page.prepare(plan)
            } catch { self.tell(L("start.failed"), describe(error)) }
        }, animated: true)
    }

    // MARK: files

    private func chooseFirmware(_ types: [UTType]) {
        guard store.isReady else { return open(.firmware, types, several: false) }
        ask(L("firmware.replace"), L("firmware.replace.text"), L("continue"), destructive: true) { [weak self] in self?.open(.firmware, types, several: false) }
    }

    private func open(_ what: Pick, _ types: [UTType], several: Bool) {
        pick = what
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types)
        picker.allowsMultipleSelection = several
        picker.delegate = self
        present(picker, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let first = urls.first else { return }
        let store = self.store
        switch pick {
        case .firmware:
            work(L("import.title")) { page in
                try store.importFirmware(from: first, progress: { p in page.show(p.message(in: Settings.language == .lt ? .lithuanian : .english), p.fraction) }, isCancelled: { page.isCancelled })
                return L("import.done")
            }
        case .applications:
            work(L("card.adding")) { page in
                let names = try store.addApplications(from: urls, isCancelled: { page.isCancelled })
                return names.isEmpty ? L("card.nothing") : L("card.added", names.joined(separator: ", "))
            }
        }
    }

    /// Runs `job` away from the main thread, behind a page with the progress and a button to cancel.
    private func work(_ title: String, _ job: @escaping (ProgressViewController) throws -> String) {
        let page = ProgressViewController(title: title, announcer: announcer)
        page.isModalInPresentation = true
        UIApplication.shared.isIdleTimerDisabled = true
        present(page, animated: true) {
            DispatchQueue.global(qos: .userInitiated).async {
                let result = Result { try job(page) }
                DispatchQueue.main.async {
                    UIApplication.shared.isIdleTimerDisabled = false
                    self.dismiss(animated: true) {
                        self.reload()
                        switch result {
                        case .success(let text): self.tell(title, text)
                        case .failure(ImportError.cancelled): self.announcer.status(L("cancelled"))
                        case .failure(let error): self.tell(L("failed"), describe(error))
                        }
                    }
                }
            }
        }
    }

    private func remove(_ name: String) {
        do { try store.removeFromCard(name) } catch { tell(L("failed"), describe(error)) }
        reload()
    }

    private func restore() {
        do {
            try store.restoreBackup()
            announcer.status(L("backup.restored"))
        } catch { tell(L("failed"), describe(error)) }
        reload()
    }

    private func erase() {
        do { try store.deleteAll() } catch { tell(L("failed"), describe(error)) }
        reload()
    }
}

final class ProgressViewController: UIViewController {
    private let label = UILabel(), bar = UIProgressView(progressViewStyle: .default), button = UIButton(type: .system)
    private let heading: String, announcer: Announcer
    private let lock = NSLock()
    private var cancelled = false, said = ""

    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }

    init(title: String, announcer: Announcer) {
        (heading, self.announcer) = (title, announcer)
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        let top = UILabel()
        top.text = heading
        top.font = .preferredFont(forTextStyle: .title2)
        top.accessibilityTraits = .header
        label.font = .preferredFont(forTextStyle: .body)
        for l in [top, label] { (l.numberOfLines, l.adjustsFontForContentSizeCategory) = (0, true) }
        bar.accessibilityLabel = heading
        button.setTitle(L("cancel"), for: .normal)
        button.titleLabel?.font = .preferredFont(forTextStyle: .title3)
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 60).isActive = true
        button.addAction(UIAction { [weak self] _ in self?.cancel() }, for: .touchUpInside)
        let stack = UIStackView(arrangedSubviews: [top, label, bar, button])
        (stack.axis, stack.spacing) = (.vertical, 24)
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 24), stack.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -24),
                                     stack.centerYAnchor.constraint(equalTo: safe.centerYAnchor)])
    }

    private func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
        button.isEnabled = false
    }

    override func accessibilityPerformEscape() -> Bool {
        cancel()
        return true
    }

    /// From any thread. VoiceOver says every new step once, and the percentage when the user goes to the bar.
    func show(_ step: String, _ fraction: Double) {
        DispatchQueue.main.async {
            self.label.text = step
            self.bar.progress = Float(fraction)
            if step != self.said { self.announcer.status(step) }
            self.said = step
        }
    }
}
