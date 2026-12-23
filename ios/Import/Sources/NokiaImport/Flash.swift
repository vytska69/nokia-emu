import CImport
import Foundation

/// Reads the blocks of a BB5 .fpsx file in order. The layout is described in tools/fpsx-extract.py; two checksums that tool does not use
/// are checked here: the byte after a block's sub-header is the complement of the sum of the bytes from the second one on, and the
/// sub-header holds the exclusive or of the data's big-endian 16-bit words.
final class FirmwareReader {
    struct Block {
        let name: String                       // empty: goes on with the area before
        let address: Int
        let length: Int
        let checksum: UInt16
    }

    let name: String
    let header: [UInt8]
    private let source: ByteSource
    private let progress: (Int) throws -> Void
    private var buffer = [UInt8](repeating: 0, count: 1 << 17)

    init(_ source: ByteSource, name: String, progress: @escaping (Int) throws -> Void) throws {
        self.source = source
        self.name = name
        self.progress = progress
        var start = [UInt8](repeating: 0, count: 5)
        let got = try start.withUnsafeMutableBytes { try source.read(into: $0) }
        guard got == 5, start[0] == 0xb2 else { throw ImportError.notFirmwareFile(name) }
        let length = Int(start.big32(1))
        guard length < 1 << 20 else { throw ImportError.notFirmwareFile(name) }
        var rest = [UInt8](repeating: 0, count: length)
        guard try rest.withUnsafeMutableBytes({ try source.read(into: $0) }) == length else { throw ImportError.damaged(name) }
        header = start + rest
        try progress(header.count)
    }

    /// The next block, or nil at the end of the file. Its data must be read with `data` before the next call.
    func next() throws -> Block? {
        var head = [UInt8](repeating: 0, count: 4)
        let got = try head.withUnsafeMutableBytes { try source.read(into: $0) }
        if got == 0 { return nil }
        guard got == 4, head[0] == 0x54 || head[0] == 0x5d else { throw ImportError.damaged(name) }
        let kind = head[2], size = Int(head[3])
        var sub = [UInt8](repeating: 0, count: size + 1)
        guard try sub.withUnsafeMutableBytes({ try source.read(into: $0) }) == size + 1 else { throw ImportError.damaged(name) }
        let sum = (head[1...] + sub[..<size]).reduce(UInt8(0)) { $0 &+ $1 }
        guard sum ^ 0xff == sub[size] else { throw ImportError.damaged(name) }
        let named = (kind == 0x27 || kind == 0x28) && size >= 45
        guard size >= 14 else { throw ImportError.damaged(name) }
        let at = named ? 37 : size - 8, check = named ? 35 : size - 11
        let text = named ? String(decoding: sub[20..<32].prefix { $0 != 0 }, as: UTF8.self) : ""
        try progress(5 + size)
        return Block(name: text, address: Int(sub.big32(at + 4)), length: Int(sub.big32(at)), checksum: UInt16(sub[check]) << 8 | UInt16(sub[check + 1]))
    }

    func data(of block: Block, _ take: (_ address: Int, _ data: UnsafeRawBufferPointer) throws -> Void) throws {
        var done = 0, sum: UInt16 = 0
        while done < block.length {
            let count = min(buffer.count, block.length - done)
            try buffer.withUnsafeMutableBytes { bytes in
                let part = UnsafeMutableRawBufferPointer(rebasing: bytes[..<count])
                guard try source.read(into: part) == count else { throw ImportError.damaged(name) }
                sum ^= nki_xor16(part.baseAddress!.assumingMemoryBound(to: UInt8.self), count)
                try take(block.address + done, UnsafeRawBufferPointer(part))
            }
            done += count
            try progress(count)
        }
        guard sum == block.checksum else { throw ImportError.damaged(name) }
    }
}

struct Partition {
    let id, attributes: UInt32
    let first, count: Int                      // blocks

    /// Record 0xee of the core file's header (see tools/make-flash.py).
    static func table(from header: [UInt8], file: String) throws -> [Partition] {
        var at = 9
        while at + 3 <= header.count {
            let kind = header[at], long = kind == 0xed || kind == 0xee
            let start = at + (long ? 3 : 2), length = long ? Int(header[at + 1]) << 8 | Int(header[at + 2]) : Int(header[at + 1])
            guard start + length <= header.count else { break }
            if kind == 0xee, length >= 18 {
                let count = Int(header.big32(start + 14))
                guard count > 0, count <= (length - 18) / 16 else { break }
                return (0..<count).map {
                    let entry = start + 18 + 16 * $0
                    return Partition(id: header.big32(entry), attributes: header.big32(entry + 4),
                                     first: Int(header.big32(entry + 8)) / Flash.block, count: Int(header.big32(entry + 12)) / Flash.block)
                }
            }
            at = start + length
        }
        throw ImportError.damaged(file)
    }
}

/// The OneNAND image, as tools/make-flash.py writes it: 2112 bytes per page, 2048 of data and 64 spare.
final class Flash {
    static let block = 0x20000, sectors = 256, blocks = 2048, reserved = 46
    static let page = 2048, stored = 2112
    static let size = block * blocks
    static let fileSize = Int64(size / page * stored)

    private let file: RawFile
    private var buffer: [UInt8] = []

