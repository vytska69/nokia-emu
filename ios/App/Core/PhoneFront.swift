import Foundation

/// The front of the real phone, after the drawings in Nokia's user guides and photos in reviews: the body, the place of the screen
/// and the keys. Everything is in points of the view. The proportions give way to the fingers: a key can be touched on at least 44 x 44
/// where the iPhone is wide enough for that, and the keypad is higher than on the phone.
public struct PhoneFront {
    public struct Key {
        public let key: PhoneKey
        public let touch: Area                   // never overlaps another one
        public let outline: Shape             // what lights up when it is pressed
    }

    /// Parts with keys. In the direct touch modes each is an element of its own for VoiceOver, so that the screen between them is left out.
    public enum Part { case keypad, side, top }

    public let screen: Area
    public private(set) var marks: [Mark] = []  // from the back to the front
    public private(set) var keys: [Key] = []    // in the order of KeypadLayout
    public private(set) var parts: [(part: Part, box: Area)] = []

    public func key(at p: Spot) -> PhoneKey? { keys.first { $0.touch.contains(p) }?.key }

    /// The colours of one phone.
    private struct Style {
        var shell, rim, glass, deck, digit, metal, select: Paint
        var edge: Ink                           // around keys
        var print, soft, call, end, onMetal, light: Ink

        /// The grey C5-00: black keys, a silver deck with blue lines for the selection keys, green and red handsets.
        static let c5 = Style(shell: Paint([Ink(0x9c9a95), Ink(0xeceae6), Ink(0xd6d4cf), Ink(0xc9c7c2), Ink(0xd6d4cf), Ink(0xeceae6), Ink(0x8f8d88)], across: true),
                              rim: Paint(0x8d8a84, 0x35332f, 0x1d1c1a, 0x4b4843), glass: Paint(0x26262a, 0x0c0c0e, 0x08080a), deck: Paint(0xd2d2d1, 0xbcbcbb, 0xa9a9a8),
                              digit: Paint(0x4a4a4d, 0x2c2c2f, 0x212123), metal: Paint(0xffffff, 0xc4c4c4, 0x8e8e8e, 0xd8d8d8), select: Paint(0xb4b4b0, 0xcfcfcb, 0xbdbdb9),
                              edge: Ink(0x050506), print: Ink(0xdbe6ee), soft: Ink(0x1f7fd6), call: Ink(0x0a8f3c), end: Ink(0xd81f33), onMetal: Ink(0x303033), light: Ink(0xffffff, 0.22))
        /// The metal grey E52: all prints are light, the handsets too.
        static let e52 = Style(shell: Paint([Ink(0x8b8d8c), Ink(0xf1f1ee), Ink(0xcfd0cd), Ink(0xbdbebb), Ink(0xcfd0cd), Ink(0xf1f1ee), Ink(0x858786)], across: true),
                               rim: Paint(0x3a3c3c, 0x191a1a), glass: Paint(0x707977, 0x59615f, 0x4b5251), deck: Paint(0x4a4a4a, 0x656564, 0x555554, 0x424241),
                               digit: Paint(0x8b8c8c, 0x737475, 0x646566), metal: Paint(0xc9cccd, 0x9a9d9e, 0x7f8283), select: Paint(0x4c4c4b, 0x656564, 0x4a4a49),
                               edge: Ink(0x0c0c0c), print: Ink(0xffffff), soft: Ink(0xf2f2f2), call: Ink(0xffffff), end: Ink(0xffffff), onMetal: Ink(0x3c4a55), light: Ink(0xffffff, 0.2))
        /// For Increase Contrast: white and signal colours on black, a white line around every key.
        static let contrast = Style(shell: Paint(0x000000), rim: Paint(0x000000), glass: Paint(0x000000), deck: Paint(0x000000), digit: Paint(0x000000), metal: Paint(0x000000),
                                    select: Paint(0x000000), edge: Ink(0xffffff), print: Ink(0xffffff), soft: Ink(0xffffff), call: Ink(0x4cff7a), end: Ink(0xff8080), onMetal: Ink(0xffffff), light: Ink(0xffffff, 0))
    }

    private let phone: Phone, style: Style, isContrast: Bool
    private var found: [PhoneKey: Key] = [:]

