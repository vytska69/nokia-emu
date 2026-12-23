import CImport
import Foundation

/// What the import leaves in the phone's folder, next to rom.bin, images.bin and flash.img.
public struct PreparedPhone: Codable, Equatable {
    public let model: PhoneModel
    public let version: String?
    /// Names of the firmware files it was made from.
    public let files: [String]
}

/// Makes the files the emulator starts from, byte for byte as scripts/run-c5.sh does:
///   rom.bin      the Symbian core ROM           (-kernel)
///   images.bin   the cellular, DSP and secure programs   (-initrd)
///   flash.img    the flash memory; the phone writes to it (-drive if=none,id=flash)
/// Everything runs on the calling thread, in a few megabytes of memory. phone.json is written last: a folder without it is not complete.
public struct Importer {
    /// Free space the three files take, with a margin.
    public static let neededMegabytes = 360

    public let folder: URL
    static let record = "phone.json"
    static let outputs = ["rom.bin", "images.bin", "flash.img"]

    public init(folder: URL) { self.folder = folder }

    /// The phone in this folder, or nil if there is none or the import did not finish.
    public var prepared: PreparedPhone? {
        guard Importer.outputs.allSatisfy({ FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }),
              let data = try? Data(contentsOf: folder.appendingPathComponent(Importer.record)) else { return nil }
        return try? JSONDecoder().decode(PreparedPhone.self, from: data)
    }

    /// - model: for firmware whose file names do not say it.
    /// - replace: a phone that is in the folder already is erased, with everything stored in it (and its secure.key and clock.txt). Only at the very end:
    ///   an import that fails or is cancelled leaves it as it was.
    /// - progress: at most about a hundred calls and one for each stage.
    @discardableResult
    public func run(_ package: FirmwarePackage, model: PhoneModel? = nil, replace: Bool = false,
                    progress: @escaping (ImportProgress) -> Void = { _ in }, isCancelled: @escaping () -> Bool = { false }) throws -> PreparedPhone {
        if let part = package.missing.first { throw ImportError.missingPart(part) }
        if !package.variants.isEmpty { throw ImportError.severalVariants(package.variants) }
        let core = package.core!
        guard let model = model ?? package.model else {
            throw package.rm.map { ImportError.unsupportedModel($0) } ?? ImportError.unknownModel(core.name)
        }
        let manager = FileManager.default
        if !replace, manager.fileExists(atPath: folder.appendingPathComponent("flash.img").path) { throw ImportError.alreadyPrepared }
        do { try manager.createDirectory(at: folder, withIntermediateDirectories: true) } catch { throw ImportError.write(folder.lastPathComponent) }
        let temporary = Importer.outputs.map { folder.appendingPathComponent($0 + ".part") }
        func clean() { temporary.forEach { try? manager.removeItem(at: $0) } }
        clean()
        if let free = (try? manager.attributesOfFileSystem(forPath: folder.path))?[.systemFreeSize] as? NSNumber,
           free.int64Value < Int64(Importer.neededMegabytes) << 20 {
            throw ImportError.noSpace(neededMegabytes: Importer.neededMegabytes)
        }

        // Unpacking weighs most: erased flash counts for a quarter of its size.
        // So does getting past the files that come before in a .dpc.
        var positions: [ObjectIdentifier: Int64] = [:], skips: Int64 = 0, dpcs: [Dpc] = []
        for (_, file) in package.files {
            guard case .dpc(let dpc, let entry) = file.place else { continue }
            if positions[ObjectIdentifier(dpc)] == nil { dpcs.append(dpc) }
            let position = positions[ObjectIdentifier(dpc)] ?? dpc.position
            skips += position > entry.offset ? entry.offset : entry.offset - position
            positions[ObjectIdentifier(dpc)] = entry.offset + entry.size
        }
        let total = Double(package.size + skips) + Double(Flash.fileSize) / 4 + 16e6
        var done = 0.0, stage = ImportProgress.Stage.erasing, shown = -1
        func advance(_ bytes: Double) throws {
            if isCancelled() { throw ImportError.cancelled }
            done += bytes
            let percent = min(100, Int(done / total * 100))
            if percent != shown {
                shown = percent
                progress(ImportProgress(stage: stage, fraction: min(1, done / total)))
            }
        }
        func enter(_ next: ImportProgress.Stage) throws {
            stage = next
            shown = -1
            try advance(0)
        }

        for dpc in dpcs { dpc.skipped = { try advance(Double($0)) } }
        defer { for dpc in dpcs { dpc.skipped = { _ in } } }
        do {
            try enter(.erasing)
            let flash = try Flash(creating: temporary[2]) { try advance(Double($0) / 4) }
            var partitions: [Partition] = []
            for (part, file) in package.files {
                try enter(.reading(part))
                var areas = Areas(file: file.name)
                do {
                    let reader = try FirmwareReader(try file.source(), name: file.name) { try advance(Double($0)) }
                    while let block = try reader.next() {
                        guard block.length <= Flash.size, block.address <= Flash.size - block.length else { throw ImportError.damaged(file.name) }
                        try reader.data(of: block) { try flash.write($1, at: $0) }
                        areas.add(block)
                    }
                    if part == .core { partitions = try Partition.table(from: reader.header, file: file.name) }
                } catch ImportError.damaged(let name) {
                    // libarchive unpacks some .rar files wrongly: the file itself may be good.
                    if let url = file.archive { throw ImportError.archiveUnsupported(url.lastPathComponent) }
                    throw ImportError.damaged(name)
                }
                if part == .core {
                    try enter(.system)
                    try writeROM(areas, flash, to: temporary[0]) { try advance(Double($0) / 4) }
                    try enter(.radio)
                    try writeImages(areas, flash, to: temporary[1])
                    try advance(0)
                }
            }
            try enter(.finishing)
            try flash.format(partitions, file: core.name)
            try flash.sync()
            if isCancelled() { throw ImportError.cancelled }
            let phone = PreparedPhone(model: model, version: package.version, files: package.files.map { $0.file.name })
            do {
                for name in [Importer.record, "secure.key", "clock.txt"] + Importer.outputs {
                    let url = folder.appendingPathComponent(name)
                    if manager.fileExists(atPath: url.path) { try manager.removeItem(at: url) }
                }
                for (name, url) in zip(Importer.outputs, temporary) { try manager.moveItem(at: url, to: folder.appendingPathComponent(name)) }
                try JSONEncoder().encode(phone).write(to: folder.appendingPathComponent(Importer.record), options: .atomic)
            } catch { throw ImportError.write(folder.lastPathComponent) }
            progress(ImportProgress(stage: .finishing, fraction: 1))
            return phone
        } catch {
            clean()
            throw error
        }
    }

