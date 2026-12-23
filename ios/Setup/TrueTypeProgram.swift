import Foundation

/// Runs the TrueType programs of one font at one size and returns the grid-fitted outline of a glyph (26.6 fixed point).
final class TrueTypeProgram {
    struct Outline {
        var x: [Int] = [], y: [Int] = [], on: [Bool] = [], ends: [Int] = []
        var advance = 0
    }

    struct Zone {
        var ox: [Int], oy: [Int]            // design units
        var gx: [Int], gy: [Int]            // scaled, before the program
        var x: [Int], y: [Int]              // now
        var tx: [Bool], ty: [Bool]
        var on: [Bool], ends: [Int]
        init(_ n: Int) {
            ox = Array(repeating: 0, count: n); oy = ox; gx = ox; gy = ox; x = ox; y = ox
            tx = Array(repeating: false, count: n); ty = tx; on = tx; ends = []
        }
    }

    enum Stop: Error { case bad }

    struct State {
        var px = 0x4000, py = 0, fx = 0x4000, fy = 0, dx = 0x4000, dy = 0      // projection, freedom, dual projection (2.14)
        var rp0 = 0, rp1 = 0, rp2 = 0, z0 = 1, z1 = 1, z2 = 1, loop = 1
        var minDistance = 64, cutIn = 68, singleCutIn = 0, singleWidth = 0
        var deltaBase = 9, deltaShift = 3, autoFlip = true, control = 0
        var round = 1, period = 64, phase = 0, threshold = 0                    // round: 0 half, 1 grid, 2 double, 3 down, 4 up, 5 off, 6 super
    }

    let font: TrueTypeFont, ppem: Int, scale: Int, gray: Bool
    var cvt: [Int] = [], storage: [Int], functions: [Int: (Int, Int, Int)] = [:]   // number: (program, start, end)
    var twilight: Zone, glyph = Zone(0), prepState = State(), usable = true
    var gs = State(), stack: [Int] = []
    let programs: [[UInt8]]
    var extra: [UInt8] = []
    var steps = 0

    init(_ font: TrueTypeFont, ppem: Int, gray: Bool) {
        self.font = font
        self.gray = gray
        self.ppem = ppem
        scale = (ppem * 64 * 65536 + font.unitsPerEm / 2) / font.unitsPerEm
        let maxp = font.tables["maxp"]!.at
        twilight = Zone(font.u16(maxp + 16) + 4)
        storage = Array(repeating: 0, count: font.u16(maxp + 18) + 1)
        programs = [Array(font.table("fpgm")), Array(font.table("prep"))]
        if let c = font.tables["cvt "] { cvt = (0..<c.length / 2).map { TrueTypeProgram.mulFix(font.i16(c.at + 2 * $0) * 64, scale >> 6) } }
        do {
            try run(0)
            gs = State()
            try run(1)
            prepState = gs
        } catch { usable = false }
    }

    static func mulFix(_ a: Int, _ b: Int) -> Int { let p = a * b; return p >= 0 ? (p + 0x8000) >> 16 : -((-p + 0x8000) >> 16) }
    static func mulDiv(_ a: Int, _ b: Int, _ c: Int) -> Int {
        if c == 0 { return 0x7fffffff }
        let p = a * b, n = abs(p), d = abs(c), q = (n + d / 2) / d
        return (p < 0) != (c < 0) ? -q : q
    }

    // MARK: glyphs

