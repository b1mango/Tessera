import AppKit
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
    let onShowInSpace: (AppRecord) -> Void

    func makeCoordinator() -> AppsTableCoordinator {
        AppsTableCoordinator(model: model)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let table = NSTableView()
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
            selectedID: selectedID)
    }
}

@MainActor
final class AppsTableCoordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    private let model: AppsModel
    private weak var table: NSTableView?
    private var rows: [AppRecord] = []
    private var lastVersion = -1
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
        listVersion: Int, columns: AppColumnSettings, sortColumn: AppColumn, ascending: Bool, selectedID: String?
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
            rows = model.visibleRecords
            table.reloadData()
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
        guard let tableColumn, let column = AppColumn(rawValue: tableColumn.identifier.rawValue),
            rows.indices.contains(row)
        else { return nil }
        let record = rows[row]
        let identifier = NSUserInterfaceItemIdentifier("cell.\(column.rawValue)")
        let cell =
            tableView.makeView(withIdentifier: identifier, owner: self) as? AppTableCell
            ?? AppTableCell(column: column, identifier: identifier)
        cell.configure(record: record, icon: column == .name ? model.icon(for: record) : nil)
        return cell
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
        model.selectedID = rows.indices.contains(row) ? rows[row].id : nil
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
            add(L10n.string("action.showInSpace"), #selector(showInSpace(_:)), record, to: menu)
            menu.addItem(.separator())
            add(L10n.string("action.copyPath"), #selector(copyPath(_:)), record, to: menu)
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

    @objc private func showInSpace(_ sender: NSMenuItem) {
        if let record = record(from: sender) { onShowInSpace?(record) }
    }

    @objc private func copyPath(_ sender: NSMenuItem) {
        if let record = record(from: sender) { FinderService.copyPath(record.path) }
    }

    @objc private func doubleClicked(_ sender: Any?) {
        guard let table, rows.indices.contains(table.clickedRow) else { return }
        onShowInSpace?(rows[table.clickedRow])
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
