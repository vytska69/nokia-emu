import UIKit

/// The picture of the phone's screen. For VoiceOver it is one element whose value is the text on the screen, and which works as the
/// five-way key: swipe up and down, double-tap to select, three fingers left and right.
final class ScreenView: UIView {
    var onKey: ((PhoneKey) -> Void)?
    var onReadAgain: (() -> Void)?
    /// nil when the app does not read the screen.
    var text: String? { didSet { accessibilityValue = text.map { $0.isEmpty ? L("screen.noText") : $0 } } }

    private let picture = CALayer()
    private let lock = NSLock()
    private var pixels: [UInt32] = []           // under the lock, like the next two
    private var size = (width: 240, height: 320)
    private var isScheduled = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        picture.magnificationFilter = .nearest
        picture.minificationFilter = .linear
        picture.contentsGravity = .resizeAspect
        layer.addSublayer(picture)
        isAccessibilityElement = true
        accessibilityTraits = .adjustable
        accessibilityIdentifier = "screen"
        accessibilityIgnoresInvertColors = true
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        picture.frame = bounds
        CATransaction.commit()
    }

    /// On the engine's thread. Pictures that come faster than the main thread draws replace each other.
    func show(_ bgra: UnsafePointer<UInt32>, width: Int, height: Int, strideBytes: Int) {
        guard width > 0, height > 0, width <= 1024, height <= 1024 else { return }
        lock.lock()
        defer { lock.unlock() }
        if pixels.count != width * height { pixels = [UInt32](repeating: 0, count: width * height) }
        size = (width, height)
        pixels.withUnsafeMutableBytes { to in
            for y in 0..<height { memcpy(to.baseAddress! + y * width * 4, UnsafeRawPointer(bgra) + y * strideBytes, width * 4) }
        }
        guard !isScheduled else { return }
        isScheduled = true
        DispatchQueue.main.async { self.draw() }
    }

    /// The picture that is shown now.
    func withPicture(_ body: (UnsafePointer<UInt32>, _ width: Int, _ height: Int) -> Void) {
        lock.lock()
        let (pixels, size) = (self.pixels, self.size)
        lock.unlock()
        if !pixels.isEmpty { pixels.withUnsafeBufferPointer { body($0.baseAddress!, size.width, size.height) } }
    }

    private func draw() {
        lock.lock()
        let (width, height) = size
        let data = pixels.withUnsafeBytes { Data($0) }
        isScheduled = false
        lock.unlock()
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue).union(.byteOrder32Little)
        guard let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        picture.contents = image
        CATransaction.commit()
    }

    // MARK: VoiceOver

    override func accessibilityIncrement() { onKey?(.up) }
    override func accessibilityDecrement() { onKey?(.down) }
    override func accessibilityActivate() -> Bool {
        onKey?(.select)
        return true
    }
    override func accessibilityPerformEscape() -> Bool {
        onKey?(.softRight)
        return true
    }
    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        switch direction {
        case .left: onKey?(.right)
        case .right: onKey?(.left)
        default: return false
        }
        return true
    }
    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
        get {
            guard text != nil else { return nil }
            return [UIAccessibilityCustomAction(name: L("screen.readAgain")) { [weak self] _ in
                self?.onReadAgain?()
                return true
            }]
        }
        set {}
    }
}