    func outline(_ index: Int, depth: Int = 0) -> Outline {
        let m = font.metrics(index), range = font.glyphRange(index)
        var out = Outline()
        out.advance = (TrueTypeProgram.mulFix(m.advance, scale) + 32) & ~63
        guard range.length > 10, depth < 6 else { return out }
        let contours = font.i16(range.at), xMin = font.i16(range.at + 2)
        var at = range.at + 10
        let pp1 = xMin - m.bearing, pp2 = pp1 + m.advance
        if contours >= 0 {
            var ends: [Int] = []
            for _ in 0..<contours { ends.append(font.u16(at)); at += 2 }
            let n = (ends.last ?? -1) + 1, length = font.u16(at)
            let program = Array(font.data[(at + 2)..<min(font.data.count, at + 2 + length)])
            at += 2 + length
            var flags: [Int] = []
            while flags.count < n {
                let f = font.u8(at); at += 1
                flags.append(f)
                if f & 8 != 0 { let r = font.u8(at); at += 1; for _ in 0..<r { flags.append(f) } }
            }
            var z = Zone(n + 4), v = 0
            for i in 0..<n {
                let f = flags[i]
                if f & 2 != 0 { v += f & 16 != 0 ? font.u8(at) : -font.u8(at); at += 1 } else if f & 16 == 0 { v += font.i16(at); at += 2 }
                z.ox[i] = v; z.on[i] = f & 1 != 0
            }
            v = 0
            for i in 0..<n {
                let f = flags[i]
                if f & 4 != 0 { v += f & 32 != 0 ? font.u8(at) : -font.u8(at); at += 1 } else if f & 32 == 0 { v += font.i16(at); at += 2 }
                z.oy[i] = v
            }
            z.ends = ends
            z.ox[n] = pp1; z.ox[n + 1] = pp2
            for i in 0..<n + 4 { z.gx[i] = TrueTypeProgram.mulFix(z.ox[i], scale); z.gy[i] = TrueTypeProgram.mulFix(z.oy[i], scale) }
            hint(&z, n, program)
            return finish(z, n)
        }
        // A composite glyph: a letter and its accent, each with its own program, then sometimes one for the whole.
        var x: [Int] = [], y: [Int] = [], on: [Bool] = [], ends: [Int] = []
        var flags = 0, a1 = TrueTypeProgram.mulFix(pp1, scale), a2 = TrueTypeProgram.mulFix(pp2, scale)
        repeat {
            flags = font.u16(at)
            let part = font.u16(at + 2)
            at += 4
            var dx = 0, dy = 0
            if flags & 1 != 0 { dx = font.i16(at); dy = font.i16(at + 2); at += 4 } else {
                dx = Int(Int8(truncatingIfNeeded: font.u8(at))); dy = Int(Int8(truncatingIfNeeded: font.u8(at + 1))); at += 2
            }
            var xx = 0x4000, xy = 0, yx = 0, yy = 0x4000
            if flags & 8 != 0 { xx = font.i16(at); yy = xx; at += 2 } else if flags & 0x40 != 0 { xx = font.i16(at); yy = font.i16(at + 2); at += 4 }
            else if flags & 0x80 != 0 { xx = font.i16(at); yx = font.i16(at + 2); xy = font.i16(at + 4); yy = font.i16(at + 6); at += 8 }
            let o = outline(part, depth: depth + 1)
            var ox = o.x, oy = o.y
            if flags & 0xc8 != 0 {
                for i in ox.indices { let a = ox[i], b = oy[i]; ox[i] = (a * xx + b * xy + 0x2000) >> 14; oy[i] = (a * yx + b * yy + 0x2000) >> 14 }
            }
            if flags & 2 != 0 {
                dx = TrueTypeProgram.mulFix(dx, scale); dy = TrueTypeProgram.mulFix(dy, scale)
                if flags & 4 != 0 { dx = (dx + 32) & ~63; dy = (dy + 32) & ~63 }
            } else {
                let k = dx & 0xff, l = dy & 0xff
                if k < x.count, l < ox.count { dx = x[k] - ox[l]; dy = y[k] - oy[l] } else { dx = 0; dy = 0 }
            }
            if flags & 0x200 != 0 { a1 = 0; a2 = o.advance }
            let base = x.count
            x += ox.map { $0 + dx }; y += oy.map { $0 + dy }; on += o.on; ends += o.ends.map { $0 + base }
        } while flags & 0x20 != 0
        let n = x.count
        var z = Zone(n + 4)
        for i in 0..<n { z.gx[i] = x[i]; z.gy[i] = y[i]; z.on[i] = on[i] }
        z.gx[n] = a1; z.gx[n + 1] = a2
        z.ends = ends
        z.ox = z.gx; z.oy = z.gy
        var program: [UInt8] = []
        if flags & 0x100 != 0 { let length = font.u16(at); program = Array(font.data[(at + 2)..<min(font.data.count, at + 2 + length)]) }
        hint(&z, n, program, composite: true)
        return finish(z, n)
    }

    private func finish(_ z: Zone, _ n: Int) -> Outline {
        let origin = z.x[n]
        return Outline(x: z.x[0..<n].map { $0 - origin }, y: Array(z.y[0..<n]), on: Array(z.on[0..<n]), ends: z.ends, advance: (z.x[n + 1] - origin + 32) & ~63)
    }

    private var scaleNow = 0x10000

    private func hint(_ z: inout Zone, _ n: Int, _ program: [UInt8], composite: Bool = false) {
        z.x = z.gx; z.y = z.gy
        z.x[n] = (z.x[n] + 32) & ~63
        z.x[n + 1] = (z.x[n + 1] + 32) & ~63
        guard usable, !program.isEmpty, prepState.control & 1 == 0 else { return }
        let saved = (cvt, storage, twilight)
        var s = prepState.control & 2 != 0 ? State() : prepState
        let d = State()
        (s.px, s.py, s.fx, s.fy, s.dx, s.dy, s.rp0, s.rp1, s.rp2, s.z0, s.z1, s.z2, s.loop) = (d.px, d.py, d.fx, d.fy, d.dx, d.dy, 0, 0, 0, 1, 1, 1, 1)
        s.round = 1
        gs = s
        glyph = z
        extra = program
        scaleNow = composite ? 0x10000 : scale
        do { try run(2); z = glyph } catch { }
        scaleNow = scale
        (cvt, storage, twilight) = saved
    }

