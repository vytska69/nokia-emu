import Foundation

/// The pictures printed on the keys, drawn with lines in a square of size 1 around the middle.
enum Glyph {
    case handset, squareHandset, power, house, menuHouse, calendar, envelope, backspace, camera, shift, silent, space, web, voicemail, bluetooth, star, plus, minus

    private var lines: Shape {
        switch self {
        case .handset:
            return Shape.lines([(-0.5, 0.2)]) + Shape.arc(Spot(-0.18, 0.12), 0.32, 180, 270) + Shape.lines([(-0.18, -0.2), (0.18, -0.2)])
                + Shape.arc(Spot(0.18, 0.12), 0.32, 270, 360)
        case .squareHandset:
            return .lines([(-0.5, 0.22), (-0.5, -0.12), (-0.42, -0.2), (0.42, -0.2), (0.5, -0.12), (0.5, 0.22)])
        case .power:
            return Shape.arc(Spot(0, 0), 0.42, -60, 60) + Shape.arc(Spot(0, 0), 0.42, 120, 240) + Shape.lines([(0, -0.2), (0, 0.2)])
        case .house:
            return Shape.lines([(-0.5, 0), (0, -0.45), (0.5, 0)]) + Shape.lines([(-0.34, -0.08), (-0.34, 0.42), (-0.12, 0.42), (-0.12, 0.12), (0.12, 0.12), (0.12, 0.42), (0.34, 0.42), (0.34, -0.08)])
        case .menuHouse:
            return .lines([(-0.5, 0), (0, -0.45), (0.5, 0), (0.3, 0), (0.3, 0.4), (0.1, 0.4), (0.1, 0.12), (-0.1, 0.12), (-0.1, 0.4), (-0.3, 0.4), (-0.3, 0)], closed: true)
        case .calendar:
            var o = Shape.box(Area(-0.44, -0.36, 0.88, 0.8), 0.1)
            for x in [-0.22, 0.22] { o = o + .lines([(x, -0.48), (x, -0.3)]) }
            for y in [-0.12, 0.05, 0.22] { o = o + .lines([(-0.28, y), (0.28, y)]) }
            for x in [-0.14, 0.05] { o = o + .lines([(x, -0.2), (x, 0.3)]) }
            return o
        case .envelope:
            return Shape.box(Area(-0.5, -0.34, 1, 0.68), 0.06) + Shape.lines([(-0.46, -0.3), (0, 0.08), (0.46, -0.3)]) + Shape.lines([(-0.46, 0.3), (-0.12, 0)]) + Shape.lines([(0.46, 0.3), (0.12, 0)])
        case .backspace:
            return Shape.lines([(-0.55, 0), (-0.25, -0.3), (0.5, -0.3), (0.5, 0.3), (-0.25, 0.3)], closed: true) + Shape.lines([(-0.02, -0.14), (0.26, 0.14)]) + Shape.lines([(-0.02, 0.14), (0.26, -0.14)])
        case .camera:
            return Shape.lines([(-0.5, -0.24), (-0.36, -0.24), (-0.3, -0.36), (-0.06, -0.36), (0, -0.24), (0.5, -0.24), (0.5, 0.36), (-0.5, 0.36)], closed: true) + Shape.circle(Spot(0, 0.06), 0.17)
        case .shift:
            return .lines([(-0.4, 0.02), (0, -0.4), (0.4, 0.02), (0.18, 0.02), (0.18, 0.38), (-0.18, 0.38), (-0.18, 0.02)], closed: true)
        case .silent:
            return Shape.circle(Spot(-0.14, 0.32), 0.12) + Shape.lines([(-0.02, 0.32), (-0.02, -0.42), (0.26, -0.2)]) + Shape.lines([(-0.34, -0.3), (0.36, 0.3)])
        case .space:
            return .lines([(-0.45, -0.12), (-0.45, 0.12), (0.45, 0.12), (0.45, -0.12)])
        case .web:
            return Shape.arc(Spot(0, 0), 0.46, 115, 330) + Shape.arc(Spot(0.02, 0.02), 0.34, -20, 130) + Shape.lines([(0.02, 0), (-0.04, 0.2)]) + Shape.lines([(0.07, -0.2), (0.08, -0.2)])
        case .voicemail:
            return Shape.circle(Spot(-0.29, 0), 0.19) + Shape.circle(Spot(0.29, 0), 0.19) + Shape.lines([(-0.29, 0.19), (0.29, 0.19)])
        case .bluetooth:
            return .lines([(-0.26, -0.24), (0.24, 0.24), (0, 0.48), (0, -0.48), (0.24, -0.24), (-0.26, 0.24)])
        case .star:
            return Shape.lines([(0, -0.42), (0, 0.42)]) + Shape.lines([(-0.36, -0.21), (0.36, 0.21)]) + Shape.lines([(-0.36, 0.21), (0.36, -0.21)])
        case .plus:
            return Shape.lines([(-0.4, 0), (0.4, 0)]) + Shape.lines([(0, -0.4), (0, 0.4)])
        case .minus:
            return .lines([(-0.4, 0), (0.4, 0)])
        }
    }

    func mark(at c: Spot, size: Double, _ ink: Ink, width: Double) -> Mark {
        .line(lines.map { Spot(c.x + $0.x * size, c.y + $0.y * size) }, ink, width: width)
    }
}
