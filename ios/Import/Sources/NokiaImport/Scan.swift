import CImport
import Foundation

public enum PhoneModel: String, Codable, CaseIterable, Sendable {
    case c5 = "RM-645"
    case e52 = "RM-469"

    public var name: String { self == .c5 ? "Nokia C5-00" : "Nokia E52" }
}

/// The firmware files the phone needs. The user data file (uda) is left out: the phone formats its own.
public enum FirmwarePart: String, Codable, CaseIterable, Sendable {
    case core, rofs2, rofs3, eno = "ENO"
}

/// A file as the user has it: in a folder or inside an archive.
public struct SourceFile {
    enum Place {
        case file(URL)
        case zip(URL, ZipArchive.Entry)
        case archive(URL, Int)
        /// In a .dpc file, which may itself be in an archive
        case dpc(Dpc, Dpc.Entry)
    }

    /// Path inside the chosen folder or archive.
    public let path: String
    public let size: Int64
    let place: Place
    let encrypted: Bool

    public var name: String { path.split(separator: "/").last.map(String.init) ?? path }
    var isInDpc: Bool { if case .dpc = place { return true } else { return false } }
    var isDpc: Bool { path.lowercased().hasSuffix(".dpc") }
    var folder: String { path.split(separator: "/").dropLast().joined(separator: "/") }

    /// The .rar or .7z it is in, directly or in a .dpc
    var archive: URL? {
        switch place {
        case .archive(let url, _): return url
        case .dpc(let dpc, _): return dpc.file.archive
        default: return nil
        }
    }

    func source() throws -> ByteSource {
        if encrypted { throw ImportError.archiveEncrypted(name) }
        switch place {
        case .file(let url): return try FileSource(url)
        case .zip(let url, let entry): return try ZipSource(RawFile(reading: url), entry)
        case .archive(let url, let index): return try ArchiveSource(url, index: index)
        case .dpc(let dpc, let entry): return DpcSource(dpc, entry)
        }
    }
}

/// One firmware found by the scan.
public struct FirmwarePackage {
    /// nil when the file names do not say it, or for a phone that is not supported (see `rm`).
    public let model: PhoneModel?
    /// "RM-645"
    public let rm: String?
    /// "071.005"
    public let version: String?
    /// In the order they are written.
    public let files: [(part: FirmwarePart, file: SourceFile)]

    /// Without these the phone does not start.
    public var missing: [FirmwarePart] { [.core, .rofs2].filter { part in !files.contains { $0.part == part } } }
    public var core: SourceFile? { files.first { $0.part == .core }?.file }
    /// Files of several regions or operators for the same place, with nothing that says which one to take.
    var variants: [String] {
        for part in [FirmwarePart.rofs2, .rofs3] {
            let names = files.filter { $0.part == part }.map { $0.file.name }
            if names.count > 1 { return names }
        }
        return []
    }
    var size: Int64 { files.reduce(0) { $0 + $1.file.size } }
}

public enum Scanner {
    /// The firmware packages in what the user chose: folders, archives (.zip, and .rar or .7z where the system can open them) or the
    /// .fpsx files themselves. The most complete copy of each firmware comes first; never empty.
    public static func firmware(in urls: [URL], isCancelled: () -> Bool = { false }) throws -> [FirmwarePackage] {
        let all = try files(in: urls, extensions: ["fpsx", "dpc", "vpl"], isCancelled: isCancelled)
        var groups: [(folder: String, dpc: ObjectIdentifier?, files: [(part: FirmwarePart, file: SourceFile)])] = []
        var lists: [(folder: String, file: SourceFile)] = []
        for (container, file) in all {
            if file.path.lowercased().hasSuffix(".vpl") { lists.append(("\(container)/\(file.folder)", file)) }
            guard file.path.lowercased().hasSuffix(".fpsx"), let part = part(of: file.name) else { continue }
            let folder = "\(container)/\(file.folder)"
            var dpc: ObjectIdentifier?                                                    // each .dpc is a set of its own, apart from files unpacked next to it
            if case .dpc(let archive, _) = file.place { dpc = ObjectIdentifier(archive) }
            if let i = groups.firstIndex(where: { $0.folder == folder && $0.dpc == dpc }) {
                groups[i].files.append((part, file))
            } else {
                groups.append((folder, dpc, [(part, file)]))
            }
        }
        let everything = groups.flatMap { $0.files }
        guard !everything.isEmpty else { throw ImportError.noFirmware }
        var packages: [FirmwarePackage] = []
        for group in groups {
            let cores = group.files.filter { $0.part == .core }
            for core in cores {
                let (rm, version) = identity(core.file.name)
                func belongs(_ item: (part: FirmwarePart, file: SourceFile)) -> Bool {
                    let (otherRM, otherVersion) = identity(item.file.name)
                    return (otherRM == nil || otherRM == rm) && (otherVersion == nil || otherVersion == version)
                }
                var parts = group.files.filter { $0.part != .core && (cores.count == 1 || belongs($0)) }
                if !parts.contains(where: { $0.part == .rofs2 }), everything.filter({ $0.part == .core }).count == 1 {
                    parts = everything.filter { $0.part != .core }                        // each file in a folder of its own
                }
                parts = try variant(parts, lists: lists.filter { $0.folder == group.folder }.map { $0.file }, isCancelled: isCancelled)
                packages.append(package([core] + parts, rm: rm ?? parts.lazy.compactMap { identity($0.file.name).rm }.first, version: version))
            }
        }
        if packages.isEmpty { throw ImportError.missingPart(.core) }
        let ranked = packages.enumerated().sorted {
            if $0.element.usable != $1.element.usable { return $0.element.usable }
            let a = $0.element.kinds, b = $1.element.kinds
            return a != b ? a > b : $0.offset < $1.offset
        }.map { $0.element }
        var seen = Set<String>()
        return ranked.filter { seen.insert($0.core!.name.lowercased()).inserted }
    }