    init(creating url: URL, progress: (Int) throws -> Void) throws {
        file = try RawFile(creating: url)
        let erased = [UInt8](repeating: 0xff, count: 128 * Flash.stored * 4)
        var at: Int64 = 0
        while at < Flash.fileSize {
            let count = Int(min(Int64(erased.count), Flash.fileSize - at))
            try erased.withUnsafeBytes { try file.write(UnsafeRawBufferPointer(rebasing: $0[..<count]), at: at) }
            at += Int64(count)
            try progress(count)
        }
    }

    /// Writes data in an erased flash: the spare bytes between the pages become 0xff.
    func write(_ data: UnsafeRawBufferPointer, at address: Int) throws {
        guard data.count > 0 else { return }
        let start = position(address), end = position(address + data.count - 1) + 1
        let length = Int(end - start)
        if buffer.count < length { buffer = [UInt8](repeating: 0xff, count: length) }
        try buffer.withUnsafeMutableBytes { bytes in
            var done = 0
            while done < data.count {
                let inPage = (address + done) % Flash.page, count = min(Flash.page - inPage, data.count - done)
                let to = Int(position(address + done) - start)
                (bytes.baseAddress! + to).copyMemory(from: data.baseAddress! + done, byteCount: count)
                done += count
                if done < data.count { memset(bytes.baseAddress! + to + count, 0xff, Flash.stored - Flash.page) }
            }
            try file.write(UnsafeRawBufferPointer(rebasing: bytes[..<length]), at: start)
        }
    }

    func read(at address: Int, into target: UnsafeMutableRawBufferPointer) throws {
        var done = 0
        while done < target.count {
            let inPage = (address + done) % Flash.page, count = min(Flash.page - inPage, target.count - done)
            try file.read(at: position(address + done), into: UnsafeMutableRawBufferPointer(rebasing: target[done..<(done + count)]))
            done += count
        }
    }

    func sync() throws { try file.sync() }

    private func position(_ address: Int) -> Int64 { Int64(address / Flash.page * Flash.stored + address % Flash.page) }

    private func put(_ bytes: [UInt8], _ address: Int) throws {
        var done = 0
        while done < bytes.count {
            let count = min(Flash.page - (address + done) % Flash.page, bytes.count - done)
            try file.write(Array(bytes[done..<(done + count)]), at: position(address + done))
            done += count
        }
    }

    /// `at` counts the spare bytes only: 16 for each sector.
    private func putSpare(_ bytes: [UInt8], _ at: Int) throws {
        try file.write(bytes, at: Int64(at / 64 * Flash.stored + Flash.page + at % 64))
    }

    /// The tables of the block manager (Samsung XSR 1.7.1), as on a freshly formatted chip without bad blocks.
    func format(_ partitions: [Partition], file name: String) throws {
        guard partitions.allSatisfy({ $0.first + $0.count <= Flash.blocks - Flash.reserved }) else { throw ImportError.damaged(name) }
        for partition in partitions where partition.id == 10 { try formatTranslation(partition) }

        func pair(_ sector: Int, _ data: [UInt8], last: Bool) throws {
            for i in 0...1 {                    // written to two sectors; 0xfe in spare byte 5 confirms each
                try put(data.padded(to: 512, with: 0xff), (sector + i) * 512)
                try putSpare([i == 1 || last ? 0xfe : 0xff], (sector + i) * 16 + 5)
            }
        }
        var table = Array("XSRPARTI".utf8)
        table.append32(0x00010000)
        table.append32(UInt32(partitions.count))
        for p in partitions { for v in [p.id, p.attributes, UInt32(p.first), UInt32(p.count)] { table.append32(v) } }
        guard table.count <= 512 else { throw ImportError.damaged(name) }
        let low = Flash.blocks - Flash.reserved
        for (signature, block, other, info) in [("LOCKPCHD", Flash.blocks - 1, Flash.blocks - 2, table), ("ULOCKPCH", low + 2, low + 3, [])] {
            let sector = block * Flash.sectors
            var head = Array(signature.utf8)
            head.append16(1)
            head.append16(UInt16(other))
            head += [UInt8](repeating: 0, count: 8)
            try pair(sector, head, last: true)
            try pair(sector + 2, info, last: true)
            let emptyMap: [UInt8] = [0xfe, 0xfc, 0x01, 0x00]
            try pair(sector + 4, emptyMap, last: false)
            try pair(sector + 6, emptyMap, last: true)
        }
    }

    /// An empty partition of the sector translation layer; why, and where the numbers come from, is in tools/make-flash.py.
    private func formatTranslation(_ partition: Partition) throws {
        var config: [UInt8] = []
        for v: UInt32 in [100, 6, 2] { config.append32(v) }
        let zeros = 96 - config.reduce(0) { $0 + $1.nonzeroBitCount }
        var head = [UInt8](repeating: 0xff, count: 1024)
        head.put(config, 0)
        head[0x0c] = zeros & 1 == 1 ? 0xff : 0x01
        head.put(Array("XSR3".utf8), 0x10)
        var ident: [UInt8] = []
        for v in [partition.id, ~partition.id, 0, 0xffffffff] { ident.append32(v) }
        head.put(ident, 0x30)
        head[0x388] = 1
        for block in stride(from: partition.first, to: partition.first + partition.count, by: 2) {
            try put(head, block * Flash.block)
            let at = block * Flash.sectors * 16
            try putSpare([0, 0, 0], at + 2)     // erase count
            try putSpare([0], at + 16 + 6)
            try putSpare([0], at + 16 + 14)
            for sector in [0, 2, 3] { try putSpare([0xf0], at + 16 * sector + 14) }
        }
    }
}
