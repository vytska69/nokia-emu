import Foundation

/// A glyph as the phone draws it: coverage 0...1 in whole pixels. `left` and `top` are relative to the pen position on the baseline.
public struct GlyphBitmap {
    public let width: Int, height: Int, left: Int, top: Int, advance: Int
    public let coverage: [Float]
}

/// The phone's own scalable fonts, with their hinting programs. The phone's font rasteriser runs these programs, which move every
/// stem to whole pixels; iOS does not run them, so text drawn by CoreText does not have the same pixels. This is a reader for the
/// tables `cmap`, `glyf`, `hmtx` and an interpreter for `fpgm`, `prep` and the glyph programs, after Apple's and Microsoft's
/// published TrueType instruction set.
public final class TrueTypeFont {
    public let name: String
    let data: [UInt8]
    var tables: [String: (at: Int, length: Int)] = [:]
    public private(set) var unitsPerEm = 2048
    var glyphCount = 0, hMetrics = 0, longLoca = false
    var maxPoints = 0
    var cmap: [Int: Int] = [:]

    func u8(_ a: Int) -> Int { a >= 0 && a < data.count ? Int(data[a]) : 0 }
    func u16(_ a: Int) -> Int { u8(a) << 8 | u8(a + 1) }
    func i16(_ a: Int) -> Int { Int(Int16(truncatingIfNeeded: u16(a))) }
    func u32(_ a: Int) -> Int { u16(a) << 16 | u16(a + 2) }

    public init?(_ bytes: [UInt8], at start: Int = 0) {
        let data = start == 0 ? bytes : Array(bytes[start...])
        guard data.count > 12, data[0] == 0, data[1] == 1, data[2] == 0, data[3] == 0 else { return nil }
        let n = Int(data[4]) << 8 | Int(data[5])
        guard n >= 8, n < 40, data.count > 12 + 16 * n else { return nil }
        var found: [String: (at: Int, length: Int)] = [:]
        for i in 0..<n {
            let e = 12 + 16 * i
            guard let tag = String(bytes: data[e..<e + 4], encoding: .ascii) else { return nil }
            func word(_ a: Int) -> Int { (0..<4).reduce(0) { $0 << 8 | Int(data[a + $1]) } }
            found[tag] = (word(e + 8), word(e + 12))
        }
        let size = data.count
        for need in ["head", "maxp", "hhea", "hmtx", "loca", "glyf", "cmap", "name"] {
            guard let t = found[need], t.at + t.length <= size else { return nil }
        }
        self.data = data
        tables = found
        name = TrueTypeFont.fullName(data, found["name"]!.at)
        let head = found["head"]!.at
        unitsPerEm = u16(head + 18)
        longLoca = u16(head + 50) != 0
        glyphCount = u16(found["maxp"]!.at + 4)
        hMetrics = u16(found["hhea"]!.at + 34)
        readCmap(found["cmap"]!.at)
        if unitsPerEm == 0 || hMetrics == 0 || cmap.isEmpty { return nil }
    }

    private static func fullName(_ d: [UInt8], _ at: Int) -> String {
        func w(_ a: Int) -> Int { a + 1 < d.count ? Int(d[a]) << 8 | Int(d[a + 1]) : 0 }
        let strings = at + w(at + 4)
        for i in 0..<w(at + 2) {
            let r = at + 6 + 12 * i
            if w(r) == 3, w(r + 6) == 4 {
                let from = strings + w(r + 10), length = w(r + 8)
                if from + length <= d.count { return String(bytes: d[from..<from + length], encoding: .utf16BigEndian) ?? "" }
            }
        }
        return ""
    }

    private func readCmap(_ at: Int) {
        for i in 0..<u16(at + 2) {
            let platform = u16(at + 4 + 8 * i), sub = at + u32(at + 8 + 8 * i)
            guard platform == 3 || platform == 0, u16(sub) == 4 else { continue }
            let seg = u16(sub + 6) / 2
            for s in 0..<seg {
                let end = u16(sub + 14 + 2 * s), start = u16(sub + 16 + 2 * seg + 2 * s)
                let delta = u16(sub + 16 + 4 * seg + 2 * s), ro = sub + 16 + 6 * seg + 2 * s, range = u16(ro)
                guard start <= end, start != 0xffff else { continue }
                for c in start...end {
                    var g = range == 0 ? c : u16(ro + range + 2 * (c - start))
                    if g != 0 || range == 0 { g = (g + delta) & 0xffff }
                    if g != 0 { cmap[c] = g }
                }
            }
            if !cmap.isEmpty { return }
        }
    }

