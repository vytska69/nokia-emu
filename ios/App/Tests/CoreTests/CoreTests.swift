import Foundation
import NokiaRing
import XCTest
@testable import NokiaAppCore

final class KeyTests: XCTestCase {
    private var time = 0.0, queue: [(Double, () -> Void)] = [], log: [String] = []

    private func sender() -> KeySender {
        KeySender(now: { self.time }, after: { self.queue.append((self.time + $0, $1)) }, send: { self.log.append(String(format: "%.2f ", self.time) + $0.rawValue + ($1 ? "+" : "-")) })
    }

    private func advance(to end: Double) {
        while let i = queue.indices.min(by: { queue[$0].0 < queue[$1].0 }), queue[i].0 <= end {
            let (t, f) = queue.remove(at: i)
            time = t
            f()
        }
        time = end
    }

    func testShortTapsAreStretchedAndKeptApart() {
        let s = sender()
        s.tap(.d2); s.tap(.d2)
        advance(to: 1)
        XCTAssertEqual(log, ["0.00 d2+", "0.10 d2-", "0.16 d2+", "0.26 d2-"])
    }

    func testHoldLastsAsLongAsTheFinger() {
        let s = sender()
        s.down(.d5, by: .touch(1)); advance(to: 2); s.up(.d5, by: .touch(1)); advance(to: 3)
        XCTAssertEqual(log, ["0.00 d5+", "2.00 d5-"])
    }

    func testLongPressAndTwoKeysTogether() {
        let s = sender()
        s.setLatch(.hash, true); advance(to: 1); s.tap(.right); advance(to: 2); s.setLatch(.hash, false); s.longPress(.home); advance(to: 5)
        XCTAssertEqual(log, ["0.00 hash+", "1.00 right+", "1.10 right-", "2.00 hash-", "2.00 home+", "3.20 home-"])
    }

    func testTwoHoldersOfOneKey() {
        let s = sender()
        s.down(.up, by: .touch(1)); s.down(.up, by: .keyboard); advance(to: 1); s.up(.up, by: .touch(1)); advance(to: 2)
        XCTAssertEqual(log, ["0.00 up+"])
        s.up(.up, by: .touch(9)); s.up(.up, by: .keyboard)
        XCTAssertEqual(log.last, "2.00 up-")
    }

    func testReleaseAll() {
        let s = sender()
        var latch: [Bool] = []
        s.onLatchChange = { latch.append($1) }
        s.setLatch(.hash, true); s.tap(.d1); s.tap(.d1); s.releaseAll(); advance(to: 3)
        XCTAssertEqual(Set(log), ["0.00 hash+", "0.00 d1+", "0.00 hash-", "0.00 d1-"])
        XCTAssertEqual(log.count, 4)
        XCTAssertEqual(latch, [true, false])
        s.tap(.d1); advance(to: 4)
        XCTAssertEqual(log.count, 6)
    }

    func testPressMode() {
        let t = TouchTracker()
        XCTAssertEqual(t.began(1, on: .home), [.found(.home), .down(.home, 1)])
        XCTAssertEqual(t.moved(1, to: .d1), [])
        XCTAssertEqual(t.began(2, on: .d3), [.found(.d3), .down(.d3, 2)])
        XCTAssertEqual(t.ended(2), [.up(.d3, 2)])
        XCTAssertEqual(t.ended(1), [.up(.home, 1)])
        XCTAssertEqual(t.began(3, on: nil) + t.ended(3), [])
    }

    func testExploreMode() {
        let t = TouchTracker()
        t.mode = .explore
        XCTAssertEqual(t.began(1, on: .d1), [.found(.d1)])
        XCTAssertEqual(t.moved(1, to: .d1), [])
        XCTAssertEqual(t.moved(1, to: .d2), [.found(.d2)])
        XCTAssertEqual(t.ended(1), [.tap(.d2)])
        // the second finger holds the key, and lifting the first one then does nothing more
        _ = t.began(1, on: .d5)
        XCTAssertEqual(t.began(2, on: .d9), [.down(.d5, 2)])
        XCTAssertEqual(t.ended(2), [.up(.d5, 2)])
        XCTAssertEqual(t.ended(1), [])
        // off the keypad and cancelled: no press
        _ = t.began(1, on: .d5)
        XCTAssertEqual(t.moved(1, to: nil), [])
        XCTAssertEqual(t.ended(1), [])
        _ = t.began(1, on: .d5)
        XCTAssertEqual(t.ended(1, cancelled: true), [])
    }

