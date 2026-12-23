import Foundation

// A drawing as plain data: Core needs no graphics library for it, and the tests can look at it. FrontView draws it.

/// Not called Point, which is a type of the system's headers already.
public struct Spot: Equatable {
    public var x, y: Double
    public init(_ x: Double, _ y: Double) { (self.x, self.y) = (x, y) }
}

public struct Area: Equatable {
    public var x, y, width, height: Double
    public init(_ x: Double, _ y: Double, _ width: Double, _ height: Double) { (self.x, self.y, self.width, self.height) = (x, y, width, height) }

    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
    public var center: Spot { Spot(x + width / 2, y + height / 2) }

    func inset(_ dx: Double, _ dy: Double) -> Area { Area(x + dx, y + dy, width - 2 * dx, height - 2 * dy) }
    func inset(_ d: Double) -> Area { inset(d, d) }
    public func contains(_ p: Spot) -> Bool { p.x >= x && p.x < maxX && p.y >= y && p.y < maxY }
    public func contains(_ b: Area) -> Bool { b.x >= x - 0.01 && b.maxX <= maxX + 0.01 && b.y >= y - 0.01 && b.maxY <= maxY + 0.01 }
    public func overlaps(_ b: Area) -> Bool { b.x < maxX - 0.01 && b.maxX > x + 0.01 && b.y < maxY - 0.01 && b.maxY > y + 0.01 }
}

public struct Shape {
    public enum Step { case move(Spot), line(Spot), curve(Spot, Spot, Spot), close }
    public private(set) var steps: [Step] = []

    static func lines(_ points: [(Double, Double)], closed: Bool = false) -> Shape {
        var o = Shape()
        for (i, p) in points.enumerated() { o.steps.append(i == 0 ? .move(Spot(p.0, p.1)) : .line(Spot(p.0, p.1))) }
        if closed { o.steps.append(.close) }
        return o
    }

    /// Radii: top left, top right, bottom right, bottom left.
    static func box(_ b: Area, _ radii: (Double, Double, Double, Double)) -> Shape {
        var o = Shape()
        let k = 0.448                           // from a corner to the control points of a quarter circle
        let (a, b1, c, d) = radii
        o.steps = [.move(Spot(b.x + a, b.y)), .line(Spot(b.maxX - b1, b.y)),
                   .curve(Spot(b.maxX - b1 * k, b.y), Spot(b.maxX, b.y + b1 * k), Spot(b.maxX, b.y + b1)), .line(Spot(b.maxX, b.maxY - c)),
                   .curve(Spot(b.maxX, b.maxY - c * k), Spot(b.maxX - c * k, b.maxY), Spot(b.maxX - c, b.maxY)), .line(Spot(b.x + d, b.maxY)),
                   .curve(Spot(b.x + d * k, b.maxY), Spot(b.x, b.maxY - d * k), Spot(b.x, b.maxY - d)), .line(Spot(b.x, b.y + a)),
                   .curve(Spot(b.x, b.y + a * k), Spot(b.x + a * k, b.y), Spot(b.x + a, b.y)), .close]
        return o
    }
    static func box(_ b: Area, _ radius: Double) -> Shape { box(b, (radius, radius, radius, radius)) }
    static func circle(_ c: Spot, _ r: Double) -> Shape { box(Area(c.x - r, c.y - r, 2 * r, 2 * r), r) }

    /// Angles in degrees, clockwise from the right.
    static func arc(_ c: Spot, _ r: Double, _ from: Double, _ to: Double) -> Shape {
        var o = Shape()
        let n = max(1, Int((abs(to - from) / 90).rounded(.up))), step = (to - from) / Double(n) * .pi / 180, k = 4 / 3 * tan(step / 4) * r
        func at(_ a: Double, _ tangent: Double = 0) -> Spot { Spot(c.x + r * cos(a) - tangent * sin(a), c.y + r * sin(a) + tangent * cos(a)) }
        var a = from * .pi / 180
        o.steps = [.move(at(a))]
        for _ in 0..<n {
            o.steps.append(.curve(at(a, k), at(a + step, -k), at(a + step)))
            a += step
        }
        return o
    }

    static func + (a: Shape, b: Shape) -> Shape {
        var o = a
        o.steps += b.steps
        return o
    }

    func map(_ f: (Spot) -> Spot) -> Shape {
        var o = Shape()
        o.steps = steps.map {
            switch $0 {
            case .move(let p): return .move(f(p))
            case .line(let p): return .line(f(p))
            case .curve(let a, let b, let p): return .curve(f(a), f(b), f(p))
            case .close: return .close
            }
        }
        return o
    }

    /// Of all points, the control points too, which here never lie outside the curve's own box by much.
    public var bounds: Area {
        let points = steps.flatMap { step -> [Spot] in
            switch step {
            case .move(let p), .line(let p): return [p]
            case .curve(let a, let b, let p): return [a, b, p]
            case .close: return []
            }
        }
        guard let x0 = points.map(\.x).min(), let x1 = points.map(\.x).max(), let y0 = points.map(\.y).min(), let y1 = points.map(\.y).max() else { return Area(0, 0, 0, 0) }
        return Area(x0, y0, x1 - x0, y1 - y0)
    }
}

public struct Ink: Equatable {
    public let red, green, blue, alpha: Double
    init(_ rgb: UInt32, _ alpha: Double = 1) {
        (red, green, blue, self.alpha) = (Double(rgb >> 16 & 255) / 255, Double(rgb >> 8 & 255) / 255, Double(rgb & 255) / 255, alpha)
    }
}

/// Colours at even distances over the box of the outline, from its top down or from left to right.
public struct Paint {
    public let inks: [Ink], isAcross: Bool
    init(_ inks: [Ink], across: Bool = false) { (self.inks, isAcross) = (inks, across) }
    init(_ rgb: UInt32...) { self.init(rgb.map { Ink($0) }) }
}

public enum Mark {
    case fill(Shape, Paint)
    case line(Shape, Ink, width: Double)      // with round ends and corners
    case text(String, center: Spot, size: Double, isBold: Bool, Ink)
}