    /// The Symbian applications (.sis, .sisx) in what the user chose, for the memory card.
    public static func applications(in urls: [URL], isCancelled: () -> Bool = { false }) throws -> [SourceFile] {
        try files(in: urls, extensions: ["sis", "sisx"], isCancelled: isCancelled).map { $0.file }
    }

    /// Nokia's packages hold the language files of several regions, all for the same place in the flash memory. The product's list (.vpl)
    /// says which of them belong to it.
    private static func variant(_ parts: [(part: FirmwarePart, file: SourceFile)], lists: [SourceFile],
                                isCancelled: () -> Bool) throws -> [(part: FirmwarePart, file: SourceFile)] {
        guard Set(parts.map { $0.part }).count < parts.count else { return parts }
        func kinds(_ files: [(part: FirmwarePart, file: SourceFile)]) -> Int { Set(files.map { $0.part }).count }
        // Those in a .dpc only when no other helps: getting to them can mean unpacking all of it.
        for lists in [lists.filter { !$0.isInDpc }, lists.filter { $0.isInDpc }] {
            var choices: [[(part: FirmwarePart, file: SourceFile)]] = []
            for list in lists where list.size < 1 << 20 {
                guard let text = try text(of: list, isCancelled: isCancelled) else { continue }
                let names = Set(text.lowercased().components(separatedBy: CharacterSet(charactersIn: "<>")))
                let chosen = parts.filter { names.contains($0.file.name.lowercased()) }
                if chosen.contains(where: { $0.part == .rofs2 }) { choices.append(chosen) }
            }
            // The lists of several products must agree, or it would be a guess.
            let best = choices.map(kinds).max() ?? 0
            choices = choices.filter { kinds($0) == best }
            if let first = choices.first {
                return choices.allSatisfy { $0.map { $0.file.path } == first.map { $0.file.path } } ? first : parts
            }
        }
        return parts
    }

    /// nil when the file cannot be read
    private static func text(of file: SourceFile, isCancelled: () -> Bool) throws -> String? {
        var bytes = [UInt8](repeating: 0, count: Int(file.size))
        do {
            let count = try withoutActuallyEscaping(isCancelled) { isCancelled -> Int in
                var dpc: Dpc?
                if case .dpc(let place, _) = file.place { dpc = place }
                dpc?.skipped = { _ in if isCancelled() { throw ImportError.cancelled } }
                defer { dpc?.skipped = { _ in } }
                let source = try file.source()
                return try bytes.withUnsafeMutableBytes { try source.read(into: $0) }
            }
            return count == bytes.count ? String(decoding: bytes, as: UTF8.self) : nil
        } catch ImportError.cancelled {
            throw ImportError.cancelled
        } catch {
            return nil
        }
    }

    private static func package(_ files: [(part: FirmwarePart, file: SourceFile)], rm: String?, version: String?) -> FirmwarePackage {
        let order = FirmwarePart.allCases
        let sorted = files.sorted {
            let a = order.firstIndex(of: $0.part)!, b = order.firstIndex(of: $1.part)!
            return a != b ? a < b : Array($0.file.name.unicodeScalars).lexicographicallyPrecedes(Array($1.file.name.unicodeScalars))
        }
        return FirmwarePackage(model: rm.flatMap(PhoneModel.init), rm: rm, version: version, files: sorted)
    }

    static func part(of name: String) -> FirmwarePart? {
        let low = name.lowercased()
        return low.contains("core") ? .core : low.contains("rofs2") ? .rofs2 : low.contains("rofs3") ? .rofs3
            : name.contains("ENO") || low.contains("_eno") ? .eno : nil
    }

    /// ("RM-645", "071.005") from "rm645_071.005_prd.core.fpsx"
    static func identity(_ name: String) -> (rm: String?, version: String?) {
        func match(_ pattern: String) -> String? {
            let whole = NSRange(name.startIndex..., in: name)
            guard let m = try! NSRegularExpression(pattern: pattern, options: .caseInsensitive).firstMatch(in: name, range: whole),
                  let r = Range(m.range(at: 1), in: name) else { return nil }
            return String(name[r])
        }
        return (match("rm-?([0-9]{2,4})(?![0-9])").map { "RM-\($0)" }, match("rm-?[0-9]{2,4}_([0-9]{3}\\.[0-9]{3})_"))
    }

