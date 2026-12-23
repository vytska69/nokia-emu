import Foundation

/// A sentence for the user in both languages of the app.
public struct SetupMessage: Equatable {
    public let lt: String, en: String
    public init(_ lt: String, _ en: String) { (self.lt, self.en) = (lt, en) }
}

public enum SetupError: Error {
    case cancelled
    /// What did not work, and what the phone's screen says.
    case stuck(SetupMessage, screen: String)
}

/// Prepares a new phone up to a speaking screen reader, with its keys only and by reading its screen, as a person would.
public final class PhoneSetup {
    public struct Plan {
        /// Names of the packages on the memory card. Without them only the phone itself is set up.
        public var voice: String?, reader: String?
        /// What the user's clock says.
        public var now = Date()
        /// The certificate of the package is valid in these years only. The phone's date is put there for the installation, openly and by
        /// the phone's own date setting, and is put right afterwards.
        public var packageYears = 2014...2022
        /// How the voice is called in the settings of Mobile Speak; nil leaves the one it takes itself.
        public var voiceName: String? = "Rosasoft"
        /// Packages that an earlier, interrupted setup has installed already.
        public var done: Set<String> = []
        public init() {}
    }
    enum Direction { case down, up }

    let hands: PhoneHands
    let plan: Plan
    let tell: (SetupMessage) -> Void
    public var trace: (String) -> Void = { _ in }
    /// A package is in the phone now; a later run can leave it out (Plan.done).
    public var installed: (String) -> Void = { _ in }
    private var calendar: Calendar = { var c = Calendar(identifier: .gregorian); c.timeZone = .current; return c }()
    /// The date that the date question gets; changes during the setup.
    private var wanted: Date
    private var installs: Bool { [plan.voice, plan.reader].contains { $0 != nil && !plan.done.contains($0!) } }

    public init(hands: PhoneHands, plan: Plan, tell: @escaping (SetupMessage) -> Void) {
        (self.hands, self.plan, self.tell) = (hands, plan, tell)
        wanted = plan.now
        if installs { wanted = installationDate }
    }

    /// Today's day and month in the last year in which the package can be installed.
    var installationDate: Date {
        let year = calendar.component(.year, from: plan.now)
        if plan.packageYears.contains(year) { return plan.now }
        var d = calendar.dateComponents([.month, .day, .hour, .minute], from: plan.now)
        d.year = plan.packageYears.upperBound
        if d.month == 2, d.day == 29 { d.day = 28 }
        return calendar.date(from: d) ?? plan.now
    }

    // MARK: words of the phone, Lithuanian and English

    enum Words {
        static let region = ["Rinkitės dabart. regioną", "Select current region"]
        static let lithuania = ["Lietuva", "Lithuania"]
        static let date = ["Data:", "Date:"]
        static let time = ["Laikas:", "Time:"]
        static let language = ["Naudoti:", "Use:"]
        static let lithuanian = ["Lietuvių"]
        static let restart = ["Phone needs to be", "Reikia iš naujo", "iš naujo įjungti"]
        static let enhancement = ["Rinkitės priedą", "Select enhancement"]
        static let unlock = ["Atrakinti", "Unlock"]
        static let updates = ["Ar ieškoti. atnaujinimų", "Ar ieškoti atnaujinimų", "Ar priminti vėliau", "check for updates", "Remind later", "Remind you later"]
        static let emergency = ["emergency call", "emergency internet call", "internet call note", "pagalbos skamb", "avarin"]
        static let menu = ["Meniu", "Menu"]
        static let applications = ["Programos", "Applications"]
        static let clock = ["Laikrodis", "Clock"]
        static let settings = ["Parametrai", "Settings"]
        static let dateAndTime = ["Data ir laikas", "Date and time", "Date & time"]
        static let timeRow = ["Laikas", "Time"]
        static let dateRow = ["Data", "Date"]
        /// The reader loses the letters that have grown together in the small "Office" under the icon.
        static let office = ["Raštinė", "Office", "ice", "0 ice", "Oice"]
        static let fileManager = ["Fail. tvark.", "File mgr.", "File manager"]
        static let card = ["NO NAME", "Atminties kort.", "Atminties kortelė", "Memory card"]
        static let ok = ["Gerai", "OK", "Ok"]
        static let codeFactory = ["Code Factory"]
        static let configure = ["Konfigūruoti Mobile Speak", "Configure Mobile Speak"]
        static let start = ["Paleisti Mobile Speak", "Start Mobile Speak"]
        static let stop = ["Sustabdyti Mobile Speak", "Stop Mobile Speak"]
        static let inUse = [", Įjun", ", On", ", Enabled", ", Active"]
        static let setProfile = ["Nustatyti aplinką", "Customize profile"]
        static let voice = ["Balsas", "Voice"]
        static let warning = ["Perspėj. apie saugumą", "Security warning"]
        static let agree = ["Taip", "Yes", "Tęsti", "Continue", "Rinktis", "Select", "Gerai", "OK", "Sutikti", "Accept", "Agree"]
        static let options = ["Funkcijos", "Options"]
        static let close = ["Uždaryti", "Close"]
        static let refused = ["sertifikat", "certificate", "Negalima", "Unable", "nepavyko", "failed", "Expired", "nesuderinam", "not supported"]
        static let no = ["No thanks", "Ne, ačiū"]
    }