    func testEveryKeyOfThePhonesIsThere() {
        // docs/c5-00.md: 24 keys and end/power; 29 keys and power
        XCTAssertEqual(Phone.c5.layout.slots.count, 25)
        XCTAssertEqual(Phone.e52.layout.slots.count, 30)
        for m in Phone.allCases {
            XCTAssertEqual(Set(m.layout.keys).count, m.layout.slots.count)
            XCTAssertEqual(Set(m.layout.keys.map(\.qcode)).count, m.layout.slots.count)
            XCTAssertTrue(m.layout.keys.contains(m.powerKey))
            XCTAssertEqual(m.layout.slots.reduce(0) { $0 + $1.width * $1.height }, 1, accuracy: 1e-9)
            for s in m.layout.slots {
                XCTAssertEqual(m.layout.key(x: s.x + s.width / 2, y: s.y + s.height / 2), s.key)
                XCTAssertTrue(s.key.caption != nil || s.key.symbol != nil)
            }
            // every key can be reached from an external keyboard
            let typed = Set((0..<0x70).flatMap { u in [false, true].compactMap { KeyboardMap.key(usage: u, shift: $0, phone: m) } })
            XCTAssertEqual(typed, Set(m.layout.keys))
        }
        XCTAssertEqual(PhoneKey.d7.qcode, "7")
        XCTAssertEqual(KeyboardMap.key(usage: 0x25, shift: true, phone: .c5), .star)
        XCTAssertEqual(KeyboardMap.key(usage: 0x25, shift: false, phone: .c5), .d8)
    }
}

final class FrontTests: XCTestCase {
    /// Width and height of the keypad view (below the buttons, without the safe area), from the first iPhone SE to the largest.
    private let sizes = [(320.0, 520.0), (375, 619), (375, 680), (390, 715), (402, 730), (430, 791), (440, 812)]

    private func all(_ check: (PhoneFront, Phone, Area) -> Void) {
        for phone in Phone.allCases {
            for (w, h) in sizes { for contrast in [false, true] { check(PhoneFront(phone, width: w, height: h, highContrast: contrast), phone, Area(0, 0, w, h)) } }
        }
    }

    func testEveryKeyCanBeTouched() {
        all { front, phone, view in
            XCTAssertEqual(front.keys.map(\.key), phone.layout.keys)       // the same keys in the same order as in the plain look
            for k in front.keys {
                XCTAssertTrue(view.contains(k.touch), "\(phone) \(k.key)")
                XCTAssertEqual(front.key(at: k.touch.center), k.key)
                XCTAssertFalse(front.screen.overlaps(k.touch), "\(phone) \(k.key)")
                XCTAssertEqual(front.keys.filter { $0.touch.overlaps(k.touch) }.count, 1, "\(phone) \(k.key)")
                XCTAssertEqual(front.parts.filter { $0.box.contains(k.touch) }.count, 1, "\(phone) \(k.key)")
                if view.width >= 375 { XCTAssertGreaterThanOrEqual(min(k.touch.width, k.touch.height), 44, "\(phone) \(k.key) \(view)") }
            }
        }
    }

    /// The finger hits the key where it sees it: the drawn key is on its place, but for small overlaps at the edges.
    func testKeysAreDrawnWhereTheyAreTouched() {
        all { front, phone, view in
            for k in front.keys {
                let b = k.outline.bounds
                XCTAssertTrue(k.touch.inset(-8).contains(b), "\(phone) \(k.key) \(b) \(k.touch)")
                XCTAssertTrue(k.touch.contains(b.center), "\(phone) \(k.key)")
            }
        }
    }

    func testScreenAndPictureFit() {
        all { front, _, view in
            XCTAssertEqual(front.screen.width / front.screen.height, 0.75, accuracy: 1e-9)
            XCTAssertTrue(view.contains(front.screen))
            XCTAssertGreaterThan(front.screen.height, view.height * 0.3)
            for part in front.parts { XCTAssertFalse(front.screen.overlaps(part.box)) }
            for mark in front.marks {
                switch mark {
                case .fill(let o, let paint):
                    XCTAssertTrue(view.contains(o.bounds))
                    XCTAssertFalse(paint.inks.isEmpty)
                case .line(let o, _, _): XCTAssertTrue(view.contains(o.bounds))
                case .text(let s, let c, let size, _, _):
                    XCTAssertTrue(!s.isEmpty && size > 5)
                    XCTAssertTrue(view.contains(c))
                }
            }
        }
    }
}