    private static func files(in urls: [URL], extensions: Set<String>, isCancelled: () -> Bool) throws -> [(container: String, file: SourceFile)] {
        var loose: [(String, SourceFile)] = [], packed: [(String, SourceFile)] = []
        var archives: [URL] = [], waiting: String?

        func visit(_ url: URL, path: String, container: String) {
            let name = url.lastPathComponent, ext = url.pathExtension.lowercased()
            if name.hasPrefix(".") {
                // ".name.fpsx.icloud" stands for a file that is still in iCloud
                if ext == "icloud", extensions.union(["zip", "rar", "7z"]).contains((name as NSString).deletingPathExtension.lowercased()
                    .split(separator: ".").last.map(String.init) ?? "") {
                    waiting = String(name.dropFirst().dropLast(7))
                }
            } else if extensions.contains(ext) {
                let real = url.resolvingSymlinksInPath()
                let size = (try? FileManager.default.attributesOfItem(atPath: real.path)[.size] as? NSNumber)?.int64Value ?? 0
                loose.append((container, SourceFile(path: path, size: size, place: .file(real), encrypted: false)))
            } else if ["zip", "rar", "7z"].contains(ext) {
                archives.append(url)
            }
        }

        for (number, url) in urls.enumerated() {
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) else { throw ImportError.unreadable(url.lastPathComponent) }
            if isFolder.boolValue {
                guard let list = FileManager.default.enumerator(atPath: url.path) else { throw ImportError.unreadable(url.lastPathComponent) }
                var paths: [String] = []
                while let path = list.nextObject() as? String {
                    if isCancelled() { throw ImportError.cancelled }
                    paths.append(path)
                }
                for path in paths.sorted() { visit(url.appendingPathComponent(path), path: path, container: "\(number)") }
            } else {
                let before = loose.count + archives.count
                visit(url, path: url.lastPathComponent, container: "files")               // files chosen together belong together
                if loose.count + archives.count == before, archiveKind(url) != nil { archives.append(url) }
            }
        }
        var failure: ImportError?
        for url in archives {
            if isCancelled() { throw ImportError.cancelled }
            do {
                switch archiveKind(url) {
                case .zip?:
                    for entry in try ZipArchive(url).entries where wanted(entry.name) {
                        packed.append((url.path, SourceFile(path: entry.name.replacingOccurrences(of: "\\", with: "/"), size: entry.size,
                                                            place: .zip(url, entry), encrypted: entry.encrypted)))
                    }
                case .other?:
                    for (i, entry) in try ArchiveSource.list(url).enumerated() where wanted(entry.name) {
                        packed.append((url.path, SourceFile(path: entry.name, size: entry.size, place: .archive(url, i), encrypted: entry.encrypted)))
                    }
                case nil:
                    throw ImportError.damaged(url.lastPathComponent)
                }
            } catch let error as ImportError {
                failure = failure ?? error
            }
        }
        func wanted(_ path: String) -> Bool {
            let name = path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
            return !name.hasPrefix(".") && extensions.contains((name as NSString).pathExtension.lowercased())
        }
        // What can be read counts; say why something could not be read only when nothing was found.
        if !(loose + packed).contains(where: { !$0.1.path.lowercased().hasSuffix(".vpl") }) {
            if let waiting { throw ImportError.notDownloaded(waiting) }
            if let failure { throw failure }
        }
        // Nokia's own packages hold the firmware files inside a .dpc file.
        var found: [(String, SourceFile)] = []
        for (container, file) in loose + packed {
            guard file.isDpc else { found.append((container, file)); continue }
            if isCancelled() { throw ImportError.cancelled }
            do {
                let dpc = try Dpc(file)
                for entry in dpc.entries where wanted(entry.name) && !entry.name.lowercased().hasSuffix(".dpc") {
                    let path = ([file.folder] + entry.name.split(whereSeparator: { $0 == "/" || $0 == "\\" }).map(String.init))
                        .filter { !$0.isEmpty }.joined(separator: "/")
                    found.append((container, SourceFile(path: path, size: entry.size, place: .dpc(dpc, entry), encrypted: false)))
                }
            } catch let error as ImportError {
                if case .damaged = error, let url = file.archive { failure = failure ?? .archiveUnsupported(url.lastPathComponent) }
                failure = failure ?? error
            }
        }
        if !found.contains(where: { !$0.1.path.lowercased().hasSuffix(".vpl") }), let failure { throw failure }
        return found
    }

    private enum ArchiveKind { case zip, other }

    private static func archiveKind(_ url: URL) -> ArchiveKind? {
        guard let head = try? RawFile(reading: url).read(at: 0, count: 6) else { return nil }
        if head.starts(with: [0x50, 0x4b]) { return .zip }
        return head.starts(with: Array("Rar!".utf8)) || head.starts(with: [0x37, 0x7a, 0xbc, 0xaf]) ? .other : nil
    }
}

private extension FirmwarePackage {
    var usable: Bool { missing.isEmpty && variants.isEmpty }
    var kinds: Int { Set(files.map { $0.part }).count }
}