    // MARK: the run

    public func run() throws {
        tell(SetupMessage("Telefonas įsijungia. Pirmą kartą tai trunka ilgiau.", "The phone is starting. The first time takes longer."))
        try reachIdle()
        if !showsDate(wanted) { try setClock(to: wanted) }
        guard let reader = plan.reader else { return tell(SetupMessage("Telefonas įjungtas ir paruoštas.", "The phone is on and ready.")) }
        let moved = !calendar.isDate(wanted, inSameDayAs: plan.now)
        if moved {
            tell(SetupMessage("Programos sertifikatas galioja tik iki \(plan.packageYears.upperBound + 1) metų, todėl diegimo metu telefone nustatyta \(plan.packageYears.upperBound) metų data. Po diegimo bus nustatyta tikra data.",
                              "The certificate of the program is valid until \(plan.packageYears.upperBound + 1) only, so during the installation the phone is set to \(plan.packageYears.upperBound). The real date follows afterwards."))
        }
        if let voice = plan.voice, !plan.done.contains(voice) { try install(voice, called: SetupMessage("Diegiamas balsas: \(voice).", "Installing the voice: \(voice).")) }
        if !plan.done.contains(reader) { try install(reader, called: SetupMessage("Diegiamas „Mobile Speak“. Tai trunka kelias minutes.", "Installing Mobile Speak. This takes some minutes.")) }
        // Before the first start of Mobile Speak: its trial time is counted from the real day.
        if moved { try setClock(to: plan.now) }
        tell(SetupMessage("Paleidžiamas „Mobile Speak“ ir parenkamas balsas.", "Starting Mobile Speak and choosing the voice."))
        do { try speakOutside() } catch SetupError.stuck(let m, let screen) {
            // Seen after a setup: the menu does not open any more, or Mobile Speak stays silent. Both were well after a restart.
            trace("restart: \(m.en) \(screen)")
            guard link.restart() else { throw SetupError.stuck(m, screen: screen) }
            tell(SetupMessage("Telefonas įsijungia iš naujo.", "The phone restarts."))
            hands.pause(5)
            try reachIdle()
            if !showsDate(plan.now) { try setClock(to: plan.now) }
            try speakOutside()
        }
        try goIdle()
        tell(SetupMessage("Telefonas paruoštas. „Mobile Speak“ kalba.", "The phone is ready. Mobile Speak is speaking."))
    }

    /// It has to go on speaking outside its own settings, too, before the user is told so.
    func speakOutside() throws {
        try again(2, startSpeech)
        try openMenu()
        hands.pause(5 * hands.pace)
        if speaks() { return }
        try restartReader()
        guard speaks() else {
            throw fail("„Mobile Speak“ įdiegtas, bet nutilo. Gali padėti telefono išjungimas ir įjungimas arba reikėti licencijos.",
                       "Mobile Speak is installed but fell silent. Turning the phone off and on may help, or it needs a licence.", hands.still())
        }
    }

