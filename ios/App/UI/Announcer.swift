import UIKit

/// Everything the app says through VoiceOver. Mobile Speak talks through the phone's sound, so what can wait does wait until the phone is quiet.
final class Announcer {
    /// Seconds since the phone was last heard.
    var quietTime: () -> Double = { .infinity }
    private var waiting: (text: String, until: Date)?
    private var timer: Timer?

    /// The key below the finger: at once, in place of what is being said.
    func key(_ name: String) { post(name, queued: false) }

    /// The answer to something the user did in the app.
    func status(_ text: String) { post(text, queued: true) }

    /// Text of the phone's screen. Only the newest is kept, for up to 6 s.
    func screen(_ text: String) {
        waiting = (text, Date() + 6)
        if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.sayWaiting() }
        }
        sayWaiting()
    }

    func forgetScreen() {
        waiting = nil
        timer?.invalidate()
        timer = nil
    }

    private func sayWaiting() {
        guard let (text, until) = waiting else { return forgetScreen() }
        let isQuiet = quietTime() > 0.4
        if isQuiet { post(text, queued: false) }
        if isQuiet || Date() > until { forgetScreen() }
    }

    private func post(_ text: String, queued: Bool) {
        guard UIAccessibility.isVoiceOverRunning, !text.isEmpty else { return }
        UIAccessibility.post(notification: .announcement, argument: NSAttributedString(string: text, attributes: [
            .accessibilitySpeechQueueAnnouncement: queued, .accessibilitySpeechLanguage: Settings.language.speech]))
    }
}

extension Settings.Language {
    var speech: String { self == .lt ? "lt-LT" : "en-US" }
}
