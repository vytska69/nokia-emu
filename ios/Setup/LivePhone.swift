import Foundation

/// The phone as an app has it: the picture is at hand, the sound comes by itself, and the phone may be paused at any moment, because
/// the app goes to the background. Then the setup waits, and its clock stands still.
public final class LivePhone: PhoneLink {
    private let picture: () -> Frame?, press: (String, Bool) -> Void, reset: () -> Void
    private let state = NSCondition()
    private var seconds = 0.0, peak = 0, counted = 0            // sound; under the lock, like the rest
    private var pausedAt: Double?, stood = 0.0, cancelled = false

    /// key: its QMP name and whether it goes down. restart: a reset of the phone.
    public init(picture: @escaping () -> Frame?, key: @escaping (String, Bool) -> Void, restart: @escaping () -> Void) {
        (self.picture, press, reset) = (picture, key, restart)
    }

    private static var uptime: Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }
    private func locked<T>(_ body: () -> T) -> T { state.lock(); defer { state.unlock() }; return body() }

    // MARK: for the app, from any thread

    public func setPaused(_ paused: Bool) {
        locked {
            if paused, pausedAt == nil { pausedAt = Self.uptime }
            if !paused, let since = pausedAt { stood += Self.uptime - since; pausedAt = nil }
            state.broadcast()
        }
    }

    public func cancel() { locked { cancelled = true; state.broadcast() } }
    public var isCancelled: Bool { locked { cancelled } }

    /// Every block of sound that the phone plays. Pieces of a hundredth of a second count when they are loud enough to hear.
    public func hear(_ pcm: UnsafePointer<Int16>, frames: Int, rate: Int, channels: Int) {
        guard frames > 0, rate >= 100, channels > 0 else { return }
        locked {
            for frame in 0..<frames {
                for channel in 0..<channels { peak = max(peak, abs(Int(pcm[frame * channels + channel]))) }
                counted += 1
                if counted >= rate / 100 {
                    if peak > 600 { seconds += 0.01 }
                    (counted, peak) = (0, 0)
                }
            }
        }
    }

    public var clock: Double { locked { (pausedAt ?? Self.uptime) - stood } }

    // MARK: PhoneLink

    public func frame() -> Frame? { picture() }
    public func key(_ qcode: String, down: Bool) {
        waitWhilePaused()
        press(qcode, down)
    }
    public func secondsWithSound() -> Double { locked { defer { seconds = 0 }; return seconds } }
    public func restart() -> Bool {
        waitWhilePaused()
        reset()
        return true
    }

    private func waitWhilePaused() { locked { while pausedAt != nil, !cancelled { state.wait() } } }
}
