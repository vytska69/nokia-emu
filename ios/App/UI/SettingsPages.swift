import UIKit

final class SettingsViewController: FormViewController {
    private let phone: Phone?                   // the phone that is running, when the page is opened from it

    init(phone: Phone?) {
        self.phone = phone
        super.init()
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override var pageTitle: String { L("settings") }

    override func viewDidLoad() {
        super.viewDidLoad()
        if phone != nil {
            navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in self?.dismiss(animated: true) })
        }
    }

    override func accessibilityPerformEscape() -> Bool {
        guard phone != nil else { return super.accessibilityPerformEscape() }
        dismiss(animated: true)
        return true
    }

    override func makeSections() -> [Section] {
        func again(_ change: @escaping () -> Void) -> () -> Void { { [weak self] in change(); self?.reload() } }
        let phones = phone.map { [$0] } ?? Phone.allCases
        return [
            Section(L("mode"), footer: L("mode.\(Settings.keypadMode.rawValue).text"), KeypadMode.allCases.map { mode in
                .choice(L("mode." + mode.rawValue), selected: Settings.keypadMode == mode, again { Settings.keypadMode = mode })
            }),
            Section(L("look"), footer: L("look.footer"), Settings.Look.allCases.map { look in
                .choice(L("look." + look.rawValue), selected: Settings.look == look, again { Settings.look = look })
            }),
            Section(L("names"), footer: L("names.footer"), Settings.KeyNames.allCases.map { names in
                .choice(L("names." + names.rawValue), selected: Settings.keyNames == names, again { Settings.keyNames = names })
            }),
            Section(L("reading"), footer: L("reading.footer"), phones.map { phone in
                .toggle(L("reading.toggle", phone.name), Settings.readsScreen(phone)) { Settings.setReadsScreen($0, phone) }
            }),
            Section(nil, footer: L("battery.footer"), [
                .toggle(L("battery"), Settings.useDeviceBattery) { Settings.useDeviceBattery = $0 },
                .toggle(L("haptics"), Settings.haptics) { Settings.haptics = $0 },
            ]),
            // each language by its own name
            Section(L("language"), [
                .choice("Lietuvių", selected: Settings.language == .lt, again { Settings.language = .lt }),
                .choice("English", selected: Settings.language == .en, again { Settings.language = .en }),
            ]),
        ]
    }
}

final class HelpViewController: FormViewController {
    override var pageTitle: String { L("help") }

    override func makeSections() -> [Section] {
        ["start", "screen", "keypad", "speak", "keyboard", "save"].map { Section(L("help.\($0)"), [.text(L("help.\($0).text"))]) }
    }
}