    public func has(_ scalar: Unicode.Scalar) -> Bool { cmap[Int(scalar.value)] != nil }

    func table(_ tag: String) -> ArraySlice<UInt8> {
        guard let t = tables[tag], t.at + t.length <= data.count else { return [] }
        return data[t.at..<t.at + t.length]
    }

    /// The font says itself (table `gasp`) at which sizes its letters get smooth edges: "up to 16 pixels" not. On the phone's screens
    /// size 16 already has them, 15 does not.
    func grayscale(_ ppem: Int) -> Bool {
        guard let t = tables["gasp"] else { return true }
        for i in 0..<u16(t.at + 2) where ppem < u16(t.at + 4 + 4 * i) { return u16(t.at + 6 + 4 * i) & 2 != 0 }
        return true
    }

    func metrics(_ glyph: Int) -> (advance: Int, bearing: Int) {
        let at = tables["hmtx"]!.at
        if glyph < hMetrics { return (u16(at + 4 * glyph), i16(at + 4 * glyph + 2)) }
        return (u16(at + 4 * (hMetrics - 1)), i16(at + 4 * hMetrics + 2 * (glyph - hMetrics)))
    }

    func glyphRange(_ glyph: Int) -> (at: Int, length: Int) {
        guard glyph >= 0, glyph < glyphCount else { return (0, 0) }
        let l = tables["loca"]!.at, g = tables["glyf"]!.at
        let a = longLoca ? u32(l + 4 * glyph) : 2 * u16(l + 2 * glyph)
        let b = longLoca ? u32(l + 4 * glyph + 4) : 2 * u16(l + 2 * glyph + 2)
        return b > a && g + b <= data.count ? (g + a, b - a) : (0, 0)
    }

    /// Font files stored in one piece in the phone's flash (out-of-band bytes already removed).
    public static func find(in flash: [UInt8], names: [String]) -> [TrueTypeFont] {
        var out: [TrueTypeFont] = []
        flash.withUnsafeBufferPointer { p in
            var i = 0
            while i + 1024 < p.count {
                // 00 01 00 00 00 nn: sfnt version 1.0 and a small number of tables. Files in the phone's file systems are 4-aligned.
                if p[i] == 0, p[i + 1] == 1, p[i + 2] == 0, p[i + 3] == 0, p[i + 4] == 0, p[i + 5] >= 9, p[i + 5] < 30, p[i + 12] >= 0x41, p[i + 12] < 0x7b {
                    let end = min(p.count, i + 700_000)
                    if let f = TrueTypeFont(Array(p[i..<end])), names.contains(f.name), !out.contains(where: { $0.name == f.name }) { out.append(f) }
                    if out.count == names.count { return }
                }
                i += 4
            }
        }
        return out
    }
}

/// One font at one size.
public final class SizedFont {
    public let font: TrueTypeFont
    public let ppem: Int
    public let gray: Bool
    let vm: TrueTypeProgram

    public init(_ font: TrueTypeFont, ppem: Int, gray: Bool? = nil) {
        self.font = font
        self.ppem = ppem
        self.gray = gray ?? font.grayscale(ppem)
        vm = TrueTypeProgram(font, ppem: ppem, gray: self.gray)
    }

    public func glyph(_ scalar: Unicode.Scalar) -> GlyphBitmap? {
        guard let g = font.cmap[Int(scalar.value)] else { return nil }
        let outline = vm.outline(g)
        return gray ? SizedFont.fill(outline) : SizedFont.fillBlackAndWhite(outline)
    }

