// The part of tools/setup-phone.py in Swift: it runs ios/Setup against a phone that the Python part reaches over QMP.
import Foundation

final class Link: PhoneLink {
    private func ask(_ line: String) { FileHandle.standardOutput.write((line + "\n").data(using: .utf8)!) }
    private func read(_ count: Int) -> [UInt8] {
        var out: [UInt8] = []
        while out.count < count {
            let d = FileHandle.standardInput.readData(ofLength: count - out.count)
            if d.isEmpty { exit(3) }
            out += d
        }
        return out
    }
    func frame() -> Frame? {
        ask("frame")
        let size = read(8).withUnsafeBytes { ($0.loadUnaligned(fromByteOffset: 0, as: UInt32.self), $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self)) }
        let w = Int(size.0), h = Int(size.1), p = read(w * h * 3)
        return Frame(width: w, height: h, pixels: (0..<w * h).map { UInt32(p[3 * $0]) << 16 | UInt32(p[3 * $0 + 1]) << 8 | UInt32(p[3 * $0 + 2]) })
    }
    func key(_ qcode: String, down: Bool) { ask("key \(qcode) \(down ? "down" : "up")") }
    func secondsWithSound() -> Double { ask("sound"); return read(8).withUnsafeBytes { $0.loadUnaligned(as: Double.self) } }
    func restart() -> Bool { ask("restart"); return true }
    func say(_ s: String) { ask(s) }
}

let a = CommandLine.arguments
/// The flash image is large, so nothing of it stays but the letters.
func makeReader(_ path: String) -> FontScreenReader? {
    let image = [UInt8](FileManager.default.contents(atPath: path)!)
    var pages: [UInt8] = []
    pages.reserveCapacity(image.count)
    for i in 0..<image.count / 2112 { pages += image[i * 2112..<i * 2112 + 2048] }
    return FontScreenReader(flash: pages)
}
guard let reader = makeReader(a[1]) else { print("no fonts in the flash image"); exit(2) }
let link = Link()

func show() {
    for l in link.frame().map(reader.text) ?? [] { link.say("    \(l.isHighlighted ? "*" : " ")\(l.continues ? "+" : " ") \(l.frame.x),\(l.frame.y) \(l.text)") }
}

if !a[5].isEmpty {
    let hands = PhoneHands(link: link, reader: reader)
    for s in a[5].split(separator: " ").map(String.init) {
        if s.hasPrefix("k=") { hands.press(String(s.dropFirst(2))) }
        else if s.hasPrefix("K=") { hands.press(String(s.dropFirst(2)), hold: 1.5) }
        else if s.hasPrefix("w") { Thread.sleep(forTimeInterval: Double(s.dropFirst()) ?? 1) }
        else if s.hasPrefix("c=") {
            let chooser = PhoneSetup(hands: hands, plan: PhoneSetup.Plan()) { _ in }
            do { try chooser.choose([s.dropFirst(2).replacingOccurrences(of: "~", with: " ")]) } catch { link.say("not found: \(s)") }
        }
        else if ["menu", "card", "installdate", "today"].contains(s) || s.hasPrefix("i=") || s.hasPrefix("j=") {
            var plan = PhoneSetup.Plan()
            plan.reader = "x"
            plan.done = Set(a[7].split(separator: "|").map(String.init))
let setup = PhoneSetup(hands: hands, plan: plan) { link.say("step " + $0.lt) }
            setup.trace = { link.say("note " + $0) }
            do {
                switch s {
                case "menu": try setup.openMenu()
                case "card": try setup.openCard()
                case _ where s.hasPrefix("i="): try setup.install(String(s.dropFirst(2)), called: SetupMessage("Diegiama.", "Installing."))
                case _ where s.hasPrefix("j="): try setup.followInstaller(String(s.dropFirst(2)))
                case "today": try setup.setClock(to: Date())
                default: try setup.setClock(to: setup.installationDate)
                }
            } catch SetupError.stuck(let m, let screen) { link.say("stuck \(m.en) \(screen)") } catch {}
        }
        else if s == "still" { _ = hands.still() }
        else if s == "read" { link.say("-- screen"); show() }
        else if s.hasPrefix("s=") { link.say("save " + s.dropFirst(2)) }
    }
    exit(0)
}

let hands = PhoneHands(link: link, reader: reader)
hands.pace = Double(a[6]) ?? 1
var plan = PhoneSetup.Plan()
if !a[3].isEmpty { plan.voice = a[3] }
if !a[4].isEmpty { plan.reader = a[4] }
plan.done = Set(a[7].split(separator: "|").map(String.init))
let setup = PhoneSetup(hands: hands, plan: plan) { link.say("step " + $0.lt + " / " + $0.en) }
setup.trace = { link.say("note " + $0) }
do { try setup.run() } catch SetupError.stuck(let m, let screen) {
    link.say("stuck \(m.lt) / \(m.en) Ekrane: \(screen)")
    show()
    exit(1)
} catch { link.say("cancelled"); exit(1) }
