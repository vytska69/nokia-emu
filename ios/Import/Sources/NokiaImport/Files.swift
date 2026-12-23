import CImport
import Foundation

/// Bytes read in order.
protocol ByteSource: AnyObject {
    /// Fills as much of the buffer as there is data for; less than asked only at the end.
    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int
}

/// An open file. Errors carry only the file's name.
final class RawFile {
    let descriptor: Int32
    let name: String

    init(reading url: URL) throws {
        name = url.lastPathComponent
        descriptor = open(url.path, O_RDONLY)
        if descriptor < 0 { throw ImportError.unreadable(name) }
    }

    init(updating url: URL) throws {
        name = url.lastPathComponent
        descriptor = open(url.path, O_RDWR)
        if descriptor < 0 { throw ImportError.unreadable(name) }
    }

    init(creating url: URL) throws {
        name = url.lastPathComponent
        descriptor = open(url.path, O_RDWR | O_CREAT | O_TRUNC, 0o644)
        if descriptor < 0 { throw ImportError.write(name) }
    }

    deinit { close(descriptor) }

    var size: Int64 {
        var info = stat()
        return fstat(descriptor, &info) == 0 ? Int64(info.st_size) : 0
    }

    func read(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer) throws {
        guard buffer.count > 0 else { return }
        if nki_pread_all(descriptor, buffer.baseAddress, buffer.count, offset) != 0 {
            throw errno == 0 ? ImportError.damaged(name) : ImportError.unreadable(name)
        }
    }

    func read(at offset: Int64, count: Int) throws -> [UInt8] {
        guard offset >= 0, count >= 0, offset + Int64(count) <= size else { throw ImportError.damaged(name) }
        var bytes = [UInt8](repeating: 0, count: count)
        try bytes.withUnsafeMutableBytes { try read(at: offset, into: $0) }
        return bytes
    }

    func write(_ buffer: UnsafeRawBufferPointer, at offset: Int64) throws {
        guard buffer.count > 0 else { return }
        if nki_pwrite_all(descriptor, buffer.baseAddress, buffer.count, offset) != 0 { throw writeError() }
    }

    func write(_ bytes: [UInt8], at offset: Int64) throws {
        try bytes.withUnsafeBytes { try write($0, at: offset) }
    }

    /// Sets the length; new space is a hole that reads as zeros.
    func setSize(_ size: Int64) throws {
        if ftruncate(descriptor, off_t(size)) != 0 { throw writeError() }
    }

    func sync() throws {
        if fsync(descriptor) != 0 { throw writeError() }
    }

    private func writeError() -> ImportError {
        errno == ENOSPC || errno == EDQUOT ? .noSpace(neededMegabytes: Importer.neededMegabytes) : .write(name)
    }
}

final class FileSource: ByteSource {
    private let file: RawFile
    private var at: Int64 = 0
    private let end: Int64

    init(_ url: URL) throws {
        file = try RawFile(reading: url)
        end = file.size
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        let count = Int(min(Int64(buffer.count), end - at))
        try file.read(at: at, into: UnsafeMutableRawBufferPointer(rebasing: buffer[..<count]))
        at += Int64(count)
        return count
    }
}

/// A file of a ZIP archive, unpacked while it is read. The CRC is checked at the end.
final class ZipSource: ByteSource {
    private let file: RawFile
    private let entry: ZipArchive.Entry
    private var at: Int64
    private var packedLeft: Int64
    private var left: Int64
    private var crc: UInt32 = 0
    private let stream: OpaquePointer?
    private var input = [UInt8](repeating: 0, count: 1 << 16)
    private var inputAt = 0, inputEnd = 0

    init(_ file: RawFile, _ entry: ZipArchive.Entry) throws {
        self.file = file
        self.entry = entry
        let local = try file.read(at: entry.offset, count: 30)
        guard local.u32(0) == 0x04034b50 else { throw ImportError.damaged(file.name) }
        at = entry.offset + 30 + Int64(local.u16(26)) + Int64(local.u16(28))
        packedLeft = entry.packed
        left = entry.size
        switch entry.method {
        case 0: stream = nil
        case 8: stream = nki_inflate_new()
        default: throw ImportError.archiveUnsupported(file.name)
        }
        guard entry.method == 8 || entry.packed == entry.size, at + packedLeft <= file.size else { throw ImportError.damaged(file.name) }
    }