    // MARK: the interpreter

    private func run(_ which: Int) throws {
        stack.removeAll(keepingCapacity: true)
        steps = 0
        let code = which == 2 ? extra : programs[which]
        try execute(which, 0, code.count, 0)
    }

    private func pop() throws -> Int {
        guard let v = stack.popLast() else { throw Stop.bad }
        return v
    }
    private func push(_ v: Int) { stack.append(Int(Int32(truncatingIfNeeded: v))) }

    private func project(_ x: Int, _ y: Int) -> Int { gs.px == 0x4000 ? x : gs.py == 0x4000 ? y : (x * gs.px + y * gs.py + 0x2000) >> 14 }
    private func dual(_ x: Int, _ y: Int) -> Int { gs.dx == 0x4000 ? x : gs.dy == 0x4000 ? y : (x * gs.dx + y * gs.dy + 0x2000) >> 14 }

    private func round(_ d: Int) -> Int {
        let a = abs(d)
        var r: Int
        switch gs.round {
        case 0: r = (a & ~63) + 32
        case 1: r = (a + 32) & ~63
        case 2: r = (a + 16) & ~31
        case 3: r = a & ~63
        case 4: r = (a + 63) & ~63
        case 5: r = a
        default:
            r = (a - gs.phase + gs.threshold) / gs.period * gs.period + gs.phase
            if a - gs.phase + gs.threshold < 0 || r < 0 { r = gs.phase }
        }
        return d < 0 ? -r : r
    }

    private func get(_ z: Int, _ p: Int) throws -> (x: Int, y: Int) {
        if z == 0 { guard p >= 0, p < twilight.x.count else { throw Stop.bad }; return (twilight.x[p], twilight.y[p]) }
        guard p >= 0, p < glyph.x.count else { throw Stop.bad }
        return (glyph.x[p], glyph.y[p])
    }
    private func original(_ z: Int, _ p: Int) throws -> (x: Int, y: Int) {
        _ = try get(z, p)
        return z == 0 ? (twilight.gx[p], twilight.gy[p]) : (glyph.gx[p], glyph.gy[p])
    }
    /// Distance between two points before the program ran, from the design coordinates when both are in the glyph.
    private func originalDistance(_ z: Int, _ p: Int, _ z2: Int, _ q: Int) throws -> Int {
        if z == 0 || z2 == 0 {
            let a = try original(z, p), b = try original(z2, q)
            return dual(a.x - b.x, a.y - b.y)
        }
        _ = try get(z, p); _ = try get(z2, q)
        return TrueTypeProgram.mulFix(dual(glyph.ox[p] - glyph.ox[q], glyph.oy[p] - glyph.oy[q]), scaleNow)
    }

    private func along() -> Int {
        let f = gs.fx == 0x4000 && gs.px == 0x4000 || gs.fy == 0x4000 && gs.py == 0x4000 ? 0x4000 : (gs.px * gs.fx + gs.py * gs.fy) >> 14
        return abs(f) < 0x400 ? 0x4000 : f
    }

    private func shift(_ z: Int, _ p: Int, _ dx: Int, _ dy: Int, touch: Bool = true) throws {
        _ = try get(z, p)
        if z == 0 {
            if gs.fx != 0 { twilight.x[p] += dx; if touch { twilight.tx[p] = true } }
            if gs.fy != 0 { twilight.y[p] += dy; if touch { twilight.ty[p] = true } }
        } else {
            if gs.fx != 0 { glyph.x[p] += dx; if touch { glyph.tx[p] = true } }
            if gs.fy != 0 { glyph.y[p] += dy; if touch { glyph.ty[p] = true } }
        }
    }
    private func move(_ z: Int, _ p: Int, _ d: Int) throws {
        let f = along()
        try shift(z, p, gs.fx == 0 ? 0 : gs.fx == f ? d : TrueTypeProgram.mulDiv(d, gs.fx, f), gs.fy == 0 ? 0 : gs.fy == f ? d : TrueTypeProgram.mulDiv(d, gs.fy, f))
    }
    private func placeTwilight(_ p: Int, _ x: Int, _ y: Int) throws {
        guard p >= 0, p < twilight.x.count else { throw Stop.bad }
        twilight.gx[p] = x; twilight.gy[p] = y; twilight.x[p] = x; twilight.y[p] = y
    }
    private func alongFreedom(_ d: Int) -> (Int, Int) { ((d * gs.fx + 0x2000) >> 14, (d * gs.fy + 0x2000) >> 14) }

