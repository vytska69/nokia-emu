import Foundation

/// Turns touches, VoiceOver actions and keyboard presses into clean down/up pairs for the phone. A tap that is shorter than the
/// phone's keypad driver can see is stretched, and a quick second tap waits for its turn. Use it from one thread.
public final class KeySender {
    public struct Timing {
        public var hold = 0.1                   // the shortest press (assumed to be enough for the keypad driver)
        public var gap = 0.06                   // the shortest pause between two presses of a key
        public var long = 1.2                   // a long press made by an action
        public init() {}
        /// Without JIT the phone looks at its keys less often. As in PhoneHands.press; still shorter than a long press.
        public static var slowPhone: Timing {
            var t = Timing()
            (t.hold, t.gap) = (0.36, 0.1)
            return t
        }
    }

    /// Who holds a key. The key goes up when the last one lets go.
    public enum Holder: Hashable { case touch(Int), keyboard, latch, action }

    private struct Edge { let down: Bool, hold: Double }
    private struct State {
        var holders: Set<Holder> = []
        var edges: [Edge] = []
        var isDown = false, readyAt = 0.0, scheduled = false
    }

    public var timing = Timing()
    public var onLatchChange: ((PhoneKey, Bool) -> Void)?
    private var states: [PhoneKey: State] = [:]
    private var generation = 0
    private let now: () -> Double, after: (Double, @escaping () -> Void) -> Void, send: (PhoneKey, Bool) -> Void

    public init(now: @escaping () -> Double, after: @escaping (Double, @escaping () -> Void) -> Void, send: @escaping (PhoneKey, Bool) -> Void) {
        (self.now, self.after, self.send) = (now, after, send)
    }

    public func down(_ key: PhoneKey, by holder: Holder) { press(key, holder, hold: timing.hold) }

    public func up(_ key: PhoneKey, by holder: Holder) {
        guard var s = states[key], s.holders.remove(holder) != nil else { return }
        if s.holders.isEmpty { s.edges.append(Edge(down: false, hold: timing.gap)) }
        states[key] = s
        run(key)
    }

    public func tap(_ key: PhoneKey) {
        down(key, by: .action)
        up(key, by: .action)
    }

    public func longPress(_ key: PhoneKey) {
        press(key, .action, hold: timing.long)
        up(key, by: .action)
    }

    public func isLatched(_ key: PhoneKey) -> Bool { states[key]?.holders.contains(.latch) ?? false }

    public func setLatch(_ key: PhoneKey, _ on: Bool) {
        guard isLatched(key) != on else { return }
        if on { down(key, by: .latch) } else { up(key, by: .latch) }
        onLatchChange?(key, on)
    }

    /// Lets go of everything at once (the app goes to the background, a sheet opens).
    public func releaseAll() {
        generation += 1
        let old = states
        states = [:]
        for (key, s) in old {
            if s.isDown { send(key, false) }
            if s.holders.contains(.latch) { onLatchChange?(key, false) }
        }
    }

    private func press(_ key: PhoneKey, _ holder: Holder, hold: Double) {
        var s = states[key] ?? State()
        if s.holders.isEmpty { s.edges.append(Edge(down: true, hold: hold)) }
        s.holders.insert(holder)
        states[key] = s
        run(key)
    }

    private func run(_ key: PhoneKey) {
        while var s = states[key], !s.scheduled, let edge = s.edges.first {
            let wait = s.readyAt - now()
            if wait > 0 {
                s.scheduled = true
                states[key] = s
                let g = generation
                after(wait) { [weak self] in
                    guard let self = self, self.generation == g else { return }
                    self.states[key]?.scheduled = false
                    self.run(key)
                }
                return
            }
            s.edges.removeFirst()
            s.isDown = edge.down
            s.readyAt = now() + edge.hold
            states[key] = s
            send(key, edge.down)
        }
    }
}
