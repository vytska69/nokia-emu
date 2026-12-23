import Foundation

/// Decides what to say when the text on the phone's screen changes: the new selection when the rest stayed, otherwise everything.
public final class ScreenNarrator {
    public struct Row: Equatable {
        public let text: String, isHighlighted: Bool
        public init(text: String, isHighlighted: Bool) { (self.text, self.isHighlighted) = (text, isHighlighted) }
    }

    private let selected: (String) -> String
    private var said: [Row] = []
    private var rows: [Row] = []

    /// selected: puts the word for "selected" to a text.
    public init(selected: @escaping (String) -> String) { self.selected = selected }

    /// The whole screen, clock included.
    public var everything: String { join(rows) }

    public func update(_ new: [Row]) -> String? {
        rows = new
        let old = said, now = new.filter { !Self.isClock($0.text) }
        guard !now.isEmpty, now != old else { return nil }
        said = now
        let before = Set(old.map(\.text)), marked = now.filter(\.isHighlighted)
        let stayed = now.filter { !$0.isHighlighted && before.contains($0.text) }.count, plain = now.count - marked.count
        if !old.isEmpty, stayed * 3 >= plain * 2, plain > 0 {
            if !marked.isEmpty, marked != old.filter(\.isHighlighted) { return join(marked) }
            let fresh = now.filter { !before.contains($0.text) }
            return fresh.isEmpty ? nil : join(fresh)
        }
        return join(now)
    }

    private func join(_ rows: [Row]) -> String { rows.map { $0.isHighlighted ? selected($0.text) : $0.text }.joined(separator: ". ") }

    private static func isClock(_ s: String) -> Bool { s.range(of: "^\\d{1,2}[:.]\\d{2}( ?[ap]\\.?m\\.?)?$", options: [.regularExpression, .caseInsensitive]) != nil }
}