final class StoreTests: XCTestCase {
    private var root = URL(fileURLWithPath: "/")
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }
    private func put(_ s: String, _ u: URL) throws { try Data(s.utf8).write(to: u) }
    private func text(_ u: URL) -> String? { try? String(contentsOf: u, encoding: .utf8) }

    private func fill(_ p: PhoneStore, _ s: String) throws {
        try FileManager.default.createDirectory(at: p.folder, withIntermediateDirectories: true)
        for n in ["rom.bin", "images.bin", "flash.img", "phone.json"] { try put(s, p.folder.appendingPathComponent(n)) }
    }

    func testBackupIsOnlyMadeFromASavedState() throws {
        let p = PhoneStore(phone: .c5, in: root)
        XCTAssertFalse(p.isReady)
        try fill(p, "one")
        XCTAssertTrue(p.isReady)
        try p.prepareForStart()
        try put("two", p.flash); try put("key", p.key); p.markSaved()
        try p.prepareForStart()                                 // copies "two"
        try put("broken", p.flash)                              // and is killed
        XCTAssertTrue(p.wasInterrupted)
        try p.prepareForStart()                                 // must keep "two"
        try p.restoreBackup()
        XCTAssertEqual(text(p.flash), "two")
        XCTAssertEqual(text(p.key), "key")
        XCTAssertFalse(p.wasInterrupted)
        XCTAssertTrue(p.hasBackup)
    }

    func testRestoreTakesTheKeyAwayWithTheFlashItBelongsTo() throws {
        let p = PhoneStore(phone: .e52, in: root)
        try fill(p, "new")
        try p.prepareForStart()
        try put("used", p.flash); try put("key", p.key)
        try p.restoreBackup()
        XCTAssertEqual(text(p.flash), "new")
        XCTAssertNil(text(p.key))
        p.forgetOldPhone()
        XCTAssertFalse(p.hasBackup)
    }

    func testArguments() throws {
        let p = PhoneStore(phone: .c5, in: root.appendingPathComponent("a,b"))
        let a = p.arguments(battery: 42, charging: true)
        XCTAssertTrue(a.contains { $0.contains("a,,b/c5-00/secure.key,clock=") && $0.contains("a,,b/c5-00/clock.txt,audiodev=snd,battery=42,charging=on") })
        XCTAssertFalse(a.contains { $0.contains("card.img") })
        XCTAssertEqual(a[a.firstIndex(of: "-kernel")! + 1], p.rom.path)
        XCTAssertEqual(a[a.firstIndex(of: "-accel")! + 1], "tcg,tb-size=256")
    }
}

final class RingTests: XCTestCase {
    private func read(_ r: OpaquePointer, _ n: Int) -> [Float] {
        var l = [Float](repeating: 9, count: n), g = l
        nokia_ring_read(r, &l, &g, Int32(n))
        XCTAssertEqual(l, g)
        return l
    }

    private func tone(_ from: Int, _ n: Int) -> [Int16] { (0..<n).map { Int16(10000 * sin(Double(from + $0) * 0.05)) } }

    /// The writer's clock is 0.2 % fast or slow, and its pieces come unevenly. Nothing may break off, and the delay stays short.
    func testDriftingClocks() {
        for speed in [0.998, 1.002] {
            let r = nokia_ring_new(48000)!
            defer { nokia_ring_free(r) }
            var written = 0, delay = 0, before: Float = 0, jump: Float = 0
            for i in 0..<20000 {                                // 256 frames each: 107 s
                let due = Int(Double((i - i % 3) * 256) * speed) + 512
                while written + 480 <= due { nokia_ring_write(r, tone(written, 480), 480, 1); written += 480 }
                for v in read(r, 256) {
                    if i > 100 { jump = max(jump, abs(v - before)) }
                    before = v
                }
                if i > 1000 { delay = max(delay, Int(nokia_ring_fill(r))) }
            }
            XCTAssertEqual(nokia_ring_underruns(r), 0)
            XCTAssertLessThan(delay, 48000 / 10)
            XCTAssertLessThan(jump, 0.02)                       // the tone itself changes by 0.0153 at most
        }
    }

    func testShortSoundIsPlayedAndBreaksAreCounted() {
        let r = nokia_ring_new(48000)!
        defer { nokia_ring_free(r) }
        XCTAssertEqual(read(r, 256), [Float](repeating: 0, count: 256))
        nokia_ring_write(r, tone(0, 480), 480, 1)
        XCTAssertGreaterThan((0..<20).flatMap { _ in read(r, 256) }.max()!, 0.3)
        XCTAssertLessThan(nokia_ring_quiet_frames(r), 5000)
        let before = nokia_ring_target(r)
        nokia_ring_write(r, tone(0, 2400), 2400, 1)
        _ = read(r, 256)
        XCTAssertEqual(nokia_ring_underruns(r), 1)
        XCTAssertGreaterThan(nokia_ring_target(r), before)
        for _ in 0..<400 { _ = read(r, 256) }
        XCTAssertGreaterThan(nokia_ring_quiet_frames(r), 48000)
        nokia_ring_write(r, tone(0, 48000), 48000, 1)           // far too much at once: skips to the wanted delay
        _ = read(r, 256)
        XCTAssertLessThan(nokia_ring_fill(r), 6000)
        XCTAssertEqual(nokia_ring_underruns(r), 1)
        XCTAssertNil(nokia_ring_new(0))
    }
}