    /// Starts Mobile Speak through its own settings, chooses the voice there and listens whether the phone speaks.
    func startSpeech() throws {
        try openMenu()
        try open(Words.codeFactory)
        let entry = try choose(Words.configure)
        hands.press("ret")
        guard hands.wait(60, for: { $0.title != entry.title }) != nil else { throw fail("Neatsidaro „Mobile Speak“ nustatymai.", "The settings of Mobile Speak do not open.", hands.still()) }
        // the pages about privacy come once
        var s = hands.still(1)
        for _ in 0..<12 where s.softKeys.left.map({ Words.ok.contains($0) }) ?? true {
            try check()
            if s.softKeys.left != nil { hands.pressAndWait("f1", limit: 15) } else { hands.pause(1) }
            s = hands.still(1)
        }
        // the profile in use says so after a comma; its menu leads to its settings
        if let used = s.body.first(where: { l in l.frame.y > 40 && Words.inUse.contains { l.text.contains($0) } }) { try choose([used.text]) }
        try menuEntry("ret", Words.setProfile)
        try choose(Words.voice)
        if let name = plan.voiceName, !hands.still().contains([name]) {
            for _ in 0..<3 where !hands.still().contains([name]) { hands.pressAndWait("ret", limit: 15) }
            try choose([name])
            hands.pressAndWait("f1", limit: 20)
            guard hands.wait(20, for: { $0.contains([name]) && !$0.softKeysAre(Words.ok) }) != nil else { throw fail("Balso pasirinkti nepavyko.", "Could not choose the voice.", hands.still()) }
        }
        for attempt in 0..<2 {
            if speaks() { return }
            if attempt == 0 {
                try openMenu()
                try open(Words.codeFactory)
                let s = hands.still()
                // two entries begin with the same words: Magnifier and Mobile Speak, which is the later one
                if let start = s.body.last(where: { l in Words.start.contains { PhoneSetup.same(l.text, $0) } }) { try choose([start.text], last: true); hands.press("ret"); hands.pause(15 * hands.pace) }
            }
        }
        throw fail("„Mobile Speak“ įdiegtas, bet nekalba. Gali reikėti licencijos.", "Mobile Speak is installed but does not speak. It may need a licence.", hands.still())
    }

    /// On the E52 Mobile Speak has fallen silent after its settings were left. Stop it and start it again with its own two entries. Mobile
    /// Magnifier has the same two, and the names are cut off: Mobile Speak is the first one to stop and the last one to start.
    func restartReader() throws {
        trace("silent: stop Mobile Speak and start it again")
        try openMenu()
        try open(Words.codeFactory)
        try choose(Words.stop)
        hands.press("ret")
        if hands.wait(30, for: { $0.softKeys.left.map { Words.agree.contains($0) } ?? false }) != nil { hands.pressAndWait("f1", limit: 20) }
        hands.pause(5 * hands.pace)
        try goIdle()
        try openMenu()
        try open(Words.codeFactory)
        try choose(Words.start, last: true)
        hands.press("ret")
        hands.pause(15 * hands.pace)
        try goIdle()
        try openMenu()
    }

    /// The note about emergency calls comes up over whatever is there and takes the keys.
    func closeNote(_ s: Screen) -> Bool {
        guard s.contains(Words.emergency), s.softKeysAre(Words.ok) else { return false }
        hands.pressAndWait("f1", limit: 20)
        return true
    }

    /// Opens a menu with this key and takes an entry of it.
    func menuEntry(_ key: String, _ names: [String]) throws {
        for _ in 0..<4 {
            try check()
            if hands.still().body.contains(where: { PhoneSetup.same($0.text, names) }) { break }
            hands.pressAndWait(key, limit: 10)
        }
        try choose(names)
        hands.pressAndWait("ret", limit: 20)
    }

    /// Moves about in a list and listens. The tones of the keys are far shorter than words.
    func speaks() -> Bool {
        for _ in 0..<4 {
            _ = link.secondsWithSound()
            hands.press("down")
            var heard = 0.0
            for _ in 0..<12 {
                hands.pause(0.5)
                heard += link.secondsWithSound()
                if heard > 0.7 { trace(String(format: "heard %.1f s", heard)); return true }
            }
            trace(String(format: "heard %.1f s", heard))
        }
        return false
    }
    private var link: PhoneLink { hands.link }

    func check() throws { if hands.isCancelled() { throw SetupError.cancelled } }

    func fail(_ lt: String, _ en: String, _ s: Screen) -> SetupError { .stuck(SetupMessage(lt, en), screen: s.spoken) }