    public init(_ phone: Phone, width: Double, height: Double, highContrast: Bool = false) {
        (self.phone, isContrast) = (phone, highContrast)
        style = highContrast ? .contrast : phone == .c5 ? .c5 : .e52
        let isC5 = phone == .c5

        // measures: the keys at the side need a strip to the right of the body, the power key of the E52 a little place above it
        let strip = 46.0, top = isC5 ? 2.0 : 13, chin = isC5 ? 15.0 : 28, bezel = isC5 ? 45.0 : 47
        let row = max(20, min(max(44, height * 0.064), (height * 0.67 - top - bezel - chin) / 7.2, 60))
        let bodyWidth = min(width - strip - 4, height * 0.62), deckHeight = row * 3.2
        let body = Area((width - strip - bodyWidth) / 2 + 2, top, bodyWidth, height - top - 2)
        let digitsTop = body.maxY - chin - 4 * row, deckTop = digitsTop - deckHeight, border = isC5 ? 10.0 : 8
        let face = Area(body.x + border, body.y + border, body.width - 2 * border, body.maxY - chin - body.y - border)
        let free = deckTop - 8 - (body.y + bezel), screenHeight = max(1, min(free, (face.width - 14) / 0.75))
        screen = Area(face.center.x - screenHeight * 0.375, body.y + bezel + (free - screenHeight) / 2, screenHeight * 0.75, screenHeight)

        drawSideKeys(body, strip)
        drawBody(body, face, deckTop)
        drawDeck(Area(face.x, deckTop, face.width, deckHeight), body)
        drawDigits(Area(face.x, digitsTop, face.width, 4 * row), body)

        keys = phone.layout.keys.compactMap { found[$0] }
        parts.insert((.keypad, Area(body.x, deckTop, body.width, deckHeight + 4 * row)), at: 0)
    }

    // MARK: drawing

    private mutating func fill(_ o: Shape, _ p: Paint) { marks.append(.fill(o, p)) }
    private mutating func line(_ o: Shape, _ ink: Ink, _ width: Double) { marks.append(.line(o, ink, width: width)) }
    private mutating func text(_ s: String, _ x: Double, _ y: Double, _ size: Double, bold: Bool = false, _ ink: Ink? = nil) {
        marks.append(.text(s, center: Spot(x, y), size: size, isBold: bold, ink ?? style.print))
    }
    private mutating func glyph(_ g: Glyph, _ x: Double, _ y: Double, _ size: Double, _ ink: Ink? = nil, width: Double = 1.5) {
        marks.append(g.mark(at: Spot(x, y), size: size, ink ?? style.print, width: isContrast ? max(width, 2) : width))
    }
    private mutating func add(_ key: PhoneKey, _ touch: Area, _ outline: Shape) { found[key] = Key(key: key, touch: touch, outline: outline) }

    private mutating func drawBody(_ body: Area, _ face: Area, _ deckTop: Double) {
        let isC5 = phone == .c5, r = body.width * (isC5 ? 0.15 : 0.12), rBottom = body.width * (isC5 ? 0.19 : 0.13)
        fill(.box(body, (r, r, rBottom, rBottom)), style.shell)
        if !isC5 && !isContrast {               // the metal foot below the keys, darker towards the edge
            let foot = Area(body.x, body.maxY - 60, body.width, 60)
            fill(.box(foot, (0, 0, rBottom, rBottom)), Paint([Ink(0x000000, 0), Ink(0x000000, 0.05), Ink(0xffffff, 0.25), Ink(0x000000, 0.45)]))
        }
        line(.box(body.inset(0.75), (r - 0.75, r - 0.75, rBottom - 0.75, rBottom - 0.75)), isContrast ? style.edge : Ink(0x000000, 0.35), 1.5)
        let d = isC5 ? 4.0 : 2.0, r1 = r - 7, r2 = faceRadius(body)
        fill(.box(face.inset(-d), (r1 + d, r1 + d, r2 + d, r2 + d)), style.rim)
        fill(.box(Area(face.x, face.y, face.width, deckTop - face.y), (r1, r1, 0, 0)), style.glass)
        if !isC5 && !isContrast {
            fill(.box(screen.inset(-5), 2), Paint(0x15181a, 0x1c2023))
        } else if isContrast {
            line(.box(screen.inset(-2), 1), style.edge, 1.5)
        }

        // earpiece, name, second camera, model
        let c = body.center.x, y = body.y
        let ear = Area(c - (isC5 ? 21 : 27), y + 14, isC5 ? 42 : 54, isC5 ? 6 : 7)
        fill(.box(ear.inset(-1.5), ear.height / 2 + 1.5), isContrast ? Paint(0xffffff) : isC5 ? Paint(0x3a3a3c, 0x5a5a5c) : Paint(0xf0f0f0, 0x9a9a9a))
        fill(.box(ear, ear.height / 2), isC5 && !isContrast ? Paint(0x8f8f8f, 0xb5b5b5) : Paint(0x0a0a0a, 0x2a2a2a))
        text("NOKIA", c, y + 32, 12.5, bold: true)
        let camera = Spot(c + (isC5 ? 52 : 62), y + 24)
        fill(.circle(camera, 5.5), Paint(0x2c2c30, 0x141416))
        fill(.circle(camera, 2.5), Paint(0x4d5a78, 0x0a0a12))
        text(isC5 ? "C5" : "E52", isC5 ? face.x + 32 : face.maxX - 32, y + 30, 11)
        if !isC5 { fill(.box(Area(face.x + 30, y + 24, 9, 4), 1.5), Paint(0x101212)) }        // light sensor
    }