    static func fill(_ o: TrueTypeProgram.Outline) -> GlyphBitmap {
        let advance = (o.advance + 32) >> 6
        guard let x0 = o.x.min(), let x1 = o.x.max(), let y0 = o.y.min(), let y1 = o.y.max(), x1 > x0, y1 > y0, x1 - x0 < 200 * 64, y1 - y0 < 200 * 64 else {
            return GlyphBitmap(width: 0, height: 0, left: 0, top: 0, advance: advance, coverage: [])
        }
        let left = x0 >> 6, right = (x1 + 63) >> 6, bottom = y0 >> 6, top = (y1 + 63) >> 6
        let w = right - left, h = top - bottom, stride = w + 2
        var acc = [Float](repeating: 0, count: stride * h)
        // Signed area accumulation: each edge adds its exact coverage; the running sum over a row is the winding-weighted area.
        func line(_ ax: Float, _ ay: Float, _ bx: Float, _ by: Float) {
            if ay == by { return }
            let dir: Float = ay < by ? 1 : -1
            let (sx, sy, ex, ey) = ay < by ? (ax, ay, bx, by) : (bx, by, ax, ay)
            let dxdy = (ex - sx) / (ey - sy)
            var x = min(max(sx, 0), Float(w))
            for row in max(0, Int(sy))..<min(h, Int(ey.rounded(.up))) {
                let dy = min(Float(row + 1), ey) - max(Float(row), sy)
                let xn = min(max(x + dxdy * dy, 0), Float(w)), d = dy * dir
                let (l, r) = x < xn ? (x, xn) : (xn, x)
                let li = l.rounded(.down), i = Int(li), rc = r.rounded(.up), base = row * stride
                if Int(rc) <= i + 1 {
                    let mid = 0.5 * (x + xn) - li
                    acc[base + i] += d - d * mid
                    acc[base + i + 1] += d * mid
                } else {
                    let s = 1 / (r - l), f = l - li, a0 = 0.5 * s * (1 - f) * (1 - f), rf = r - rc + 1, am = 0.5 * s * rf * rf
                    acc[base + i] += d * a0
                    let last = Int(rc)
                    if last == i + 2 {
                        acc[base + i + 1] += d * (1 - a0 - am)
                    } else {
                        let a1 = s * (1.5 - f)
                        acc[base + i + 1] += d * (a1 - a0)
                        for k in (i + 2)..<(last - 1) { acc[base + k] += d * s }
                        let a2 = a1 + Float(last - i - 3) * s
                        acc[base + last - 1] += d * (1 - a2 - am)
                    }
                    acc[base + last] += d * am
                }
                x = xn
            }
        }
        walk(o, left, top, line)
        var out = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            var sum: Float = 0
            for x in 0..<w {
                sum += acc[y * stride + x]
                out[y * w + x] = min(1, abs(sum))
            }
        }
        return GlyphBitmap(width: w, height: h, left: left, top: top, advance: advance, coverage: out)
    }

    /// All edges of an outline as straight lines, in pixels from the top left corner.
    private static func walk(_ o: TrueTypeProgram.Outline, _ left: Int, _ top: Int, _ line: (Float, Float, Float, Float) -> Void) {
        var start = 0
        for end in o.ends {
            defer { start = end + 1 }
            guard end - start >= 2 else { continue }
            let n = end - start + 1
            func p(_ i: Int) -> (Float, Float, Bool) {
                let k = start + i % n
                return (Float(o.x[k] - left * 64) / 64, Float(top * 64 - o.y[k]) / 64, o.on[k])
            }
            var first = p(0), from = 0
            if !first.2 {
                let l = p(n - 1)
                if l.2 { first = l; from = n - 1 } else { first = ((first.0 + l.0) / 2, (first.1 + l.1) / 2, true); from = -1 }
            }
            var cur = (first.0, first.1), control: (Float, Float)?
            func curve(_ c: (Float, Float), _ e: (Float, Float)) {
                let steps = 8
                var last = cur
                for s in 1...steps {
                    let t = Float(s) / Float(steps), u = 1 - t
                    let q = (u * u * cur.0 + 2 * u * t * c.0 + t * t * e.0, u * u * cur.1 + 2 * u * t * c.1 + t * t * e.1)
                    line(last.0, last.1, q.0, q.1)
                    last = q
                }
                cur = e
            }
            for i in 1...(from < 0 ? n : n - 1) {
                let q = p(from + i)
                if q.2 {
                    if let c = control { curve(c, (q.0, q.1)); control = nil } else { line(cur.0, cur.1, q.0, q.1); cur = (q.0, q.1) }
                } else {
                    if let c = control { curve(c, ((c.0 + q.0) / 2, (c.1 + q.1) / 2)) }
                    control = (q.0, q.1)
                }
            }
            if let c = control { curve(c, (first.0, first.1)) } else { line(cur.0, cur.1, first.0, first.1) }
        }
    }

    /// Without smooth edges a pixel is on when its middle is inside the outline; where a thin stroke passes between two middles, the
    /// nearer pixel is set (drop-out control), in rows and in columns.
    static func fillBlackAndWhite(_ o: TrueTypeProgram.Outline) -> GlyphBitmap {
        let advance = (o.advance + 32) >> 6
        guard let x0 = o.x.min(), let x1 = o.x.max(), let y0 = o.y.min(), let y1 = o.y.max(), x1 - x0 < 200 * 64, y1 - y0 < 200 * 64, x1 > x0 || y1 > y0 else {
            return GlyphBitmap(width: 0, height: 0, left: 0, top: 0, advance: advance, coverage: [])
        }
        let left = (x0 >> 6) - 1, top = ((y1 + 63) >> 6) + 1, w = ((x1 + 63) >> 6) + 1 - left, h = top - (y0 >> 6) + 1
        var rows = [[(Float, Int)]](repeating: [], count: h), columns = [[(Float, Int)]](repeating: [], count: w)
        func cross(_ ax: Float, _ ay: Float, _ bx: Float, _ by: Float, _ lines: inout [[(Float, Int)]]) {      // ay..by across the middles of rows
            if ay == by { return }
            let d = ay < by ? 1 : -1, lo = min(ay, by), hi = max(ay, by)
            var r = Int((lo - 0.5).rounded(.up))
            while Float(r) + 0.5 < hi, r < lines.count {
                if r >= 0 { lines[r].append((ax + (Float(r) + 0.5 - ay) * (bx - ax) / (by - ay), d)) }
                r += 1
            }
        }
        walk(o, left, top) { cross($0, $1, $2, $3, &rows); cross($1, $0, $3, $2, &columns) }
        var on = [Float](repeating: 0, count: w * h)
        func spans(_ c: [(Float, Int)], _ use: (Float, Float) -> Void) {
            var wind = 0, from: Float = 0
            for (x, d) in c.sorted(by: { $0.0 < $1.0 }) {
                if wind == 0 { from = x }
                wind += d
                if wind == 0 { use(from, x) }
            }
        }
        func fill(_ lines: [[(Float, Int)]], _ size: Int, _ at: (Int, Int) -> Int, inside: Bool) {
            for (r, c) in lines.enumerated() {
                spans(c) { a, b in
                    let i = Int((a - 0.5).rounded(.up)), j = Int((b - 0.5).rounded(.down))
                    if i <= j { if inside { for k in max(0, i)...min(size - 1, j) { on[at(r, k)] = 1 } } }
                    else if !inside {
                        let k = min(size - 1, max(0, Int(((a + b) / 2).rounded(.down)))), n = j >= 0 && j < size && on[at(r, j)] == 1 || i >= 0 && i < size && on[at(r, i)] == 1
                        if !n { on[at(r, k)] = 1 }
                    }
                }
            }
        }
        let row = { (r: Int, k: Int) in r * w + k }, column = { (r: Int, k: Int) in k * w + r }
        fill(rows, w, row, inside: true)
        fill(rows, w, row, inside: false)
        fill(columns, h, column, inside: false)
        // Cut the empty border off.
        var l = w, r = -1, t = h, b = -1
        for y in 0..<h { for x in 0..<w where on[y * w + x] == 1 { l = min(l, x); r = max(r, x); t = min(t, y); b = max(b, y) } }
        if r < 0 { return GlyphBitmap(width: 0, height: 0, left: 0, top: 0, advance: advance, coverage: []) }
        var out: [Float] = []
        for y in t...b { out += on[(y * w + l)...(y * w + r)] }
        return GlyphBitmap(width: r - l + 1, height: b - t + 1, left: left + l, top: top - t, advance: advance, coverage: out)
    }
}