    /// Answers whatever the phone asks until the idle screen stands there.
    func reachIdle(limit: Double = 300, quiet: Double = 12) throws {
        let end = hands.now() + limit * hands.pace
        var unknown = 0, last: [String] = [], idleSince: Double?, failed = 0
        while hands.now() < end {
            try check()
            let s = hands.still()
            if isIdle(s) {
                // after a start more questions come up over the idle screen, some seconds apart
                if idleSince == nil { idleSince = hands.now() }
                if hands.now() - idleSince! > quiet * hands.pace { return }
                hands.pause(0.3)
                continue
            }
            idleSince = nil
            do { if try answer(s) { unknown = 0; continue } } catch SetupError.stuck(let m, let screen) {
                // something else may have come up in between: look again
                failed += 1
                trace("try \(failed): \(m.en) \(screen)")
                if failed > 3 { throw SetupError.stuck(m, screen: screen) }
                continue
            }
            hands.pause(0.5)
            // the start-up animation and the notes that go away by themselves have no names on the selection keys
            guard s.softKeys.left != nil || s.softKeys.right != nil else { continue }
            unknown = s.signature == last ? unknown + 1 : 0
            last = s.signature
            if unknown > 0, unknown % 6 == 0 {                     // back out; some dialogs do not take the first key
                trace("unknown: " + s.spoken)
                hands.press("f2")
            }
            if unknown > 40 { break }
        }
        throw fail("Telefonas nepasiekė pradinio ekrano.", "The phone did not reach its idle screen.", hands.still())
    }

    func isIdle(_ s: Screen) -> Bool {
        guard let left = s.softKeys.left, Words.menu.contains(left), s.title.map({ !Words.menu.contains($0) }) ?? true else { return false }
        return s.softKeys.right != nil
    }

    /// The questions that can come at any time. False when this is none of them.
    func answer(_ s: Screen) throws -> Bool {
        if let left = s.softKeys.left, Words.unlock.contains(left) {
            // the ordinary keypad lock, which comes by itself after a minute at the idle screen and has no code
            hands.press("f1")
            hands.pause(0.7)
            hands.press("kp_multiply")
            _ = hands.wait(8) { !$0.softKeysAre(Words.unlock) }
        } else if s.contains(Words.emergency), s.softKeys.left != nil {      // a note, which lies on top of the questions below
            _ = hands.pressAndWait("f1", limit: 20)
        } else if s.contains(Words.region) {
            tell(SetupMessage("Pasirenkamas regionas: Lietuva.", "Choosing the region: Lithuania."))
            // the list has a search field: three times key 5 is L; the arrows do it alone when that went wrong
            for _ in 0..<3 { hands.press("5") }
            if hands.wait(12, for: { $0.highlighted?.text.hasPrefix("L") ?? false }) == nil {
                // a slow phone takes the three presses for J, J, J, and shows only what fits: empty the search field, then use the arrows
                for _ in 0..<4 { hands.press("backspace"); hands.pause(0.5 * hands.pace) }
                _ = hands.still(1)
            }
            _ = try choose(Words.lithuania)
            try confirm("f1", gone: Words.region)
        } else if s.contains(Words.date) {
            try setDate(s)
        } else if s.contains(Words.time) {
            try setTime(s)
        } else if s.contains(Words.restart) {
            tell(SetupMessage("Telefonas įsijungia iš naujo.", "The phone restarts."))
            try confirm("f1", gone: Words.restart)
        } else if s.contains(Words.language), s.body.contains(where: { Words.lithuanian.contains($0.text) }) || s.contains(["English"]) {
            tell(SetupMessage("Pasirenkama lietuvių kalba.", "Choosing the Lithuanian language."))
            // Not every phone has it (the English C5-00 has six languages of the west): then English. The list wraps around at its end.
            do { _ = try choose(Words.lithuanian, limit: 25) } catch SetupError.stuck {
                tell(SetupMessage("Šiame telefone lietuvių kalbos nėra, paliekama anglų kalba.", "This phone has no Lithuanian, it stays in English."))
                _ = try choose(["English"], limit: 25)
            }
            try confirm("f1", gone: ["English"])
        } else if s.contains(Words.enhancement) {
            try confirm("f1", gone: Words.enhancement)
        } else if let right = s.softKeys.right, Words.no.contains(right) {
            _ = hands.pressAndWait("f2", limit: 20)
        } else if s.contains(Words.updates) {
            _ = hands.pressAndWait("f2", limit: 20)             // not now, and no reminder: the phone has no network
        } else { return false }
        return true
    }