    private func faceRadius(_ body: Area) -> Double { body.width * (phone == .c5 ? 0.15 : 0.1) }

    /// The keys on the edges of the phone, seen from the front as buttons that stand out.
    private mutating func drawSideKeys(_ body: Area, _ strip: Double) {
        let h = max(46, min(body.height * 0.075, 56)), x = body.maxX - 2, out = 22.0
        func touch(_ y: Double) -> Area { Area(body.maxX, y, strip, h) }
        func button(_ y: Double, _ radius: Double = 6) -> Shape { .box(Area(x - 6, y + 2, out + 6, h - 4), (0, radius, radius, 0)) }
        let icon = x + 2 + (out - 2) / 2, up = body.y + body.height * 0.2

        if phone == .c5 {                       // one long rocker
            let rocker = Shape.box(Area(x - 6, up + 2, out + 6, 2 * h - 4), (0, 6, 6, 0))
            fill(rocker, isContrast ? style.metal : Paint([Ink(0x202022), Ink(0x5a5a5e), Ink(0x343438)], across: true))
            line(rocker, isContrast ? style.edge : Ink(0x77777c), 1)
            glyph(.plus, icon, up + h * 0.4, 13, Ink(0xffffff), width: 2)
            glyph(.minus, icon, up + h * 1.6, 13, Ink(0xffffff), width: 2)
            add(.volumeUp, touch(up), .box(Area(x, up + 2, out, h - 2), (0, 6, 0, 0)))
            add(.volumeDown, touch(up + h), .box(Area(x, up + h, out, h - 2), (0, 0, 6, 0)))
            parts.append((.side, Area(body.maxX, up, strip, 2 * h)))
            return
        }
        let camera = body.y + body.height * 0.54 - h / 2
        for (key, y) in [(PhoneKey.volumeUp, up), (.mute, up + h), (.volumeDown, up + 2 * h), (.camera, camera)] {
            let o = button(y)
            fill(o, isContrast ? style.metal : Paint([Ink(0x6f7273), Ink(0xf4f5f5), Ink(0xb4b7b8)], across: true))
            line(o, isContrast ? style.edge : Ink(0x2a2b2c), 1)
            add(key, touch(y), .box(Area(x, y + 2, out, h - 4), (0, 6, 6, 0)))
        }
        // both volume keys carry the same line, along the edge; the key between them has no print
        for y in [up, up + 2 * h] { line(.lines([(icon, y + h * 0.32), (icon, y + h * 0.68)]), style.onMetal, 3) }
        glyph(.camera, icon, camera + h / 2, 13, style.onMetal, width: 1.8)
        parts.append((.side, Area(body.maxX, up, strip, camera + h - up)))

        let c = body.center.x, button2 = Shape.box(Area(c - 27, 1, 54, body.y + 4), (6, 6, 0, 0))
        fill(button2, isContrast ? style.metal : Paint(0xf4f5f5, 0xb4b7b8, 0x8a8d8e))
        line(button2, isContrast ? style.edge : Ink(0x2a2b2c), 1)
        glyph(.power, c, 7.2, 8, style.onMetal, width: 1.2)
        let place = Area(c - 40, 0, 80, 44)
        add(.power, place, .box(Area(c - 27, 1, 54, body.y - 1), (6, 6, 0, 0)))
        parts.append((.top, place))
    }

