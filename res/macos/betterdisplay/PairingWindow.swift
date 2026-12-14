import AppKit

struct RecentController: Codable {
    let id: String
    let connectedAt: Date? // Agent.5 stored only the ID.
    private static var file: URL { directory.appendingPathComponent("recent-controller.json") }

    static func load() throws -> Self? {
        do { return try JSONDecoder().decode(Self.self, from: Data(contentsOf: file)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    static func record(_ value: String) throws {
        let recent = Self(id: ControllerProfile.validID(value) ? value : "", connectedAt: Date())
        try JSONEncoder().encode(recent).write(to: file, options: .atomic)
    }
}

private enum Column: String, CaseIterable {
    case name = "主控名称", controller = "RustDesk ID", virtual = "专用虚拟屏", physical = "首选物理屏"
    case autoSwitch = "兼容客户端"
    var isScreen: Bool { self == .virtual || self == .physical }
}

// Standard cell-based table editing normally takes a second click on the selected row.
private final class ProfileTable: NSTableView {
    override func frameOfCell(atColumn column: Int, row: Int) -> NSRect {
        let frame = super.frameOfCell(atColumn: column, row: row)
        guard tableColumns.indices.contains(column),
              let cell = tableColumns[column].dataCell as? NSTextFieldCell else { return frame }
        let height = min(frame.height, cell.cellSize.height)
        return NSRect(x: frame.minX, y: frame.midY - height / 2, width: frame.width, height: height)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let col = column(at: point), row = row(at: point)
        if row >= 0, col >= 0, tableColumns[col].dataCell is NSTextFieldCell {
            guard window?.makeFirstResponder(self) == true else { return }
            selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            editColumn(col, row: row, with: nil, select: true)
        } else { super.mouseDown(with: event) }
    }
}

final class PairingWindow: NSWindow, NSWindowDelegate, NSTableViewDelegate, NSTableViewDataSource, NSSearchFieldDelegate {
    private let virtual: [DisplayChoice]
    private let physical: [DisplayChoice]
    private var profiles: [ControllerProfile]
    private var filteredRows: [ControllerProfile] = []
    private let table = ProfileTable()
    private let search = NSSearchField()
    private let removeButton = NSButton()
    private let status = NSTextField(wrappingLabelWithString: "")
    private static let dynamicHint = "动态屏无需配对。首选物理屏仅用于选屏，断屏开关适用于全部物理屏。"

    init(virtual: [DisplayChoice]?, physical: [DisplayChoice]?) throws {
        self.virtual = virtual ?? []
        self.physical = physical ?? []
        let settings = try Settings.forEditing() ?? Settings()
        profiles = settings.profiles + settings.drafts
        super.init(contentRect: NSRect(x: 0, y: 0, width: 810, height: 355),
                   styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        title = "配对与显示器设置"
        isReleasedWhenClosed = false
        contentMinSize = NSSize(width: 620, height: 255)
        delegate = self

        let recentButton = NSPopUpButton(frame: .zero, pullsDown: true)
        recentButton.addItem(withTitle: "添加最近…")
        recentButton.setAccessibilityLabel("添加最近…")
        recentButton.addItem(withTitle: "(最近没有连接)")
        recentButton.menu?.autoenablesItems = false
        recentButton.lastItem?.isEnabled = false
        NotificationCenter.default.addObserver(self, selector: #selector(prepareRecentMenu(_:)),
                                               name: NSPopUpButton.willPopUpNotification, object: recentButton)

        search.placeholderString = "搜索名称、ID 或显示器"
        search.setAccessibilityLabel("搜索主控")
        search.delegate = self
        search.sendsSearchStringImmediately = true
        let add = NSButton(title: "添加", target: self, action: #selector(addRow))
        removeButton.title = "移除"
        removeButton.bezelStyle = .rounded
        removeButton.target = self
        removeButton.action = #selector(removeRow)
        let toolbar = NSStackView(views: [search, NSView(), recentButton, add, removeButton])
        search.widthAnchor.constraint(equalToConstant: 230).isActive = true

        table.usesAlternatingRowBackgroundColors = true
        table.allowsColumnReordering = false
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.rowHeight = 27
        table.setAccessibilityLabel("主控显示设置")
        for kind in Column.allCases {
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(kind.rawValue))
            col.title = kind.rawValue
            col.minWidth = 105
            col.width = kind.isScreen ? 205 : 165
            col.isEditable = true
            if kind.isScreen {
                let cell = NSPopUpButtonCell(textCell: "", pullsDown: false)
                cell.controlSize = .small
                col.dataCell = cell
            } else if kind == .autoSwitch {
                let cell = NSButtonCell(textCell: "自动切屏")
                cell.setButtonType(.switch)
                cell.controlSize = .small
                col.dataCell = cell
                col.headerToolTip = "为无法请求显示联动的客户端启用。该主控登录可控桌面时自动使用配对虚拟屏。"
                col.width = 105
            } else {
                let cell = NSTextFieldCell(textCell: "")
                cell.font = .systemFont(ofSize: NSFont.systemFontSize)
                cell.isEditable = true
                cell.lineBreakMode = .byTruncatingTail
                col.dataCell = cell
            }
            col.sortDescriptorPrototype = NSSortDescriptor(key: kind.rawValue, ascending: true)
            table.addTableColumn(col)
        }
        table.dataSource = self
        table.delegate = self
        let scroll = NSScrollView()
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.documentView = table
        status.textColor = .secondaryLabelColor
        status.stringValue = Self.dynamicHint
        let stack = NSStackView(views: [toolbar, scroll, status])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        let root = NSView()
        root.addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
        ] + stack.arrangedSubviews.map { $0.widthAnchor.constraint(equalTo: stack.widthAnchor) })
        contentView = root
        initialFirstResponder = search
        refresh()
        center()
    }

    private func screens(_ kind: Column) -> [DisplayChoice] { kind == .virtual ? virtual : physical }

    private func choices(_ profile: ControllerProfile, _ kind: Column) -> [DisplayChoice] {
        let tag = kind == .virtual ? profile.virtualTag : profile.physicalTag
        var values = [DisplayChoice(tag: 0, name: kind == .physical ? "自动" : "请选择")] + screens(kind)
        if kind == .virtual { values.append(DisplayChoice(tag: -1, name: "仅动态建屏")) }
        if tag != 0 && !values.contains(where: { $0.tag == tag }) {
            values.append(DisplayChoice(tag: tag, name: "当前不可用"))
        }
        return values
    }

    private func text(_ row: ControllerProfile, _ kind: Column) -> String {
        switch kind {
        case .name: return row.name
        case .controller: return row.controller
        case .autoSwitch: return row.autoSwitch == true ? "自动切屏" : ""
        case .virtual, .physical:
            let tag = kind == .virtual ? row.virtualTag : row.physicalTag
            if kind == .virtual && row.dynamicOnly == true { return "仅动态建屏" }
            guard tag != 0 else { return kind == .physical ? "自动" : "请选择" }
            return "\(screens(kind).first { $0.tag == tag }?.name ?? "当前不可用")（#\(tag)）"
        }
    }

    private func refresh(select id: String? = nil) {
        let selectedID = id ?? selected?.controller
        let query = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        filteredRows = profiles.filter { row in
            query.isEmpty || Column.allCases.contains { text(row, $0).localizedCaseInsensitiveContains(query) }
        }
        if let sort = table.sortDescriptors.first, let key = sort.key, let kind = Column(rawValue: key) {
            filteredRows.sort { a, b in
                let order = text(a, kind).localizedStandardCompare(text(b, kind))
                if order == .orderedSame { return a.controller < b.controller }
                return sort.ascending ? order == .orderedAscending : order == .orderedDescending
            }
        }
        table.reloadData()
        if let index = filteredRows.firstIndex(where: { $0.controller == selectedID }) {
            table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            if id != nil { table.scrollRowToVisible(index) }
        } else { table.deselectAll(nil) }
        removeButton.isEnabled = selected != nil
    }

    override func sendEvent(_ event: NSEvent) {
        // NSWindow ends field editing before dispatching mouseDown to the table. Capture the
        // clicked profile before that commit can move rows under the pointer.
        guard event.type == .leftMouseDown, table.editedRow >= 0 else { super.sendEvent(event); return }
        let point = table.convert(event.locationInWindow, from: nil)
        let col = table.column(at: point), row = table.row(at: point)
        guard table.visibleRect.contains(point), col >= 0, filteredRows.indices.contains(row) else {
            super.sendEvent(event)
            return
        }
        let target = filteredRows[row].controller
        let editedTarget = row == table.editedRow
        if editedTarget && col == table.editedColumn { super.sendEvent(event); return }
        guard makeFirstResponder(table) else { return }
        guard let index = filteredRows.firstIndex(where: { $0.controller == target }) ??
                (editedTarget && table.selectedRow >= 0 ? table.selectedRow : nil) else { return }
        if table.row(at: table.convert(event.locationInWindow, from: nil)) == index { super.sendEvent(event); return }
        table.scrollRowToVisible(index)
        let cell = table.frameOfCell(atColumn: col, row: index)
        let location = table.convert(NSPoint(x: cell.midX, y: cell.midY), to: nil)
        if let relocated = NSEvent.mouseEvent(with: .leftMouseDown, location: location, modifierFlags: event.modifierFlags,
                                               timestamp: event.timestamp, windowNumber: windowNumber, context: nil,
                                               eventNumber: event.eventNumber, clickCount: event.clickCount, pressure: event.pressure) {
            super.sendEvent(relocated)
        }
    }

    private var selected: ControllerProfile? {
        filteredRows.indices.contains(table.selectedRow) ? filteredRows[table.selectedRow] : nil
    }

    @objc private func prepareRecentMenu(_ notification: Notification) {
        guard let button = notification.object as? NSPopUpButton, let item = button.lastItem else { return }
        item.isEnabled = false
        item.representedObject = nil
        do {
            guard let recent = try RecentController.load(), ControllerProfile.validID(recent.id) else {
                item.title = "(最近没有连接)"
                return
            }
            if let date = recent.connectedAt {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.timeZone = .current
                formatter.dateFormat = "yyyy-MM-dd HH:mm"
                item.title = "\(recent.id) (连接于 \(formatter.string(from: date)))"
            } else { item.title = "\(recent.id) (连接时间未知)" }
            item.representedObject = recent.id
            item.target = self
            item.action = #selector(openRecent(_:))
            item.isEnabled = true
        } catch { item.title = "(无法读取最近连接)" }
    }

    private func change(_ old: ControllerProfile?, to new: ControllerProfile?) {
        var selection = old?.controller
        do {
            try Settings.update { previous in
                var settings = previous ?? Settings()
                if let old {
                    let group = old.complete ? \Settings.profiles : \Settings.drafts
                    guard let i = settings[keyPath: group].firstIndex(of: old) else {
                        throw DisplayError("这条设置已在其他位置修改，请在最新记录上重试。")
                    }
                    if let new, new.complete == old.complete {
                        settings[keyPath: group][i] = new
                        return settings
                    }
                    settings[keyPath: group].remove(at: i)
                }
                if let new {
                    if new.complete { settings.profiles.append(new) } else { settings.drafts.append(new) }
                }
                return settings
            }
            selection = new?.controller
            status.textColor = .secondaryLabelColor
            status.stringValue = new?.complete == false ? "已保存，可继续填写 ID 或选择显示器。" : Self.dynamicHint
        } catch {
            status.textColor = .systemRed
            status.stringValue = String(describing: error)
        }
        do {
            let settings = try Settings.forEditing() ?? Settings()
            profiles = settings.profiles + settings.drafts
        } catch { status.textColor = .systemRed; status.stringValue = String(describing: error) }
        refresh(select: selection)
    }

    private func revealOrAdd(id: String, name: String = "") {
        _ = makeFirstResponder(table)
        search.stringValue = ""
        if profiles.contains(where: { $0.controller == id }) { refresh(select: id) }
        else {
            let row = ControllerProfile(controller: id, name: name, virtualTag: virtual.count == 1 ? virtual[0].tag : 0,
                                        physicalTag: physical.count == 1 ? physical[0].tag : 0,
                                        automaticPhysical: physical.count == 1 ? nil : true)
            change(nil, to: row)
        }
    }

    @objc private func openRecent(_ item: NSMenuItem) {
        guard let id = item.representedObject as? String else { return }
        revealOrAdd(id: id, name: "主控 \(id)")
    }
    @objc private func addRow() {
        revealOrAdd(id: "")
        if let row = filteredRows.firstIndex(where: { $0.controller.isEmpty }) {
            table.editColumn(1, row: row, with: nil, select: true)
        }
    }
    @objc private func removeRow() {
        _ = makeFirstResponder(table)
        if let selected { change(selected, to: nil) }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { filteredRows.count }
    func tableViewSelectionDidChange(_ notification: Notification) { removeButton.isEnabled = selected != nil }
    func controlTextDidChange(_ notification: Notification) {
        if notification.object as? NSSearchField === search { refresh() }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool { makeFirstResponder(nil) }
    func windowDidResignKey(_ notification: Notification) {
        if table.editedRow >= 0 { _ = makeFirstResponder(table) }
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        _ = makeFirstResponder(table)
        refresh()
    }

    func tableView(_ tableView: NSTableView, dataCellFor tableColumn: NSTableColumn?, row: Int) -> NSCell? {
        guard let col = tableColumn, let kind = Column(rawValue: col.identifier.rawValue),
              kind.isScreen, filteredRows.indices.contains(row) else { return tableColumn?.dataCell as? NSCell }
        let cell = col.dataCell as! NSPopUpButtonCell
        cell.removeAllItems()
        for choice in choices(filteredRows[row], kind) {
            cell.addItem(withTitle: choice.tag <= 0 ? choice.name : "\(choice.name)（#\(choice.tag)）")
        }
        return cell
    }

    func tableView(_ tableView: NSTableView, objectValueFor tableColumn: NSTableColumn?, row: Int) -> Any? {
        guard filteredRows.indices.contains(row), let col = tableColumn, let kind = Column(rawValue: col.identifier.rawValue) else { return nil }
        let profile = filteredRows[row]
        if kind == .autoSwitch { return NSNumber(value: profile.autoSwitch == true) }
        if kind.isScreen {
            let tag = kind == .virtual ? profile.virtualTag : profile.physicalTag
            let selection = kind == .virtual && profile.dynamicOnly == true ? -1 : tag
            return choices(profile, kind).firstIndex { $0.tag == selection } ?? 0
        }
        return text(profile, kind)
    }

    func tableView(_ tableView: NSTableView, setObjectValue value: Any?, for tableColumn: NSTableColumn?, row: Int) {
        guard filteredRows.indices.contains(row), let col = tableColumn, let kind = Column(rawValue: col.identifier.rawValue) else { return }
        let old = filteredRows[row]
        var new = old
        switch kind {
        case .name: new.name = (value as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        case .controller: new.controller = (value as? String ?? "").replacingOccurrences(of: " ", with: "")
        case .autoSwitch:
            guard let state = value as? NSNumber else { return }
            if old.dynamicOnly == true {
                status.stringValue = "仅动态建屏的主控需要从增强版请求，无需自动切屏。"
                table.reloadData()
                return
            }
            new.autoSwitch = state.boolValue ? true : nil
        case .virtual, .physical:
            let options = choices(old, kind)
            guard let i = value as? Int, options.indices.contains(i) else { return }
            if kind == .virtual {
                new.dynamicOnly = options[i].tag == -1 ? true : nil
                new.virtualTag = max(0, options[i].tag)
                if new.dynamicOnly == true { new.autoSwitch = nil }
                if new.physicalTag == 0 { new.automaticPhysical = true }
            } else {
                new.physicalTag = options[i].tag
                new.automaticPhysical = new.physicalTag == 0 ? true : nil
            }
        }
        if old != new { change(old, to: new) }
    }
}