    /// Presses a key until the dialog with these words has gone. The phone may be busy and answer late, so it is pressed again only
    /// after a long wait.
    func confirm(_ key: String, gone words: [String]) throws {
        for _ in 0..<3 {
            try check()
            trace("press \(key)")
            hands.press(key)
            // the first start keeps the phone busy for a minute, and a second press would answer the next question
            if hands.wait(60, for: { !$0.contains(words) }) != nil { return }
        }
        throw fail("Telefonas neatsako į mygtuką.", "The phone does not answer to a key.", hands.still())
    }

    // MARK: lists and menus

    static func same(_ shown: String, _ name: String) -> Bool {
        // where f and i have grown together the reader may lose the f
        func plain(_ s: String) -> String { s.lowercased().replacingOccurrences(of: "ı", with: "i").filter { $0 != "f" && $0 != " " } }
        let a = plain(shown), b = plain(name)
        if a == b { return true }
        guard a.hasSuffix("…"), a.count > 4 else { return false }
        return b.hasPrefix(a.dropLast())
    }
    static func same(_ shown: String, _ names: [String]) -> Bool { names.contains { same(shown, $0) } }

    /// Moves the highlight to one of these names, in a list or in a menu of icons. Scrolls as long as new rows come.
    @discardableResult
    func choose(_ names: [String], _ direction: Direction = .down, limit: Int = 90, last: Bool = false) throws -> Screen {
        let forth = direction == .down ? "down" : "up"
        var s = hands.still(), first: String?, moved = 0, jumped = false, blind = 0, sent = 0
        for _ in 0..<limit {
            try check()
            if closeNote(s) { s = hands.still(1); continue }
            guard let at = s.highlighted else {
                hands.pause(0.3)
                s = hands.still()
                if s.highlighted == nil { hands.press(forth); s = hands.still(1); blind += 1 }
                if blind > 8 { break }
                continue
            }
            let found = s.body.filter { $0.frame.y > 40 && PhoneSetup.same($0.text, names) }        // not the title
            if let target = last ? found.last : found.first(where: { $0 == at }) ?? found.first {
                if target == at { return s }      // not the title
                let dy = middle(target).y - middle(at).y, dx = middle(target).x - middle(at).x
                if abs(dy) > 8 {
                    // the first time over all the rows between at once, then one by one: entries may have two lines
                    let low = min(at.frame.y, target.frame.y) + 8, high = max(at.frame.y, target.frame.y) - 8
                    let between = low < high ? Set(s.body.filter { (low...high).contains($0.frame.y) && abs($0.frame.x - at.frame.x) < 12 }.map { $0.frame.y }).count : 0
                    sent = jumped || abs(dx) > 60 ? 1 : 1 + between
                    s = move(dy > 0 ? "down" : "up", sent, from: s)
                    jumped = true
                } else { s = move(dx > 0 ? "right" : "left", 1, from: s) }
                continue
            }
            // not on this page: to the last row that is visible, and one more
            if first == nil { first = at.text } else if moved > 4, at.text == first { break }
            // (a whole page: what was scrolled past last is then still on the screen); in a menu of icons one row
            let column = Set(s.body.filter { abs($0.frame.x - at.frame.x) < 12 && $0.frame.y > 40 }.map { $0.frame.y })
            let icons = s.body.contains { abs($0.frame.y - at.frame.y) < 5 && abs(middle($0).x - middle(at).x) > 50 }
            sent = icons ? 1 : max(1, min(column.count - 1, 5))
            s = move(forth, sent, from: s)
            moved += 1
        }
        throw fail("Sąraše nerasta: \(names[0]).", "Not found in the list: \(names[0]).", hands.still())
    }

    // MARK: getting about

    /// To the idle screen from anywhere, with the right selection key (back, close, cancel): the menu key would only hide an application,
    /// which then comes up again in the middle of what it did.
    func goIdle() throws {
        for _ in 0..<20 {
            try check()
            let s = hands.still()
            if isIdle(s) { return }
            trace("to idle from: \(s.title ?? "-")")
            if try answer(s) { continue }
            if s.softKeys.right == nil || hands.pressAndWait("f2", limit: 12) == nil { hands.pressAndWait("home", limit: 12) }
        }
        throw fail("Nepavyko grįžti į pradinį ekraną.", "Could not go back to the idle screen.", hands.still())
    }