    private func cvtAt(_ i: Int) throws -> Int {
        guard i >= 0, i < cvt.count else { throw Stop.bad }
        return cvt[i]
    }

    private func unit(_ x: Int, _ y: Int) -> (Int, Int) {
        if x == 0 && y == 0 { return (0x4000, 0) }
        let l = (Double(x) * Double(x) + Double(y) * Double(y)).squareRoot()
        return (Int((Double(x) / l * 16384).rounded()), Int((Double(y) / l * 16384).rounded()))
    }

    private func superRound(_ n: Int, _ grid: Int) {
        gs.round = 6
        gs.period = [grid / 2, grid, grid * 2, grid][(n >> 6) & 3]
        gs.phase = [0, gs.period / 4, gs.period / 2, gs.period * 3 / 4][(n >> 4) & 3]
        gs.threshold = n & 15 == 0 ? gs.period - 1 : ((n & 15) - 4) * gs.period / 8
        gs.period >>= 8; gs.phase >>= 8; gs.threshold >>= 8
    }

    private func skip(_ code: [UInt8], _ at: Int) -> Int {
        let op = Int(code[at])
        if op == 0x40 { return at + 2 + (at + 1 < code.count ? Int(code[at + 1]) : 0) }
        if op == 0x41 { return at + 2 + 2 * (at + 1 < code.count ? Int(code[at + 1]) : 0) }
        if op >= 0xb0 && op <= 0xb7 { return at + 2 + op - 0xb0 }
        if op >= 0xb8 && op <= 0xbf { return at + 1 + 2 * (op - 0xb7) }
        return at + 1
    }

