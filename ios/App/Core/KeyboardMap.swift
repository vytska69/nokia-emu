import Foundation

/// An external keyboard. Usage numbers are those of the USB HID usage table (page 7), which UIKit's UIKeyboardHIDUsage has as raw values.
public enum KeyboardMap {
    public static func key(usage: Int, shift: Bool, phone: Phone) -> PhoneKey? {
        if shift {
            if usage == 0x25 { return .star }           // Shift+8
            if usage == 0x20 { return .hash }           // Shift+3
        }
        guard let key = table[usage] else { return nil }
        if phone.layout.keys.contains(key) { return key }
        return phone == .c5 && (key == .end || key == .power) ? .endPower : nil
    }

    private static let table: [Int: PhoneKey] = {
        var t: [Int: PhoneKey] = [
            0x4f: .right, 0x50: .left, 0x51: .down, 0x52: .up, 0x28: .select, 0x58: .select,
            0x2a: .clear, 0x4c: .clear, 0x4a: .home, 0x4b: .volumeUp, 0x4e: .volumeDown,
            0x55: .star, 0x54: .hash, 0x2d: .star, 0x2e: .hash,                 // keypad * and /, then - and =
            // F1 to F9 as in the emulator
            0x3a: .softLeft, 0x3b: .softRight, 0x3c: .call, 0x3d: .end, 0x3e: .email, 0x3f: .calendar, 0x40: .camera, 0x41: .power, 0x42: .mute,
            // letters, for keyboards without those keys: Q W, A S, M, P, E, K, C, T, and + - on the left: X Z
            0x14: .softLeft, 0x1a: .softRight, 0x04: .call, 0x16: .end, 0x10: .home, 0x13: .power,
            0x08: .email, 0x0e: .calendar, 0x06: .camera, 0x17: .mute, 0x1b: .volumeUp, 0x1d: .volumeDown,
        ]
        let digits: [PhoneKey] = [.d1, .d2, .d3, .d4, .d5, .d6, .d7, .d8, .d9, .d0]
        for (i, key) in digits.enumerated() {
            t[0x1e + i] = key
            t[0x59 + i] = key
        }
        return t
    }()
}
