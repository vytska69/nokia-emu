import Foundation

/// One picture of the phone's screen, 0x00RRGGBB per pixel (the low 24 bits of the engine's BGRA words).
public struct Frame: Equatable {
    public let width: Int, height: Int
    public var pixels: [UInt32]

    public init(width: Int, height: Int, pixels: [UInt32]) {
        self.width = width
        self.height = height
        self.pixels = pixels.map { $0 & 0xffffff }
    }

    /// From the engine's frame callback.
    public init(bgra: UnsafePointer<UInt32>, width: Int, height: Int, strideBytes: Int) {
        self.width = width
        self.height = height
        var p: [UInt32] = []
        p.reserveCapacity(width * height)
        for y in 0..<height { for x in 0..<width { p.append(bgra[y * (strideBytes / 4) + x] & 0xffffff) } }
        pixels = p
    }
}

public struct Box: Equatable {
    public var x: Int, y: Int, width: Int, height: Int
    public var right: Int { x + width }
    public var bottom: Int { y + height }
}

public struct Line: Equatable {
    public var text: String
    public var isHighlighted: Bool
    public var frame: Box
    /// Colour of the letters and the usual colour behind them.
    public var color: UInt32, background: UInt32
    public var fontSize: Int
    public var fontName: String
    /// True when this piece touches the piece before it (a date whose year is highlighted is two pieces).
    public var continues: Bool
}

public protocol ScreenReader: AnyObject {
    func text(for frame: Frame) -> [Line]
}

/// Reads the screen by comparing it with the letters of the phone's own fonts, drawn the way the phone draws them. No learning and no
/// guessing: a letter is accepted only when every full pixel of it has the text colour and every empty pixel has not.
public final class FontScreenReader: ScreenReader {
    public static let fontNames = ["Nokia Sans S60 Regular", "Nokia Sans S60 SemiBold", "Nokia Sans TitleSmBd S60"]
    /// The sizes to look for: (font, pixels, smooth edges). These are the ones seen on the screens of the two phones, with some room.
    public static let usualSizes: [(String, Int, Bool)] =
        [12, 13, 14, 15].flatMap { n in fontNames[0...2].map { ($0, n, false) } }
        + [14, 15, 16, 17, 18].map { (fontNames[0], $0, true) } + [15, 16, 17, 18, 19, 21].map { (fontNames[1], $0, true) }
        + [15, 16, 17, 18, 19, 20, 21, 22, 27, 28].map { (fontNames[2], $0, true) }

    /// The phone draws some pairs as one glyph.
    static let ligatures: [Unicode.Scalar: String] = ["\u{fb00}": "ff", "\u{fb01}": "fi", "\u{fb02}": "fl", "\u{fb03}": "ffi", "\u{fb04}": "ffl"]
    static let alphabet: String = {
        var s = ""
        for c in 0x21...0x17f where !(0x7f...0xa0).contains(c) && c != 0xad && ![0x132, 0x133, 0x13f, 0x140, 0x149, 0x17f].contains(c) { s.unicodeScalars.append(Unicode.Scalar(UInt32(c))!) }
        return s + "\u{fb00}\u{fb01}\u{fb02}\u{fb03}\u{fb04}\u{2013}\u{2014}\u{2018}\u{2019}\u{201c}\u{201d}\u{201e}\u{2022}\u{2026}\u{20ac}\u{2122}"
    }()

    struct Template {
        let scalar: Unicode.Scalar
        let left: Int, top: Int, width: Int, height: Int, advance: Int
        let solid: [UInt64], empty: [UInt64]        // one word per row, bit 0 = left
        let count: Int                              // full pixels
        let firstX: Int, firstY: Int                // a full pixel with nothing or little above it and left of it: the search starts there
        let open: Bool                              // nothing above it either
        let runs: ClosedRange<Int>                  // how many full pixels follow it to the right, and
        let depths: ClosedRange<Int>                // downwards; the phone's rasteriser rounds the edges a little differently
        let partial: [(x: Int, y: Int, a: Float)]
    }
    struct Size { let name: String, ppem: Int, space: Int, height: Int; let templates: [Template] }
    struct Hit { let t: Int, x: Int, y: Int, value: Int }       // template, pen position, baseline, pixels explained