    func isMenu(_ s: Screen) -> Bool { s.title.map { Words.menu.contains($0) } ?? false }

    func openMenu() throws {
        for n in 0..<4 {
            try goIdle()
            hands.press(n % 2 == 0 ? "f1" : "home")             // the idle screen names its left key so
            if hands.wait(20, for: isMenu) != nil, isMenu(hands.still()) { return }
        }
        throw fail("Nepavyko atidaryti meniu.", "Could not open the menu.", hands.still())
    }

    /// Selects an entry and opens it; ready when the screen has another title or other contents.
    @discardableResult
    func open(_ names: [String], limit: Double = 30) throws -> Screen {
        for _ in 0..<3 {
            let s = try choose(names)
            hands.press("ret")
            if hands.wait(limit, for: { $0.title != s.title || $0.body.first?.text != s.body.first?.text }) != nil { return hands.still(1, limit: 15) }
        }
        throw fail("Neatsidaro: \(names[0]).", "Does not open: \(names[0]).", hands.still())
    }

    /// The phone may bring something else to the front in the middle of the way, above all in the minutes after its first start. Every
    /// way begins at the idle screen, so it is simply gone again.
    func again(_ times: Int = 3, _ way: () throws -> Void) throws {
        for n in 1...times {
            do { return try way() } catch SetupError.stuck(let m, let screen) {
                trace("try \(n): \(m.en) \(screen)")
                if n == times { throw SetupError.stuck(m, screen: screen) }
            }
        }
    }

    /// Sets the date in the clock application.
    func setClock(to date: Date) throws { try again { try self.setClockOnce(to: date) } }

    private func setClockOnce(to date: Date) throws {
        wanted = date
        try openMenu()
        try open(Words.applications)
        try open(Words.clock)
        for _ in 0..<3 where !Words.dateAndTime.contains(hands.still().title ?? "") {
            hands.press("f1")
            if hands.wait(15, for: { s in s.body.contains { PhoneSetup.same($0.text, Words.settings) } }) != nil { break }
        }
        if !Words.dateAndTime.contains(hands.still().title ?? "") { try open(Words.settings) }
        try choose(Words.dateRow)
        hands.press("ret")
        guard hands.wait(20, for: { self.fields($0, below: Words.date)?.count == 3 }) != nil else { throw fail("Datos pakeisti nepavyko.", "Could not change the date.", hands.still()) }
        try setDate(hands.still())
        // a restart loses the time, too
        try choose(Words.timeRow)
        hands.press("ret")
        guard hands.wait(20, for: { self.fields($0, below: Words.time)?.count == 2 }) != nil else { throw fail("Laiko pakeisti nepavyko.", "Could not change the time.", hands.still()) }
        try setTime(hands.still())
        try goIdle()
    }

    /// File manager, memory card.
    func openCard() throws {
        try openMenu()
        // in the main menu of the E52, in the applications of the C5-00
        if !hands.still().body.contains(where: { PhoneSetup.same($0.text, Words.office) }) { try open(Words.applications) }
        try open(Words.office)
        try open(Words.fileManager)
        if !Words.card.contains(hands.still().title ?? "") { try open(Words.card) }
    }

    /// Installs a package from the memory card with the phone's own installer. Its warnings are passed on to the user.
    func install(_ name: String, called: SetupMessage) throws {
        tell(called)
        // The question about the language may come late, and the restart after it loses the date.
        try goIdle()
        if !showsDate(wanted) { try setClock(to: wanted) }
        try again { try self.installOnce(name) }
        installed(name)
    }

    private func installOnce(_ name: String) throws {
        do {
            try self.openCard()
            let list = try self.choose([name])
            self.hands.press("ret")
            guard self.hands.wait(60, for: { $0.signature != list.signature }) != nil else { throw self.fail("Diegimas neprasideda.", "The installation does not start.", self.hands.still()) }
        }
        try followInstaller(name)
    }

