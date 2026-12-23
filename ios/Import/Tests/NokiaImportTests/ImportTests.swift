import CImport
import Foundation
import XCTest
@testable import NokiaImport

/// Everything here is made up by the test: no firmware is needed. The comparison with the user's own firmware is Tests/compare.sh.
final class ImportTests: XCTestCase {
    var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("nokia-import-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    // MARK: a made-up firmware

    func big(_ v: Int) -> [UInt8] { [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: v >> $0) } }

    func block(_ name: String, _ address: Int, _ data: [UInt8]) -> [UInt8] {
        let sum = nki_xor16(data, data.count)
        var sub: [UInt8] = name.isEmpty ? [] : [UInt8](repeating: 7, count: 20)
        if !name.isEmpty { sub += Array(name.utf8).padded(to: 12, with: 0) }
        sub += [0, 3, 0, UInt8(sum >> 8), UInt8(sum & 0xff)]
        if name.isEmpty { sub.append(1) }
        sub += big(data.count)
        sub += big(address)
        var bytes: [UInt8] = [name.isEmpty ? 0x54 : 0x5d, 1, name.isEmpty ? 0x17 : 0x27, UInt8(sub.count)]
        bytes += sub
        bytes.append(~bytes[1...].reduce(UInt8(0)) { $0 &+ $1 })
        return bytes + data
    }

    func fpsx(_ blocks: [[UInt8]], partitions: Bool = false) -> [UInt8] {
        var header = big(1) + [0xe6, 4, 1, 2, 3, 4]
        if partitions {
            let table = [[2, 2, 0x20000, 0x80000], [10, 1, 0x100000, 0x40000]].flatMap { $0.flatMap { big($0) } }
            let record = [UInt8](repeating: 1, count: 14) + big(2) + table
            header += [0xee, 0, UInt8(record.count)] + record
        }
        header.append(0)                       // the byte between the header and the blocks
        return [0xb2] + big(header.count) + header + blocks.flatMap { $0 }
    }

    func packed(_ text: [UInt8]) -> [UInt8] {
        var head = [UInt8](repeating: 0, count: 0x400), digest = [UInt8](repeating: 0, count: 20)
        nki_sha1(text, text.count, &digest)
        head.put([0xa3, 0x95, 0x97, 0x80], 0)
        head.put(digest, 0x24)
        // one stored deflate block
        let size = UInt8(text.count)
        head += [1, size, 0, ~size, 0xff]
        return head + text
    }

    let isa = Array("cellular".utf8), dsp = Array("sound".utf8)
    var rom: [UInt8] { (0..<5000).map { UInt8(truncatingIfNeeded: $0 * 7) } }

    func coreFile() -> [UInt8] {
        let loader = [UInt8](repeating: 0x55, count: 0x300) + Array("EPOCARM4ROM".utf8).padded(to: 0x100, with: 9)
        return fpsx([block("", 0, [1, 2, 3]), block("SOS*ISASW", 0x10000, packed(isa)), block("SOS*DSP0", 0x20000, packed(dsp)),
                     block("PASUBTOC", 0x30000, [1, 1, 1]), block("PAPUBKEYS", 0x31000, [2, 2]),
                     block("SOS+CORE", 0x40000, loader), block("", 0x40000 + loader.count, Array(rom[..<3001])),
                     block("", 0x40000 + loader.count + 3500, Array(rom[3500...]))], partitions: true)
    }

