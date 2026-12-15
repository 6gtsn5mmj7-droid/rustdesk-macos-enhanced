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
    case name = "主控名称", controller = "RustDesk ID", virtual = "预设虚拟屏", autoSwitch = "自动切屏"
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
    private var virtual: [DisplayChoice]
    private var profiles: [ControllerProfile]
    private var filteredRows: [ControllerProfile] = []
    private let table = ProfileTable()
    private let search = NSSearchField()
    private let removeButton = NSButton()
    private let reloadButton = NSButton()
    private let empty = NSTextField(labelWithString: "")
    private let status = NSTextField(wrappingLabelWithString: "")
    private static let autoHint = "勾选“自动切屏”后，选择“遵循被控端设置”的主控和兼容客户端会自动使用预设屏。"
    private var inventoryHint = ""

    init(virtual: [DisplayChoice]? = nil) throws {
        self.virtual = virtual ?? []
        let settings = try Settings.load() ?? Settings()
        profiles = settings.profiles + settings.drafts
        super.init(contentRect: NSRect(x: 0, y: 0, width: 780, height: 345),
                   styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        title = "预设虚拟屏配对"
        isReleasedWhenClosed = false
        contentMinSize = NSSize(width: 640, height: 260)
        delegate = self
        let hint = NSTextField(labelWithString: "为主控指定 BetterDisplay 预设虚拟屏。使用动态屏或物理屏无需配对。")
        hint.textColor = .secondaryLabelColor

        let recentButton = NSPopUpButton(frame: .zero, pullsDown: true)
        recentButton.addItem(withTitle: "添加最近…")
        recentButton.setAccessibilityLabel("添加最近…")
        recentButton.addItem(withTitle: "(最近没有连接)")
        recentButton.menu?.autoenablesItems = false
        recentButton.lastItem?.isEnabled = false
        NotificationCenter.default.addObserver(self, selector: #selector(prepareRecentMenu(_:)),
                                               name: NSPopUpButton.willPopUpNotification, object: recentButton)

        search.placeholderString = "搜索名称、ID 或预设屏"
        search.setAccessibilityLabel("搜索主控")
        search.delegate = self
        search.sendsSearchStringImmediately = true
        let add = NSButton(title: "添加", target: self, action: #selector(addRow))
        removeButton.title = "移除"
        removeButton.bezelStyle = .rounded
        removeButton.target = self
        removeButton.action = #selector(removeRow)
        reloadButton.bezelStyle = .rounded
        reloadButton.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "刷新预设屏")
        reloadButton.setAccessibilityLabel("刷新预设屏")
        reloadButton.toolTip = "重新读取 BetterDisplay 的预设虚拟屏和已保存的配对"
        reloadButton.target = self
        reloadButton.action = #selector(reloadDisplays)
        let toolbar = NSStackView(views: [search, NSView(), reloadButton, recentButton, add, removeButton])
        search.widthAnchor.constraint(equalToConstant: 220).isActive = true

        table.usesAlternatingRowBackgroundColors = true
        table.allowsColumnReordering = false
        table.columnAutoresizingStyle = .sequentialColumnAutoresizingStyle
        table.rowHeight = 30
        table.setAccessibilityLabel("预设虚拟屏配对")
        for kind in Column.allCases {
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(kind.rawValue))
            col.title = kind.rawValue
            col.minWidth = kind == .virtual ? 205 : 135
            col.width = kind == .virtual ? 285 : 170
            col.isEditable = true
            if kind == .virtual {
                let cell = NSPopUpButtonCell(textCell: "", pullsDown: false)
                cell.controlSize = .small
                col.dataCell = cell
            } else if kind == .autoSwitch {
                let cell = NSButtonCell(textCell: "启用")
                cell.setButtonType(.switch)
                cell.controlSize = .small
                col.dataCell = cell
                col.headerToolTip = Self.autoHint
                col.minWidth = 88
                col.width = 98
                col.maxWidth = 130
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
        empty.textColor = .secondaryLabelColor
        empty.translatesAutoresizingMaskIntoConstraints = false
        status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        let stack = NSStackView(views: [hint, toolbar, scroll, status])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        let root = NSView()
        root.addSubview(stack)
        root.addSubview(empty)
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            empty.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: scroll.centerYAnchor, constant: 10),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 90),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
        ] + stack.arrangedSubviews.map { $0.widthAnchor.constraint(equalTo: stack.widthAnchor) })
        contentView = root
        initialFirstResponder = search
        refresh()
        showStatus()
        center()
        if virtual == nil { reloadDisplays() }
    }

    @objc private func reloadDisplays() {
        guard reloadButton.isEnabled, makeFirstResponder(nil) else { return }
        reloadButton.isEnabled = false
        inventoryHint = "正在读取 BetterDisplay 预设屏…"
        showStatus()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let choices = try? DisplayChoice.list()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.reloadButton.isEnabled = true
                self.virtual = choices ?? []
                if choices == nil {
                    self.inventoryHint = "未能读取预设屏。请确认 BetterDisplay 已运行并允许命令行控制，然后点刷新。"
                } else if self.virtual.isEmpty {
                    self.inventoryHint = "请在 BetterDisplay 中创建虚拟屏，然后点刷新。"
                } else { self.inventoryHint = "" }
                // Do not end or replace an in-progress text edit when the CLI returns.
                if self.table.editedRow < 0 {
                    do {
                        let settings = try Settings.load() ?? Settings()
                        self.profiles = settings.profiles + settings.drafts
                        self.refresh()
                    } catch { self.showStatus("无法读取配对设置。原文件已保留。", error: true); return }
                } else {
                    self.table.reloadData(forRowIndexes: IndexSet(integersIn: 0..<self.filteredRows.count),
                                          columnIndexes: IndexSet(integer: 2))
                }
                self.showStatus()
            }
        }
    }

    private func showStatus(_ message: String? = nil, error: Bool = false) {
        status.textColor = error ? .systemRed : .secondaryLabelColor
        status.stringValue = message ?? (!inventoryHint.isEmpty ? inventoryHint : "更改会自动保存。" + Self.autoHint)
    }

    private func choices(_ profile: ControllerProfile) -> [DisplayChoice] {
        let tag = profile.virtualTag
        let prompt = profile.unconfirmedDraft ? "请确认原预设（#\(tag)）" : "请选择预设屏"
        var values = [DisplayChoice(tag: 0, name: prompt)] + virtual
        if tag != 0 && !values.contains(where: { $0.tag == tag }) {
            values.append(DisplayChoice(tag: tag, name: reloadButton.isEnabled ? "当前不可用" : "正在读取"))
        }
        return values
    }

    private func text(_ row: ControllerProfile, _ kind: Column) -> String {
        switch kind {
        case .name: return row.name
        case .controller: return row.controller
        case .autoSwitch: return row.autoSwitch == true ? "自动切屏" : ""
        case .virtual:
            let tag = row.virtualTag
            guard tag != 0 else { return "请选择预设屏" }
            return "\(virtual.first { $0.tag == tag }?.name ?? "当前不可用")（#\(tag)）"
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
        empty.isHidden = !filteredRows.isEmpty
        empty.stringValue = profiles.isEmpty ? "还没有配对。点“添加最近…”或“添加”来选择主控。" : "没有匹配的配对"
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
            if let new, old?.controller != new.controller, !new.controller.isEmpty,
               !ControllerProfile.validID(new.controller) {
                throw DisplayError("请输入 1 至 64 位数字的 RustDesk ID。")
            }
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
            showStatus(new?.complete == false ? "草稿已保存。填写 RustDesk ID 并选择预设屏后生效。" : nil)
        } catch {
            showStatus(error is DisplayError ? String(describing: error) : "保存失败，请检查设置文件和访问权限。", error: true)
        }
        do {
            let settings = try Settings.load() ?? Settings()
            profiles = settings.profiles + settings.drafts
        } catch { showStatus("无法读取配对设置。原文件已保留。", error: true) }
        refresh(select: selection)
    }

    private func revealOrAdd(id: String, name: String = "") {
        _ = makeFirstResponder(table)
        search.stringValue = ""
        if profiles.contains(where: { $0.controller == id }) { refresh(select: id) }
        else {
            let row = ControllerProfile(controller: id, name: name, virtualTag: virtual.count == 1 ? virtual[0].tag : 0,
                                        automaticPhysical: true)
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
        guard makeFirstResponder(table), let selected else { return }
        if selected.controller.isEmpty && selected.name.isEmpty { change(selected, to: nil); return }
        let alert = NSAlert()
        alert.messageText = "移除“\(selected.name.isEmpty ? selected.controller : selected.name)”的配对？"
        alert.informativeText = "只移除此主控的配对记录。BetterDisplay 中的虚拟屏和当前连接会保留。"
        alert.addButton(withTitle: "移除").hasDestructiveAction = true
        alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: self) { [weak self] result in
            if result == .alertFirstButtonReturn { self?.change(selected, to: nil) }
        }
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
              filteredRows.indices.contains(row) else { return tableColumn?.dataCell as? NSCell }
        if kind == .autoSwitch, let cell = col.dataCell as? NSButtonCell {
            cell.isEnabled = filteredRows[row].virtualTag > 0 && !filteredRows[row].unconfirmedDraft
            return cell
        }
        guard kind == .virtual else { return col.dataCell as? NSCell }
        let cell = col.dataCell as! NSPopUpButtonCell
        cell.removeAllItems()
        for choice in choices(filteredRows[row]) {
            cell.addItem(withTitle: choice.tag <= 0 ? choice.name : "\(choice.name)（#\(choice.tag)）")
        }
        return cell
    }

    func tableView(_ tableView: NSTableView, objectValueFor tableColumn: NSTableColumn?, row: Int) -> Any? {
        guard filteredRows.indices.contains(row), let col = tableColumn, let kind = Column(rawValue: col.identifier.rawValue) else { return nil }
        let profile = filteredRows[row]
        if kind == .autoSwitch { return NSNumber(value: profile.autoSwitch == true) }
        if kind == .virtual {
            if profile.unconfirmedDraft { return 0 }
            return choices(profile).firstIndex { $0.tag == profile.virtualTag } ?? 0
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
            guard let state = value as? NSNumber, old.virtualTag > 0, !old.unconfirmedDraft else { return }
            new.autoSwitch = state.boolValue ? true : nil
        case .virtual:
            let options = choices(old)
            guard let i = value as? Int, options.indices.contains(i) else { return }
            new.dynamicOnly = nil
            new.virtualTag = options[i].tag
            if new.virtualTag == 0 { new.autoSwitch = nil }
            new.preserveLegacyFormat()
        }
        if old != new { change(old, to: new) }
    }
}