    /// Answers the installer until the list of files is free again.
    func followInstaller(_ name: String) throws {
        let end = hands.now() + 900 * hands.pace
        tell(SetupMessage("Telefonas ruošiasi diegti. Tai gali trukti kelias minutes.", "The phone is preparing the installation. This can take some minutes."))
        var asked = 0, tries = 0, warned = false, freeSince: Double?
        while hands.now() < end {
            try check()
            let s = hands.still(0.5, limit: 4)
            guard let left = s.softKeys.left else { freeSince = nil; hands.pause(0.5); continue }    // preparing, copying
            if Words.options.contains(left) {
                if s.contains(Words.refused), Words.close.contains(s.softKeys.right ?? "") { hands.pressAndWait("f2"); continue }      // the details of a warning
                // the list is free for some seconds between two questions, too
                if asked == 1, Words.card.contains(s.title ?? "") {
                    // after the first question it only prepares; when nothing follows, it has given up without a word
                    if freeSince == nil { freeSince = hands.now() }
                    if hands.now() - freeSince! > 90 * hands.pace { throw fail("Diegimas nutrūko.", "The installation stopped.", s) }
                }
                if asked > 1, Words.card.contains(s.title ?? "") {
                    if freeSince == nil { freeSince = hands.now() }
                    if hands.now() - freeSince! > 10 * hands.pace { trace("installed after \(asked) questions"); return }
                }
                hands.pause(0.5)
                continue
            }
            freeSince = nil
            guard Words.agree.contains(left) else { hands.pause(0.5); continue }
            let note = question(s)
            trace("asked: \(note)")
            if s.contains(Words.warning) {
                if !warned { tell(SetupMessage("Telefonas įspėja: \(note) Diegiama toliau, nes tai jūsų pasirinktas failas.", "The phone warns: \(note) Going on, because you chose this file.")) }
                warned = true
            } else if s.contains(Words.refused) {
                throw fail("Telefonas neįdiegė programos \(name).", "The phone did not install \(name).", s)
            }
            if hands.pressAndWait("f1", limit: 6) == nil {
                // the installer sometimes does not take a key in a new dialog
                tries += 1
                if tries > 12 { throw fail("Telefonas neatsako į mygtuką.", "The phone does not answer to a key.", s) }
            } else { asked += 1; tries = 0 }
        }
        throw fail("Diegimas nesibaigė.", "The installation did not end.", hands.still())
    }

    /// The text of the dialog at the bottom, without the list behind it.
    private func question(_ s: Screen) -> String {
        let head = s.body.last { l in l.text.hasSuffix(":") && l.fontSize >= 17 }?.frame.y ?? 100
        return s.body.filter { $0.frame.y >= head }.map { $0.text }.joined(separator: " ")
    }

    private func middle(_ l: Line) -> (x: Int, y: Int) { (l.frame.x + l.frame.width / 2, l.frame.y + l.frame.height / 2) }

    private func move(_ key: String, _ times: Int, from s: Screen) -> Screen {
        trace("move \(key) \(times) from \(s.highlighted?.text ?? "-")")
        for _ in 0..<times { hands.press(key) }
        // the highlight must have moved; when the phone is busy that comes late
        _ = hands.wait(15) { $0.signature != s.signature }
        return hands.still(times > 1 ? 0.8 : 0.4)
    }

    // MARK: date and time

    /// The fields of a date or time editor, for example 2010 -10 -12 or 03 /06 /2011, as numbers from left to right.
    func fields(_ s: Screen, below words: [String]) -> [Int]? {
        guard let label = s.body.first(where: { l in words.contains { l.text.hasPrefix($0) } }) else { return nil }
        let text = s.body.filter { $0.frame.y > label.frame.y + 10 }.map { $0.text }.joined(separator: " ")
        let numbers = text.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        return numbers.isEmpty ? nil : numbers
    }

    /// Compares the date on the idle screen, whatever its order. True when none is shown.
    func showsDate(_ date: Date) -> Bool {
        let d = calendar.dateComponents([.year, .month, .day], from: date)
        for l in hands.still().body {
            let n = l.text.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
            if n.count == 3, n.contains(where: { $0 > 1999 }) {
                let same = n.sorted() == [d.year!, d.month!, d.day!].sorted()
                if !same { trace("the phone shows the date \(l.text)") }
                return same
            }
        }
        return true
    }

