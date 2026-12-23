import Foundation

/// The files of one phone. Names are those of scripts/run-c5.sh. flash.img is what the phone has written; secure.key and clock.txt, its
/// clock, belong to it: they are only ever copied, restored and deleted together.
public struct PhoneStore {
    public let phone: Phone
    public let folder: URL

    public init(phone: Phone, in root: URL) {
        self.phone = phone
        folder = root.appendingPathComponent(phone.rawValue, isDirectory: true)
    }

    public var rom: URL { folder.appendingPathComponent("rom.bin") }
    public var images: URL { folder.appendingPathComponent("images.bin") }
    public var flash: URL { folder.appendingPathComponent("flash.img") }
    public var key: URL { folder.appendingPathComponent("secure.key") }
    public var clock: URL { folder.appendingPathComponent("clock.txt") }
    public var card: URL { folder.appendingPathComponent("card.img") }
    /// The phone's fonts, kept for reading its screen.
    static let fontFolder = "fonts"
    var runningMark: URL { folder.appendingPathComponent("running") }
    var backup: URL { folder.appendingPathComponent("backup", isDirectory: true) }

    private var files: FileManager { .default }
    private func exists(_ url: URL) -> Bool { files.fileExists(atPath: url.path) }

    /// The importer writes phone.json last.
    public var isReady: Bool { [rom, images, flash, folder.appendingPathComponent("phone.json")].allSatisfy(exists) }
    public var hasBackup: Bool { exists(backup.appendingPathComponent("flash.img")) }
    /// The emulator was stopped by force while it was running, so the last writes may be missing.
    public var wasInterrupted: Bool { exists(runningMark) }

    // MARK: running

    /// Before the start: keeps a copy of the last state that was saved in order. On the iPhone's file system a copy takes no time
    /// and almost no room. After an interruption the older copy stays, because it is the better one.
    public func prepareForStart() throws {
        if !wasInterrupted { try copy(from: folder, to: backup) }
        try markRunning()
    }

    public func markRunning() throws { try Data().write(to: runningMark) }
    public func markSaved() { try? files.removeItem(at: runningMark) }

    public func restoreBackup() throws {
        guard hasBackup else { throw CocoaError(.fileNoSuchFile) }
        try copy(from: backup, to: folder)
        markSaved()
    }

    private func copy(from source: URL, to target: URL) throws {
        let new = folder.appendingPathComponent("copy", isDirectory: true)
        try? files.removeItem(at: new)
        try files.createDirectory(at: new, withIntermediateDirectories: true)
        try files.createDirectory(at: target, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: new) }
        let names = ["flash.img", "secure.key", "clock.txt"]
        for name in names where exists(source.appendingPathComponent(name)) {
            try files.copyItem(at: source.appendingPathComponent(name), to: new.appendingPathComponent(name))
        }
        for name in names {
            let to = target.appendingPathComponent(name), from = new.appendingPathComponent(name)
            if exists(to) { try files.removeItem(at: to) }
            if exists(from) { try files.moveItem(at: from, to: to) }
        }
    }

    /// After new firmware was put in place: the old copy and the fonts belong to the phone that is gone.
    public func forgetOldPhone() {
        try? files.removeItem(at: backup)
        try? files.removeItem(at: folder.appendingPathComponent(PhoneStore.fontFolder))
        markSaved()
    }

    public func deleteAll() throws { if exists(folder) { try files.removeItem(at: folder) } }

    // MARK: emulator

    public struct Options {
        public var audioDriver = "nokia"        // -audiodev driver of the engine
        public var extra: [String] = []
        public init() {}
    }

    public func arguments(battery: Int, charging: Bool, options: Options = Options()) -> [String] {
        func q(_ url: URL) -> String { url.path.replacingOccurrences(of: ",", with: ",,") }     // a comma ends a QEMU option
        var a = ["nokia", "-M", "nokia-c5,secure-apps=on,secure-key=\(q(key)),clock=\(q(clock)),audiodev=snd,battery=\(battery),charging=\(charging ? "on" : "off")",
                 "-audiodev", "\(options.audioDriver),id=snd",
                 // MB for translated code without JIT; QEMU's own choice is an eighth of the memory, for which iOS might end the app
                 "-accel", "tcg,tb-size=256",
                 "-kernel", rom.path, "-initrd", images.path, "-display", "none", "-serial", "none", "-monitor", "none",
                 "-drive", "if=none,id=flash,format=raw,file=\(q(flash))"]
        if exists(card) { a += ["-drive", "if=none,id=card,format=raw,file=\(q(card))"] }
        return a + options.extra
    }
}