final class NarratorTests: XCTestCase {
    private func row(_ t: String, _ on: Bool = false) -> ScreenNarrator.Row { .init(text: t, isHighlighted: on) }

    func testOnlyTheChangeIsSaid() {
        let n = ScreenNarrator(selected: { "pasirinkta " + $0 })
        XCTAssertEqual(n.update([row("9:00"), row("Meniu"), row("Kalba", true), row("Data"), row("Gerai")]), "Meniu. pasirinkta Kalba. Data. Gerai")
        XCTAssertNil(n.update([row("9:01"), row("Meniu"), row("Kalba", true), row("Data"), row("Gerai")]))
        XCTAssertEqual(n.update([row("9:01"), row("Meniu"), row("Kalba"), row("Data", true), row("Gerai")]), "pasirinkta Data")
        XCTAssertEqual(n.update([row("9:01"), row("Meniu"), row("Data"), row("Laikas", true), row("Gerai")]), "pasirinkta Laikas")
        XCTAssertEqual(n.update([row("Data:"), row("29", true), row("/05"), row("Gerai")]), "Data:. pasirinkta 29. /05. Gerai")
        XCTAssertNil(n.update([]))                              // an empty picture between two screens
        XCTAssertEqual(n.everything, "")
        XCTAssertEqual(n.update([row("Data:"), row("30", true), row("/05"), row("Gerai")]), "pasirinkta 30")
    }
}

final class PackageTests: XCTestCase {
    func testGuess() {
        let card = ["readme.txt", "MobileSpeak_S60_v5.82.sisx", "MobileSpeak_S60_v5.90.sisx", "MobileSpeak_S60_v5.9.sisx", "rosasoft_16k_3rd.SIS", "Snake.sis"]
        XCTAssertEqual(ReaderPackages.reader(in: card), "MobileSpeak_S60_v5.90.sisx")
        XCTAssertEqual(ReaderPackages.voice(in: card), "rosasoft_16k_3rd.SIS")
        XCTAssertEqual(ReaderPackages.voiceName(of: "rosasoft_16k_3rd.SIS"), "Rosasoft")
        XCTAssertNil(ReaderPackages.reader(in: ["Snake.sis", "Speak.txt"]))
        XCTAssertNil(ReaderPackages.voice(in: []))
        XCTAssertNil(ReaderPackages.voiceName(of: "Eloquence voice.sis"))
    }
}

final class TextTests: XCTestCase {
    /// Both languages have every text that the source asks for, with the same places for arguments.
    func testStrings() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func read(_ path: String) throws -> String { try String(contentsOf: app.appendingPathComponent(path), encoding: .utf8) }
        func table(_ language: String) throws -> [String: String] {
            var out: [String: String] = [:]
            for line in try read("Resources/\(language).lproj/Localizable.strings").split(separator: "\n") {
                let parts = line.dropFirst().dropLast(2).components(separatedBy: "\" = \"")
                XCTAssertEqual(parts.count, 2, String(line))
                XCTAssertNil(out.updateValue(parts[1], forKey: parts[0]), parts[0])
            }
            return out
        }
        let lt = try table("lt"), en = try table("en")
        XCTAssertEqual(Set(lt.keys), Set(en.keys))
        for (key, text) in lt { XCTAssertEqual(text.components(separatedBy: "%@").count, en[key]?.components(separatedBy: "%@").count, key) }
        for key in PhoneKey.allCases { XCTAssertNotNil(lt[key.nameKey]) }
        for mode in KeypadMode.allCases { XCTAssertNotNil(lt["mode.\(mode.rawValue)"]); XCTAssertNotNil(lt["mode.\(mode.rawValue).text"]) }

        var source = ""
        for file in try FileManager.default.contentsOfDirectory(atPath: app.appendingPathComponent("UI").path) { source += try read("UI/" + file) }
        let calls = try NSRegularExpression(pattern: "L\\(([^()]*(\\([^()]*\\))?[^()]*)"), quoted = try NSRegularExpression(pattern: "\"([a-z][A-Za-z.]*[a-zA-Z])\"")
        let all = source as NSString
        for call in calls.matches(in: source, range: NSRange(location: 0, length: all.length)) {
            let inside = all.substring(with: call.range)
            for m in quoted.matches(in: inside, range: NSRange(location: 0, length: (inside as NSString).length)) {
                XCTAssertNotNil(lt[(inside as NSString).substring(with: m.range(at: 1))], inside)
            }
        }
    }
}
