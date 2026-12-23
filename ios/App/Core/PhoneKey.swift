import Foundation

/// Every key of the C5-00 and the E52 (docs/c5-00.md, "Keys").
public enum PhoneKey: String, CaseIterable, Hashable {
    case power, volumeUp, volumeDown, mute, camera
    case softLeft, softRight, home, calendar, email, clear, call, end, endPower
    case up, down, left, right, select
    case d1, d2, d3, d4, d5, d6, d7, d8, d9, star, d0, hash

    /// The name for the emulator, as in QMP send-key.
    public var qcode: String {
        switch self {
        case .power, .endPower: return "f8"
        case .volumeUp: return "pgup"
        case .volumeDown: return "pgdn"
        case .mute: return "f9"
        // e-mail and calendar were seen to open their applications on the E52; the camera key is the one that is left
        case .email: return "f5"
        case .calendar: return "f6"
        case .camera: return "f7"
        case .softLeft: return "f1"
        case .softRight: return "f2"
        case .call: return "f3"
        case .end: return "f4"
        case .home: return "home"
        case .clear: return "backspace"
        case .up: return "up"
        case .down: return "down"
        case .left: return "left"
        case .right: return "right"
        case .select: return "ret"
        case .star: return "kp_multiply"
        case .hash: return "kp_divide"
        default: return String(rawValue.dropFirst())
        }
    }

    /// Key of the spoken name in Localizable.strings.
    public var nameKey: String { "key." + rawValue }

    /// What is printed on the key: digits with their letters; nil when a picture is drawn.
    public var caption: (String, String)? {
        switch self {
        case .d1: return ("1", ".,")
        case .d2: return ("2", "abc")
        case .d3: return ("3", "def")
        case .d4: return ("4", "ghi")
        case .d5: return ("5", "jkl")
        case .d6: return ("6", "mno")
        case .d7: return ("7", "pqrs")
        case .d8: return ("8", "tuv")
        case .d9: return ("9", "wxyz")
        case .d0: return ("0", "")
        case .star: return ("*", "+")
        case .hash: return ("#", "")
        case .clear: return ("C", "")
        default: return nil
        }
    }

    /// SF Symbol for the other keys (all of them exist since iOS 13 or 14).
    public var symbol: String? {
        switch self {
        case .power: return "power"
        case .volumeUp: return "speaker.wave.3"
        case .volumeDown: return "speaker.wave.1"
        case .mute: return "mic.slash"
        case .camera: return "camera"
        case .softLeft, .softRight: return "minus"
        case .home: return "house"
        case .calendar: return "calendar"
        case .email: return "envelope"
        case .call: return "phone"
        case .end, .endPower: return "phone.down"
        case .up: return "chevron.up"
        case .down: return "chevron.down"
        case .left: return "chevron.left"
        case .right: return "chevron.right"
        case .select: return "circle"
        default: return nil
        }
    }
}
