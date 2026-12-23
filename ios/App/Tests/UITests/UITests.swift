import XCTest

/// The app with the stand-in for the emulator, in the simulator: no firmware is needed. VoiceOver itself cannot run there; what is
/// tested is what VoiceOver is told: elements, names and Apple's accessibility audit.
final class UITests: XCTestCase {
    private var app: XCUIApplication!

    /// Settings are given as arguments, which UserDefaults reads before its own values.
    private func launch(_ settings: [String: String] = [:]) {
        continueAfterFailure = true
        app = XCUIApplication()
        app.launchArguments = ["-uitest"] + settings.flatMap { ["-" + $0.key, $0.value] }
        app.launch()
    }

    private func open(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
        let row = app.cells.containing(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch, text = app.staticTexts[name].firstMatch
        for _ in 0..<8 where !(row.exists && row.isHittable) && !(text.exists && text.isHittable) { app.swipeUp() }
        if text.exists, text.isHittable { text.tap() } else if row.exists { row.tap() } else { XCTFail("no row \(name)", file: file, line: line) }
    }

    private func back() { app.navigationBars.buttons.firstMatch.tap() }

    private func openPhone(_ phone: Phone) {
        open(phone.name)
        XCTAssertTrue(app.navigationBars[phone.name].waitForExistence(timeout: 5), phone.name)
    }

    private func startPhone(_ phone: Phone) {
        openPhone(phone)
        open("Įjungti telefoną")
        XCTAssertTrue(app.otherElements["key.d5"].waitForExistence(timeout: 10) || app.buttons["key.d5"].exists, "no keys")
    }

    private func key(_ key: PhoneKey) -> XCUIElement { app.descendants(matching: .any).matching(identifier: "key." + key.rawValue).firstMatch }

    /// ignoring: what this page is allowed to have, with the reason where it is called.
    private func audit(_ page: String, _ types: XCUIAccessibilityAuditType = .all, ignoring: @escaping (XCUIAccessibilityAuditIssue) -> Bool = { _ in false }) {
        var found: [String] = []
        do {
            try app.performAccessibilityAudit(for: types) { issue in
                if ignoring(issue) { return true }
                found.append("\(issue.compactDescription) [\(issue.auditType.rawValue)] \(issue.element.map { "\($0.elementType.rawValue) '\($0.identifier)' '\($0.label)' \($0.frame)" } ?? "-")")
                return true
            }
        } catch { found.append("the audit did not run: \(error)") }
        for text in found { XCTFail("AUDIT \(page): \(text)") }
    }

    func testPages() {
        launch()
        XCTAssertTrue(app.navigationBars["Nokia telefonai"].waitForExistence(timeout: 10))
        audit("list")
        for page in ["Nustatymai", "Pagalba", "Licencijos ir pirminis kodas"] {
            open(page)
            XCTAssertTrue(app.navigationBars[page].waitForExistence(timeout: 5), page)
            audit(page)
            back()
        }
        openPhone(.c5)
        XCTAssertTrue(app.staticTexts["Paruošti telefoną"].exists)
        audit("phone")
        open("Paruošti telefoną")
        XCTAssertTrue(app.navigationBars["Paruošti telefoną"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Speak test.sis"].firstMatch.exists)
        audit("prepare")
    }

    func testEnglish() {
        launch(["language": "en"])
        XCTAssertTrue(app.navigationBars["Nokia phones"].waitForExistence(timeout: 10))
        open("Help")
        XCTAssertTrue(app.staticTexts["Getting started"].waitForExistence(timeout: 5) || app.staticTexts["GETTING STARTED"].exists)
    }

    private func checkKeys(_ phone: Phone, look: String) {
        launch(["look": look])
        startPhone(phone)
        let expected = phone.layout.keys, all = app.frame
        XCTAssertEqual(expected.count, phone == .c5 ? 25 : 30)
        var names = Set<String>()
        for each in expected {
            let element = key(each)
            guard element.exists else { XCTFail("\(phone.name): no key \(each.rawValue)"); continue }
            XCTAssertFalse(element.label.isEmpty || element.label.hasPrefix("key."), "\(phone.name): \(each.rawValue) has no name")
            XCTAssertTrue(names.insert(element.label).inserted, "\(phone.name): two keys are called \(element.label)")
            XCTAssertTrue(all.contains(element.frame) && element.frame.width > 10 && element.frame.height > 10, "\(phone.name): \(each.rawValue) at \(element.frame)")
        }
        let screen = app.descendants(matching: .any).matching(identifier: "screen").firstMatch
        XCTAssertEqual(screen.label, phone.name + " ekranas")
        for name in ["Išjungti ir įrašyti", "Pristabdyti", "Klaviatūros veikimas", "Nustatymai"] { XCTAssertTrue(app.buttons[name].exists, name) }
        for each in expected { key(each).tap() }        // none of them may end the app
        XCTAssertEqual(app.state, .runningForeground)
        // The phone is drawn as it is, with keys and letters of its own sizes; the large plain keys are there for those who need them.
        audit("\(phone.name) \(look)", look == "plain" ? .all : [.elementDetection, .sufficientElementDescription, .trait, .contrast], ignoring: { issue in
            // The picture of the phone's screen, which the app reads out by itself. And what is printed on the keys: it is not an element of
            // its own (the key has a name), and it cannot grow without end, because the key around it cannot. The audit names no element then.
            issue.element?.identifier == "screen" || (issue.element == nil && [.elementDetection, .dynamicType, .textClipped].contains(issue.auditType))
        })
    }

    func testKeysC5() { checkKeys(.c5, look: "phone") }
    func testKeysC5Plain() { checkKeys(.c5, look: "plain") }
    func testKeysE52() { checkKeys(.e52, look: "phone") }
    func testKeysE52Plain() { checkKeys(.e52, look: "plain") }

    /// The stand-in has no fonts in its memory, so the preparation stops and has to say why.
    func testPreparation() {
        launch()
        openPhone(.e52)
        open("Paruošti telefoną")
        open("Pradėti ruošimą")
        let alert = app.alerts["Ruošimas sustojo"]
        XCTAssertTrue(alert.waitForExistence(timeout: 30), "no message about the end")
        XCTAssertTrue(alert.staticTexts["Telefono atmintyje nerasta jo šriftų, todėl programa negali skaityti ekrano."].exists)
        alert.buttons["Tęsti pačiam"].tap()
        XCTAssertTrue(key(.d5).waitForExistence(timeout: 5))
        XCTAssertTrue(key(.d5).isHittable)
    }
}