    func setDate(_ s: Screen) throws {
        let d = calendar.dateComponents([.year, .month, .day], from: wanted)
        guard let old = fields(s, below: Words.date), old.count == 3 else { hands.pause(0.5); return }
        tell(SetupMessage(String(format: "Nustatoma data: %04d-%02d-%02d.", d.year!, d.month!, d.day!), String(format: "Setting the date: %04d-%02d-%02d.", d.year!, d.month!, d.day!)))
        let yearFirst = old[0] > 31
        try enter(yearFirst ? [(d.year!, 4), (d.month!, 2), (d.day!, 2)] : [(d.day!, 2), (d.month!, 2), (d.year!, 4)], Words.date)
        try confirm("f1", gone: Words.date)
    }

    func setTime(_ s: Screen) throws {
        let now = calendar.dateComponents([.hour, .minute], from: Date())
        guard let old = fields(s, below: Words.time), old.count == 2 else { hands.pause(0.5); return }
        let text = s.body.map { $0.text }.joined(separator: " ").lowercased()
        let twelve = text.contains(" am") || text.contains(" pm")
        let hour = twelve ? (now.hour! + 11) % 12 + 1 : now.hour!
        tell(SetupMessage(String(format: "Nustatomas laikas: %02d:%02d.", now.hour!, now.minute!), String(format: "Setting the time: %02d:%02d.", now.hour!, now.minute!)))
        try enter([(hour, 2), (now.minute!, 2)], Words.time)
        if twelve, let t = hands.still().body.map({ $0.text }).joined(separator: " ").lowercased() as String?, t.contains(" pm") != (now.hour! >= 12) {
            _ = hands.pressAndWait("kp_multiply", limit: 10)
        }
        try confirm("f1", gone: Words.time)
    }

    /// Types the numbers and compares what the phone shows. The editor goes to the next field by itself after the last digit of one.
    func enter(_ numbers: [(value: Int, digits: Int)], _ words: [String]) throws {
        // the numbers and which one is marked, without the cursor
        func digits(_ s: Screen) -> [String] { s.body.map { ($0.isHighlighted ? "*" : "") + $0.text.filter { $0.isNumber } } }
        for _ in 0..<4 {
            try check()
            if closeNote(hands.still()) { _ = hands.still(1) }
            // To the first field with the arrow, which goes round from the first to the last. The mark counts only after an arrow has moved it:
            // with Mobile Speak running the first one works late, and the picture before it would be believed. A half typed number has a
            // cursor instead of the mark and does not let the arrows out: fill it up. (No waiting for a still screen, the cursor blinks.)
            func atFirst(_ s: Screen) -> Bool {
                guard let label = s.body.first(where: { l in words.contains { l.text.hasPrefix($0) } }) else { return false }
                let value = s.body.filter { $0.frame.y > label.frame.y + 10 }.sorted { $0.frame.x < $1.frame.x }
                return value.first?.isHighlighted == true && !value.dropFirst().contains { $0.isHighlighted }    // (what touches is one line)
            }
            var unmoved = 0
            for n in 0..<16 {
                if n > 0, unmoved == 0, atFirst(hands.read()) {
                    hands.pause(0.7 * hands.pace)
                    if atFirst(hands.read()) { break }
                }
                let before = digits(hands.read())
                hands.press(unmoved > 1 ? "0" : "left")
                unmoved = hands.wait(4, for: { digits($0) != before }) == nil ? unmoved + 1 : 0
                hands.pause(0.3 * hands.pace)
            }
            var first = true
            for n in numbers {
                // with Mobile Speak running the phone loses keys that come too soon after each other
                for c in String(format: "%0\(n.digits)d", n.value) {
                    let before = digits(hands.read())
                    hands.press(String(c))
                    // Each digit changes what is shown. A slow phone has lost the first one after a pause.
                    if hands.wait(4, for: { digits($0) != before }) == nil, first { trace("again \(c)"); hands.press(String(c)); _ = hands.wait(4) { digits($0) != before } }
                    first = false
                    hands.pause(0.15)                              // no longer: the editor closes a half typed number by itself
                }
            }
            if hands.wait(15, for: { self.fields($0, below: words) == numbers.map { $0.value } }) != nil { return }
            trace("typed wrong: \(hands.read().spoken)")
        }
        throw fail("Datos ar laiko įvesti nepavyko.", "The date or time could not be entered.", hands.still())
    }
}
