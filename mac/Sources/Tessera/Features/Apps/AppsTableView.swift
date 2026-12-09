import AppKit
@preconcurrency import QuickLookUI
import SwiftUI

/// Native `NSTableView` for the applications inventory: smooth scrolling,
/// resizable and reorderable columns, header sorting, header context menu for
/// column visibility, and a row context menu.
struct AppsTableView: NSViewRepresentable {
    let model: AppsModel
    // Plain values read by the parent body, so SwiftUI updates this view when
    // they change.
    let listVersion: Int
    let columns: AppColumnSettings
    let sortColumn: AppColumn
    let ascending: Bool
    let selectedID: String?
    let checkedPaths: Set<String>
    let onShowInSpace: (AppRecord) -> Void

    /// Fixed, non-hideable first column holding the batch checkboxes.
    static let checkColumnID = NSUserInterfaceItemIdentifier("check")

    func makeCoordinator() -> AppsTableCoordinator {
        AppsTableCoordinator(model: model)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let table = AppsNSTableView()
        table.onQuickLook = { [weak coordinator = context.coordinator] in coordinator?.quickLookSelection() }
        table.style = .fullWidth
        table.usesAlternatingRowBackgroundColors = true
        table.rowHeight = 24
        table.intercellSpacing = NSSize(width: 10, height: 0)
        table.allowsColumnReordering = true
        table.allowsColumnResizing = true
        table.allowsMultipleSelection = false
        table.allowsEmptySelection = true
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.gridStyleMask = []
        table.focusRingType = .none

        let check = NSTableColumn(identifier: Self.checkColumnID)
        check.title = ""
        check.headerToolTip = L10n.string("apps.check.header")
        check.width = 22
        check.minWidth = 22
        check.maxWidth = 22
        check.resizingMask = []
        table.addTableColumn(check)

        for column in AppColumn.allCases {
            let tableColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(column.rawValue))
            tableColumn.title = column.title
            tableColumn.width = column.defaultWidth
            tableColumn.minWidth = column.minWidth
            tableColumn.maxWidth = 1200
            tableColumn.resizingMask = .userResizingMask
            tableColumn.sortDescriptorPrototype = NSSortDescriptor(
                key: column.rawValue, ascending: !column.prefersDescending)
            tableColumn.headerCell.alignment = column.isNumeric ? .right : .left
            tableColumn.isHidden = !columns.isVisible(column)
            table.addTableColumn(tableColumn)
        }
        // Restores user widths and order; visibility comes from AppColumnSettings.
        table.autosaveName = "TesseraAppsTable"
        table.autosaveTableColumns = true
        // Autosave may restore an order saved before the checkbox column existed.
        let checkIndex = table.column(withIdentifier: Self.checkColumnID)
        if checkIndex > 0 { table.moveColumn(checkIndex, toColumn: 0) }

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false

        context.coordinator.attach(table)
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onShowInSpace = onShowInSpace
        coordinator.update(
            listVersion: listVersion, columns: columns, sortColumn: sortColumn, ascending: ascending,
            selectedID: selectedID, checkedPaths: checkedPaths)
    }
}

