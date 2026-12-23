import AVFoundation

/// Plays the phone's sound beside VoiceOver: it mixes with other sound and asks nobody to be quieter.
final class AudioOutput {
    private final class Ring {
        let pointer: OpaquePointer, rate: Int
        init?(rate: Int) {
            guard let p = nokia_ring_new(Int32(rate)) else { return nil }
            (pointer, self.rate) = (p, rate)
        }
        deinit { nokia_ring_free(pointer) }
    }

    private var engine = AVAudioEngine()
    private var source: AVAudioSourceNode?
    private var ring: Ring?                     // the writer's; changed under the lock
    private let lock = NSLock()
    private var wanted = false
    private var observers: [NSObjectProtocol] = []

    init() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { [weak self] note in
            if let self = self, note.object as? AVAudioEngine === self.engine { self.restart() }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            (self.engine, self.source) = (AVAudioEngine(), nil)     // the old one stays silent after this
            self.restart()
        })
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            if note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.ended.rawValue { self?.restart() }
        })
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    /// Seconds since the phone was last heard.
    var quietTime: Double {
        lock.lock()
        defer { lock.unlock() }
        return ring.map { Double(nokia_ring_quiet_frames($0.pointer)) / Double($0.rate) } ?? .infinity
    }

    /// On the engine's thread.
    func write(_ pcm: UnsafePointer<Int16>, frames: Int, rate: Int, channels: Int) {
        lock.lock()
        var ring = self.ring
        if ring?.rate != rate {
            ring = Ring(rate: rate)
            self.ring = ring
            DispatchQueue.main.async { self.restart() }
        }
        lock.unlock()
        if let ring = ring { nokia_ring_write(ring.pointer, pcm, Int32(frames), Int32(channels)) }
    }

    func start() {
        wanted = true
        restart()
    }

    func stop() {
        wanted = false
        engine.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func restart() {
        guard wanted else { return }
        engine.stop()
        if let old = source { engine.detach(old) }
        source = nil
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try? session.setPreferredSampleRate(48000)
            try? session.setPreferredIOBufferDuration(0.005)
            try session.setActive(true)
            lock.lock()
            let ring = self.ring
            lock.unlock()
            // nothing was played yet: the first sound comes here again
            guard let ring = ring, let format = AVAudioFormat(standardFormatWithSampleRate: Double(ring.rate), channels: 2) else { return }
            let node = AVAudioSourceNode(format: format) { _, _, count, list in
                let buffers = UnsafeMutableAudioBufferListPointer(list)
                guard buffers.count == 2, let left = buffers[0].mData, let right = buffers[1].mData else { return noErr }
                nokia_ring_read(ring.pointer, left.assumingMemoryBound(to: Float.self), right.assumingMemoryBound(to: Float.self), Int32(count))
                return noErr
            }
            engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: format)
            source = node
            try engine.start()
        } catch {
            NSLog("sound: %@", "\(error)")
        }
    }
}