    /// The selection keys, the keys below them and the five-way key.
    private mutating func drawDeck(_ deck: Area, _ body: Area) {
        let isC5 = phone == .c5, h = deck.height / 3
        fill(.box(deck, 0), style.deck)
        if !isC5 && !isContrast {               // brushed metal
            for y in stride(from: deck.y + 1, to: deck.maxY, by: 2.5) { line(.lines([(deck.x, y), (deck.maxX, y)]), Ink(0xffffff, 0.06), 0.6) }
        }
        line(.lines([(deck.x, deck.y), (deck.maxX, deck.y)]), style.edge, 1)

        let middle = max(132, min(deck.height, body.width - 4 * 44)), side = (body.width - middle) / 2
        let center = body.center.x, left = body.x, right = center + middle / 2
        func cell(_ x: Double, _ row: Double, _ width: Double) -> Area { Area(x, deck.y + row * h, width, h) }
        func visible(_ b: Area) -> Area { let x = max(b.x, deck.x); return Area(x, b.y, min(b.maxX, deck.maxX) - x, b.height) }

        // the outer keys: the lines of the selection keys and the handsets are printed on the deck itself
        for (key, x, row) in [(PhoneKey.softLeft, left, 0.0), (.softRight, right, 0), (.call, left, 2), (isC5 ? .endPower : .end, right, 2)] {
            let touch = cell(x, row, side), seen = visible(touch), c = seen.center
            let o = Shape.box(seen.inset(2), 5)
            if isContrast { line(o, style.edge, 1.5) }
            add(key, touch, o)
            let outer = c.x + (x == left ? -1 : 1) * (isC5 ? 0 : seen.width * 0.12)
            switch key {
            case .softLeft, .softRight: line(.lines([(outer - 13, c.y), (outer + 13, c.y)]), style.soft, isC5 ? 3 : 3.5)
            case .call: glyph(isC5 ? .handset : .squareHandset, outer, c.y + 2, isC5 ? 27 : 25, style.call, width: isC5 ? 4 : 3.5)
            default:
                glyph(isC5 ? .handset : .squareHandset, outer, c.y - (isC5 ? 1 : 0), isC5 ? 27 : 25, style.end, width: isC5 ? 4 : 3.5)
                if isC5 { glyph(.power, outer, c.y + 7, 13, style.end, width: 1.8) } else { line(.lines([(outer - 5, c.y + 5), (outer + 5, c.y + 5)]), style.end, 3) }
            }
        }

        // the raised keys between them reach from the edge to near the five-way key
        for isLeft in [true, false] {
            let all = visible(cell(isLeft ? left : right, 1, side)), low = isC5 ? h * 0.2 : 2.0, r = isC5 ? 9.0 : 10
            let b = Area(all.x + (isLeft ? 0 : 6), all.y + low, all.width - 6, all.height - 2 * low)
            let radii = isLeft ? (0.0, r, r, 0.0) : (r, 0.0, 0.0, r), o = Shape.box(b, radii)
            fill(.box(b.inset(-2), isLeft ? (0, r + 2, r + 2, 0) : (r + 2, 0, 0, r + 2)), isContrast ? style.deck : isC5 ? Paint(0x4a4a4a, 0x7c7c7c) : Paint(0xf4f4f4, 0x9a9a9a, 0x2a2a2a))
            fill(o, isC5 ? style.metal : style.digit)
            line(o, isC5 && !isContrast ? Ink(0x55555a) : style.edge, isContrast ? 1.5 : 1)
            if isC5 {
                let key = isLeft ? PhoneKey.home : .clear
                add(key, cell(isLeft ? left : right, 1, side), o)
                if isLeft { glyph(.menuHouse, b.center.x, b.center.y, 16, style.onMetal, width: 1.4) } else { text("C", b.center.x, b.center.y, 17, bold: true, style.onMetal) }
            } else {
                let half = b.width / 2, x = isLeft ? left : right
                let two: [(PhoneKey, Glyph, Double)] = isLeft ? [(.home, .house, 19), (.calendar, .calendar, 18)] : [(.email, .envelope, 20), (.clear, .backspace, 20)]
                for (i, (key, icon, size)) in two.enumerated() {
                    let part = Area(b.x + Double(i) * half, b.y, half, b.height)
                    add(key, Area(x + Double(i) * side / 2, all.y, side / 2, h), .box(part.inset(1), i == (isLeft ? 1 : 0) ? radii : (0, 0, 0, 0)))
                    glyph(icon, part.center.x, part.center.y, size, width: 1.3)
                }
                if isContrast { line(.lines([(b.center.x, b.y), (b.center.x, b.maxY)]), style.edge, 1.5) }
            }
        }

        // the five-way key: a frame of chrome or metal for the directions, the large middle selects
        let size = min(middle, deck.height) - 12, ring = Area(center - size / 2, deck.center.y - size / 2, size, size)
        let d = min(44, deck.height / 3)        // how deep the directions are
        let select = Area(center - middle / 2 + 44, deck.y + d, middle - 88, deck.height - 2 * d), wide = select.width > 40 ? select : ring.inset(size * 0.3)
        let r = size * (isC5 ? 0.33 : 0.24), rs = min(wide.width, wide.height) * (isC5 ? 0.3 : 0.18)
        fill(.box(ring.inset(-3), r + 3), isContrast ? style.deck : Paint(0x2a2a2c, 0x6a6a6a))
        fill(.box(ring, r), isContrast ? style.metal : isC5 ? Paint(0xffffff, 0xb9bbbe, 0x86888b, 0xc9cbce, 0xf6f6f6) : Paint(0xb9bdbf, 0x959a9c, 0x878c8e, 0xa5aaac))
        line(.box(ring.inset(1), r - 1), isContrast ? style.edge : Ink(0xffffff, 0.8), 1.5)
        if isC5 && !isContrast {                // the chrome is a narrow frame, all the rest a plate
            let slope = ring.inset(9)
            fill(.box(slope, r - 7), Paint(0x9b9b99, 0xb2b2af, 0xc6c6c3))
        }
        fill(.box(wide.inset(-2), rs + 2), isContrast ? style.deck : isC5 ? Paint(0x868684, 0xdededc) : Paint(0x1c1c1e, 0x3a3a3c))
        fill(.box(wide, rs), style.select)
        if isContrast { line(.box(wide, rs), style.edge, 1.5) }
        add(.select, select, .box(wide, rs))
        let band = (size - wide.height) / 2, m = middle
        add(.up, Area(center - m / 2, deck.y, m, d), .box(Area(wide.x, ring.y + 2, wide.width, band - 4), 6))
        add(.down, Area(center - m / 2, deck.maxY - d, m, d), .box(Area(wide.x, ring.maxY - band + 2, wide.width, band - 4), 6))
        add(.left, Area(center - m / 2, deck.y + d, 44, deck.height - 2 * d), .box(Area(ring.x + 2, wide.y, wide.x - ring.x - 4, wide.height), 6))
        add(.right, Area(center + m / 2 - 44, deck.y + d, 44, deck.height - 2 * d), .box(Area(wide.maxX + 2, wide.y, ring.maxX - wide.maxX - 4, wide.height), 6))
    }