    private func execute(_ which: Int, _ from: Int, _ to: Int, _ depth: Int) throws {
        guard depth < 40 else { throw Stop.bad }
        let code = which == 2 ? extra : programs[which]
        var pc = from
        while pc < to, pc < code.count {
            steps += 1
            if steps > 400_000 { throw Stop.bad }
            let op = Int(code[pc])
            var next = skip(code, pc)
            guard next <= code.count else { throw Stop.bad }
            switch op {
            case 0x00, 0x01: let v = op == 1 ? (0x4000, 0) : (0, 0x4000); (gs.px, gs.py) = v; (gs.fx, gs.fy) = v; (gs.dx, gs.dy) = v
            case 0x02, 0x03: let v = op == 3 ? (0x4000, 0) : (0, 0x4000); (gs.px, gs.py) = v; (gs.dx, gs.dy) = v
            case 0x04, 0x05: (gs.fx, gs.fy) = op == 5 ? (0x4000, 0) : (0, 0x4000)
            case 0x06, 0x07, 0x08, 0x09:
                let p2 = try pop(), p1 = try pop()
                let a = try get(gs.z1, p1), b = try get(gs.z2, p2)
                var (x, y) = (a.x - b.x, a.y - b.y)
                if op & 1 != 0, !(x == 0 && y == 0) { (x, y) = (-y, x) }
                let v = unit(x, y)
                if op < 8 { (gs.px, gs.py) = v; (gs.dx, gs.dy) = v } else { (gs.fx, gs.fy) = v }
            case 0x0a, 0x0b:
                let y = Int(Int16(truncatingIfNeeded: try pop())), x = Int(Int16(truncatingIfNeeded: try pop())), v = unit(x, y)
                if op == 0x0a { (gs.px, gs.py) = v; (gs.dx, gs.dy) = v } else { (gs.fx, gs.fy) = v }
            case 0x0c: push(gs.px); push(gs.py)
            case 0x0d: push(gs.fx); push(gs.fy)
            case 0x0e: (gs.fx, gs.fy) = (gs.px, gs.py)
            case 0x0f:
                let b1 = try pop(), b0 = try pop(), a1 = try pop(), a0 = try pop(), p = try pop()
                let pa0 = try get(gs.z1, a0), pa1 = try get(gs.z1, a1), pb0 = try get(gs.z0, b0), pb1 = try get(gs.z0, b1)
                let dbx = pb1.x - pb0.x, dby = pb1.y - pb0.y, dax = pa1.x - pa0.x, day = pa1.y - pa0.y
                let dx = pb0.x - pa0.x, dy = pb0.y - pa0.y, det = dax * -dby + day * dbx, dot = dax * dbx + day * dby
                var r = ((pa0.x + pa1.x + pb0.x + pb1.x) / 4, (pa0.y + pa1.y + pb0.y + pb1.y) / 4)
                if 19 * abs(det) > abs(dot) { let v = dx * -dby + dy * dbx; r = (pa0.x + TrueTypeProgram.mulDiv(v, dax, det), pa0.y + TrueTypeProgram.mulDiv(v, day, det)) }
                _ = try get(gs.z2, p)
                if gs.z2 == 0 { twilight.x[p] = r.0; twilight.y[p] = r.1; twilight.tx[p] = true; twilight.ty[p] = true }
                else { glyph.x[p] = r.0; glyph.y[p] = r.1; glyph.tx[p] = true; glyph.ty[p] = true }
            case 0x10: gs.rp0 = try pop()
            case 0x11: gs.rp1 = try pop()
            case 0x12: gs.rp2 = try pop()
            case 0x13: gs.z0 = try pop()
            case 0x14: gs.z1 = try pop()
            case 0x15: gs.z2 = try pop()
            case 0x16: gs.z0 = try pop(); gs.z1 = gs.z0; gs.z2 = gs.z0
            case 0x17: gs.loop = max(1, try pop())
            case 0x18: gs.round = 1
            case 0x19: gs.round = 0
            case 0x1a: gs.minDistance = try pop()
            case 0x1b: next = try block(code, pc, elseToo: false)                 // ELSE reached from the true part: go to EIF
            case 0x1c: next = pc + (try pop()); if next < 0 { throw Stop.bad }
            case 0x1d: gs.cutIn = try pop()
            case 0x1e: gs.singleCutIn = try pop()
            case 0x1f: gs.singleWidth = TrueTypeProgram.mulFix(try pop(), scale)
            case 0x20: guard let t = stack.last else { throw Stop.bad }; push(t)
            case 0x21: _ = try pop()
            case 0x22: stack.removeAll(keepingCapacity: true)
            case 0x23: let a = try pop(), b = try pop(); push(a); push(b)
            case 0x24: push(stack.count)
            case 0x25: let k = try pop(); guard k > 0, k <= stack.count else { throw Stop.bad }; push(stack[stack.count - k])
            case 0x26: let k = try pop(); guard k > 0, k <= stack.count else { throw Stop.bad }; push(stack.remove(at: stack.count - k))
            case 0x27:
                let p1 = try pop(), p2 = try pop()
                let a = try get(gs.z1, p1), b = try get(gs.z0, p2), d = project(b.x - a.x, b.y - a.y) / 2
                try move(gs.z1, p1, d); try move(gs.z0, p2, -d)
            case 0x29:
                let p = try pop(); _ = try get(gs.z0, p)
                if gs.z0 != 0 { if gs.fx != 0 { glyph.tx[p] = false }; if gs.fy != 0 { glyph.ty[p] = false } }
            case 0x2a, 0x2b:
                let f = try pop(), count = op == 0x2a ? try pop() : 1
                guard let d = functions[f] else { throw Stop.bad }
                if count > 0 { for _ in 0..<count { try execute(d.0, d.1, d.2, depth + 1) } }
            case 0x2c:
                let f = try pop()
                var i = next
                while i < code.count, code[i] != 0x2d { i = skip(code, i) }
                functions[f] = (which, next, i)
                next = i + 1
            case 0x2d: return
            case 0x2e, 0x2f:
                let p = try pop(), a = try get(gs.z0, p), c = project(a.x, a.y)
                try move(gs.z0, p, op & 1 != 0 ? round(c) - c : 0)
                gs.rp0 = p; gs.rp1 = p
            case 0x30, 0x31: interpolateUntouched(horizontal: op == 0x31)
            case 0x32, 0x33:
                let (dx, dy, _, _) = try referenceShift(op)
                for _ in 0..<gs.loop { try shift(gs.z2, try pop(), dx, dy) }
                gs.loop = 1
            case 0x34, 0x35:
                let c = try pop(), (dx, dy, z, r) = try referenceShift(op)
                guard c >= 0, c < glyph.ends.count else { break }
                for p in (c == 0 ? 0 : glyph.ends[c - 1] + 1)...glyph.ends[c] where !(z == gs.z2 && p == r) { try shift(gs.z2, p, dx, dy) }
            case 0x36, 0x37:
                _ = try pop()
                let (dx, dy, z, r) = try referenceShift(op)
                let n = gs.z2 == 0 ? twilight.x.count : glyph.x.count - 4
                for p in 0..<n where !(z == gs.z2 && p == r) { try shift(gs.z2, p, dx, dy, touch: false) }
            case 0x38:
                let (dx, dy) = alongFreedom(try pop())
                for _ in 0..<gs.loop { try shift(gs.z2, try pop(), dx, dy) }
                gs.loop = 1
            case 0x39:
                let twi = gs.z0 == 0 || gs.z1 == 0 || gs.z2 == 0
                let base = try get(gs.z0, gs.rp1), end = try get(gs.z1, gs.rp2)
                let old = twi ? try twilightDistance(gs.z1, gs.rp2) : try originalDistance(1, gs.rp2, 1, gs.rp1)
                let now = project(end.x - base.x, end.y - base.y)
                for _ in 0..<gs.loop {
                    let p = try pop(), c = try get(gs.z2, p)
                    let was = twi ? try twilightDistance(gs.z2, p) : try originalDistance(1, p, 1, gs.rp1)
                    let want = was == 0 ? 0 : old == 0 ? was : TrueTypeProgram.mulDiv(was, now, old)
                    try move(gs.z2, p, want - project(c.x - base.x, c.y - base.y))
                }
                gs.loop = 1
            case 0x3a, 0x3b:
                let d = try pop(), p = try pop(), r0 = try get(gs.z0, gs.rp0)
                if gs.z1 == 0 { let o = try original(gs.z0, gs.rp0), v = alongFreedom(d); try placeTwilight(p, o.x + v.0, o.y + v.1) }
                let c = try get(gs.z1, p)
                try move(gs.z1, p, d - project(c.x - r0.x, c.y - r0.y))
                gs.rp1 = gs.rp0; gs.rp2 = p
                if op & 1 != 0 { gs.rp0 = p }
            case 0x3c:
                for _ in 0..<gs.loop { let p = try pop(), a = try get(gs.z1, p), r = try get(gs.z0, gs.rp0); try move(gs.z1, p, -project(a.x - r.x, a.y - r.y)) }
                gs.loop = 1
            case 0x3d: gs.round = 2
            case 0x3e, 0x3f:
                let entry = try pop(), p = try pop()
                var d = try cvtAt(entry)
                if gs.z0 == 0 { let v = alongFreedom(d); try placeTwilight(p, v.0, v.1) }
                let a = try get(gs.z0, p), c = project(a.x, a.y)
                if op & 1 != 0 { if abs(d - c) > gs.cutIn { d = c }; d = round(d) }
                try move(gs.z0, p, d - c)
                gs.rp0 = p; gs.rp1 = p
            case 0x40: for i in 0..<Int(code[pc + 1]) { push(Int(code[pc + 2 + i])) }
            case 0x41: for i in 0..<Int(code[pc + 1]) { push(Int(Int16(truncatingIfNeeded: Int(code[pc + 2 + 2 * i]) << 8 | Int(code[pc + 3 + 2 * i])))) }
            case 0xb0...0xb7: for i in 0...(op - 0xb0) { push(Int(code[pc + 1 + i])) }
            case 0xb8...0xbf: for i in 0...(op - 0xb8) { push(Int(Int16(truncatingIfNeeded: Int(code[pc + 1 + 2 * i]) << 8 | Int(code[pc + 2 + 2 * i])))) }
            case 0x42: let v = try pop(), i = try pop(); guard i >= 0, i < storage.count else { throw Stop.bad }; storage[i] = v
            case 0x43: let i = try pop(); push(i >= 0 && i < storage.count ? storage[i] : 0)
            case 0x44: let v = try pop(), i = try pop(); _ = try cvtAt(i); cvt[i] = v
            case 0x45: push(try cvtAt(try pop()))
            case 0x46, 0x47:
                let p = try pop()
                if op & 1 != 0 { let a = try original(gs.z2, p); push(dual(a.x, a.y)) } else { let a = try get(gs.z2, p); push(project(a.x, a.y)) }
            case 0x48:
                let k = try pop(), p = try pop(), a = try get(gs.z2, p)
                try move(gs.z2, p, k - project(a.x, a.y))
                if gs.z2 == 0 { twilight.gx[p] = twilight.x[p]; twilight.gy[p] = twilight.y[p] }
            case 0x49, 0x4a:
                let k = try pop(), l = try pop()
                if op & 1 != 0 { let a = try get(gs.z0, l), b = try get(gs.z1, k); push(project(a.x - b.x, a.y - b.y)) } else { push(try originalDistance(gs.z0, l, gs.z1, k)) }
            case 0x4b, 0x4c: push(ppem)
            case 0x4d: gs.autoFlip = true
            case 0x4e: gs.autoFlip = false
            case 0x4f: break
            case 0x50...0x55:
                let b = try pop(), a = try pop()
                push([a < b, a <= b, a > b, a >= b, a == b, a != b][op - 0x50] ? 1 : 0)
            case 0x56, 0x57: let r = round(try pop()) & 127; push((op == 0x56) == (r == 64) ? 1 : 0)
            case 0x58: if try pop() == 0 { next = try block(code, pc, elseToo: true) }
            case 0x59: break
            case 0x5a: let b = try pop(), a = try pop(); push(a != 0 && b != 0 ? 1 : 0)
            case 0x5b: let b = try pop(), a = try pop(); push(a != 0 || b != 0 ? 1 : 0)
            case 0x5c: push(try pop() == 0 ? 1 : 0)
            case 0x5d, 0x71, 0x72:
                for _ in 0..<max(0, try pop()) {
                    let p = try pop(), arg = try pop()
                    if let d = delta(arg, op == 0x5d ? 0 : op == 0x71 ? 16 : 32), p >= 0, p < glyph.x.count { try move(gs.z0, p, d) }
                }
            case 0x73, 0x74, 0x75:
                for _ in 0..<max(0, try pop()) {
                    let i = try pop(), arg = try pop()
                    if let d = delta(arg, (op - 0x73) * 16) { cvt[i] = try cvtAt(i) + d }
                }
            case 0x5e: gs.deltaBase = try pop()
            case 0x5f: gs.deltaShift = try pop(); guard (0...6).contains(gs.deltaShift) else { throw Stop.bad }
            case 0x60: let b = try pop(), a = try pop(); push(a + b)
            case 0x61: let b = try pop(), a = try pop(); push(a - b)
            case 0x62: let b = try pop(), a = try pop(); guard b != 0 else { throw Stop.bad }; push(a * 64 / b)
            case 0x63: let b = try pop(), a = try pop(); push(TrueTypeProgram.mulDiv(a, b, 64))
            case 0x64: push(abs(try pop()))
            case 0x65: push(-(try pop()))
            case 0x66: push(try pop() & ~63)
            case 0x67: push((try pop() + 63) & ~63)
            case 0x68...0x6b: push(round(try pop()))
            case 0x6c...0x6f: break
            case 0x70: let v = try pop(), i = try pop(); _ = try cvtAt(i); cvt[i] = TrueTypeProgram.mulFix(v, scale)
            case 0x76: superRound(try pop(), 0x4000)
            case 0x77: superRound(try pop(), 0x2d41)
            case 0x78, 0x79: let c = try pop(), o = try pop(); if (c != 0) == (op == 0x78) { next = pc + o; if next < 0 { throw Stop.bad } }
            case 0x7a: gs.round = 5
            case 0x7c: gs.round = 4
            case 0x7d: gs.round = 3
            case 0x7e, 0x7f, 0x85, 0x8d: _ = try pop()
            case 0x80: for _ in 0..<gs.loop { let p = try pop(); if p >= 0, p < glyph.on.count { glyph.on[p].toggle() } }; gs.loop = 1
            case 0x81, 0x82: let h = try pop(), l = try pop(); if l >= 0, l <= h, h < glyph.on.count { for p in l...h { glyph.on[p] = op == 0x81 } }
            case 0x86, 0x87:
                let p2 = try pop(), p1 = try pop()
                let a = try original(gs.z1, p1), b = try original(gs.z2, p2), c = try get(gs.z1, p1), d = try get(gs.z2, p2)
                var u = (a.x - b.x, a.y - b.y), v = (c.x - d.x, c.y - d.y)
                if op & 1 != 0 { u = (-u.1, u.0); v = (-v.1, v.0) }
                (gs.dx, gs.dy) = unit(u.0, u.1); (gs.px, gs.py) = unit(v.0, v.1)
            case 0x88: let s = try pop(); push((s & 1 != 0 ? 35 : 0) | (s & 32 != 0 && gray ? 1 << 12 : 0))
            case 0x8a: let a = try pop(), b = try pop(), c = try pop(); push(b); push(a); push(c)
            case 0x8b: let b = try pop(), a = try pop(); push(max(a, b))
            case 0x8c: let b = try pop(), a = try pop(); push(min(a, b))
            case 0x8e: let s = try pop(), v = try pop(); if s == 1 || s == 2 { gs.control = gs.control & ~s | (v != 0 ? s : 0) }
            case 0xc0...0xdf:
                let p = try pop()
                var d = try originalDistance(gs.z1, p, gs.z0, gs.rp0)
                let o = d
                if abs(abs(d) - gs.singleWidth) < gs.singleCutIn { d = d >= 0 ? gs.singleWidth : -gs.singleWidth }
                if op & 4 != 0 { d = round(d) }
                if op & 8 != 0 { d = o >= 0 ? max(d, gs.minDistance) : min(d, -gs.minDistance) }
                let a = try get(gs.z1, p), r = try get(gs.z0, gs.rp0)
                try move(gs.z1, p, d - project(a.x - r.x, a.y - r.y))
                gs.rp1 = gs.rp0; gs.rp2 = p
                if op & 16 != 0 { gs.rp0 = p }
            case 0xe0...0xff:
                let entry = try pop(), p = try pop()
                var c = entry == -1 ? 0 : try cvtAt(entry)
                if abs(c - gs.singleWidth) < gs.singleCutIn { c = c >= 0 ? gs.singleWidth : -gs.singleWidth }
                let r0 = try original(gs.z0, gs.rp0)
                if gs.z1 == 0 { let v = alongFreedom(c); try placeTwilight(p, r0.x + v.0, r0.y + v.1) }
                let g = try original(gs.z1, p), a = try get(gs.z1, p), r = try get(gs.z0, gs.rp0)
                let o = dual(g.x - r0.x, g.y - r0.y), now = project(a.x - r.x, a.y - r.y)
                if gs.autoFlip, (o ^ c) < 0 { c = -c }
                var d = c
                if op & 4 != 0 { if gs.z0 == gs.z1, abs(c - o) > gs.cutIn { d = o }; d = round(d) }
                if op & 8 != 0 { d = o >= 0 ? max(d, gs.minDistance) : min(d, -gs.minDistance) }
                try move(gs.z1, p, d - now)
                gs.rp1 = gs.rp0; gs.rp2 = p
                if op & 16 != 0 { gs.rp0 = p }
            default: throw Stop.bad
            }
            pc = next
        }
    }

