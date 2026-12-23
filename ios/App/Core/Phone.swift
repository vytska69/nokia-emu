import Foundation

public enum Phone: String, CaseIterable, Codable {
    case c5 = "c5-00"
    case e52

    public var name: String { self == .c5 ? "Nokia C5-00" : "Nokia E52" }
    public var layout: KeypadLayout { self == .c5 ? .c5 : .e52 }

    /// The C5-00 has one key to end a call and to switch the phone on and off.
    public var powerKey: PhoneKey { self == .c5 ? .endPower : .power }
}