    let sets: [Size]
    /// The same templates in one flat table without references, for the search that runs over the whole picture.
    private struct Quick { let set: Int32, index: Int32, x: Int32, y: Int32, width: Int32, height: Int32, rows: Int32, missing: Int32, strange: Int32 }
    private var quick: [Quick] = [], quickRows: [UInt64] = []                           // solid and empty in turn
    /// quick[shapes[k]..<shapes[k + 1]]: by the number of full pixels right of and below the first one, to try only what can fit.
    private var shapes: [Int] = []

    public init?(fonts: [TrueTypeFont], sizes: [(String, Int, Bool)] = FontScreenReader.usualSizes) {
        var out: [Size] = []
        for f in fonts {
            for (_, px, gray) in sizes.filter({ $0.0 == f.name }) {
                let sized = SizedFont(f, ppem: px, gray: gray)
                var list: [Template] = []
                for scalar in FontScreenReader.alphabet.unicodeScalars {
                    guard f.has(scalar), let g = sized.glyph(scalar), let t = FontScreenReader.template(scalar, g) else { continue }
                    if list.contains(where: { $0.solid == t.solid && $0.empty == t.empty && $0.top == t.top && $0.left == t.left && $0.advance == t.advance }) { continue }
                    list.append(t)
                }
                let space = sized.glyph(" ")?.advance ?? px / 4
                if !list.isEmpty { out.append(Size(name: f.name + (gray ? "" : " (black and white)"), ppem: px, space: max(1, space), height: px, templates: list)) }
            }
        }
        if out.isEmpty { return nil }
        sets = out
        var byShape: [[Quick]] = Array(repeating: [], count: 17 * 9 * 2)
        for (s, set) in sets.enumerated() {
            for (i, t) in set.templates.enumerated() where t.count > 0 {
                let q = Quick(set: Int32(s), index: Int32(i), x: Int32(t.firstX), y: Int32(t.firstY), width: Int32(t.width), height: Int32(t.height), rows: Int32(quickRows.count),
                              missing: Int32(1 + t.count / 12), strange: t.count >= 40 ? 2 : t.count >= 16 ? 1 : 0)
                for k in 0..<t.height { quickRows.append(t.solid[k]); quickRows.append(t.empty[k]) }
                for r in t.runs { for d in t.depths { byShape[(r * 9 + d) * 2 + (t.open ? 1 : 0)].append(q) } }
            }
        }
        shapes = [0]
        for list in byShape { quick += list; shapes.append(quick.count) }
    }

    /// From the contents of the phone's flash without the 64 spare bytes after every 2048.
    public convenience init?(flash: [UInt8]) {
        self.init(fonts: TrueTypeFont.find(in: flash, names: FontScreenReader.fontNames))
    }

    static func template(_ scalar: Unicode.Scalar, _ g: GlyphBitmap) -> Template? {
        guard g.width > 0, g.width <= 64 else { return nil }
        var solid = [UInt64](repeating: 0, count: g.height), empty = solid, partial: [(x: Int, y: Int, a: Float)] = [], count = 0
        for y in 0..<g.height {
            for x in 0..<g.width {
                let a = g.coverage[y * g.width + x]
                if a >= 0.985 {
                    solid[y] |= 1 << UInt64(x)
                    count += 1
                } else if a <= 0.02 {
                    if g.left + x >= 0, g.left + x < g.advance { empty[y] |= 1 << UInt64(x) }
                } else { partial.append((x, y, a)) }
            }
        }
        func a(_ x: Int, _ y: Int) -> Float { x < 0 || y < 0 || x >= g.width || y >= g.height ? 0 : g.coverage[y * g.width + x] }
        var start: (x: Int, y: Int, edge: Float)?
        for y in 0..<g.height { for x in 0..<g.width where a(x, y) >= 0.985 && a(x - 1, y) < 0.7 {
            let edge = a(x, y - 1)
            if start == nil || edge < start!.edge - 0.3 { start = (x, y, edge) }
        } }
        if start == nil { count = 0 }                                                   // no full pixel: found only beside other letters
        let s = start ?? (0, 0, 0)
        func length(_ dx: Int, _ dy: Int, _ least: Float, _ most: Int) -> Int {
            var n = 1
            while n < most, a(s.x + n * dx, s.y + n * dy) >= least { n += 1 }
            return n
        }
        return Template(scalar: scalar, left: g.left, top: g.top, width: g.width, height: g.height, advance: g.advance, solid: solid, empty: empty, count: count,
                        firstX: s.x, firstY: s.y, open: s.edge < 0.7, runs: length(1, 0, 0.985, 16)...length(1, 0, 0.75, 16), depths: length(0, 1, 0.985, 8)...length(0, 1, 0.75, 8), partial: partial)
    }

