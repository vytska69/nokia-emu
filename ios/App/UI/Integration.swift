import Foundation
import NokiaImport

// The places where the app meets ios/Import and ios/Setup.

extension Phone {
    var importModel: NokiaImport.PhoneModel { self == .c5 ? .c5 : .e52 }
}

extension PhoneStore {
    /// Puts the user's own firmware in place. On a background thread.
    func importFirmware(from url: URL, progress: @escaping (ImportProgress) -> Void, isCancelled: @escaping () -> Bool) throws {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        progress(ImportProgress(stage: .searching, fraction: 0))
        let packages = try Scanner.firmware(in: [url], isCancelled: isCancelled)
        // the package for this phone, if there are several; one that does not say its model is taken as this phone
        guard let package = packages.first(where: { $0.model == phone.importModel }) ?? packages.first(where: { $0.model == nil && $0.rm == nil }) else {
            throw WrongPhone(found: packages.compactMap { $0.model?.name ?? $0.rm }.joined(separator: ", "))
        }
        try Importer(folder: folder).run(package, model: phone.importModel, replace: true, progress: progress, isCancelled: isCancelled)
        forgetOldPhone()
    }

    /// Copies .sis and .sisx files, also from folders and archives, to the memory card. Returns their names. Not while the phone runs.
    func addApplications(from urls: [URL], isCancelled: @escaping () -> Bool) throws -> [String] {
        let access = urls.filter { $0.startAccessingSecurityScopedResource() }
        defer { access.forEach { $0.stopAccessingSecurityScopedResource() } }
        let found = try Scanner.applications(in: urls, isCancelled: isCancelled)
        guard !found.isEmpty else { return [] }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: card.path) { try MemoryCard.create(at: card) }
        let memoryCard = try MemoryCard(card)
        for file in found { try memoryCard.add(file, isCancelled: isCancelled) }
        try memoryCard.save()
        return found.map(\.name)
    }

    var cardItems: [MemoryCard.Item] {
        FileManager.default.fileExists(atPath: card.path) ? (try? MemoryCard(card).items) ?? [] : []
    }

    func removeFromCard(_ name: String) throws {
        let memoryCard = try MemoryCard(card)
        try memoryCard.remove(name)
        try memoryCard.save()
    }
}

struct WrongPhone: Error { let found: String }

func describe(_ error: Error) -> String {
    switch error {
    case let error as ImportError: return error.message(in: Settings.language == .lt ? .lithuanian : .english)
    case let error as WrongPhone: return L("import.wrongPhone", error.found)
    default: return error.localizedDescription
    }
}

private let fontSearch = NSLock()

/// The phone's own fonts, from its flash memory. Searching takes a while, so they are kept in the phone's folder.
func makeScreenReader(flash: URL) -> ScreenReader? {
    fontSearch.lock()                           // the second one to ask finds the kept fonts, and the memory is needed once only
    defer { fontSearch.unlock() }
    let folder = flash.deletingLastPathComponent().appendingPathComponent(PhoneStore.fontFolder, isDirectory: true)
    let kept = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
    var fonts = kept.compactMap { url in (try? Data(contentsOf: url)).flatMap { TrueTypeFont([UInt8]($0)) } }
    if fonts.isEmpty, let image = try? Data(contentsOf: flash, options: .alwaysMapped) {
        // pages of 2048 bytes, each followed by 64 spare bytes
        var pages = [UInt8](repeating: 0xff, count: image.count / 2112 * 2048)
        pages.withUnsafeMutableBytes { to in
            image.withUnsafeBytes { from in
                for i in 0 ..< image.count / 2112 { memcpy(to.baseAddress! + i * 2048, from.baseAddress! + i * 2112, 2048) }
            }
        }
        fonts = TrueTypeFont.find(in: pages, names: FontScreenReader.fontNames)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for font in fonts { try? Data(font.data).write(to: folder.appendingPathComponent(font.name + ".ttf"), options: .atomic) }
    }
    return FontScreenReader(fonts: fonts)
}

/// Reads the text on the phone's screen, away from the main thread, when the picture has stood still for a moment.
final class ScreenTextSource {
    private let queue = DispatchQueue(label: "screen text", qos: .utility)
    private let lock = NSLock()
    private var latest: Frame?, isScheduled = false, on = false     // under the lock
    private var reader: ScreenReader?, hasReader = false            // on the queue
    private let flash: URL
    private let report: ([ScreenNarrator.Row]) -> Void

    init(flash: URL, report: @escaping ([ScreenNarrator.Row]) -> Void) {
        (self.flash, self.report) = (flash, report)
        queue.async { self.reader = makeScreenReader(flash: flash) }
    }

    var isOn: Bool {
        get { lock.lock(); defer { lock.unlock() }; return on }
        set { lock.lock(); on = newValue; lock.unlock() }
    }

    /// On the engine's thread, for every change of the picture.
    func frame(_ bgra: UnsafePointer<UInt32>, width: Int, height: Int, strideBytes: Int) {
        guard isOn else { return }
        let frame = Frame(bgra: bgra, width: width, height: height, strideBytes: strideBytes)
        lock.lock()
        latest = frame
        let schedule = !isScheduled
        isScheduled = true
        lock.unlock()
        if schedule { queue.asyncAfter(deadline: .now() + 0.15) { self.read(waited: 0) } }
    }

    private func read(waited: Int) {
        lock.lock()
        let frame = latest
        latest = nil
        // still moving: wait, but not for ever, as an animation may run beside the text
        if let moving = frame, waited < 4 {
            pending = moving
            lock.unlock()
            queue.asyncAfter(deadline: .now() + 0.1) { self.read(waited: waited + 1) }
            return
        }
        let still = frame ?? pending
        pending = nil
        isScheduled = false
        lock.unlock()
        guard let picture = still, let reader = reader else { return }
        let rows = Self.rows(reader.text(for: picture))
        DispatchQueue.main.async { self.report(rows) }
    }

    private var pending: Frame?

    /// Pieces of one line are put together again unless only a part of the line is highlighted.
    private static func rows(_ lines: [Line]) -> [ScreenNarrator.Row] {
        var out: [ScreenNarrator.Row] = []
        for line in lines where !line.text.trimmingCharacters(in: .whitespaces).isEmpty {
            if line.continues, let last = out.last, last.isHighlighted == line.isHighlighted {
                out[out.count - 1] = .init(text: last.text + line.text, isHighlighted: last.isHighlighted)
            } else {
                out.append(.init(text: line.text, isHighlighted: line.isHighlighted))
            }
        }
        return out
    }
}
