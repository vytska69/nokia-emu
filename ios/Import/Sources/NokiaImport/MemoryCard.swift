import CImport
import Foundation

/// A memory card image (-drive if=none,id=card,format=raw), as tools/make-card.py makes and fills it: 512 MB, one FAT16 partition. The
/// image is a sparse file, so an empty card takes almost no space. Do not use it while the phone is running.
///
///     try MemoryCard.create(at: url)
///     let card = try MemoryCard(url)
///     for file in try Scanner.applications(in: chosen) { try card.add(file) }
///     try card.save()
public final class MemoryCard {
    public struct Item: Equatable, Sendable {
        public let name: String
        public let size: Int
        public let isFolder: Bool
    }

    private struct Entry {
        let name: String
        let short: [UInt8]
        let first: Int                         // index of the first (long name) entry
        let last: Int                          // index of the short entry
    }

    private static let sectors = 1 << 20, partition = 8192, clusterSectors = 16, reservedSectors = 8, rootEntries = 512

    private let file: RawFile
    private let clusterSize: Int, tables: Int, tableSize: Int, entries: Int
    private let tableAt: Int64, rootAt: Int64, dataAt: Int64
    private var table: [UInt16]
    private var root: [UInt8]

    /// Makes an empty card. An existing file is not touched.
    public static func create(at url: URL, serial: UInt32 = UInt32(truncatingIfNeeded: Int64(Date().timeIntervalSince1970))) throws {
        if FileManager.default.fileExists(atPath: url.path) { throw ImportError.write(url.lastPathComponent) }
        let size = sectors - partition
        let fat = ((size - reservedSectors - rootEntries / 16) / clusterSectors + 2) * 2 / 512 + 1
        var boot: [UInt8] = [0xeb, 0x3c, 0x90] + Array("MSDOS5.0".utf8)
        boot.append16(512)
        boot.append(UInt8(clusterSectors))
        boot.append16(UInt16(reservedSectors))
        boot.append(2)
        boot.append16(UInt16(rootEntries))
        boot.append16(0)
        boot.append(0xf8)
        boot.append16(UInt16(fat))
        boot.append16(63)
        boot.append16(255)
        boot.append32(UInt32(partition))
        boot.append32(UInt32(size))
        boot += [0x80, 0, 0x29]
        boot.append32(serial)
        boot += Array("NO NAME    FAT16   ".utf8)
        var mbr: [UInt8] = [0, 0xfe, 0xff, 0xff, 6, 0xfe, 0xff, 0xff]
        mbr.append32(UInt32(partition))
        mbr.append32(UInt32(size))
        do {
            let file = try RawFile(creating: url)
            try file.setSize(Int64(sectors * 512))
            try file.write(mbr.padded(to: 64, with: 0) + [0x55, 0xaa], at: 446)
            try file.write(boot.padded(to: 510, with: 0) + [0x55, 0xaa], at: Int64(partition * 512))
            for i in 0..<2 { try file.write([0xf8, 0xff, 0xff, 0xff], at: Int64((partition + reservedSectors + i * fat) * 512)) }
            try file.sync()
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    public init(_ url: URL) throws {
        file = try RawFile(updating: url)
        do {
            let mbr = try file.read(at: 0, count: 512)
            let start = [4, 6, 14].contains(mbr[450]) ? Int64(mbr.u32(454)) : 0
            let boot = try file.read(at: start * 512, count: 512)
            let sectorSize = boot.u16(11), cluster = Int(boot[13]), reserved = Int(boot.u16(14)), small = Int(boot.u16(19))
            tables = Int(boot[16])
            entries = Int(boot.u16(17))
            tableSize = Int(boot.u16(22))
            guard boot[510] == 0x55, boot[511] == 0xaa, sectorSize == 512, tableSize > 0, cluster > 0, entries > 0 else { throw ImportError.notMemoryCard }
            clusterSize = cluster * 512
            tableAt = (start + Int64(reserved)) * 512
            rootAt = tableAt + Int64(tables * tableSize * 512)
            dataAt = rootAt + Int64(entries * 32)
            let total = small != 0 ? small : Int(boot.u32(32))
            let count = (total - reserved - tables * tableSize - entries / 16) / cluster
            guard count >= 4085, count < 65525, 2 * (count + 2) <= tableSize * 512 else { throw ImportError.notMemoryCard }
            let raw = try file.read(at: tableAt, count: 2 * (count + 2))
            table = (0..<(count + 2)).map { raw.u16(2 * $0) }
            root = try file.read(at: rootAt, count: entries * 32)
        } catch ImportError.damaged {
            throw ImportError.notMemoryCard
        }
    }

    /// The files and folders in the main folder of the card.
    public var items: [Item] {
        list().map { Item(name: $0.name, size: Int(root.u32(32 * $0.last + 28)), isFolder: root[32 * $0.last + 11] & 0x10 != 0) }
    }

    /// Free space in bytes.
    public var free: Int { table[2...].reduce(0) { $0 + ($1 == 0 ? 1 : 0) } * clusterSize }

    public func add(_ source: SourceFile, date: Date = Date(), progress: (Double) -> Void = { _ in }, isCancelled: () -> Bool = { false }) throws {
        try add(try source.source(), name: source.name, size: source.size, date: date, progress: progress, isCancelled: isCancelled)
    }

    /// Copies a file into the main folder; a file of the same name is replaced. The card changes for good with `save`.
    public func add(_ url: URL, date: Date = Date(), progress: (Double) -> Void = { _ in }, isCancelled: () -> Bool = { false }) throws {
        let size = try RawFile(reading: url).size
        try add(try FileSource(url), name: url.lastPathComponent, size: size, date: date, progress: progress, isCancelled: isCancelled)
    }

    public func remove(_ name: String) throws {
        for item in list() where item.name.lowercased() == name.lowercased() {
            if root[32 * item.last + 11] & 0x10 != 0 { throw ImportError.cardNameIsFolder(name) }
            var cluster = Int(root.u16(32 * item.last + 26))
            while cluster >= 2, cluster < table.count {
                (table[cluster], cluster) = (0, Int(table[cluster]))
            }
            for i in item.first...item.last { root[32 * i] = 0xe5 }
        }
    }

    public func save() throws {
        var raw: [UInt8] = []
        raw.reserveCapacity(2 * table.count)
        for v in table { raw.append16(v) }
        for i in 0..<tables { try file.write(raw, at: tableAt + Int64(i * tableSize * 512)) }
        try file.write(root, at: rootAt)
        try file.sync()
    }

    private func add(_ source: ByteSource, name given: String, size: Int64, date: Date, progress: (Double) -> Void, isCancelled: () -> Bool) throws {
        // iOS may hand out names with separate accents, which the phone would not show as one letter.
        let name = given.precomposedStringWithCanonicalMapping
        guard !name.isEmpty, name.utf16.count <= 255, !name.unicodeScalars.contains(where: { $0.value < 32 || "\\/:*?\"<>|".unicodeScalars.contains($0) })
        else { throw ImportError.cardNameTooLong(given) }
        let before = (table, root)
        do {
            try remove(name)
            guard size <= Int64(table.count) * Int64(clusterSize) else { throw ImportError.cardFull(name) }
            let count = Int(size), needed = (count + clusterSize - 1) / clusterSize
            let clusters = Array(table.indices.lazy.filter { $0 >= 2 && self.table[$0] == 0 }.prefix(needed))
            guard clusters.count == needed else { throw ImportError.cardFull(name) }

            let short = shortName(name)
            let check = short.reduce(UInt8(0)) { ($0 >> 1 | $0 << 7) &+ $1 }
            var new: [UInt8] = []
            let text = name.utf16.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8($0 >> 8)] }
            let parts = stride(from: 0, to: text.count, by: 26).map { Array(text[$0..<min($0 + 26, text.count)]) }
            for (i, part) in parts.enumerated().reversed() {
                let full = (part.count < 26 ? part + [0, 0] : part).padded(to: 26, with: 0xff)
                new.append(UInt8(i + 1) | (i == parts.count - 1 ? 0x40 : 0))
                new += full[..<10]
                new += [0x0f, 0, check]
                new += full[10..<22]
                new += [0, 0]
                new += full[22...]
            }
            let t = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
            let hour = t.hour! << 11, minute = t.minute! << 5, year = min(127, max(0, t.year! - 1980)) << 9, month = t.month! << 5
            let time = UInt16(hour | minute | t.second! / 2), day = UInt16(year | month | t.day!)
            new += short + [0x20, 0, 0]
            for v in [time, day, day, 0, time, day, UInt16(clusters.first ?? 0)] { new.append16(v) }
            new.append32(UInt32(count))

            var run = 0, end = 0
            while run < new.count / 32 {
                guard end < entries else { throw ImportError.cardFolderFull }
                run = root[32 * end] == 0 || root[32 * end] == 0xe5 ? run + 1 : 0
                end += 1
            }
            root.put(new, 32 * (end - run))

            var data = [UInt8](repeating: 0, count: clusterSize)
            for (i, cluster) in clusters.enumerated() {
                if isCancelled() { throw ImportError.cancelled }
                let length = min(clusterSize, count - i * clusterSize)
                guard try data.withUnsafeMutableBytes({ try source.read(into: UnsafeMutableRawBufferPointer(rebasing: $0[..<length])) }) == length else {
                    throw ImportError.damaged(name)
                }
                for j in length..<clusterSize { data[j] = 0 }
                try file.write(data, at: dataAt + Int64(cluster - 2) * Int64(clusterSize))
                table[cluster] = i + 1 < clusters.count ? UInt16(clusters[i + 1]) : 0xffff
                progress(Double(i + 1) / Double(clusters.count))
            }
        } catch {
            (table, root) = before
            throw error
        }
    }