    /// In some sizes the capital O and the zero have the same pixels: beside letters it is the letter.
    static func sortOutZeros(_ text: String) -> String {
        var c = Array(text)
        if c.count > 1, c.allSatisfy({ $0 == "0" || $0 == "O" }) { return String(repeating: "0", count: c.count) }      // the hour at midnight
        for i in c.indices where c[i] == "0" || c[i] == "O" {
            let near = [i - 1, i + 1].filter { c.indices.contains($0) }.map { c[$0] }
            if near.contains(where: { $0.isLetter && $0 != "O" }), !near.contains(where: { $0.isNumber && $0 != "0" }) { c[i] = "O" }
            else if near.contains(where: { $0.isNumber && $0 != "0" }), !near.contains(where: { $0.isLetter && $0 != "O" }) { c[i] = "0" }
        }
        return String(c)
    }

    // MARK: reading

    struct Mask {
        let width: Int, height: Int, words: Int
        var bits: [UInt64]
        init(_ w: Int, _ h: Int) { width = w; height = h; words = w / 64 + 2; bits = Array(repeating: 0, count: words * h) }
        @inline(__always) func row(_ x: Int, _ y: Int) -> UInt64 {                      // 64 pixels from x on; outside the screen: 0
            if y < 0 || y >= height || x >= width { return 0 }
            if x < 0 { return x <= -64 ? 0 : bits[y * words] << UInt64(-x) }
            let i = y * words + x >> 6, s = UInt64(x & 63)
            return s == 0 ? bits[i] : bits[i] >> s | bits[i + 1] << (64 - s)
        }
        mutating func set(_ x: Int, _ y: Int) { bits[y * words + x >> 6] |= 1 << UInt64(x & 63) }
    }

    struct Chain { var set: Int, hits: [Hit], score: Int, color: UInt32 }

    public func text(for frame: Frame) -> [Line] {
        let w = frame.width, h = frame.height
        guard w > 0, w <= 1024, frame.pixels.count == w * h else { return [] }
        var counts: [UInt32: Int] = [:]
        // Letters have upright strokes: three pixels of one colour under each other with something else on the left and soon on the right.
        frame.pixels.withUnsafeBufferPointer { p in
            for y in 0..<(h - 2) {
                for x in 0..<w {
                    let i = y * w + x, c = p[i]
                    if !near(p[i + w], c, 16) || !near(p[i + 2 * w], c, 16) || x > 0 && near(p[i - 1], c, 30) { continue }
                    if (1...6).contains(where: { x + $0 >= w || !near(p[i + $0], c, 30) }) { counts[c, default: 0] += 1 }
                }
            }
        }
        var chains: [Chain] = []
        // The phone mixes letters with their background in few bits, so one text has a handful of almost equal colours: take them together.
        var done: [UInt32] = []
        for (color, n) in counts.sorted(by: { ($0.value, $0.key) > ($1.value, $1.key) }) where n >= 4 {
            if done.contains(where: { near($0, color, 13) }) { continue }
            done.append(color)
            var mask = Mask(w, h)
            for y in 0..<h { for x in 0..<w where near(frame.pixels[y * w + x], color, 16) { mask.set(x, y) } }
            chains += read(mask, color, frame)
        }
        // Rows of dashes and dots, which edges look like, must not take the place of the text.
        func letters(_ c: Chain) -> Int { c.hits.filter { sets[c.set].templates[$0.t].scalar.properties.isAlphabetic }.count }
        func digits(_ c: Chain) -> Int { c.hits.filter { sets[c.set].templates[$0.t].scalar.properties.numericType != nil }.count }
        chains.removeAll { (letters($0) + digits($0)) * 2 < $0.hits.count }
        chains.sort { $0.score > $1.score }
        // Two readings of the same place: keep the one that explains more pixels.
        var kept: [(Chain, Box)] = []
        for c in chains {
            let b = box(c)
            // (the marked month of a date stands in the gap of the rest, which is one text in another colour)
            if !kept.contains(where: { k in overlap(k.1, b) && !apart(k.0, c) }) { kept.append((c, b)) }
        }
        // A single letter inside a picture is not text, unless words in the same letters and colour are on the screen too.
        let words = kept.filter { letters($0.0) >= 3 }.map { $0.0 }
        kept.removeAll { (c, _) in
            letters(c) == 1 && digits(c) == 0 && !words.contains { $0.set == c.set && near($0.color, c.color, 24) }
        }
        return lines(kept, frame)
    }