    @discardableResult
    func makeFirmware(_ name: String = "fw", core: [UInt8]? = nil) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data(core ?? coreFile()).write(to: url.appendingPathComponent("rm645_071.005_prd.core.fpsx"))
        try Data(fpsx([block("SOS+ROFS2", 0x60001, [9, 8, 7])])).write(to: url.appendingPathComponent("rm645_071.005_02.01_X_prd.rofs2.fpsx"))
        try Data(fpsx([])).write(to: url.appendingPathComponent("rm645_071.005_U000.000_prd.uda.fpsx"))
        return url
    }

    func error(_ body: () throws -> Void) -> ImportError? {
        do { try body() } catch { return error as? ImportError }
        return nil
    }

    // MARK: import

    func testImport() throws {
        let package = try Scanner.firmware(in: [makeFirmware()])[0]
        XCTAssertEqual(package.model, .c5)
        XCTAssertEqual(package.version, "071.005")
        XCTAssertEqual(package.files.map { $0.part }, [.core, .rofs2])
        let importer = Importer(folder: folder.appendingPathComponent("phone"))
        XCTAssertNil(importer.prepared)
        var fractions: [Double] = [], stages: [ImportProgress.Stage] = []
        let phone = try importer.run(package, progress: {
            fractions.append($0.fraction)
            if stages.last != $0.stage { stages.append($0.stage) }
        })
        XCTAssertEqual(importer.prepared, phone)
        XCTAssertEqual(stages, [.erasing, .reading(.core), .system, .radio, .reading(.rofs2), .finishing])
        XCTAssertEqual(fractions, fractions.sorted())
        XCTAssertEqual(fractions.last, 1)

        var expected = rom
        for i in 3001..<3500 { expected[i] = 0xff }                                        // no block writes there
        XCTAssertEqual([UInt8](try Data(contentsOf: importer.folder.appendingPathComponent("rom.bin"))), expected)
        let images = [UInt8](try Data(contentsOf: importer.folder.appendingPathComponent("images.bin")))
        XCTAssertEqual(images.u32(0), 0x200)
        XCTAssertEqual(images.u32(4), UInt32(0x400 + isa.count))
        XCTAssertEqual(images.u32(16), 0x10480000)
        XCTAssertEqual(Array(images[20..<32]), Array("SOS-ISASW".utf8) + [0, 0, 0])
        XCTAssertEqual(Array(images[0x600..<(0x600 + isa.count)]), isa)
        XCTAssertEqual(images.count % 16, 0)
        let flash = try RawFile(reading: importer.folder.appendingPathComponent("flash.img"))
        XCTAssertEqual(flash.size, 276824064)
        XCTAssertEqual(try flash.read(at: 0, count: 4), [1, 2, 3, 0xff])
        XCTAssertEqual(try flash.read(at: 0x60000 / 2048 * 2112, count: 5), [0xff, 9, 8, 7, 0xff])
        XCTAssertEqual(try flash.read(at: 8 * 64 * 2112, count: 4), [100, 0, 0, 0])            // the formatted PMM partition
        XCTAssertEqual(try flash.read(at: 2047 * 64 * 2112, count: 8), Array("LOCKPCHD".utf8))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: importer.folder.path).contains { $0.hasSuffix(".part") })

        // The phone is not erased by accident, nor by an import that is cancelled.
        try Data("key".utf8).write(to: importer.folder.appendingPathComponent("secure.key"))
        XCTAssertEqual(error { try importer.run(package) }, .alreadyPrepared)
        var calls = 0
        XCTAssertEqual(error { try importer.run(package, replace: true, isCancelled: { calls += 1; return calls > 20 }) }, .cancelled)
        XCTAssertEqual(importer.prepared, phone)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: importer.folder.path).count, 5)
        try importer.run(package, replace: true)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: importer.folder.path).sorted(), ["flash.img", "images.bin", "phone.json", "rom.bin"])
    }

    func testDamagedFiles() throws {
        let good = coreFile(), out = Importer(folder: folder.appendingPathComponent("phone")), name = "rm645_071.005_prd.core.fpsx"
        var flipped = good
        flipped[good.count - 10] ^= 1
        for (bytes, expected) in [(flipped, ImportError.damaged(name)), (Array(good.dropLast(7)), .damaged(name)), (Array(good[..<3]), .notFirmwareFile(name)),
                                  ([], .notFirmwareFile(name)), (Array("hello, world".utf8), .notFirmwareFile(name))] {
            let package = try Scanner.firmware(in: [makeFirmware(core: bytes)])[0]
            XCTAssertEqual(error { try out.run(package) }, expected)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: out.folder.path), [])
        }
        // Random damage must give an error, never a crash.
        var random = SystemRandomNumberGenerator()
        for _ in 0..<300 {
            var bytes = good
            for _ in 0..<3 { bytes[Int.random(in: 1..<bytes.count, using: &random)] = UInt8.random(in: 0...255, using: &random) }
            let reader = { try FirmwareReader(MemorySource(bytes), name: "x") { _ in } }
            _ = error {
                let r = try reader()
                while let block = try r.next() { try r.data(of: block) { _, _ in } }
                _ = try Partition.table(from: r.header, file: "x")
            }
        }
    }

    func testScan() throws {
        XCTAssertEqual(error { _ = try Scanner.firmware(in: [folder]) }, .noFirmware)
        try Data().write(to: folder.appendingPathComponent(".rm645_071.005_prd.core.fpsx.icloud"))
        XCTAssertEqual(error { _ = try Scanner.firmware(in: [folder]) }, .notDownloaded("rm645_071.005_prd.core.fpsx"))
        func put(_ path: String) throws -> URL {
            let url = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: url)
            return url
        }
        let rofs = try put("a/rm469_071.004_04.01_prd.rofs2.fpsx")
        XCTAssertEqual(error { _ = try Scanner.firmware(in: [folder]) }, .missingPart(.core))
        let core = try put("a/RM469_071.004_prd.core.FPSX")
        XCTAssertEqual(try Scanner.firmware(in: [folder])[0].model, .e52)
        XCTAssertEqual(try Scanner.firmware(in: [core, rofs])[0].missing, [])                 // files chosen one by one
        XCTAssertEqual(try Scanner.firmware(in: [core])[0].missing, [.rofs2])
        _ = try put("a/._rm469_071.004_prd.core.fpsx")
        _ = try put("b/rm645_061.005_prd.core.fpsx")
        _ = try put("b/rm645_061.005_01.01_prd.rofs2.fpsx")
        _ = try put("b/rm645_071.005_prd.core.fpsx")
        _ = try put("b/rm645_ENO_v_0.fpsx")
        let found = try Scanner.firmware(in: [folder])
        XCTAssertEqual(found.map { $0.version }, ["061.005", "071.004", "071.005"])
        XCTAssertEqual(found.map { $0.files.count }, [3, 2, 2])
        let other = try put("c/rm123_1_core.fpsx"), otherRofs = try put("c/rofs2.fpsx")
        let phone = Importer(folder: folder.appendingPathComponent("phone"))
        XCTAssertEqual(error { try phone.run(try Scanner.firmware(in: [other, otherRofs])[0]) }, .unsupportedModel("RM-123"))
    }

    /// Made with Python's lzma: the core, two language files and an empty file.
    let dpc = [UInt8](Data(base64Encoded:
        "XQAQAAAEAAAAGwAAAHJtNjQ1XzA3MS4wMDVfcHJkLmNvcmUuZnBzeAAAAAAoIwAAAAAAACQAAABybTY0NV8wNzEuMDA1XzAxLjAxX0FfcHJkLnJvZnMyLmZw" +
        "c3gAAAAA9AEAAAAAAAAkAAAAcm02NDVfMDcxLjAwNV8wMi4wMV9CX3ByZC5yb2ZzMi5mcHN4AAAAAI4rAAAAAAAABQAAAEUuZGNwAAAAAAAAAAAAAAAAAAAC" +
        "D1cCaMZ4ztgPkObrtt0fcGKwIScU+bGVilhgIXosrOd3mN9FhtqsaTRpDThkVeK3GBaqRBWZvqKQiwnWH8lH/+/emsaNvzPZtdRqrxbt9IO8aXTRI+bHhB4S" +
        "m6Z1kFaQiXIaWH9aPoAGTFZlP3jrrdfGVTsfZ+OoN4oZmfJM5qXLAHGJW88WI4GS8fcHv5vu3PoWEw5R0BBpiD7e5L3DpuCVgytLqJV1mHobigJ0eKah/Gpg" +
        "8KWtKshVxM8vBg9iG52FuRUcyJuUGWbUBiCGJqOtfGiEAi97jytXcjJWs9iID01/A1Y9w9War4y2pWgSIryM4Zg9NVt+L1vFxMsBfUW65J7Xc502x4lSBzXT" +
        "w/7a2HYa00sXbWIat6ltnSlPVt4Zp+XxcZe7Paof2kjUMtUYTxxs6Z5I46rakcGFytTo19CTgbRLekEnyVlPpKgqpR8Lw+Rm+1+dwbZeIGe9AAdpnPsgGZDO" +
        "/lc+NmbwKdNLJhdAAh/I437GmyhqH3LbHJqvL+MSw/rVVD9XlwxDLbfUwG2o3dwy61ydF399vk0N1lA1FS1KFmny9ipjbxAluD12q5dMrKFbpbIgGMgYbaYk" +
        "4lI8D4OkpJ0DNG/FoHFLjmFnv3tHQcpJifXRjHMr+LZCyLaHyRNlQ5TY+JkSPtqYmesC+mVg7yqQwiZ34JfAoaF+criPwstVHzjJ740A/h1M1EgswTtmaGm+" +
        "wOGR4/U6BbbdNUXHdGWZYxhj3xJI+jK0VOANASCrpx211adpRyGpnJHQI5Kc46ek4gCKW0ubheQLLf9t13rJ3V6NRn0iUnm/IkHrEFJIEPvMaRYkZsRyD71x" +
        "keCcEeG7kIJiP9s70Ca5zlpIxlB0hW0+Jbv323nm6qh/KWhlB4Hpox5xOvTvP0X5E1t+ncDOu5bsJzy4UERE18V3bwdcCvCprTXw/s1pRDrQdm/ZCVncN2d3" +
        "Y+u7NBfDw8Zme5eKh+3KC/UnawlnKUrQ8y/O/PC7IWeDmJFhbUHBU2Jr3nE9y77+/NP6qdMp00D8RajWt5w6xjILk9AnPqn4ZZWJivotZEcSBM+6mxHmcC+6" +
        "+g3MxW1IvS4FWfSB1t7ivTpWKTa2gDaN36PUH2xv7xtvnuqPk3fv/ogGEb6SWnFSUsXJiriuEZBM2H0hPTCxanJ7EQhI02CpzW7JM+RCJT5ghdRotQEjSjpo" +
        "8FRfZuq90FoGQTokT+tRoKErT0Lk0FZCU1wMZAhOaCVK5x6M2ZPlbJxn8m369ReR3aQcB2f+BdkuUEUwdiMprTqhJINXpSXE7Ff5l39Sr5haFIRjOfs/mKjK" +
        "UF8uG+y+SKUqrSDyVX4HrXRnOhpeVyf//rGcRw==")!)

    func testDpc() throws {
        let url = folder.appendingPathComponent("compressed_files.dpc")
        try Data(dpc).write(to: url)
        let package = try Scanner.firmware(in: [folder])[0]
        XCTAssertEqual(package.model, .c5)
        XCTAssertEqual(package.files.map { $0.file.size }, [9000, 500, 11150])
        func content(_ file: SourceFile, step: Int) throws -> [UInt8] {
            let source = try file.source()
            var all: [UInt8] = [], part = [UInt8](repeating: 0, count: step)
            while case let got = try part.withUnsafeMutableBytes({ try source.read(into: $0) }), got > 0 { all += part[..<got] }
            return all
        }
        var x = 1
        let noise = (0..<500).map { _ -> UInt8 in
            x = (x * 1103515245 + 12345) & 0x7fffffff
            return UInt8(truncatingIfNeeded: x >> 16)
        }
        for step in [1, 777, 1 << 16] {
            XCTAssertEqual(try content(package.files[0].file, step: step), (0..<9000).map { UInt8(truncatingIfNeeded: $0 * 7 + $0 / 251) })
            XCTAssertEqual(try content(package.files[1].file, step: step), noise)
            XCTAssertEqual(try content(package.files[2].file, step: step), (0..<400).flatMap { Array("line \($0 % 97) of the made-up file\n".utf8) })
        }
        // Two languages: the product's list chooses; without it nothing is guessed.
        let importer = Importer(folder: folder.appendingPathComponent("phone"))
        XCTAssertEqual(error { try importer.run(package) }, .severalVariants(package.files[1...].map { $0.file.name }))
        try Data("<Name>RM645_071.005_prd.core.fpsx</Name><Name>rm645_071.005_02.01_B_prd.rofs2.fpsx</Name>".utf8)
            .write(to: folder.appendingPathComponent("a.vpl"))
        XCTAssertEqual(try Scanner.firmware(in: [folder])[0].files.map { $0.file.size }, [9000, 11150])
        try Data("<Name>rm645_071.005_01.01_A_prd.rofs2.fpsx</Name>".utf8).write(to: folder.appendingPathComponent("b.vpl"))
        XCTAssertEqual(try Scanner.firmware(in: [folder])[0].variants.count, 2)              // the lists do not agree
        try FileManager.default.removeItem(at: folder.appendingPathComponent("b.vpl"))

        // Cancel works while the stream is only unpacked to get to a file.
        let chosen = try Scanner.firmware(in: [folder])[0]
        guard case .dpc(let archive, let entry) = chosen.files[1].file.place else { return XCTFail() }
        var skipped = 0
        archive.skipped = { skipped += $0 }
        XCTAssertEqual(try content(chosen.files[1].file, step: 5000).count, 11150)
        XCTAssertEqual(skipped, Int(entry.offset))
        archive.skipped = { _ in throw ImportError.cancelled }
        XCTAssertEqual(error { _ = try content(chosen.files[1].file, step: 5000) }, .cancelled)

        // The same firmware unpacked next to it, or in a folder of its own, is taken instead of a .dpc that is not clear.
        try FileManager.default.removeItem(at: folder.appendingPathComponent("a.vpl"))
        for place in ["", "unpacked/"] {
            let copy = try makeFirmware(place.isEmpty ? "." : "unpacked")
            let found = try Scanner.firmware(in: [folder])
            XCTAssertEqual(found.count, 1)
            XCTAssertEqual(found[0].files.map { $0.file.path }, ["rm645_071.005_prd.core.fpsx", "rm645_071.005_02.01_X_prd.rofs2.fpsx"].map { place + $0 })
            for name in try FileManager.default.contentsOfDirectory(atPath: copy.path) where name.hasSuffix(".fpsx") {
                try FileManager.default.removeItem(at: copy.appendingPathComponent(name))
            }
        }

        // The list next to a damaged .dpc does not hide what is wrong.
        try Data("<Name>x</Name>".utf8).write(to: folder.appendingPathComponent("a.vpl"))
        try Data(dpc[..<60]).write(to: url)
        XCTAssertEqual(error { _ = try Scanner.firmware(in: [folder]) }, .damaged("compressed_files.dpc"))
        try FileManager.default.removeItem(at: folder.appendingPathComponent("a.vpl"))

        // Damage must give an error or other bytes, never a crash.
        try Data(dpc.dropLast(200)).write(to: url)
        XCTAssertEqual(error { _ = try content(try Scanner.firmware(in: [url])[0].files[2].file, step: 5000) }, .damaged("compressed_files.dpc"))
        var random = SystemRandomNumberGenerator()
        for _ in 0..<200 {
            var bytes = dpc
            for _ in 0..<2 { bytes[Int.random(in: 0..<bytes.count, using: &random)] = UInt8.random(in: 0...255, using: &random) }
            try Data(bytes).write(to: url)
            _ = error { for file in try Scanner.firmware(in: [url])[0].files { _ = try content(file.file, step: 5000) } }
        }
    }

    func testBrokenArchives() throws {
        let url = folder.appendingPathComponent("a.zip")
        for bytes in [[], Array("PK".utf8), [0x50, 0x4b, 5, 6] + [UInt8](repeating: 0xff, count: 18), [0x50, 0x4b, 3, 4] + [UInt8](repeating: 0, count: 400)] as [[UInt8]] {
            try Data(bytes).write(to: url)
            XCTAssertEqual(error { _ = try Scanner.firmware(in: [url]) }, .damaged("a.zip"))
        }
    }

    // MARK: memory card

    func testCard() throws {
        let url = folder.appendingPathComponent("card")
        try MemoryCard.create(at: url, serial: 1)
        XCTAssertNotNil(error { try MemoryCard.create(at: url) })
        var info = stat()
        XCTAssertEqual(stat(url.path, &info), 0)
        XCTAssertEqual(info.st_size, 512 << 20)
        XCTAssertLessThan(info.st_blocks * 512, 1 << 20)
        func file(_ name: String, _ count: Int, _ value: UInt8) throws -> URL {
            let url = folder.appendingPathComponent(name)
            try Data([UInt8](repeating: value, count: count)).write(to: url)
            return url
        }
        var card = try MemoryCard(url)
        let free = card.free
        try card.add(try file("Mobile Speak ąčęėįšųūž.sisx", 20000, 1))
        try card.add(try file("empty.sis", 0, 0))
        try card.add(try file("mobile speak 2.sisx", 8192, 2))
        try card.add(try file("EMPTY.SIS", 8193, 3))
        try card.save()
        card = try MemoryCard(url)
        XCTAssertEqual(Set(card.items.map { $0.name }), ["Mobile Speak ąčęėįšųūž.sisx", "mobile speak 2.sisx", "EMPTY.SIS"])
        XCTAssertEqual(card.items.first { $0.name == "EMPTY.SIS" }?.size, 8193)
        XCTAssertEqual(card.free, free - 6 * 8192)
        XCTAssertEqual(error { try card.add(file("a?b.sis", 1, 1)) }, .cardNameTooLong("a?b.sis"))
        XCTAssertEqual(error { try card.add(file("empty.sis", 9000, 1), isCancelled: { true }) }, .cancelled)
        XCTAssertEqual(card.items.first { $0.name == "EMPTY.SIS" }?.size, 8193)             // still the old one
        for item in card.items { try card.remove(item.name) }
        XCTAssertEqual(card.free, free)
        XCTAssertEqual(error { for i in 0..<600 { try card.add(file("f", i, 1)); try card.add(file("file number \(i).sis", 1, 1)) } }, .cardFolderFull)
        try Data(count: 5000).write(to: url)
        XCTAssertEqual(error { _ = try MemoryCard(url) }, .notMemoryCard)
        try Data().write(to: url)
        XCTAssertEqual(error { _ = try MemoryCard(url) }, .notMemoryCard)
    }

    func testSHA1() {
        for (count, expected) in [(0, "da39a3ee5e6b4b0d3255bfef95601890afd80709"), (55, "c1c8bbdc22796e28c0e15163d20899b65621d65a"),
                                  (56, "c2db330f6083854c99d4b5bfb6e8f29f201be699"), (64, "0098ba824b5c16427bd7a1122a5a442a25ec644d")] {
            var digest = [UInt8](repeating: 0, count: 20)
            nki_sha1([UInt8](repeating: 0x61, count: count), count, &digest)
            XCTAssertEqual(digest.map { String(format: "%02x", $0) }.joined(), expected)
        }
    }

    func testMessages() {
        XCTAssertEqual(ImportError.cancelled.message(in: .lithuanian), "Atšaukta.")
        XCTAssertTrue(ImportError.missingPart(.rofs2).message(in: .english).contains("rofs2"))
    }
}

final class MemorySource: ByteSource {
    private var bytes: ArraySlice<UInt8>
    init(_ bytes: [UInt8]) { self.bytes = bytes[...] }
    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        let part = bytes.prefix(buffer.count)
        buffer.copyBytes(from: part)
        bytes = bytes.dropFirst(part.count)
        return part.count
    }
}
