import UIKit

/// A page of rows from standard table cells, so that VoiceOver, Dynamic Type and Bold Text work by themselves.
class FormViewController: UITableViewController {
    struct Section {
        var title: String?, footer: String?
        var rows: [Row]
        init(_ title: String? = nil, footer: String? = nil, _ rows: [Row]) { (self.title, self.footer, self.rows) = (title, footer, rows) }
    }

    enum Row {
        case text(String, String? = nil)
        case action(String, String? = nil, enabled: Bool = true, destructive: Bool = false, () -> Void)
        case link(String, String? = nil, () -> Void)
        case toggle(String, Bool, (Bool) -> Void)
        case choice(String, selected: Bool, () -> Void)
        case removable(String, String?, () -> Void)
    }

    private var sections: [Section] = []

    init() { super.init(style: .insetGrouped) }
    required init?(coder: NSCoder) { fatalError("not used") }

    func makeSections() -> [Section] { [] }
    var pageTitle: String { "" }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reload()
    }

    /// Keeps the VoiceOver cursor on its row, as the cells are used again in place.
    func reload() {
        title = pageTitle
        let old = sections
        sections = makeSections()
        if old.map(\.rows.count) == sections.map(\.rows.count), !old.isEmpty {
            tableView.visibleCells.forEach { cell in tableView.indexPath(for: cell).map { fill(cell, sections[$0.section].rows[$0.row]) } }
            for i in sections.indices where sections[i].footer != old[i].footer || sections[i].title != old[i].title { tableView.reloadSections([i], with: .none) }
        } else {
            tableView.reloadData()
        }
    }

    override func numberOfSections(in tableView: UITableView) -> Int { sections.count }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { sections[section].rows.count }
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? { sections[section].title }
    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? { sections[section].footer }

    override func tableView(_ tableView: UITableView, cellForRowAt path: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "row") ?? UITableViewCell(style: .subtitle, reuseIdentifier: "row")
        fill(cell, sections[path.section].rows[path.row])
        return cell
    }

    private func fill(_ cell: UITableViewCell, _ row: Row) {
        cell.accessoryType = .none
        cell.accessoryView = nil
        cell.selectionStyle = .default
        cell.accessibilityTraits = .button
        guard let title = cell.textLabel, let detail = cell.detailTextLabel else { return }
        title.numberOfLines = 0
        detail.numberOfLines = 0
        title.textColor = .label
        detail.text = nil
        title.font = .preferredFont(forTextStyle: .body)
        detail.font = .preferredFont(forTextStyle: .subheadline)
        title.adjustsFontForContentSizeCategory = true
        detail.adjustsFontForContentSizeCategory = true
        switch row {
        case .text(let text, let more):
            (title.text, detail.text) = (text, more)
            cell.selectionStyle = .none
            cell.accessibilityTraits = .staticText
        case .action(let text, let more, let enabled, let destructive, _):
            (title.text, detail.text) = (text, more)
            title.textColor = enabled ? (destructive ? .systemRed : .systemBlue) : .secondaryLabel
            if !enabled { cell.accessibilityTraits = [.button, .notEnabled] }
        case .link(let text, let more, _):
            (title.text, detail.text) = (text, more)
            cell.accessoryType = .disclosureIndicator
        case .toggle(let text, let on, let change):
            title.text = text
            let control = UISwitch()
            control.isOn = on
            control.addAction(UIAction { action in (action.sender as? UISwitch).map { change($0.isOn) } }, for: .valueChanged)
            cell.accessoryView = control
            cell.accessibilityTraits = control.accessibilityTraits       // "switch", not "button"
            cell.selectionStyle = .none
        case .choice(let text, let selected, _):
            title.text = text
            cell.accessoryType = selected ? .checkmark : .none
            cell.accessibilityTraits = selected ? [.button, .selected] : .button
        case .removable(let text, let more, _):
            (title.text, detail.text) = (text, more)
            cell.selectionStyle = .none
            cell.accessibilityTraits = .staticText
        }
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt path: IndexPath) {
        tableView.deselectRow(at: path, animated: true)
        switch sections[path.section].rows[path.row] {
        case .action(_, _, true, _, let run), .link(_, _, let run), .choice(_, _, let run): run()
        default: break
        }
    }

    override func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt path: IndexPath) -> UISwipeActionsConfiguration? {
        guard case .removable(_, _, let remove) = sections[path.section].rows[path.row] else { return UISwipeActionsConfiguration(actions: []) }
        return UISwipeActionsConfiguration(actions: [UIContextualAction(style: .destructive, title: L("delete")) { _, _, done in
            remove()
            done(true)
        }])
    }
}

extension UIViewController {
    func tell(_ title: String, _ message: String?, then: (() -> Void)? = nil) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: L("ok"), style: .default) { _ in then?() })
        present(alert, animated: true)
    }

    func ask(_ title: String, _ message: String?, _ action: String, destructive: Bool = false, _ run: @escaping () -> Void) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: L("cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: action, style: destructive ? .destructive : .default) { _ in run() })
        present(alert, animated: true)
    }
}
