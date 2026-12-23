import Foundation

/// The user's choices. Every change is announced with `Settings.changed`.
enum Settings {
    static let changed = Notification.Name("SettingsChanged")

    enum Language: String, CaseIterable { case lt, en }
    enum Look: String, CaseIterable { case phone, plain }
    enum KeyNames: String, CaseIterable { case automatic, always, never }

    private static var store: UserDefaults { .standard }
    private static func set(_ value: Any, _ key: String) {
        store.set(value, forKey: key)
        NotificationCenter.default.post(name: changed, object: nil)
    }
    private static func bool(_ key: String, _ standard: Bool) -> Bool { store.object(forKey: key) as? Bool ?? standard }
    private static func choice<T: RawRepresentable>(_ key: String, _ standard: T) -> T where T.RawValue == String { store.string(forKey: key).flatMap(T.init) ?? standard }

    /// Lithuanian, whatever language the iPhone speaks: iOS would otherwise pick English on a device without Lithuanian in its list.
    static var language: Language {
        get { choice("language", .lt) }
        set { set(newValue.rawValue, "language") }
    }
    static var keypadMode: KeypadMode {
        get { choice("keypadMode", .doubleTap) }
        set { set(newValue.rawValue, "keypadMode") }
    }
    static var look: Look {
        get { choice("look", .phone) }
        set { set(newValue.rawValue, "look") }
    }
    static var keyNames: KeyNames {
        get { choice("keyNames", .automatic) }
        set { set(newValue.rawValue, "keyNames") }
    }
    static var haptics: Bool {
        get { bool("haptics", true) }
        set { set(newValue, "haptics") }
    }
    static var useDeviceBattery: Bool {
        get { bool("useDeviceBattery", true) }
        set { set(newValue, "useDeviceBattery") }
    }
    /// Off once Mobile Speak talks in this phone.
    static func readsScreen(_ phone: Phone) -> Bool { bool("readsScreen." + phone.rawValue, true) }
    static func setReadsScreen(_ on: Bool, _ phone: Phone) { set(on, "readsScreen." + phone.rawValue) }
}

/// A text of the app in the chosen language; English where Lithuanian lacks it. Each %@ becomes the next argument.
func L(_ key: String, _ arguments: String...) -> String {
    for language in [Settings.language.rawValue, "en"] {
        guard let path = Bundle.main.path(forResource: language, ofType: "lproj"), let bundle = Bundle(path: path) else { continue }
        let text = bundle.localizedString(forKey: key, value: "\u{0}", table: nil)
        if text != "\u{0}" { return zip(text.components(separatedBy: "%@"), arguments + [""]).map { $0 + $1 }.joined() }
    }
    return key
}

extension PhoneKey {
    var name: String { L(nameKey) }
}