    deinit { nki_inflate_free(stream) }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        let want = Int(min(Int64(buffer.count), left))
        guard want > 0 else { return 0 }
        let target = UnsafeMutableRawBufferPointer(rebasing: buffer[..<want])
        if let stream {
            var done = 0
            while done < want {
                if inputAt == inputEnd, packedLeft > 0 {
                    inputEnd = Int(min(Int64(input.count), packedLeft))
                    inputAt = 0
                    try input.withUnsafeMutableBytes { try file.read(at: at, into: UnsafeMutableRawBufferPointer(rebasing: $0[..<inputEnd])) }
                    at += Int64(inputEnd)
                    packedLeft -= Int64(inputEnd)
                }
                var used = 0, made = 0
                let result = input.withUnsafeBufferPointer {
                    nki_inflate_run(stream, $0.baseAddress! + inputAt, inputEnd - inputAt, &used,
                                    target.baseAddress!.assumingMemoryBound(to: UInt8.self) + done, want - done, &made)
                }
                inputAt += used
                done += made
                if result < 0 || done < want && (result == 1 || used == 0 && made == 0) { throw ImportError.damaged(entry.name) }
            }
        } else {
            try file.read(at: at, into: target)
            at += Int64(want)
        }
        crc = nki_crc32(crc, target.baseAddress!.assumingMemoryBound(to: UInt8.self), want)
        left -= Int64(want)
        if left == 0, crc != entry.crc { throw ImportError.damaged(entry.name) }
        return want
    }
}

struct ZipArchive {
    struct Entry {
        let name: String
        let method: UInt16
        let crc: UInt32
        let packed: Int64
        let size: Int64
        let offset: Int64
        let encrypted: Bool
    }

    let file: RawFile
    let entries: [Entry]

    init(_ url: URL) throws {
        file = try RawFile(reading: url)
        let size = file.size
        let tail = Int(min(size, 65557))
        let bytes = try file.read(at: size - Int64(tail), count: tail)
        guard tail >= 22, let end = stride(from: tail - 22, through: 0, by: -1).first(where: { bytes.u32($0) == 0x06054b50 }) else {
            throw ImportError.damaged(file.name)
        }
        var count = Int(bytes.u16(end + 10)), length = Int64(bytes.u32(end + 12)), start = Int64(bytes.u32(end + 16))
        if end >= 20, bytes.u32(end - 20) == 0x07064b50 {                               // ZIP64
            let more = try file.read(at: Int64(clamping: bytes.u64(end - 12)), count: 56)
            guard more.u32(0) == 0x06064b50 else { throw ImportError.damaged(file.name) }
            count = Int(clamping: more.u64(32))
            length = Int64(clamping: more.u64(40))
            start = Int64(clamping: more.u64(48))
        }
        guard length <= 64 << 20, start <= size - length else { throw ImportError.damaged(file.name) }
        let list = try file.read(at: start, count: Int(length))
        var found: [Entry] = []
        var at = 0
        for _ in 0..<count {
            guard at + 46 <= list.count, list.u32(at) == 0x02014b50 else { throw ImportError.damaged(file.name) }
            let nameEnd = at + 46 + Int(list.u16(at + 28)), extraEnd = nameEnd + Int(list.u16(at + 30))
            guard extraEnd <= list.count else { throw ImportError.damaged(file.name) }
            let raw = list[(at + 46)..<nameEnd]
            let name = String(bytes: raw, encoding: .utf8) ?? String(raw.map { Character(UnicodeScalar($0)) })
            var packed = Int64(list.u32(at + 20)), full = Int64(list.u32(at + 24)), offset = Int64(list.u32(at + 42))
            var extra = nameEnd
            while extra + 4 <= extraEnd {
                let fieldEnd = extra + 4 + Int(list.u16(extra + 2))
                if list.u16(extra) == 1, fieldEnd <= extraEnd {
                    var value = extra + 4
                    func next(_ old: inout Int64) {
                        if old == 0xffffffff, value + 8 <= fieldEnd {
                            old = Int64(clamping: list.u64(value))
                            value += 8
                        }
                    }
                    next(&full)
                    next(&packed)
                    next(&offset)
                }
                extra = fieldEnd
            }
            if !name.hasSuffix("/") {
                guard offset <= size, packed <= size else { throw ImportError.damaged(file.name) }
                found.append(Entry(name: name, method: list.u16(at + 10), crc: list.u32(at + 16), packed: packed, size: full, offset: offset,
                                   encrypted: list.u16(at + 8) & 1 != 0))
            }
            at = extraEnd + Int(list.u16(at + 32))
        }
        entries = found
    }
}

