import AppKit

struct DisplayChoice {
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
    private let disconnect = NSMenuItem(title: "联动时断开所有物理屏", action: #selector(toggleDisconnect), keyEquivalent: "")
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
        let settings = try? (Settings.load() ?? Settings())
        enable.state = settings?.enabled == true ? .on : .off
        disconnect.state = settings?.disconnectPhysical == true ? .on : .off
        enable.isEnabled = settings != nil
        enable.toolTip = "开启后，已登录且有控制权限的增强版主控可直接申请动态屏。"
        disconnect.isEnabled = settings != nil
        disconnect.toolTip = "虚拟屏就绪后，断开当前在线的所有物理屏。退出后恢复原布局。"
        configure.isEnabled = !loadingChoices
    }

    @objc private func toggleEnabled() { toggle(\.enabled) }
    @objc private func toggleDisconnect() { toggle(\.disconnectPhysical) }

    private func toggle(_ key: WritableKeyPath<Settings, Bool>) {
        do {
            try Settings.update { previous in
                var settings = previous ?? Settings()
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