    private func twilightDistance(_ z: Int, _ p: Int) throws -> Int {
        let a = try original(z, p), b = try original(gs.z0, gs.rp1)
        return dual(a.x - b.x, a.y - b.y)
    }

    private func delta(_ arg: Int, _ more: Int) -> Int? {
        guard (arg >> 4) & 15 + gs.deltaBase + more == ppem else { return nil }
        var m = (arg & 15) - 8
        if m >= 0 { m += 1 }
        return m * (1 << (6 - gs.deltaShift))
    }

    /// The end of an IF part: after ELSE (when `elseToo`) or after EIF, skipping nested IFs.
    private func block(_ code: [UInt8], _ at: Int, elseToo: Bool) throws -> Int {
        var depth = 0, i = skip(code, at)
        while i < code.count {
            let op = code[i], n = skip(code, i)
            if op == 0x58 { depth += 1 } else if op == 0x59 { if depth == 0 { return n }; depth -= 1 } else if op == 0x1b, depth == 0, elseToo { return n }
            i = n
        }
        throw Stop.bad
    }

    private func referenceShift(_ op: Int) throws -> (Int, Int, Int, Int) {
        let (z, p) = op & 1 != 0 ? (gs.z0, gs.rp1) : (gs.z1, gs.rp2)
        let c = try get(z, p), g = try original(z, p), d = project(c.x - g.x, c.y - g.y), f = along()
        return (gs.fx == 0 ? 0 : TrueTypeProgram.mulDiv(d, gs.fx, f), gs.fy == 0 ? 0 : TrueTypeProgram.mulDiv(d, gs.fy, f), z, p)
    }

