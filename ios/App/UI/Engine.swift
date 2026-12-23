import Foundation

/// The emulator behind ios/Engine/nokia_engine.h, or the stand-in for previews. The callbacks come on threads of the engine; set them
/// before `start`.
protocol PhoneEngine: AnyObject {
    var onFrame: ((UnsafePointer<UInt32>, _ width: Int, _ height: Int, _ strideBytes: Int) -> Void)? { get set }
    var onAudio: ((UnsafePointer<Int16>, _ frames: Int, _ rate: Int, _ channels: Int) -> Void)? { get set }
    var onExit: ((_ status: Int, _ message: String) -> Void)? { get set }
    var isJITAvailable: Bool { get }
    var lastError: String { get }
    func start(_ arguments: [String]) -> Bool
    func key(_ qcode: String, down: Bool)
    func setBattery(percent: Int, charging: Bool)
    func pause(_ paused: Bool)                  // true: returns when flash and card are written
    func quit()                                 // the same
    func restart()
    var isFast: Bool { get }                    // after start: whether the phone runs at full speed
}

#if !NOKIA_FAKE_ENGINE
final class QemuEngine: PhoneEngine {
    static let shared = QemuEngine()            // the C callbacks cannot carry an object; there is one phone per process anyway

    var onFrame: ((UnsafePointer<UInt32>, Int, Int, Int) -> Void)?
    var onAudio: ((UnsafePointer<Int16>, Int, Int, Int) -> Void)?
    var onExit: ((Int, String) -> Void)?

    var isJITAvailable: Bool { nokia_jit_available() }
    var lastError: String { nokia_last_error().map { String(cString: $0) } ?? "" }

    func start(_ arguments: [String]) -> Bool {
        nokia_set_frame_callback({ pixels, width, height, stride, _ in
            guard let pixels = pixels else { return }
            QemuEngine.shared.onFrame?(pixels, Int(width), Int(height), Int(stride))
        }, nil)
        nokia_set_audio_callback({ pcm, frames, rate, channels, _ in
            guard let pcm = pcm else { return }
            QemuEngine.shared.onAudio?(pcm, Int(frames), Int(rate), Int(channels))
        }, nil)
        nokia_set_exit_callback({ status, message, _ in
            QemuEngine.shared.onExit?(Int(status), message.map { String(cString: $0) } ?? "")
        }, nil)
        var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        return nokia_start(Int32(arguments.count), &argv) == 0
    }

    func key(_ qcode: String, down: Bool) { nokia_key(qcode, down) }
    func setBattery(percent: Int, charging: Bool) { nokia_set_battery(Int32(percent), charging) }
    func pause(_ paused: Bool) { nokia_pause(paused) }
    func quit() { nokia_quit() }
    func restart() { nokia_restart() }
    var isFast: Bool { nokia_engine_name().map { String(cString: $0) == "jit" } ?? false }
}
#endif

/// Shows a list on the screen that the arrow keys move in, and beeps for every key: enough to try the app without a phone.
final class FakeEngine: PhoneEngine {
    var onFrame: ((UnsafePointer<UInt32>, Int, Int, Int) -> Void)?
    var onAudio: ((UnsafePointer<Int16>, Int, Int, Int) -> Void)?
    var onExit: ((Int, String) -> Void)?
    let isJITAvailable = false
    let lastError = ""
    private let queue = DispatchQueue(label: "fake engine")
    private var row = 0, held = Set<String>()

    func start(_ arguments: [String]) -> Bool {
        queue.async { self.draw() }
        return true
    }

    func key(_ qcode: String, down: Bool) {
        queue.async {
            if down { self.held.insert(qcode) } else { self.held.remove(qcode) }
            if down && qcode == "down" { self.row = (self.row + 1) % 8 }
            if down && qcode == "up" { self.row = (self.row + 7) % 8 }
            if down { self.beep() }
            self.draw()
        }
    }

    func setBattery(percent: Int, charging: Bool) {}
    func pause(_ paused: Bool) {}
    func quit() { onExit?(0, "") }
    func restart() {}
    let isFast = true

    private func draw() {
        var picture = [UInt32](repeating: 0xff10_2040, count: 240 * 320)
        for y in 0..<320 { for x in 0..<240 where y / 40 == row || (y > 310 && x < held.count * 40) { picture[y * 240 + x] = 0xff40_a0ff } }
        picture.withUnsafeBufferPointer { onFrame?($0.baseAddress!, 240, 320, 960) }
    }

    private func beep() {
        let pcm = (0..<4800).map { Int16(6000 * sin(Double($0) * 0.08)) }
        pcm.withUnsafeBufferPointer { onAudio?($0.baseAddress!, pcm.count, 48000, 1) }
    }
}