    private func shortName(_ name: String) -> [UInt8] {
        func clean(_ text: Substring) -> [UInt8] {
            Array(text.uppercased().utf8.filter { 0x30...0x39 ~= $0 || 0x41...0x5a ~= $0 || $0 == 0x5f || $0 == 0x2d })
        }
        let dot = name.lastIndex(of: ".")
        let stem = clean(dot.map { name[..<$0] } ?? name[...]), ext = clean(dot.map { name[name.index(after: $0)...] } ?? "")
        let used = Set(list().map { $0.short })
        for n in 1... {
            let tail = Array("~\(n)".utf8)
            let short = (stem.prefix(8 - tail.count) + tail).padded(to: 8, with: 0x20) + Array(ext.prefix(3)).padded(to: 3, with: 0x20)
            if !used.contains(short) { return short }
        }
        fatalError("there are at most 65535 entries")
    }

    private func list() -> [Entry] {
        var found: [Entry] = [], long: [UInt8: [UInt8]] = [:], first: Int?
        for i in 0..<entries {
            let e = Array(root[(32 * i)..<(32 * i + 32)])
            if e[0] == 0 { break }
            if e[0] == 0xe5 {
                long = [:]
                first = nil
            } else if e[11] == 0x0f {
                first = first ?? i
                long[e[0] & 0x3f] = Array(e[1..<11] + e[14..<26] + e[28..<32])
            } else {
                if e[11] & 8 == 0 {
                    let text = long.keys.sorted().flatMap { long[$0]! }
                    let units = stride(from: 0, to: text.count, by: 2).map { text.u16($0) }.prefix { $0 != 0 }
                    func trimmed(_ bytes: ArraySlice<UInt8>) -> String {
                        String(bytes.reversed().drop { $0 == 0x20 }.reversed().map { Character(UnicodeScalar($0)) })
                    }
                    let ext = trimmed(e[8..<11])
                    let plain = trimmed(e[..<8]) + (ext.isEmpty ? "" : "." + ext)
                    found.append(Entry(name: units.isEmpty ? plain : String(decoding: units, as: UTF16.self), short: Array(e[..<11]), first: first ?? i, last: i))
                }
                long = [:]
                first = nil
            }
        }
        return found
    }
}