/// A file of a .rar or .7z archive, read through the system's libarchive.
final class ArchiveSource: ByteSource {
    private let archive: OpaquePointer
    private let name: String
    private var left: Int64

    static func list(_ url: URL) throws -> [(name: String, size: Int64, encrypted: Bool)] {
        guard let archive = nki_archive_open(url.path) else { throw ImportError.archiveUnsupported(url.lastPathComponent) }
        defer { nki_archive_close(archive) }
        var found: [(name: String, size: Int64, encrypted: Bool)] = []
        while let entry = try next(archive, url.lastPathComponent) { found.append(entry) }
        return found
    }

    private static func next(_ archive: OpaquePointer, _ file: String) throws -> (name: String, size: Int64, encrypted: Bool)? {
        var name: UnsafePointer<CChar>?, size: Int64 = 0, encrypted: Int32 = 0
        switch nki_archive_next(archive, &name, &size, &encrypted) {
        case 0: return nil
        case 1: return (String(cString: name!).replacingOccurrences(of: "\\", with: "/"), size, encrypted != 0)
        default: throw ImportError.damaged(file)
        }
    }

    init(_ url: URL, index: Int) throws {
        name = url.lastPathComponent
        guard let archive = nki_archive_open(url.path) else { throw ImportError.archiveUnsupported(url.lastPathComponent) }
        self.archive = archive
        left = 0
        for _ in 0...index {
            guard let entry = try ArchiveSource.next(archive, name) else { throw ImportError.damaged(name) }
            left = entry.size
        }
    }

    deinit { nki_archive_close(archive) }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        var done = 0
        while done < buffer.count {
            let count = nki_archive_read(archive, buffer.baseAddress! + done, buffer.count - done)
            if count < 0 { throw ImportError.damaged(name) }
            if count == 0 { break }
            done += count
        }
        left -= Int64(done)
        if done < buffer.count, left != 0 { throw ImportError.damaged(name) }
        return done
    }
}

/// The compressed_files.dpc of Nokia's firmware packages: five bytes of LZMA properties, the list of the files, then all of them one
/// after another in a single LZMA stream. The number between a file's name and its size is not used here.
/// A file that begins after the last byte read goes on from there, so that the stream is not unpacked again for each file.
final class Dpc {
    struct Entry {
        let name: String
        let size: Int64
        /// Where it begins in the unpacked data
        let offset: Int64
    }

    /// Unpacks the stream from its beginning.
    private final class Stream {
        private let source: ByteSource
        private let name: String
        private var lzma: OpaquePointer?
        private var error: Error?
        private(set) var position: Int64 = 0

        init(_ source: ByteSource, properties: [UInt8], name: String) throws {
            self.source = source
            self.name = name
            lzma = nki_lzma_new(properties, { context, buffer, size in
                let stream = Unmanaged<Stream>.fromOpaque(context!).takeUnretainedValue()
                do { return try stream.source.read(into: UnsafeMutableRawBufferPointer(start: buffer, count: size)) } catch {
                    stream.error = error
                    return -1
                }
            }, Unmanaged.passUnretained(self).toOpaque())
            if lzma == nil { throw ImportError.archiveUnsupported(name) }
        }

        deinit { nki_lzma_free(lzma) }

        /// `buffer` nil skips the bytes.
        func read(_ buffer: UnsafeMutableRawPointer?, _ count: Int) throws {
            position += Int64(count)
            if nki_lzma_read(lzma, buffer?.assumingMemoryBound(to: UInt8.self), count) != 0 { throw error ?? ImportError.damaged(name) }
        }
    }