    private mutating func drawDigits(_ block: Area, _ body: Area) {
        let isC5 = phone == .c5, w = block.width / 3, h = block.height / 4, r = faceRadius(body) - 1
        let sag = isC5 ? 0.0 : 4.0              // the rows of the E52 hang down a little in the middle
        func bent(_ o: Shape) -> Shape {
            o.map { p in
                let u = (p.x - block.center.x) / (block.width / 2)
                return Spot(p.x, p.y + sag * (1 - u * u) * min(1, (p.y - block.y) / h) * (p.y > block.maxY - h / 2 ? 0.5 : 1))
            }
        }
        let all: [PhoneKey] = [.d1, .d2, .d3, .d4, .d5, .d6, .d7, .d8, .d9, .star, .d0, .hash]
        for (i, key) in all.enumerated() {
            let column = i % 3, row = Double(i / 3), last = i >= 9
            let b = Area(block.x + Double(column) * w, block.y + row * h, w, h), seen = b.inset(isC5 ? 0.6 : 1)
            let radii = (0.0, 0.0, last && column == 2 ? r : 0, last && column == 0 ? r : 0)
            // corners in the middle of the edges too, so that bending makes a curve of them
            let o = bent(Self.tile(seen, radii))
            fill(o, style.digit)
            if isContrast { line(o, style.edge, 1.5) } else {
                line(bent(Self.edge(seen, seen.y + 1)), style.light, 1)
                if !isC5 && !last { line(bent(Self.edge(seen, seen.maxY - 1.5)), Ink(0x000000, 0.3), 2) }
            }
            add(key, Area(body.x + Double(column) * body.width / 3, b.y, body.width / 3, h), o)

            let c = bent(.lines([(b.center.x, b.center.y)])).bounds, y = c.y, big = min(h * 0.54, w * 0.26), small = big * (isC5 ? 0.7 : 0.62)
            func x(_ part: Double) -> Double { b.x + part * w }
            switch key {
            case .star:
                glyph(.star, x(0.34), y, big * 0.72, width: 2)
                glyph(.plus, x(isC5 ? 0.62 : 0.57), y, big * 0.42, width: 1.6)
                if !isC5 { glyph(.bluetooth, x(0.76), y, big * 0.7) }
            case .hash:
                glyph(.shift, x(0.26), y, big * 0.6)
                glyph(.silent, x(0.46), y, big * 0.72)
                text("#", x(0.7), y, big * 0.95)
            case .d0:
                text("0", x(isC5 ? 0.38 : 0.28), y, big)
                if isC5 {
                    glyph(.web, x(0.62), y - big * 0.12, big * 0.56, width: 1.7)
                    glyph(.space, x(0.62), y + big * 0.42, big * 0.42)
                } else {
                    glyph(.space, x(0.5), y + big * 0.22, big * 0.55)
                    glyph(.web, x(0.72), y, big * 0.62, width: 1.7)
                }
            default:                            // in the right column the letters come first
                let (digit, letters) = key.caption!, isRight = column == 2, text1 = isC5 ? letters : letters.uppercased()
                text(digit, x(isRight ? 0.74 : 0.27), y, big)
                if key == .d1 { glyph(.voicemail, x(0.58), y + 1, small * 1.05) } else { text(text1, x(isRight ? 0.4 : 0.6), y + big * 0.08, small) }
            }
            if key == .d5 {                     // what the finger finds the middle by
                let ridge = isC5 ? [Area(x(0.5) - 8, b.maxY - 8, 16, 3)] : [Area(x(0.045), y - 5, 3, 11), Area(x(0.955) - 3, y - 5, 3, 11)]
                for box in ridge { fill(.box(box, 1.5), isContrast ? Paint(0xffffff) : isC5 ? Paint(0x9a9a9c, 0x4a4a4c) : Paint(0xf0f0f0, 0xa0a0a0)) }
            }
        }
    }