    @inline(__always) private func near(_ a: UInt32, _ b: UInt32, _ d: Int) -> Bool {
        abs(Int(a >> 16) - Int(b >> 16)) <= d && abs(Int(a >> 8 & 255) - Int(b >> 8 & 255)) <= d && abs(Int(a & 255) - Int(b & 255)) <= d
    }

    private func overlap(_ a: Box, _ b: Box) -> Bool {
        let x = min(a.right, b.right) - max(a.x, b.x), y = min(a.bottom, b.bottom) - max(a.y, b.y)
        return x > 0 && y > 0 && 3 * x * y > min(a.width * a.height, b.width * b.height)
    }

    /// True when one text stands in a gap between the letters of the other.
    private func apart(_ a: Chain, _ b: Chain) -> Bool {
        func spans(_ c: Chain) -> [(Int, Int)] { c.hits.map { let g = sets[c.set].templates[$0.t]; return ($0.x + g.left, $0.x + g.left + g.width) } }
        let p = spans(a), q = spans(b)
        return near(a.color, b.color, 90) == false && !p.contains { x in q.contains { $0.0 < x.1 && x.0 < $0.1 } }
    }

    private func box(_ c: Chain) -> Box {
        let t = sets[c.set].templates
        var x0 = Int.max, y0 = Int.max, x1 = 0, y1 = 0
        for h in c.hits {
            let g = t[h.t]
            x0 = min(x0, h.x + g.left); x1 = max(x1, h.x + g.left + g.width); y0 = min(y0, h.y - g.top); y1 = max(y1, h.y - g.top + g.height)
        }
        return Box(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    private func read(_ mask: Mask, _ color: UInt32, _ frame: Frame) -> [Chain] {
        var hits: [Int: [Hit]] = [:]                                                    // by size and baseline
        // One 64-pixel window per position instead of shifting for every template.
        var windows = [UInt64](repeating: 0, count: mask.height + 80)
        quick.withUnsafeBufferPointer { quick in quickRows.withUnsafeBufferPointer { rows in shapes.withUnsafeBufferPointer { shapes in
            for x in 0..<mask.width {
                var loaded = false
                for y in 0..<mask.height where mask.bits[y * mask.words + x >> 6] >> UInt64(x & 63) & 1 != 0 {
                    if mask.row(x - 1, y) & 1 != 0 { continue }
                    let run = (~mask.row(x, y)).trailingZeroBitCount
                    if run > 24 || !stands(x, y, color, frame) { continue }
                    var deep = 1
                    while deep < 8, mask.row(x, y + deep) & 1 != 0 { deep += 1 }
                    if !loaded {                                                        // starts 16 pixels left of x
                        for k in 0..<mask.height { windows[k] = mask.row(x - 16, k) }
                        loaded = true
                    }
                    let shape = (min(16, run) * 9 + deep) * 2, last = mask.row(x, y - 1) & 1 == 0 ? shapes[shape + 2] : shapes[shape + 1]
                    windows.withUnsafeBufferPointer { w in
                        for n in shapes[shape]..<last {
                            let q = quick[n], ox = x - Int(q.x), oy = y - Int(q.y)
                            if ox < 0 || oy < 0 || ox + Int(q.width) > mask.width || oy + Int(q.height) > mask.height || q.x > 16 || q.width > 48 { continue }
                            let s = UInt64(16 - q.x)
                            var missing: Int32 = 0, strange: Int32 = 0, r = Int(q.rows)
                            for k in oy..<(oy + Int(q.height)) {
                                let m = w[k] >> s
                                strange += Int32(truncatingIfNeeded: (m & rows[r + 1]).nonzeroBitCount)
                                missing += Int32(truncatingIfNeeded: (rows[r] & ~m).nonzeroBitCount)
                                if missing > q.missing || strange > q.strange { break }
                                r += 2
                            }
                            if missing > q.missing || strange > q.strange { continue }
                            let t = sets[Int(q.set)].templates[Int(q.index)]
                            if let quality = shades(t, ox, oy, color, frame) {
                                hits[Int(q.set) << 16 | (oy + t.top + 256), default: []].append(Hit(t: Int(q.index), x: ox - t.left, y: oy + t.top, value: 10 * t.count + quality - 30 - 30 * Int(missing + strange)))
                            }
                        }
                    }
                }
            }
        } } }
        var out: [Chain] = []
        for (key, list) in hits {
            var rest = list.sorted { $0.x < $1.x }, row: [Chain] = []
            let s = key >> 16, set = sets[s]
            while let c = best(rest, s, color) {
                row.append(c)
                let b = box(c)
                rest.removeAll { h in let g = set.templates[h.t]; return h.x + g.left < b.right && h.x + g.left + g.width > b.x }
            }
            row.removeAll { !hasLetters($0) }
            row.sort { $0.hits[0].x < $1.hits[0].x }
            var joined: [Chain] = []
            for c in row {
                if var before = joined.last, let l = before.hits.last {
                    let gap = c.hits[0].x - l.x - set.templates[l.t].advance
                    if gap >= -1, gap <= 2 * set.height {
                        before.hits += c.hits
                        joined[joined.count - 1] = before
                        continue
                    }
                }
                joined.append(c)
            }
            for i in joined.indices {
                complete(&joined[i], mask, frame, from: i == 0 ? 0 : box(joined[i - 1]).right, until: i + 1 < joined.count ? joined[i + 1].hits[0].x : frame.width)
            }
            out += joined
        }
        return out
    }

    private func hasText(_ c: Chain) -> Bool {
        let t = sets[c.set].templates
        return c.hits.contains { t[$0.t].width >= 4 && t[$0.t].width * 3 >= t[$0.t].height && t[$0.t].scalar.properties.isAlphabetic || t[$0.t].scalar.properties.numericType != nil }
    }

    /// Lines, dots and corners of the graphics look like dashes and thin letters: a piece needs a letter or digit with some body.
    private func hasLetters(_ c: Chain) -> Bool {
        let t = sets[c.set].templates
        let good = c.hits.filter { t[$0.t].scalar.properties.isAlphabetic || t[$0.t].scalar.properties.numericType != nil }
        let body = good.filter { t[$0.t].width >= 4 && t[$0.t].height >= 6 }
        return body.count >= 2 || body.count == 1 && (t[body[0].t].count >= 14 || good.count >= 3)
    }

    /// How many full pixels are missing or strange; nil when the letter is not there.
    private func fits(_ t: Template, _ ox: Int, _ oy: Int, _ mask: Mask) -> Int? {
        var missing = 0, strange = 0
        let allow = 1 + t.count / 12
        for k in 0..<t.height {
            let m = mask.row(ox, oy + k)
            strange += (m & t.empty[k]).nonzeroBitCount
            missing += (t.solid[k] & ~m).nonzeroBitCount
            if missing > allow || strange > (t.count >= 40 ? 2 : t.count >= 16 ? 1 : 0) { return nil }
        }
        return missing + strange
    }

    /// The best letter at a pen position, also one without a full pixel (a full stop in some sizes).
    private func letter(_ s: Int, _ pen: Int, _ y: Int, _ color: UInt32, _ mask: Mask, _ frame: Frame, until: Int) -> Hit? {
        var found: Hit?
        for (i, t) in sets[s].templates.enumerated() {
            let ox = pen + t.left, oy = y - t.top
            if ox < 0 || oy < 0 || pen + t.advance > until + 1 || ox + t.width > frame.width || oy + t.height > frame.height { continue }
            guard let miss = fits(t, ox, oy, mask), let q = shades(t, ox, oy, color, frame) else { continue }
            let v = 10 * t.count + q - 30 * miss
            if v >= (t.count == 0 ? 8 : 20), found == nil || v > found!.value { found = Hit(t: i, x: pen, y: y, value: v) }
        }
        return found
    }

    /// Fills the gaps between the letters found, and goes on before the first and after the last.
    private func complete(_ c: inout Chain, _ mask: Mask, _ frame: Frame, from: Int, until: Int) {
        let set = sets[c.set], y = c.hits[0].y
        var out: [Hit] = []
        func run(_ start: Int, _ end: Int) {
            var pen = start
            while pen < end {
                if let h = letter(c.set, pen, y, c.color, mask, frame, until: end) { out.append(h); pen += set.templates[h.t].advance }
                else if let h = letter(c.set, pen + set.space, y, c.color, mask, frame, until: end) { out.append(h); pen += set.space + set.templates[h.t].advance }
                else { return }
            }
        }
        for (i, h) in c.hits.enumerated() {
            if i > 0 { let l = c.hits[i - 1], pen = l.x + set.templates[l.t].advance; if h.x - pen > 1 { run(pen, h.x) } }
            out.append(h)
        }
        let l = c.hits[c.hits.count - 1]
        run(l.x + set.templates[l.t].advance, until)
        var pen = c.hits[0].x, before: [Hit] = []
        while pen > from {
            var found: Hit?
            for a in Set(set.templates.map { $0.advance }) where pen - a >= from {
                if let h = letter(c.set, pen - a, y, c.color, mask, frame, until: pen), pen - a + set.templates[h.t].advance == pen, found == nil || h.value > found!.value { found = h }
            }
            guard let h = found else { break }
            before.insert(h, at: 0)
            pen = h.x
        }
        c.hits = before + out
        c.score = c.hits.reduce(0) { $0 + $1.value }
    }

    /// The edge pixels must lie between the letter's colour and what is behind it, about as far as the letter covers them.
    private func shades(_ t: Template, _ ox: Int, _ oy: Int, _ color: UInt32, _ frame: Frame) -> Int? {
        var br = 0, bg = 0, bb = 0, n = 0
        func rgb(_ p: UInt32) -> (Int, Int, Int) { (Int(p >> 16), Int(p >> 8 & 255), Int(p & 255)) }
        for k in 0..<t.height {
            var e = t.empty[k]
            while e != 0 { let x = e.trailingZeroBitCount; e &= e - 1; let c = rgb(frame.pixels[(oy + k) * frame.width + ox + x]); br += c.0; bg += c.1; bb += c.2; n += 1 }
        }
        if n == 0 {
            // No empty pixel inside (a full stop, a dash): it must stand alone.
            for k in -1...t.height { for x in (ox - 1)...(ox + t.width) where k == -1 || k == t.height || x == ox - 1 || x == ox + t.width {
                guard x >= 0, x < frame.width, oy + k >= 0, oy + k < frame.height else { continue }
                let p = frame.pixels[(oy + k) * frame.width + x], c = rgb(p)
                if near(p, color, 10) { return nil }
                br += c.0; bg += c.1; bb += c.2; n += 1
            } }
        } else if t.width < 5 {
            // A thin letter (l, i, !) needs something else than its own colour beside it.
            var same = 0
            for k in 0..<t.height where t.solid[k] != 0 {
                let y = (oy + k) * frame.width
                if t.left >= 0, ox == 0 || near(frame.pixels[y + ox - 1], color, 10) { same += 1 }
                if ox + t.width >= frame.width || near(frame.pixels[y + ox + t.width], color, 10) { same += 1 }
            }
            if same * 4 > t.height { return nil }
        }
        let c = rgb(color), dr = Float(br) / Float(n) - Float(c.0), dg = Float(bg) / Float(n) - Float(c.1), db = Float(bb) / Float(n) - Float(c.2)
        let l = dr * dr + dg * dg + db * db
        if l < 900 { return nil }                                                       // no contrast
        var error: Float = 0, wrong = 0
        for p in t.partial {
            let q = rgb(frame.pixels[(oy + p.y) * frame.width + ox + p.x])
            let k = (Float(q.0 - c.0) * dr + Float(q.1 - c.1) * dg + Float(q.2 - c.2) * db) / l     // 0 the letter's colour, 1 the background
            let e = min(1, abs(k - (1 - p.a)))
            error += e
            if e > 0.35 { wrong += 1 }
        }
        var extra: Float = 0                                                            // shade where the letter has none
        for k in 0..<t.height {
            var m = t.empty[k]
            while m != 0 {
                let x = m.trailingZeroBitCount, q = rgb(frame.pixels[(oy + k) * frame.width + ox + x])
                m &= m - 1
                let e = min(1, abs(1 - (Float(q.0 - c.0) * dr + Float(q.1 - c.1) * dg + Float(q.2 - c.2) * db) / l))
                if e > 0.15 { extra += e }
            }
        }
        for k in 0..<t.height {
            var m = t.solid[k]
            while m != 0 {
                let x = m.trailingZeroBitCount, q = rgb(frame.pixels[(oy + k) * frame.width + ox + x])
                m &= m - 1
                let e = min(1, (Float(q.0 - c.0) * dr + Float(q.1 - c.1) * dg + Float(q.2 - c.2) * db) / l)
                if e > 0.1 { error += e }
                if e > 0.35 { return nil }
            }
        }
        let n1 = Float(max(1, t.partial.count))
        if error / n1 > 0.25 || wrong > 1 + t.partial.count / 6 { return nil }
        return Int((Float(t.partial.count) * 9 - 25 * error - 20 * extra - 30 * Float(wrong)).rounded())
    }

    /// Something clearly different right above or left of the pixel: not a grain of the background pattern.
    private func stands(_ x: Int, _ y: Int, _ color: UInt32, _ frame: Frame) -> Bool {
        func far(_ px: Int, _ py: Int) -> Bool {
            if px < 0 || py < 0 { return true }
            let p = frame.pixels[py * frame.width + px]
            return abs(Int(p >> 16) - Int(color >> 16)) + abs(Int(p >> 8 & 255) - Int(color >> 8 & 255)) + abs(Int(p & 255) - Int(color & 255)) > 70
        }
        return far(x - 1, y) || far(x - 2, y) || far(x, y - 1) || far(x, y - 2)
    }

    /// The row of letters that explains most pixels: each letter starts where the one before it, or a space, ends.
    private func best(_ hits: [Hit], _ s: Int, _ color: UInt32) -> Chain? {
        if hits.isEmpty { return nil }
        let set = sets[s]
        var ends: [Int: Int] = [:]                                                      // pen position: best hit that ends there
        var score = [Int](repeating: 0, count: hits.count), from = [Int](repeating: -1, count: hits.count), top = -1
        for (i, h) in hits.enumerated() {
            let t = set.templates[h.t]
            var gain = 0
            for gap in 0...3 {
                if let j = ends[h.x - gap * set.space], score[j] - 20 * gap > gain { gain = score[j] - 20 * gap; from[i] = j }
            }
            score[i] = gain + h.value
            let e = h.x + t.advance
            if let j = ends[e], score[j] >= score[i] { } else { ends[e] = i }
            if top < 0 || score[i] > score[top] { top = i }
        }
        guard score[top] >= 90 else { return nil }
        var chain: [Hit] = [], i = top
        while i >= 0 { chain.append(hits[i]); i = from[i] }
        chain.reverse()
        return Chain(set: s, hits: chain, score: score[top], color: color)
    }

    /// Words far apart are different texts (two softkeys, the columns of the menu).
    private func split(_ c: Chain) -> [(Chain, Box)] {
        let set = sets[c.set]
        var parts: [Chain] = [], now: [Hit] = []
        for h in c.hits {
            if let l = now.last, h.x - l.x - set.templates[l.t].advance > 2 * set.space { parts.append(Chain(set: c.set, hits: now, score: c.score, color: c.color)); now = [] }
            now.append(h)
        }
        parts.append(Chain(set: c.set, hits: now, score: c.score, color: c.color))
        return parts.filter(hasText).map { ($0, box($0)) }
    }

    private func lines(_ chains: [(Chain, Box)], _ frame: Frame) -> [Line] {
        var out: [(Line, Int, Int, Int)] = []                                           // line, baseline, pen start, pen end
        for (c, b) in chains.flatMap({ (c, _) in split(c) }) {
            let set = sets[c.set]
            var text = "", pen = c.hits[0].x
            for h in c.hits {
                if h.x > pen { text += String(repeating: " ", count: max(h.x - pen > 1 ? 1 : 0, (h.x - pen) / set.space)) }
                text += FontScreenReader.ligatures[set.templates[h.t].scalar] ?? String(set.templates[h.t].scalar)
                pen = h.x + set.templates[h.t].advance
            }
            text = FontScreenReader.sortOutZeros(text).replacingOccurrences(of: "fI·", with: "ffi")      // f, f and i grown together
            // The phone draws f and i together differently from the font in some sizes: the f is not found and the i has no dot. Neither
            // Lithuanian nor English has a letter like that.
            text = text.replacingOccurrences(of: "([\\p{L}]) ı", with: "$1fi", options: .regularExpression).replacingOccurrences(of: "ı", with: "i")
            var around: [UInt32: Int] = [:]
            for x in max(0, b.x - 1)..<min(frame.width, b.right + 1) {
                for y in [max(0, b.y - 1), min(frame.height - 1, b.bottom)] { around[frame.pixels[y * frame.width + x], default: 0] += 1 }
            }
            let back = around.max { ($0.value, $0.key) < ($1.value, $1.key) }?.key ?? 0
            out.append((Line(text: text, isHighlighted: false, frame: b, color: c.color, background: back, fontSize: set.ppem, fontName: set.name, continues: false), c.hits[0].y, c.hits[0].x, pen))
        }
        out.sort { abs($0.1 - $1.1) > 2 ? $0.1 < $1.1 : $0.2 < $1.2 }
        for i in out.indices.dropFirst() where out[i].1 == out[i - 1].1 && abs(out[i].2 - out[i - 1].3) <= 2 { out[i].0.continues = true }
        var result = out.map { $0.0 }
        highlight(&result, frame)
        return result
    }

    /// The selected item turns the letters over: light on dark (C5-00: white on green) where the others are dark on light, or the other
    /// way round (E52). The title and the names of the soft keys are not part of a list.
    private func highlight(_ l: inout [Line], _ frame: Frame) {
        func light(_ c: UInt32) -> Int { Int(c >> 16) * 3 + Int(c >> 8 & 255) * 6 + Int(c & 255) }
        func onDark(_ x: Line) -> Bool { light(x.color) > light(x.background) }
        func besides(_ a: Line, _ b: Line) -> Bool {
            let gap = b.frame.x - a.frame.right
            return abs(a.frame.y - b.frame.y) <= 4 && gap >= 0 && gap <= 14 && abs(a.fontSize - b.fontSize) <= 2 && a.fontSize >= 16 && onDark(a) != onDark(b)
        }
        let list = l.indices.filter { l[$0].frame.y >= 44 && l[$0].frame.bottom < frame.height - 24 }
        var single: [Int] = [], i = 0
        while i < list.count {
            var run = [list[i]]
            i += 1
            // (the colon beside a marked number may be lost, so pieces with a small gap are one field, too)
            while i < list.count, list[i] == run.last! + 1, l[list[i]].continues || besides(l[run.last!], l[list[i]]) { run.append(list[i]); i += 1 }
            if run.count == 1 { single += run; continue }
            // A field with one part selected (the year of a date): the part whose background is not that of the field.
            let y = l[run[0]].frame.y + 5, x0 = max(0, l[run[0]].frame.x - 8), x1 = min(frame.width - 1, l[run.last!].frame.right + 8)
            let field = [light(frame.pixels[y * frame.width + x0]), light(frame.pixels[y * frame.width + x1])]
            func far(_ k: Int) -> Int { field.map { abs($0 - light(l[k].background)) }.min()! }
            if let k = run.max(by: { far($0) < far($1) }), far(k) > 300 { l[k].isHighlighted = true }
        }
        let dark = single.filter { onDark(l[$0]) }, bright = single.filter { !onDark(l[$0]) }
        guard !single.isEmpty else { return }
        // How light most of the list is; the bar of the selected item covers less than half of it.
        var levels: [Int] = []
        for y in stride(from: 44, to: frame.height - 28, by: 4) { for x in stride(from: 4, to: frame.width - 4, by: 8) { levels.append(light(frame.pixels[y * frame.width + x])) } }
        levels.sort()
        let isLight = levels[levels.count / 2] > 1275
        let marked: [Int]
        if dark.isEmpty || bright.isEmpty {
            // Every line is of one kind: a list with one entry has a bar behind it from side to side, at the top. (A note looks like that
            // too, but it stands at the bottom.)
            guard single.count <= 2, l[single[0]].frame.y < 110, dark.isEmpty != isLight else { return }
            let b = l[single[0]].frame, y = b.y + b.height / 2
            let bar = stride(from: 8, to: frame.width - 12, by: 2).filter { abs(light(frame.pixels[y * frame.width + $0]) - levels[levels.count / 2]) > 300 }
            guard bar.count > (frame.width - 20) / 2 * 3 / 4 else { return }
            marked = single
        } else {
            marked = dark.count != bright.count ? (dark.count < bright.count ? dark : bright) : (isLight ? dark : bright)
        }
        for k in marked { l[k].isHighlighted = true }
        // The choices of a setting (Mobile Speak's voices) stand in a box of their own. The bar of the chosen one is white in a pale box
        // (C5-00) or dark in a brown one (E52), and the letters keep their colour.
        for box in [bright, dark].map({ $0.filter { l[$0].frame.x > 50 } }) {
            guard box.count >= 3, box.count < 8, box.allSatisfy({ abs(l[$0].frame.x - l[box[0]].frame.x) <= 2 }) else { continue }
            let levels = box.map { light(l[$0].background) }, middle = levels.sorted()[box.count / 2]
            let far = box.indices.filter { abs(levels[$0] - middle) > 60 }
            guard far.count == 1, abs(levels[far[0]] - middle) > 150 else { continue }
            for k in l.indices { l[k].isHighlighted = k == box[far[0]] }
        }
    }
}
