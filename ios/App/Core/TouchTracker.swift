import Foundation

public enum KeypadMode: String, CaseIterable {
    case doubleTap                              // each key is an ordinary VoiceOver button
    case explore                                // direct touch: slide to find, lift to press, second finger to hold
    case press                                  // direct touch: a key goes down when touched and up when let go
}

/// What fingers on the keypad mean. Without VoiceOver the keypad always works in `press`.
public final class TouchTracker {
    public enum Event: Equatable {
        case found(PhoneKey)                    // the finger came to this key: say its name
        case down(PhoneKey, Int), up(PhoneKey, Int)
        case tap(PhoneKey)
    }

    public var mode = KeypadMode.press { didSet { if mode != oldValue { _ = cancelAll() } } }
    private var pressed: [Int: PhoneKey] = [:]  // touch -> key it holds down
    private var finger: Int?, under: PhoneKey?  // explore: the first finger and the key below it
    private var used = false                    // explore: the second finger has pressed, so lifting the first one does not

    public init() {}

    public func began(_ touch: Int, on key: PhoneKey?) -> [Event] {
        if mode == .explore {
            if finger == nil {
                (finger, under, used) = (touch, key, false)
                return key.map { [.found($0)] } ?? []
            }
            guard let key = under, pressed.isEmpty else { return [] }
            used = true
            pressed[touch] = key
            return [.down(key, touch)]
        }
        guard let key = key else { return [] }
        pressed[touch] = key
        return [.found(key), .down(key, touch)]
    }

    public func moved(_ touch: Int, to key: PhoneKey?) -> [Event] {
        guard mode == .explore, touch == finger, key != under, pressed.isEmpty else { return [] }
        under = key
        used = false
        return key.map { [.found($0)] } ?? []
    }

    public func ended(_ touch: Int, cancelled: Bool = false) -> [Event] {
        if let key = pressed.removeValue(forKey: touch) { return [.up(key, touch)] }
        guard mode == .explore, touch == finger else { return [] }
        var events = pressed.map { Event.up($0.value, $0.key) }
        pressed = [:]
        if let key = under, !used, !cancelled { events.append(.tap(key)) }
        (finger, under, used) = (nil, nil, false)
        return events
    }

    public func cancelAll() -> [Event] {
        let events = pressed.map { Event.up($0.value, $0.key) }
        (pressed, finger, under, used) = ([:], nil, nil, false)
        return events
    }
}