    let file: SourceFile
    let entries: [Entry]
    private var stream: Stream?
    /// Called with the size of every piece that is unpacked only to get past it; may throw to stop
    var skipped: (Int) throws -> Void = { _ in }
    var position: Int64 { stream?.position ?? 0 }

    init(_ file: SourceFile) throws {
        self.file = file
        entries = try Dpc.header(file.source(), file.name).entries
    }

    private static func header(_ source: ByteSource, _ name: String) throws -> (properties: [UInt8], entries: [Entry]) {
        func bytes(_ count: Int) throws -> [UInt8] {
            var part = [UInt8](repeating: 0, count: count)
            guard try part.withUnsafeMutableBytes({ try source.read(into: $0) }) == count else { throw ImportError.damaged(name) }
            return part
        }
        let start = try bytes(9), count = start.u32(5)
        guard count <= 4096 else { throw ImportError.damaged(name) }
        var entries: [Entry] = [], offset: Int64 = 0
        for _ in 0..<count {
            let length = Int(try bytes(4).u32(0))
            guard (1...1024).contains(length) else { throw ImportError.damaged(name) }
            let raw = try bytes(length), size = Int64(clamping: try bytes(12).u64(4))
            guard size <= 4 << 30 else { throw ImportError.damaged(name) }
            entries.append(Entry(name: String(bytes: raw, encoding: .utf8) ?? String(raw.map { Character(UnicodeScalar($0)) }),
                                 size: size, offset: offset))
            offset += size
        }
        return (Array(start[..<5]), entries)
    }

    fileprivate func read(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer) throws {
        if stream == nil || stream!.position > offset {
            stream = nil
            let source = try file.source()
            stream = try Stream(source, properties: Dpc.header(source, file.name).properties, name: file.name)
        }
        let stream = stream!
        do {
            while stream.position < offset {
                let count = Int(min(offset - stream.position, 1 << 20))
                try stream.read(nil, count)
                try skipped(count)
            }
            try stream.read(buffer.baseAddress!, buffer.count)
        } catch {
            self.stream = nil
            throw error
        }
    }
}

final class DpcSource: ByteSource {
    private let dpc: Dpc
    private var at: Int64
    private let end: Int64

    init(_ dpc: Dpc, _ entry: Dpc.Entry) {
        self.dpc = dpc
        at = entry.offset
        end = entry.offset + entry.size
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        let want = Int(min(Int64(buffer.count), end - at))
        guard want > 0 else { return 0 }
        try dpc.read(at: at, into: UnsafeMutableRawBufferPointer(rebasing: buffer[..<want]))
        at += Int64(want)
        return want
    }
}

// Numbers in byte arrays. The callers check the bounds.
extension Array where Element == UInt8 {
    func u16(_ at: Int) -> UInt16 { UInt16(self[at]) | UInt16(self[at + 1]) << 8 }
    func u32(_ at: Int) -> UInt32 { UInt32(u16(at)) | UInt32(u16(at + 2)) << 16 }
    func u64(_ at: Int) -> UInt64 { UInt64(u32(at)) | UInt64(u32(at + 4)) << 32 }
    func big32(_ at: Int) -> UInt32 { u32(at).byteSwapped }

    mutating func append16(_ value: UInt16) { append(contentsOf: [UInt8(truncatingIfNeeded: value), UInt8(value >> 8)]) }
    mutating func append32(_ value: UInt32) {
        append16(UInt16(truncatingIfNeeded: value))
        append16(UInt16(value >> 16))
    }
    mutating func put16(_ value: UInt16, _ at: Int) {
        self[at] = UInt8(truncatingIfNeeded: value)
        self[at + 1] = UInt8(value >> 8)
    }
    mutating func put(_ bytes: [UInt8], _ at: Int) { replaceSubrange(at..<(at + bytes.count), with: bytes) }
    func padded(to count: Int, with value: UInt8) -> [UInt8] { self + [UInt8](repeating: value, count: Swift.max(0, count - self.count)) }
}