@MainActor
final class AppsTableCoordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    private let model: AppsModel
    private weak var table: NSTableView?
    private var rows: [AppRecord] = []
    private var lastVersion = -1
    private var lastChecked: Set<String> = []
    private var isApplyingState = false
    private let headerMenu = NSMenu()
    private let rowMenu = NSMenu()
    var onShowInSpace: ((AppRecord) -> Void)?

    init(model: AppsModel) {
        self.model = model
    }

    func attach(_ table: NSTableView) {
        self.table = table
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(doubleClicked(_:))
        headerMenu.delegate = self
        rowMenu.delegate = self
        table.headerView?.menu = headerMenu
        table.menu = rowMenu
    }

    func update(
        listVersion: Int, columns: AppColumnSettings, sortColumn: AppColumn, ascending: Bool, selectedID: String?,
        checkedPaths: Set<String>
    ) {
        guard let table else { return }
        isApplyingState = true
        defer { isApplyingState = false }

        for tableColumn in table.tableColumns {
            guard let column = AppColumn(rawValue: tableColumn.identifier.rawValue) else { continue }
            let hidden = !columns.isVisible(column)
            if tableColumn.isHidden != hidden { tableColumn.isHidden = hidden }
        }

        let descriptor = NSSortDescriptor(key: sortColumn.rawValue, ascending: ascending)
        if table.sortDescriptors.first != descriptor {
            table.sortDescriptors = [descriptor]
        }

        if listVersion != lastVersion {
            lastVersion = listVersion
            lastChecked = checkedPaths
            rows = model.visibleRecords
            table.reloadData()
        } else if checkedPaths != lastChecked {
            lastChecked = checkedPaths
            refreshCheckboxes(in: table)
        }

        let wanted = selectedID.flatMap { id in rows.firstIndex { $0.id == id } }
        if let wanted {
            if table.selectedRow != wanted {
                table.selectRowIndexes(IndexSet(integer: wanted), byExtendingSelection: false)
                table.scrollRowToVisible(wanted)
            }
        } else if table.selectedRow >= 0 {
            table.deselectAll(nil)
        }
    }

    // MARK: Data source and delegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        rows.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, rows.indices.contains(row) else { return nil }
        let record = rows[row]
        if tableColumn.identifier == AppsTableView.checkColumnID {
            let cell =
                tableView.makeView(withIdentifier: AppCheckCell.reuseID, owner: self) as? AppCheckCell
                ?? AppCheckCell()
            cell.onToggle = { [weak self] path, checked in self?.setChecked(path: path, checked) }
            configure(cell, record: record)
            return cell
        }
        guard let column = AppColumn(rawValue: tableColumn.identifier.rawValue) else { return nil }
        let identifier = NSUserInterfaceItemIdentifier("cell.\(column.rawValue)")
        let cell =
            tableView.makeView(withIdentifier: identifier, owner: self) as? AppTableCell
            ?? AppTableCell(column: column, identifier: identifier)
        cell.configure(record: record, icon: column == .name ? model.icon(for: record) : nil)
        return cell
    }

    private func configure(_ cell: AppCheckCell, record: AppRecord) {
        let enabled = model.canCheck(record)
        cell.configure(
            path: record.path, checked: model.isChecked(record), enabled: enabled,
            toolTip: enabled
                ? L10n.format("apps.check.tooltip", record.name)
                : L10n.string("apps.check.protected"))
    }

    /// Updates checkbox states in place; row selection is untouched.
    private func refreshCheckboxes(in table: NSTableView) {
        let column = table.column(withIdentifier: AppsTableView.checkColumnID)
        guard column >= 0 else { return }
        let visible = table.rows(in: table.visibleRect)
        guard visible.length > 0 else { return }
        for row in visible.location..<(visible.location + visible.length) where rows.indices.contains(row) {
            if let cell = table.view(atColumn: column, row: row, makeIfNecessary: false) as? AppCheckCell {
                configure(cell, record: rows[row])
            }
        }
    }

    private func setChecked(path: String, _ checked: Bool) {
        guard let record = rows.first(where: { $0.path == path }) else { return }
        model.setChecked(record, checked)
    }

    /// The checkbox column always stays first.
    func tableView(_ tableView: NSTableView, shouldReorderColumn columnIndex: Int, toColumn newColumnIndex: Int) -> Bool {
        let checkIndex = tableView.column(withIdentifier: AppsTableView.checkColumnID)
        return columnIndex != checkIndex && newColumnIndex != checkIndex
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard !isApplyingState, let first = tableView.sortDescriptors.first, let key = first.key,
            let column = AppColumn(rawValue: key)
        else { return }
        model.setSort(column, ascending: first.ascending)
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isApplyingState, let table else { return }
        let row = table.selectedRow
        let record = rows.indices.contains(row) ? rows[row] : nil
        model.selectedID = record?.id
        QuickLookService.shared.updateIfVisible(path: record?.path)
    }

    func quickLookSelection() {
        guard let table else { return }
        let row = table.selectedRow
        guard rows.indices.contains(row) else { return }
        QuickLookService.shared.toggle(path: rows[row].path)
    }

    // MARK: Menus

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if menu === headerMenu {
            for column in AppColumn.allCases {
                let item = NSMenuItem(title: column.title, action: #selector(toggleColumn(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = column.rawValue
                item.state = model.columns.isVisible(column) ? .on : .off
                item.isEnabled = column.isHideable
                menu.addItem(item)
            }
            menu.addItem(.separator())
            let reset = NSMenuItem(
                title: L10n.string("apps.columns.reset"), action: #selector(resetColumns(_:)), keyEquivalent: "")
            reset.target = self
            menu.addItem(reset)
        } else if menu === rowMenu, let record = clickedRecord() {
            add(L10n.string("action.revealInFinder"), #selector(revealInFinder(_:)), record, to: menu)
            add(L10n.string("action.quickLook"), #selector(quickLook(_:)), record, to: menu)
            add(L10n.string("action.showInSpace"), #selector(showInSpace(_:)), record, to: menu)
            menu.addItem(.separator())
            add(L10n.string("action.copyPath"), #selector(copyPath(_:)), record, to: menu)
            if model.canCheck(record) {
                menu.addItem(.separator())
                add(L10n.string("apps.action.uninstall"), #selector(uninstallApp(_:)), record, to: menu)
                add(
                    L10n.string(model.isChecked(record) ? "apps.check.menu.off" : "apps.check.menu.on"),
                    #selector(toggleCheck(_:)), record, to: menu)
            }
        }
    }

    private func add(_ title: String, _ action: Selector, _ record: AppRecord, to menu: NSMenu) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = record.path
        menu.addItem(item)
    }

    private func clickedRecord() -> AppRecord? {
        guard let table else { return nil }
        let row = table.clickedRow >= 0 ? table.clickedRow : table.selectedRow
        return rows.indices.contains(row) ? rows[row] : nil
    }

    private func record(from sender: NSMenuItem) -> AppRecord? {
        guard let path = sender.representedObject as? String else { return nil }
        return rows.first { $0.path == path }
    }

    @objc private func toggleColumn(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let column = AppColumn(rawValue: raw) else { return }
        model.setColumn(column, visible: !model.columns.isVisible(column))
    }

    @objc private func resetColumns(_ sender: NSMenuItem) {
        model.resetColumns()
    }

    @objc private func revealInFinder(_ sender: NSMenuItem) {
        if let record = record(from: sender) { FinderService.reveal(record.path) }
    }

    @objc private func quickLook(_ sender: NSMenuItem) {
        if let table { table.window?.makeFirstResponder(table) }
        if let record = record(from: sender) { QuickLookService.shared.preview(path: record.path) }
    }

    @objc private func showInSpace(_ sender: NSMenuItem) {
        if let record = record(from: sender) { onShowInSpace?(record) }
    }

    @objc private func copyPath(_ sender: NSMenuItem) {
        if let record = record(from: sender) { FinderService.copyPath(record.path) }
    }

    @objc private func toggleCheck(_ sender: NSMenuItem) {
        if let record = record(from: sender) { model.toggleChecked(record) }
    }

    @objc private func uninstallApp(_ sender: NSMenuItem) {
        if let record = record(from: sender) { model.beginUninstall(for: record) }
    }

    @objc private func doubleClicked(_ sender: Any?) {
        guard let table, rows.indices.contains(table.clickedRow) else { return }
        onShowInSpace?(rows[table.clickedRow])
    }
}

/// `NSTableView` subclass that handles Spacebar Quick Look for the selected row
/// and participates in AppKit's `QLPreviewPanelController` responder chain
/// without intercepting typing in the toolbar search field.
final class AppsNSTableView: NSTableView {
    var onQuickLook: (() -> Void)?

    override var acceptsFirstResponder: Bool { !ModalKeyboardGate.isSettingsPresented }

    override func keyDown(with event: NSEvent) {
        if ModalKeyboardGate.isSettingsPresented {
            if event.keyCode == 53 { super.keyDown(with: event) }
            return
        }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option])
        if event.keyCode == 49 && modifiers.isEmpty {
            onQuickLook?()
            return
        }
        super.keyDown(with: event)
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        true
    }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        guard let panel else { return }
        MainActor.assumeIsolated {
            QuickLookService.shared.beginControl(of: panel)
        }
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        guard let panel else { return }
        MainActor.assumeIsolated {
            QuickLookService.shared.endControl(of: panel)
        }
    }
}

/// Checkbox cell of the first column. Clicking the box toggles the check
/// without changing the row selection.
final class AppCheckCell: NSTableCellView {
    static let reuseID = NSUserInterfaceItemIdentifier("cell.check")

    private let checkbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private var path = ""
    var onToggle: ((String, Bool) -> Void)?

    init() {
        super.init(frame: .zero)
        identifier = Self.reuseID
        checkbox.translatesAutoresizingMaskIntoConstraints = false
        checkbox.controlSize = .small
        checkbox.target = self
        checkbox.action = #selector(toggled(_:))
        checkbox.setAccessibilityLabel(L10n.string("apps.check.header"))
        addSubview(checkbox)
        NSLayoutConstraint.activate([
            checkbox.centerXAnchor.constraint(equalTo: centerXAnchor),
            checkbox.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func configure(path: String, checked: Bool, enabled: Bool, toolTip: String) {
        self.path = path
        checkbox.state = checked && enabled ? .on : .off
        checkbox.isEnabled = enabled
        checkbox.toolTip = toolTip
        self.toolTip = toolTip
    }

    @objc private func toggled(_ sender: NSButton) {
        onToggle?(path, sender.state == .on)
    }
}

/// One table cell; the name column adds the app icon.
final class AppTableCell: NSTableCellView {
    private let column: AppColumn
    private let label = NSTextField(labelWithString: "")
    private let icon = NSImageView()

    init(column: AppColumn, identifier: NSUserInterfaceItemIdentifier) {
        self.column = column
        super.init(frame: .zero)
        self.identifier = identifier

        label.translatesAutoresizingMaskIntoConstraints = false
        label.cell?.usesSingleLineMode = true
        label.alignment = column.isNumeric ? .right : .left
        label.lineBreakMode = column == .installPath || column == .bundleID ? .byTruncatingMiddle : .byTruncatingTail
        label.font = Self.font(for: column)
        label.textColor = Self.secondaryColumns.contains(column) ? .secondaryLabelColor : .labelColor
        addSubview(label)
        textField = label

        var constraints = [
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
        ]
        if column == .name {
            icon.translatesAutoresizingMaskIntoConstraints = false
            icon.imageScaling = .scaleProportionallyUpOrDown
            addSubview(icon)
            imageView = icon
            constraints += [
                icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
                icon.centerYAnchor.constraint(equalTo: centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 18),
                icon.heightAnchor.constraint(equalToConstant: 18),
                label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            ]
        } else {
            constraints.append(label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2))
        }
        NSLayoutConstraint.activate(constraints)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func configure(record: AppRecord, icon image: NSImage?) {
        label.stringValue = column.text(for: record)
        switch column {
        case .certificate:
            toolTip = record.certificate.isEmpty ? record.signingKind.title : record.certificate
            label.textColor =
                record.signingKind == .unsigned || record.signingKind == .adHoc
                ? .systemOrange : .labelColor
        case .installPath, .name:
            toolTip = record.path
        default:
            toolTip = nil
        }
        if column == .name { icon.image = image }
    }

    private static let secondaryColumns: Set<AppColumn> = [
        .installPath, .bundleID, .teamID, .installDate, .modifiedDate, .lastUsed, .minOS,
    ]

    private static func font(for column: AppColumn) -> NSFont {
        switch column {
        case .installPath, .bundleID, .teamID:
            NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        case .size, .version, .installDate, .modifiedDate, .lastUsed, .minOS:
            NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        case .name:
            NSFont.systemFont(ofSize: 12, weight: .medium)
        default:
            NSFont.systemFont(ofSize: 12)
        }
    }
}