    private func interpolateUntouched(horizontal: Bool) {
        var cur = horizontal ? glyph.x : glyph.y
        let org = horizontal ? glyph.gx : glyph.gy, des = horizontal ? glyph.ox : glyph.oy, touched = horizontal ? glyph.tx : glyph.ty
        func fill(_ points: [Int], _ r1: Int, _ r2: Int) {
            var a = r1, b = r2
            if des[a] > des[b] { swap(&a, &b) }
            let o1 = org[a], o2 = org[b], c1 = cur[a], c2 = cur[b], d1 = c1 - o1, d2 = c2 - o2
            let flat = c1 == c2 || des[a] == des[b]
            let s = flat ? 0 : TrueTypeProgram.mulDiv(c2 - c1, 0x10000, des[b] - des[a])
            for i in points {
                let x = org[i]
                cur[i] = x <= o1 ? x + d1 : x >= o2 ? x + d2 : flat ? c1 : c1 + TrueTypeProgram.mulFix(des[i] - des[a], s)
            }
        }
        var start = 0
        for end in glyph.ends where end >= start {
            defer { start = end + 1 }
            let t = (start...end).filter { touched[$0] }
            guard let first = t.first, let last = t.last else { continue }
            if t.count == 1 {
                let d = cur[first] - org[first]
                for i in start...end where i != first { cur[i] += d }
                continue
            }
            for k in 1..<t.count where t[k] - t[k - 1] > 1 { fill(Array(t[k - 1] + 1..<t[k]), t[k - 1], t[k]) }
            let rest = Array(last + 1..<end + 1) + Array(start..<first)
            if !rest.isEmpty { fill(rest, last, first) }
        }
        if horizontal { glyph.x = cur } else { glyph.y = cur }
    }
}
