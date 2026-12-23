import Foundation

/// "Prepare the phone": ios/Setup presses the keys of the running phone and reads its screen until Mobile Speak talks.
final class Preparation {
    enum State { case working, done(readerTalks: Bool), stuck(String), cancelled }

    let plan: PhoneSetup.Plan
    let link: LivePhone
    /// Both on the main thread.
    private(set) var state = State.working { didSet { onChange?() } }
    private(set) var step = L("prepare.starting") { didSet { onChange?() } }
    var onChange: (() -> Void)?
    var isWorking: Bool { if case .working = state { return true } else { return false } }

    init(plan: PhoneSetup.Plan, link: LivePhone) { (self.plan, self.link) = (plan, link) }

    /// pace: how many times slower than a computer the phone may be. installed: a package is in the phone now. finished: on the main thread.
    func start(flash: URL, pace: Double, say: @escaping (String) -> Void, installed: @escaping (String) -> Void, finished: @escaping () -> Void) {
        let isLithuanian = Settings.language == .lt
        func text(_ m: SetupMessage) -> String { isLithuanian ? m.lt : m.en }
        let end = { (state: State) in
            DispatchQueue.main.async {
                finished()
                self.state = state
            }
        }
        let thread = Thread { [plan, link] in
            guard let reader = makeScreenReader(flash: flash) else { return end(.stuck(L("prepare.noFonts"))) }
            let hands = PhoneHands(link: link, reader: reader)
            hands.pace = pace
            hands.clock = { link.clock }
            hands.isCancelled = { link.isCancelled }
            let setup = PhoneSetup(hands: hands, plan: plan) { message in
                DispatchQueue.main.async {
                    self.step = text(message)
                    say(self.step)
                }
            }
            setup.installed = { name in DispatchQueue.main.async { installed(name) } }
            do {
                try setup.run()
                end(link.isCancelled ? .cancelled : .done(readerTalks: plan.reader != nil))
            } catch SetupError.stuck(let message, let screen) {
                end(link.isCancelled ? .cancelled : .stuck(text(message) + (screen.isEmpty ? "" : "\n\n" + L("prepare.onScreen", screen))))
            } catch { end(.cancelled) }
        }
        thread.stackSize = 4 << 20              // the half megabyte of an ordinary thread is little for the font programs
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    func cancel() { link.cancel() }
}

/// Asks which files of the memory card are the screen reader and its voice.
final class PrepareViewController: FormViewController {
    private let packages: [String], begin: (PhoneSetup.Plan) -> Void
    private var reader: String?, voice: String?

    init(packages: [String], begin: @escaping (PhoneSetup.Plan) -> Void) {
        (self.packages, self.begin) = (packages, begin)
        (reader, voice) = (ReaderPackages.reader(in: packages), ReaderPackages.voice(in: packages))
        super.init()
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override var pageTitle: String { L("prepare") }

    override func makeSections() -> [Section] {
        func choices(_ chosen: String?, _ set: @escaping (String?) -> Void) -> [Row] {
            let all: [String?] = packages + [nil]
            return all.map { name in .choice(name ?? L("prepare.none"), selected: name == chosen) { [weak self] in set(name); self?.reload() } }
        }
        var sections = [Section(nil, [.text(L("prepare.text"))])]
        if packages.isEmpty {
            sections.append(Section(nil, [.text(L("prepare.noPackages"))]))
        } else {
            sections.append(Section(L("prepare.reader"), footer: L("prepare.reader.footer"), choices(reader) { [weak self] in self?.reader = $0 }))
            if reader != nil { sections.append(Section(L("prepare.voice"), choices(voice) { [weak self] in self?.voice = $0 })) }
        }
        sections.append(Section(nil, footer: L("prepare.start.footer"), [.action(L("prepare.start")) { [weak self] in self?.go() }]))
        return sections
    }

    private func go() {
        var plan = PhoneSetup.Plan()
        plan.reader = reader
        plan.voice = reader == nil || voice == reader ? nil : voice
        plan.voiceName = ReaderPackages.voiceName(of: plan.voice)
        begin(plan)
    }
}
