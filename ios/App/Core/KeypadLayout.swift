import Foundation

/// Where the keys are in the plain look, in a unit square, and their order in both looks (PhoneFront has the places on the real phone). The keys touch each other, so that a finger in the area is always on one.
public struct KeypadLayout {
    public struct Slot {
        public let key: PhoneKey
        public let x, y, width, height: Double
    }

    public let slots: [Slot]                    // in reading order

    public var keys: [PhoneKey] { slots.map(\.key) }

    public func key(x: Double, y: Double) -> PhoneKey? {
        slots.first { x >= $0.x && x < $0.x + $0.width && y >= $0.y && y < $0.y + $0.height }?.key
    }

    /// Rows of (key, width).
    init(rows: [[(PhoneKey, Double)]]) {
        var slots: [Slot] = []
        for (r, row) in rows.enumerated() {
            let sum = row.reduce(0) { $0 + $1.1 }
            var x = 0.0
            for (key, width) in row {
                slots.append(Slot(key: key, x: x / sum, y: Double(r) / Double(rows.count), width: width / sum, height: 1 / Double(rows.count)))
                x += width
            }
        }
        self.slots = slots
    }

    private static let digits: [[(PhoneKey, Double)]] = [
        [(.d1, 1), (.d2, 1), (.d3, 1)], [(.d4, 1), (.d5, 1), (.d6, 1)], [(.d7, 1), (.d8, 1), (.d9, 1)], [(.star, 1), (.d0, 1), (.hash, 1)],
    ]

    /// The columns follow the order of the parts list in the C5-00 user guide: selection, home, call on the left; selection, clear,
    /// end/power on the right. The volume keys, on the side of the phone, are the first row.
    public static let c5 = KeypadLayout(rows: [
        [(.volumeDown, 1), (.volumeUp, 1)],
        [(.softLeft, 3.6), (.up, 4.8), (.softRight, 3.6)],
        [(.home, 3.6), (.left, 1.6), (.select, 1.6), (.right, 1.6), (.clear, 3.6)],
        [(.call, 3.6), (.down, 4.8), (.endPower, 3.6)],
    ] + digits)

    /// As drawn in the E52 user guide, issue 1, page 13. The power key (on top) and the keys on the right side are the first row.
    public static let e52 = KeypadLayout(rows: [
        [(.power, 1), (.volumeDown, 1), (.mute, 1), (.volumeUp, 1), (.camera, 1)],
        [(.softLeft, 3.6), (.up, 4.8), (.softRight, 3.6)],
        [(.home, 1.8), (.calendar, 1.8), (.left, 1.6), (.select, 1.6), (.right, 1.6), (.email, 1.8), (.clear, 1.8)],
        [(.call, 3.6), (.down, 4.8), (.end, 3.6)],
    ] + digits)
}
