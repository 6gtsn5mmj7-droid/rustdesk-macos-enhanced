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
        enable.isEnabled = settings != nil
        disconnect.isEnabled = settings != nil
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
    private let controllerID: NSTextField
    private let virtualScreen: NSPopUpButton
    private let physicalScreen: NSPopUpButton
    private let message = NSTextField(wrappingLabelWithString: "新设置在下次建立显示联动时生效。")

    private static func picker(_ choices: [DisplayChoice]?, selected: Int?, label: String) -> NSPopUpButton {
        let popup = NSPopUpButton()
        popup.setAccessibilityLabel(label)
        popup.addItem(withTitle: "请选择")
        for choice in choices ?? [] {
            popup.addItem(withTitle: "\(choice.name)（#\(choice.tag)）")
            popup.lastItem?.tag = choice.tag
        }
        if let selected {
            if popup.menu?.item(withTag: selected) == nil {
                popup.addItem(withTitle: "已配置的显示器（#\(selected)，当前不可用）")
                popup.lastItem?.tag = selected
            }
            popup.selectItem(withTag: selected)
        }
        return popup
    }

    init(virtual: [DisplayChoice]?, physical: [DisplayChoice]?) throws {
        let saved = try Settings.forEditing()
        let idLabel = "主控 RustDesk ID"
        let virtualLabel = "专用虚拟屏"
        let physicalLabel = "物理屏"
        controllerID = NSTextField(string: saved?.controller ?? "")
        controllerID.setAccessibilityLabel(idLabel)
        virtualScreen = Self.picker(virtual, selected: saved?.virtualTag, label: virtualLabel)
        physicalScreen = Self.picker(physical, selected: saved?.physicalTag, label: physicalLabel)

        super.init(contentRect: NSRect(x: 0, y: 0, width: 450, height: 220),
                   styleMask: [.titled, .closable], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        title = "配对与显示器设置"
        let grid = NSGridView(views: [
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
        initialFirstResponder = controllerID
        center()
    }

    @objc private func saveSettings() {
        do {
            try Settings.savePairing(controller: controllerID.stringValue.replacingOccurrences(of: " ", with: ""),
                                     virtualTag: virtualScreen.selectedTag(), physicalTag: physicalScreen.selectedTag())
            close()
        } catch {
            message.textColor = .systemRed
            message.stringValue = String(describing: error)
        }
    }
}
