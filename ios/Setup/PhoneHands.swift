import Foundation

/// What the setup needs from a running phone: the engine in the app, QMP in tools/setup-phone.py. Called from one background thread.
public protocol PhoneLink: AnyObject {
    /// The picture as it is now; nil before the first one.
    func frame() -> Frame?
    /// A key by its QMP name.
    func key(_ qcode: String, down: Bool)
    /// Seconds in which the phone made a sound since the last question.
    func secondsWithSound() -> Double
    /// Turns the phone off and on again. False where that is not possible.
    func restart() -> Bool
}
public extension PhoneLink {
    func restart() -> Bool { false }
}

/// One reading of the screen.
public struct Screen: Equatable {
    public let lines: [Line]
    public let height: Int

    /// The names of the left, middle and right selection key.
    public var softKeys: (left: String?, middle: String?, right: String?) {
        let row = lines.filter { $0.frame.y >= height - 26 }
        return (row.first { $0.frame.x < 40 }?.text, row.first { $0.frame.x >= 60 && $0.frame.right < 180 }?.text, row.first { $0.frame.right > 200 }?.text)
    }
    /// Everything above the names of the selection keys, joined where a line is in pieces.
    public var body: [Line] {
        var out: [Line] = []
        for l in lines where l.frame.y < height - 26 {
            if l.continues, var last = out.last {
                last.text += l.text
                last.frame.width = l.frame.right - last.frame.x
                last.isHighlighted = last.isHighlighted || l.isHighlighted
                out[out.count - 1] = last
            } else { out.append(l) }
        }
        return out
    }
    /// The selected entry. A pop-up menu stands over a list whose own selection may still be visible above it, so the lowest one counts;
    /// of an entry with a number or a second line the line with the name.
    public var highlighted: Line? {
        var group: [Line] = [], after = false
        for l in body {
            if l.isHighlighted {
                if after { group = [] }
                group.append(l)
                after = false
            } else if !group.isEmpty { after = true }
        }
        return group.first { $0.text.count > 1 } ?? group.first
    }
    func softKeysAre(_ names: [String]) -> Bool { softKeys.left.map { names.contains($0) } ?? false }
    public var title: String? { lines.first { $0.frame.y < 30 && $0.frame.x < 100 && $0.fontSize > 12 }?.text }
    /// For the user, when the setup does not know what to do.
    public var spoken: String {
        let keys = softKeys
        return (body.map { $0.text } + [keys.left, keys.middle, keys.right].compactMap { $0 }).joined(separator: ". ")
    }
    public func contains(_ words: [String]) -> Bool {
        let all = body.map { $0.text }.joined(separator: " ").lowercased()
        return words.contains { all.contains($0.lowercased()) }
    }
    /// Without the clock, which changes by itself, and without scraps of letters in moving pictures.
    var signature: [String] {
        lines.filter { ($0.text.count > 2 || $0.isHighlighted) && ($0.frame.y > 30 || $0.text.range(of: "^\\d{1,2}[:.]\\d{2}( ?[ap]m)?$", options: .regularExpression) == nil) }.map { ($0.isHighlighted ? "*" : "") + $0.text + "@\($0.frame.y)" }
    }
}

/// Eyes and fingers: reads the screen when it stands still, presses keys. Nothing here depends on how fast the phone runs, except how
/// long to wait before something counts as missing; `pace` stretches that.
public final class PhoneHands {
    public let link: PhoneLink
    let reader: ScreenReader
    /// 1 for a phone at its normal speed, 3 for one that needs three times as long.
    public var pace = 1.0
    public var isCancelled: () -> Bool = { false }
    /// Seconds; must stand still while the phone does.
    public var clock: () -> Double = { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }
    private var lastFrame: Frame?, lastScreen: Screen?

    public init(link: PhoneLink, reader: ScreenReader) {
        self.link = link
        self.reader = reader
    }

    func now() -> Double { clock() }
    func pause(_ s: Double) { Thread.sleep(forTimeInterval: s) }

    public func read() -> Screen {
        guard let f = link.frame() else { return Screen(lines: [], height: 320) }
        if f == lastFrame, let s = lastScreen { return s }
        let s = Screen(lines: reader.text(for: f), height: f.height)
        lastFrame = f
        lastScreen = s
        return s
    }

    /// Waits until the text has not changed for a moment.
    public func still(_ quiet: Double = 0.6, limit: Double = 8) -> Screen {
        let end = now() + limit * pace
        var s = read(), since = now()
        while now() < end, now() - since < quiet * pace.squareRoot() {
            pause(0.12)
            let n = read()
            if n.signature != s.signature { s = n; since = now() }
        }
        return s
    }

    public func press(_ qcode: String, hold: Double = 0.12) {
        // a slow phone looks at its keys less often; more than about half a second would count as a long press
        link.key(qcode, down: true)
        pause(min(max(hold, 0.45), hold * pace))
        link.key(qcode, down: false)
        pause(0.08)
    }

    /// Presses a key and waits for the screen to answer; nil when nothing changed.
    @discardableResult
    public func pressAndWait(_ qcode: String, limit: Double = 5) -> Screen? {
        let before = read().signature
        press(qcode)
        let end = now() + limit * pace
        while now() < end {
            if read().signature != before { return still() }
            pause(0.12)
        }
        return nil
    }

    public func wait(_ limit: Double, for test: (Screen) -> Bool) -> Screen? {
        let end = now() + limit * pace
        while now() < end, !isCancelled() {
            let s = read()
            if test(s) { return s }
            pause(0.25)
        }
        return nil
    }
}
