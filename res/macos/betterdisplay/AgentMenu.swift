import AppKit

private struct DisplayChoice {
    let tag: Int
    let name: String

    static func list(virtual: Bool) throws -> [DisplayChoice] {
        let filter = virtual ? ["-type=VirtualScreen", "-objectType=virtualScreen"] : ["-type=Display", "-objectType=display"]
        return try identifiers(filter, until: now() + 2).compactMap { record in
            guard let value = record["tagID"] as? String, let tag = Int(value), tag > 0 else { return nil }
            return DisplayChoice(tag: tag, name: record["name"] as? String ?? "显示器")
        }
    }
}

final class AgentMenu: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private let enable = NSMenuItem(title: "启用显示联动", action: #selector(toggleEnabled), keyEquivalent: "")
    private let disconnect = NSMenuItem(title: "联动时断开物理屏", action: #selector(toggleDisconnect), keyEquivalent: "")
    private let configure = NSMenuItem(title: "配对与显示器设置…", action: #selector(editSettings), keyEquivalent: "")
    private var loadingChoices = false
    private var settingsWindow: PairingWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.autosaveName = "RustDeskDisplayAgent"
        let title = "RustDesk 显示助手"
        let icon = NSImage(systemSymbolName: "display.2", accessibilityDescription: title)
        icon?.isTemplate = true
        item.button?.image = icon
        if icon == nil { item.button?.title = "RD" }
        item.button?.toolTip = title
        item.button?.setAccessibilityLabel(title)
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        menu.addItem(withTitle: title, action: nil, keyEquivalent: "").isEnabled = false
        menu.addItem(.separator())
        for option in [enable, disconnect, configure] {
            option.target = self
            menu.addItem(option)
        }
        item.menu = menu
        statusItem = item

        // Accessory processes need an Edit menu for shortcuts in the ID text field.
        let editMenu = NSMenu(title: "编辑")
        let main = NSMenu()
        main.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = NSMenu()
        main.addItem(withTitle: "编辑", action: nil, keyEquivalent: "").submenu = editMenu
        for (name, command, key) in [("剪切", #selector(NSText.cut(_:)), "x"), ("复制", #selector(NSText.copy(_:)), "c"),
                                     ("粘贴", #selector(NSText.paste(_:)), "v"), ("全选", #selector(NSText.selectAll(_:)), "a")] {
            editMenu.addItem(withTitle: name, action: command, keyEquivalent: key)
        }
        NSApp.mainMenu = main
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Let the service finish its normal shutdown and journal recovery before exiting.
        kill(getpid(), SIGTERM)
        return .terminateLater
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        let settings = try? Settings.load()
        enable.state = settings?.enabled == true ? .on : .off
        disconnect.state = settings?.disconnectPhysical == true ? .on : .off
        enable.isEnabled = settings?.profiles.isEmpty == false
        disconnect.isEnabled = enable.isEnabled
        configure.isEnabled = !loadingChoices
    }

    @objc private func toggleEnabled() { toggle(\.enabled) }
    @objc private func toggleDisconnect() { toggle(\.disconnectPhysical) }

    private func toggle(_ key: WritableKeyPath<Settings, Bool>) {
        do {
            try Settings.update { previous in
                guard var settings = previous else { throw DisplayError("请先设置配对与显示器。") }
                settings[keyPath: key].toggle()
                return settings
            }
        } catch { showError(error) }
    }

    private func showError(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "无法保存显示助手设置"
        alert.informativeText = String(describing: error)
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    @objc private func editSettings() {
        if let window = settingsWindow, window.isVisible {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }
        guard !loadingChoices else { return }
        loadingChoices = true
        DispatchQueue.global(qos: .userInitiated).async {
            let virtual = try? DisplayChoice.list(virtual: true)
            let physical = try? DisplayChoice.list(virtual: false)
            DispatchQueue.main.async {
                self.loadingChoices = false
                do {
                    let window = try PairingWindow(virtual: virtual, physical: physical)
                    self.settingsWindow = window
                    NSApp.activate(ignoringOtherApps: true)
                    window.makeKeyAndOrderFront(nil)
                } catch { self.showError(error) }
            }
        }
    }
}

private final class PairingWindow: NSWindow {
    private let originalProfiles: [ControllerProfile]
    private var profiles: [ControllerProfile]
    private var selected: Int?
    private let profilePicker = NSPopUpButton()
    private let deleteButton = NSButton()
    private let controllerID = NSTextField()
    private let controllerName = NSTextField()
    private let virtualScreen = NSPopUpButton()
    private let physicalScreen = NSPopUpButton()
    private let message = NSTextField(wrappingLabelWithString: "新设置在下次建立显示联动时生效。")

    private static func populate(_ popup: NSPopUpButton, choices: [DisplayChoice]?, label: String) {
        popup.setAccessibilityLabel(label)
        popup.addItem(withTitle: "请选择")
        for choice in choices ?? [] {
            popup.addItem(withTitle: "\(choice.name)（#\(choice.tag)）")
            popup.lastItem?.tag = choice.tag
        }
        popup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    private func selectTag(_ tag: Int, in popup: NSPopUpButton) {
        if popup.menu?.item(withTag: tag) == nil {
            popup.addItem(withTitle: "已配置的显示器（#\(tag)，当前不可用）")
            popup.lastItem?.tag = tag
        }
        popup.selectItem(withTag: tag)
    }

    init(virtual: [DisplayChoice]?, physical: [DisplayChoice]?) throws {
        originalProfiles = try Settings.forEditing()?.profiles ?? []
        profiles = originalProfiles
        let idLabel = "主控 RustDesk ID"
        let virtualLabel = "专用虚拟屏"
        let physicalLabel = "物理屏"
        let nameLabel = "主控名称"
        controllerID.setAccessibilityLabel(idLabel)
        controllerName.setAccessibilityLabel(nameLabel)
        controllerName.placeholderString = "选填"
        Self.populate(virtualScreen, choices: virtual, label: virtualLabel)
        Self.populate(physicalScreen, choices: physical, label: physicalLabel)

        super.init(contentRect: NSRect(x: 0, y: 0, width: 500, height: 300),
                   styleMask: [.titled, .closable], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        title = "配对与显示器设置"
        profilePicker.setAccessibilityLabel("已配对主控")
        profilePicker.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        profilePicker.target = self
        profilePicker.action = #selector(switchProfile)
        let add = NSButton(title: "添加", target: self, action: #selector(addProfile))
        deleteButton.title = "移除"
        deleteButton.bezelStyle = .rounded
        deleteButton.target = self
        deleteButton.action = #selector(deleteProfile)
        let controls = NSStackView(views: [profilePicker, add, deleteButton])
        let grid = NSGridView(views: [
            [NSTextField(labelWithString: "主控列表"), controls],
            [NSTextField(labelWithString: nameLabel), controllerName],
            [NSTextField(labelWithString: idLabel), controllerID],
            [NSTextField(labelWithString: virtualLabel), virtualScreen],
            [NSTextField(labelWithString: physicalLabel), physicalScreen],
        ])
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).xPlacement = .fill
        grid.rowSpacing = 10

        if virtual?.isEmpty != false || physical?.isEmpty != false {
            message.stringValue = "部分显示器不可用。请确认 BetterDisplay 正在运行、虚拟屏已创建、物理屏已连接。"
        }
        message.textColor = .secondaryLabelColor
        let cancel = NSButton(title: "取消", target: self, action: #selector(close))
        cancel.keyEquivalent = "\u{1b}"
        let save = NSButton(title: "保存", target: self, action: #selector(saveSettings))
        save.keyEquivalent = "\r"
        let buttons = NSStackView(views: [cancel, save])
        let form = NSStackView(views: [grid, message, buttons])
        form.orientation = .vertical
        form.alignment = .trailing
        form.spacing = 16
        let root = NSView()
        root.addSubview(form)
        form.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            form.topAnchor.constraint(equalTo: root.topAnchor, constant: 20),
            form.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            form.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            form.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -16),
            grid.widthAnchor.constraint(equalTo: form.widthAnchor),
            message.widthAnchor.constraint(equalTo: form.widthAnchor),
        ])
        contentView = root
        initialFirstResponder = profiles.isEmpty ? add : controllerID
        showProfile(at: profiles.indices.first)
        center()
    }

    private func captureFields() {
        guard let selected else { return }
        profiles[selected] = ControllerProfile(
            controller: controllerID.stringValue.replacingOccurrences(of: " ", with: ""),
            name: controllerName.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
            virtualTag: virtualScreen.selectedTag(), physicalTag: physicalScreen.selectedTag())
    }

    private func showProfile(at index: Int?) {
        selected = index
        profilePicker.removeAllItems()
        for (offset, profile) in profiles.enumerated() {
            profilePicker.addItem(withTitle: "\(offset + 1). \(profile.title)")
        }
        if let index { profilePicker.selectItem(at: index) }
        let profile = index.map { profiles[$0] } ?? ControllerProfile()
        controllerID.stringValue = profile.controller
        controllerName.stringValue = profile.name
        selectTag(profile.virtualTag, in: virtualScreen)
        selectTag(profile.physicalTag, in: physicalScreen)
        for control: NSControl in [controllerID, controllerName, virtualScreen, physicalScreen, profilePicker, deleteButton] {
            control.isEnabled = index != nil
        }
    }

    @objc private func switchProfile() {
        let next = profilePicker.indexOfSelectedItem
        guard profiles.indices.contains(next) else { return }
        captureFields()
        showProfile(at: next)
    }

    @objc private func addProfile() {
        captureFields()
        if let blank = profiles.firstIndex(of: ControllerProfile()) {
            showProfile(at: blank)
        } else {
            profiles.append(ControllerProfile())
            showProfile(at: profiles.count - 1)
        }
        makeFirstResponder(controllerName)
    }

    @objc private func deleteProfile() {
        guard let selected else { return }
        profiles.remove(at: selected)
        showProfile(at: profiles.isEmpty ? nil : min(selected, profiles.count - 1))
    }

    @objc private func saveSettings() {
        captureFields()
        do {
            try Settings.update { previous in
                var settings = previous ?? Settings()
                guard settings.profiles == originalProfiles else {
                    throw DisplayError("主控列表已在其他位置修改。请重新打开设置后再编辑。")
                }
                settings.profiles = profiles
                return settings
            }
            close()
        } catch {
            message.textColor = .systemRed
            message.stringValue = String(describing: error)
        }
    }
}