    private func writeROM(_ areas: Areas, _ flash: Flash, to url: URL, progress: (Int) throws -> Void) throws {
        let area = try areas.area("SOS+CORE"), mark = Array("EPOCARM4ROM".utf8)
        var at = area.low, chunk = [UInt8](repeating: 0, count: 1 << 18), start: Int?
        while start == nil, at + mark.count <= area.high {
            let count = min(chunk.count, area.high - at)
            try areas.read(area, flash, at, &chunk, count)
            start = chunk.withUnsafeBytes { bytes in
                mark.withUnsafeBytes { memmem(bytes.baseAddress!, count, $0.baseAddress!, $0.count) }.map { $0 - UnsafeMutableRawPointer(mutating: bytes.baseAddress!) }
            }.map { at + $0 }
            at += count == chunk.count ? count - mark.count + 1 : count
        }
        guard let start, start + 0x100 <= area.high else { throw ImportError.damaged(areas.file) }
        let rom = try RawFile(creating: url)
        at = start + 0x100
        while at < area.high {
            let count = min(chunk.count, area.high - at)
            try areas.read(area, flash, at, &chunk, count)
            try chunk.withUnsafeBytes { try rom.write(UnsafeRawBufferPointer(rebasing: $0[..<count]), at: Int64(at - start - 0x100)) }
            at += count
            try progress(count)
        }
        try rom.sync()
    }

