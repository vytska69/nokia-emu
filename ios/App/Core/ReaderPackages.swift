import Foundation

/// Which of the files on the memory card is the screen reader and which its voice, by their names. Only a first guess: the user chooses.
public enum ReaderPackages {
    public static func isPackage(_ name: String) -> Bool { [".sis", ".sisx"].contains { name.lowercased().hasSuffix($0) } }

    /// The newest one, as the version is in the name.
    public static func reader(in names: [String]) -> String? { newest(names, ["mobilespeak", "speak", "talks"]) }
    public static func voice(in names: [String]) -> String? { newest(names.filter { $0 != reader(in: names) }, ["rosa", "voice", "balsas", "tts"]) }

    /// What Mobile Speak calls the voice in its settings; nil when that is not known.
    public static func voiceName(of package: String?) -> String? { package.flatMap { $0.lowercased().contains("rosa") ? "Rosasoft" : nil } }

    private static func newest(_ names: [String], _ words: [String]) -> String? {
        for word in words {
            let found = names.filter { isPackage($0) && plain($0).contains(word) }
            if let last = found.max(by: { $0.compare($1, options: [.numeric, .caseInsensitive]) == .orderedAscending }) { return last }
        }
        return nil
    }
    private static func plain(_ name: String) -> String { name.lowercased().filter { $0.isLetter || $0.isNumber } }
}