    private static func tile(_ b: Area, _ r: (Double, Double, Double, Double)) -> Shape {
        let k = 0.448, n = 6.0
        func across(_ x0: Double, _ x1: Double, _ y: Double) -> [(Double, Double)] { (0...6).map { (x0 + (x1 - x0) * Double($0) / n, y) } }
        func corner(_ a: Spot, _ c: Spot, _ e: Spot) -> [(Double, Double)] {
            (1..<8).map { i in
                let t = Double(i) / 8, u = 1 - t
                let p = Spot(c.x + (a.x - c.x) * k, c.y + (a.y - c.y) * k), q = Spot(c.x + (e.x - c.x) * k, c.y + (e.y - c.y) * k)
                return (u * u * u * a.x + 3 * u * u * t * p.x + 3 * u * t * t * q.x + t * t * t * e.x, u * u * u * a.y + 3 * u * u * t * p.y + 3 * u * t * t * q.y + t * t * t * e.y)
            }
        }
        var points = across(b.x, b.maxX, b.y) + [(b.maxX, b.maxY - r.2)]
        if r.2 > 0 { points += corner(Spot(b.maxX, b.maxY - r.2), Spot(b.maxX, b.maxY), Spot(b.maxX - r.2, b.maxY)) }
        points += across(b.maxX - r.2, b.x + r.3, b.maxY)
        if r.3 > 0 { points += corner(Spot(b.x + r.3, b.maxY), Spot(b.x, b.maxY), Spot(b.x, b.maxY - r.3)) }
        return .lines(points, closed: true)
    }

    private static func edge(_ b: Area, _ y: Double) -> Shape { .lines((0...6).map { (b.x + b.width * Double($0) / 6, y) }) }
}