    /// The image table of images.bin; what it holds and why is in scripts/run-c5.sh.
    private func writeImages(_ areas: Areas, _ flash: Flash, to url: URL) throws {
        let file = try RawFile(creating: url)
        var table: [UInt8] = [], end = 0x200
        func add(_ image: [UInt8], _ name: String, _ load: UInt32) throws {
            for v in [UInt32(end), UInt32(image.count), 0, 0, load] { table.append32(v) }
            table += Array(name.utf8).padded(to: 12, with: 0)
            let padded = image.padded(to: (image.count + 15) & ~15, with: 0)
            try file.write(padded, at: Int64(end))
            end += padded.count
        }
        for (name, label, load) in [("SOS*ISASW", "SOS-ISASW", UInt32(0x10480000)), ("SOS*DSP0", "DSP0", 0x10200000)] {
            let packed = try areas.bytes(name, flash)
            guard packed.count > 0x400, packed.starts(with: [0xa3, 0x95, 0x97, 0x80]) else { throw ImportError.damaged(areas.file) }
            let data = try inflate(packed, from: 0x400)
            var digest = [UInt8](repeating: 0, count: 20)
            nki_sha1(data, data.count, &digest)
            guard digest == Array(packed[0x24..<0x38]) else { throw ImportError.damaged(areas.file) }
            try add(packed[..<0x400] + data, label, load)
        }
        for (name, load) in [("PASUBTOC", UInt32(0x103d0000)), ("PAPUBKEYS", 0x103e8000)] { try add(try areas.bytes(name, flash), name, load) }
        try file.write(table.padded(to: 0x200, with: 0xff), at: 0)
        try file.sync()

        func inflate(_ packed: [UInt8], from start: Int) throws -> [UInt8] {
            guard let stream = nki_inflate_new() else { throw ImportError.damaged(areas.file) }
            defer { nki_inflate_free(stream) }
            var out: [UInt8] = [], piece = [UInt8](repeating: 0, count: 1 << 18), at = start
            out.reserveCapacity(4 << 20)
            while true {
                var used = 0, made = 0
                let result = packed.withUnsafeBufferPointer { nki_inflate_run(stream, $0.baseAddress! + at, packed.count - at, &used, &piece, piece.count, &made) }
                at += used
                out += piece[..<made]
                if result == 1 { return out }
                guard result == 0, used > 0 || made > 0, out.count < 32 << 20 else { throw ImportError.damaged(areas.file) }
            }
        }
    }
}

/// Which parts of the flash the areas of a file cover, to read an area back as tools/fpsx-extract.py writes it.
struct Areas {
    struct Area {
        var low, high: Int
        var blocks: [Range<Int>]
    }

    let file: String
    private var areas: [String: Area] = [:]
    private var current = "area-00"

    init(file: String) { self.file = file }

    mutating func add(_ block: FirmwareReader.Block) {
        if !block.name.isEmpty { current = block.name }
        let range = block.address..<(block.address + block.length)
        var area = areas[current] ?? Area(low: range.lowerBound, high: range.upperBound, blocks: [])
        area.low = min(area.low, range.lowerBound)
        area.high = max(area.high, range.upperBound)
        area.blocks.append(range)
        areas[current] = area
    }

    func area(_ name: String) throws -> Area {
        guard let area = areas[name] else { throw ImportError.damaged(file) }
        // Another area inside this one would show through in the flash.
        for (other, item) in areas where other != name && item.blocks.contains(where: { $0.overlaps(area.low..<area.high) }) {
            throw ImportError.damaged(file)
        }
        return area
    }

    /// Bytes no block writes are erased flash (0xff) already.
    func read(_ area: Area, _ flash: Flash, _ at: Int, _ target: inout [UInt8], _ count: Int) throws {
        try target.withUnsafeMutableBytes { try flash.read(at: at, into: UnsafeMutableRawBufferPointer(rebasing: $0[..<count])) }
    }

    func bytes(_ name: String, _ flash: Flash) throws -> [UInt8] {
        let area = try area(name)
        guard area.high - area.low <= 16 << 20 else { throw ImportError.damaged(file) }
        var bytes = [UInt8](repeating: 0, count: area.high - area.low)
        try read(area, flash, area.low, &bytes, bytes.count)
        return bytes
    }
}
