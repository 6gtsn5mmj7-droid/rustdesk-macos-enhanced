import AppKit

struct DisplayChoice {
    let tag: Int
    let name: String

    static func list() throws -> [DisplayChoice] {
        let filter = ["-type=VirtualScreen", "-objectType=virtualScreen"]
        return try identifiers(filter, until: now() + 3, allowEmpty: true).compactMap { record in
            guard record["deviceType"] as? String == "VirtualScreen",
                  let value = record["tagID"] as? String, let tag = Int(value), tag > 0 else { return nil }
            return DisplayChoice(tag: tag, name: record["name"] as? String ?? "显示器")
        }.sorted { $0.tag < $1.tag }
    }
}

final class AgentMenu: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private let state = NSMenuItem()
    private let enable = NSMenuItem(title: "启用显示联动", action: #selector(toggleEnabled), keyEquivalent: "")
    private let disconnect = NSMenuItem(title: "联动时断开所有物理屏", action: #selector(toggleDisconnect), keyEquivalent: "")
    private let configure = NSMenuItem(title: "预设虚拟屏配对…", action: #selector(editSettings), keyEquivalent: ",")
    private let quit = NSMenuItem(title: "退出显示助手", action: #selector(quitAgent), keyEquivalent: "q")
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
        menu.addItem(withTitle: title + "  " + (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""),
                     action: nil, keyEquivalent: "").isEnabled = false
        state.isEnabled = false
        menu.addItem(state)
        menu.addItem(.separator())
        for option in [enable, disconnect, configure] {
            option.target = self
            menu.addItem(option)
        }
        menu.addItem(.separator())
        quit.target = self
        quit.toolTip = "只退出显示助手。下次启动 RustDesk 后台服务时会自动运行。"
        menu.addItem(quit)
        item.menu = menu
        statusItem = item

        // Accessory processes need an Edit menu for shortcuts in the ID text field.
        let editMenu = NSMenu(title: "编辑")
        let main = NSMenu()
        let application = NSMenu()
        main.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = application
        application.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        application.addItem(quit.copy() as! NSMenuItem)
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
        let busy = AgentControl.hasJournal
        if busy {
            state.title = "正在使用或恢复虚拟屏，恢复完成后可退出"
        } else if settings == nil {
            state.title = "配置文件无法读取，联动已暂停"
        } else if settings?.enabled == false {
            state.title = "联动已关闭"
        } else {
            state.title = "已就绪 · 随 RustDesk 后台服务启停"
        }
        enable.state = settings?.enabled == true ? .on : .off
        disconnect.state = settings?.disconnectPhysical == true ? .on : .off
        enable.isEnabled = settings != nil
        enable.toolTip = "开启后，已登录且有控制权限的增强版主控可直接申请动态屏。"
        disconnect.isEnabled = settings?.enabled == true
        disconnect.toolTip = "先断开可确认的物理屏，再启用虚拟屏。动态屏还需主控请求。结束时先撤虚拟屏，再接回原屏。"
        quit.isEnabled = !busy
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

    private func showError(_ error: Error, title: String = "无法保存显示助手设置", offerFile: Bool = true) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = error is DisplayError ? String(describing: error) : error.localizedDescription
        alert.addButton(withTitle: "好")
        if offerFile && FileManager.default.fileExists(atPath: settingsFile.path) {
            alert.addButton(withTitle: "在访达中显示设置文件")
        }
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertSecondButtonReturn {
            NSWorkspace.shared.activateFileViewerSelecting([settingsFile])
        }
    }

    @objc func editSettings() {
        if let window = settingsWindow, window.isVisible {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }
        do {
            let window = try PairingWindow()
            settingsWindow = window
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        } catch { showError(error, title: "无法读取配对设置。原文件已保留。") }
    }

    @objc private func quitAgent() {
        guard settingsWindow?.makeFirstResponder(nil) != false else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                if try AgentControl.send(.quit) == "stopped" { return }
                throw DisplayError("请先断开使用虚拟屏的远控连接，等待原屏恢复。")
            } catch {
                DispatchQueue.main.async { self.showError(error, title: "暂时无法退出显示助手", offerFile: false) }
            }
        }
    }
}
