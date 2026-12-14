import Foundation
import CoreGraphics
import ColorSync
import Darwin

struct DisplayError: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

struct ControllerProfile: Codable, Equatable {
    var controller = ""
    var name = ""
    var virtualTag = 0
    var physicalTag = 0
    var autoSwitch: Bool?
    var dynamicOnly: Bool?

    static func validID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 128 &&
            value.rangeOfCharacter(from: CharacterSet.whitespacesAndNewlines.union(.controlCharacters)) == nil
    }

    var complete: Bool {
        !controller.isEmpty && (dynamicOnly == true || (virtualTag > 0 && physicalTag > 0))
    }

    func validate(draft: Bool) throws {
        guard (controller.isEmpty && draft) || Self.validID(controller) else {
            throw DisplayError("RustDesk ID 不能包含空白或控制字符，最长为 128 字节。")
        }
        guard dynamicOnly != true || (virtualTag == 0 && autoSwitch != true) else {
            throw DisplayError("仅动态建屏的主控不能自动切换到预设屏。")
        }
        guard virtualTag >= 0, physicalTag >= 0, virtualTag == 0 || virtualTag != physicalTag,
              draft != complete else { throw DisplayError("请选择不同的虚拟屏和物理屏。") }
    }

}

struct Settings: Codable {
    var profiles: [ControllerProfile] = []
    var drafts: [ControllerProfile] = []
    var enabled = true
    var disconnectPhysical = true

    init() {}

    private enum CodingKeys: String, CodingKey { case profiles, drafts, enabled, disconnectPhysical, dynamicProfiles }
    private enum LegacyKeys: String, CodingKey { case controller, virtualTag, physicalTag }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try values.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        disconnectPhysical = try values.decodeIfPresent(Bool.self, forKey: .disconnectPhysical) ?? true
        if values.contains(.profiles) {
            profiles = try values.decode([ControllerProfile].self, forKey: .profiles)
            profiles += try values.decodeIfPresent([ControllerProfile].self, forKey: .dynamicProfiles) ?? []
        } else {
            let legacy = try decoder.container(keyedBy: LegacyKeys.self)
            profiles = [try ControllerProfile(controller: legacy.decode(String.self, forKey: .controller),
                                              virtualTag: legacy.decode(Int.self, forKey: .virtualTag),
                                              physicalTag: legacy.decode(Int.self, forKey: .physicalTag))]
        }
        drafts = try values.decodeIfPresent([ControllerProfile].self, forKey: .drafts) ?? []
        try validate()
    }

    // Older agents require virtualTag > 0 in every complete profile. Keep
    // dynamic-only rows in an optional key so a rollback can still read presets.
    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        let dynamic = profiles.filter { $0.dynamicOnly == true }
        try values.encode(profiles.filter { $0.dynamicOnly != true }, forKey: .profiles)
        if !dynamic.isEmpty { try values.encode(dynamic, forKey: .dynamicProfiles) }
        try values.encode(drafts, forKey: .drafts)
        try values.encode(enabled, forKey: .enabled)
        try values.encode(disconnectPhysical, forKey: .disconnectPhysical)
    }

    private func validate() throws {
        var ids = Set<String>()
        for (items, draft) in [(profiles, false), (drafts, true)] {
            for profile in items {
                try profile.validate(draft: draft)
                guard ids.insert(profile.controller).inserted else {
                    throw DisplayError(profile.controller.isEmpty ? "已有一条待填写 ID 的设置。" : "这个 RustDesk ID 已有设置。")
                }
            }
        }

    }

    static func load() throws -> Settings? {
        do { return try JSONDecoder().decode(Settings.self, from: Data(contentsOf: settingsFile)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    // A deliberate reconfiguration can repair malformed data. Keep filesystem errors visible.
    static func forEditing() throws -> Settings? {
        do { return try load() }
        catch is DecodingError { return nil }
        catch is DisplayError { return nil }
    }

    static func savePairing(controller: String, virtualTag: Int, physicalTag: Int, name: String?) throws {
        try update { previous in
            var settings = previous ?? Settings()
            let draft = settings.drafts.firstIndex { $0.controller == controller }.map { settings.drafts.remove(at: $0) }
            if let index = settings.profiles.firstIndex(where: { $0.controller == controller }) {
                settings.profiles[index].dynamicOnly = nil
                settings.profiles[index].virtualTag = virtualTag
                settings.profiles[index].physicalTag = physicalTag
                if let name { settings.profiles[index].name = name }
            } else {
                settings.profiles.append(ControllerProfile(controller: controller, name: name ?? draft?.name ?? "",
                                                          virtualTag: virtualTag, physicalTag: physicalTag,
                                                          autoSwitch: draft?.autoSwitch))
            }
            return settings
        }
    }

    static func update(_ change: (Settings?) throws -> Settings) throws {
        // The CLI and the menu both merge fields. Atomic replacement alone can lose a concurrent edit.
        let fd = open(directory.path, O_RDONLY)
        guard fd >= 0 else { throw DisplayError("无法打开显示助手配置目录。") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw DisplayError("无法锁定显示助手配置。") }
        let updated = try change(forEditing())
        try updated.validate()
        try JSONEncoder().encode(updated).write(to: settingsFile, options: .atomic)
    }
}

struct Physical: Codable {
    let tag: Int
    let uuid: String

    var selector: [String] { ["-type=Display", "-objectType=display", "-UUID=\(uuid)"] }

    func setConnected(_ connected: Bool, until end: Double, dynamic: Bool = false) throws {
        let value = connected ? "on" : "off"
        let args = ["set"] + selector + ["-connected=\(value)"]
        do {
            _ = try bd(args, until: dynamic ? end - 0.6 : end, commandLimit: dynamic ? 5 : 3.5)
        } catch {
            // A CLI timeout does not cancel a request already sent to the app.
            // Never repeat a disconnect. Check both observers before accepting it.
            guard dynamic, now() < end, (activeID != nil) == connected else { throw error }
            NSLog("BetterDisplay: verifying physical state after %@", String(describing: error))
        }
        repeat {
            if (activeID != nil) == connected,
               (try? bd(["get"] + selector + ["-connected"], until: end)) == value { return }
            usleep(80_000)
        } while now() < end
        throw DisplayError("Physical display did not report connected=\(value) in time")
    }

    var activeID: CGDirectDisplayID? {
        guard UUID(uuidString: uuid) != nil, let value = CFUUIDCreateFromString(nil, uuid as CFString) else { return nil }
        // ColorSync requires a WindowServer connection even in a CLI/LaunchAgent process.
        guard CGMainDisplayID() != 0 else { return nil }
        let id = CGDisplayGetDisplayIDFromUUID(value)
        return id != 0 && CGDisplayIsActive(id) > 0 ? id : nil
    }
}

struct Recovery: Codable {
    let virtualTag: Int
    let physical: [Physical] // The original physical primary (or configured fallback) comes first.
    var reconnect: Physical? // Absent in older journals and until a disconnect is about to be issued.
    var onlyPhysicalDevice: Bool?
}

// WindowServer creates this "unkn"/"virt" framebuffer when the last real output disappears.
// A sole synthetic framebuffer and a missing physical record distinguish this from normal retries.
func hasOnlyHeadlessFramebuffer(until end: Double) -> Bool {
    let id = CGMainDisplayID()
    var count: UInt32 = 0
    guard CGGetOnlineDisplayList(0, nil, &count) == .success, count == 1,
          CGDisplayVendorNumber(id) == 0x756e6b6e, CGDisplayModelNumber(id) == 0x76697274,
          let records = try? identifiers(["-type=Display", "-objectType=display"], until: end)
    else { return false }
    return records.count == 1 && records[0]["displayID"] as? String == String(id)
}

func now() -> Double {
    // mach_continuous_time includes time spent asleep.
    var scale = mach_timebase_info_data_t()
    mach_timebase_info(&scale)
    return Double(mach_continuous_time()) * Double(scale.numer) / Double(scale.denom) / 1e9
}

let betterDisplay = URL(fileURLWithPath: "/Applications/BetterDisplay.app/Contents/MacOS/BetterDisplay")

func bd(_ args: [String], until deadline: Double, commandLimit: Double = 3.5) throws -> String {
    guard now() < deadline else { throw DisplayError("Display operation timed out") }
    let process = Process()
    let pipe = Pipe()
    process.executableURL = betterDisplay
    process.arguments = args
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    let start = now()
    try process.run()
    // On wake both the change and its readback can block past the first display notification.
    // Keep a shared deadline so slow CLI calls cannot each extend the login.
    let end = min(deadline, now() + commandLimit)
    while process.isRunning && now() < end { usleep(15_000) }
    if process.isRunning {
        kill(process.processIdentifier, SIGKILL)
        process.waitUntilExit()
        throw DisplayError("BetterDisplay CLI timed out: \(args.first ?? "") \(args.last ?? "")")
    }
    if now() - start >= 1.6 {
        NSLog("BetterDisplay: %@ %@ finished in %.2fs", args.first ?? "", args.last ?? "", now() - start)
    }
    guard process.terminationStatus == 0 else { throw DisplayError("BetterDisplay rejected \(args.joined(separator: " "))") }
    let output = pipe.fileHandleForReading.readDataToEndOfFile()
    return String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
}

func select(_ tag: Int, definition: Bool = false) -> [String] {
    ["-tagID=\(tag)", definition ? "-objectType=virtualScreen" : "-objectType=display"]
}

func identifiers(_ args: [String], until end: Double) throws -> [[String: Any]] {
    let records = try bd(["get"] + args + ["-identifiers"], until: end)
    // The installed CLI emits comma-separated JSON objects without the containing array.
    let array = records.hasPrefix("[") ? records : "[\(records)]"
    guard let objects = try JSONSerialization.jsonObject(with: Data(array.utf8)) as? [[String: Any]],
          !objects.isEmpty, objects.allSatisfy({ $0["tagID"] is String && $0["deviceType"] is String })
    else { throw DisplayError("Cannot read BetterDisplay inventory") }
    return objects
}

func physicalDisplays(until end: Double) throws -> [Physical] {
    let objects = try identifiers(["-type=Display", "-objectType=display"], until: end)
    return objects.compactMap { record in
        guard let tag = Int(record["tagID"] as? String ?? ""),
              let uuid = record["UUID"] as? String else { return nil }
        let screen = Physical(tag: tag, uuid: uuid)
        return screen.activeID != nil ? screen : nil
    }
}

func makePrimary(_ id: CGDirectDisplayID) -> Bool {
    if id == CGMainDisplayID() { return true }
    var config: CGDisplayConfigRef?
    guard CGBeginDisplayConfiguration(&config) == .success, let config else { return false }
    let offset = CGDisplayBounds(id).origin
    let oldMain = CGMainDisplayID()
    guard CGConfigureDisplayOrigin(config, id, 0, 0) == .success,
          CGConfigureDisplayOrigin(config, oldMain, -Int32(offset.x), -Int32(offset.y)) == .success
    else { CGCancelDisplayConfiguration(config); return false }
    return CGCompleteDisplayConfiguration(config, .forSession) == .success && CGMainDisplayID() == id
}

func movePointerIfNeeded(to id: CGDirectDisplayID, physical: [Physical]) {
    let bounds = CGDisplayBounds(id)
    if let location = CGEvent(source: nil)?.location,
       !physical.compactMap({ $0.activeID }).contains(where: { CGDisplayBounds($0).contains(location) }) {
        CGWarpMouseCursorPosition(CGPoint(x: bounds.midX, y: bounds.midY))
    }
}

struct DisplayLayout: Equatable {
    let virtualTag: Int
    let physicalTag: Int
    let disconnectPhysical: Bool
    let resolution: String?
}

final class Displays {
    let journal: URL
    private var current: (id: CGDirectDisplayID, settings: DisplayLayout)?
    private var pointerRestoredTo: CGDirectDisplayID?
    var pending: Bool { FileManager.default.fileExists(atPath: journal.path) }
    var lostVirtualDisplay: Bool { current.map { CGDisplayIsOnline($0.id) <= 0 } ?? false }

    init(directory: URL) {
        journal = directory.appendingPathComponent("recovery.json")
    }

    private func save(_ recovery: Recovery) throws {
        try JSONEncoder().encode(recovery).write(to: journal, options: .atomic)
        let file = try FileHandle(forWritingTo: journal)
        try file.synchronize()
        try file.close()
    }

    // A screen-sharing session can leave WindowServer waking while the first CLI query times out.
    // Retry only the read-only checks, taking a fresh inventory before recording any recovery state.
    private func readyDisplays(_ settings: DisplayLayout, until end: Double) throws -> ([Physical], Physical) {
        let virtual = select(settings.virtualTag, definition: true)
        var reported = false
        while true {
            do {
                guard try bd(["get", "-type=VirtualScreen"] + virtual + ["-identifier=tagID"], until: end) == String(settings.virtualTag)
                else { throw DisplayError("Configured virtual screen definition is unavailable") }
                let screens = try physicalDisplays(until: end)
                guard let managed = screens.first(where: { $0.tag == settings.physicalTag }),
                      try bd(["get"] + managed.selector + ["-connected"], until: end) == "on"
                else { throw DisplayError("Configured physical display is already offline or unavailable") }
                return (screens, managed)
            } catch {
                guard now() + 0.25 < end else { throw error }
                if !reported {
                    NSLog("BetterDisplay: retrying display checks after %@", String(describing: error))
                    reported = true
                }
                usleep(250_000)
            }
        }
    }

    func acquire(_ settings: DisplayLayout) throws -> CGDirectDisplayID {
        if let current {
            guard current.settings == settings else { throw DisplayError("Display settings changed during the current lease") }
            let id = current.id
            guard CGDisplayIsActive(id) > 0, CGMainDisplayID() == id
            else { throw DisplayError("The linked display was manually disconnected or changed") }
            return id
        }
        guard !pending else { throw DisplayError("Physical display recovery is pending") }
        // RustDesk waits 9 seconds for the socket reply. Reserve time for activation and IPC.
        let start = now()
        let (screens, managed) = try readyDisplays(settings, until: start + 4.5)
        let end = start + 8.5
        let virtual = select(settings.virtualTag, definition: true)
        let original = screens.first(where: { $0.activeID == CGMainDisplayID() }) ?? managed
        pointerRestoredTo = nil
        var recovery = Recovery(virtualTag: settings.virtualTag,
                                physical: [original] + screens.filter { $0.tag != original.tag })
        recovery.onlyPhysicalDevice = (try? bd(["get", "-type=Display", "-objectType=display", "-identifier=tagID"],
                                               until: end)) == String(managed.tag)
        try save(recovery)

        if try bd(["get"] + virtual + ["-connected"], until: end) != "on" {
            _ = try bd(["set"] + virtual + ["-connected=on"], until: end)
        }
        let display = select(settings.virtualTag)
        var target: UInt32?
        repeat {
            if let text = try? bd(["get"] + display + ["-identifier=displayID"], until: end),
               let id = UInt32(text), id != 0, CGDisplayIsActive(id) > 0 {
                target = id
                break
            }
            usleep(100_000)
        } while now() < end
        guard let id = target, original.activeID != id else { throw DisplayError("Virtual desktop did not appear") }
        if let resolution = settings.resolution {
            if try bd(["get"] + display + ["-resolution"], until: end) != resolution {
                _ = try bd(["set"] + display + ["-resolution=\(resolution)"], until: end)
            }
            guard try bd(["get"] + display + ["-resolution"], until: end) == resolution
            else { throw DisplayError("Virtual desktop did not accept \(resolution)") }
        }
        if CGMainDisplayID() != id { _ = try bd(["set"] + display + ["-main=on"], until: end) }
        while CGMainDisplayID() != id && now() < end { usleep(40_000) }
        guard CGMainDisplayID() == id, CGDisplayIsActive(id) > 0,
              let physicalID = managed.activeID, physicalID != id
        else { throw DisplayError("Cannot verify virtual primary and physical fallback") }
        if settings.disconnectPhysical {
            recovery.reconnect = managed
            try save(recovery)
            try managed.setConnected(false, until: end)
            guard CGDisplayIsActive(id) > 0, CGMainDisplayID() == id
            else { throw DisplayError("Physical display did not disconnect with virtual primary active") }
        }
        current = (id, settings)
        return id
    }

    // Idempotent after a partial activation, helper crash, CLI failure or wake.
    func restore() throws {
        current = nil
        guard pending else { return }
        let saved = try JSONDecoder().decode(Recovery.self, from: Data(contentsOf: journal))
        let end = now() + 6
        if let managed = saved.reconnect {
            // A timed-out set may still be in flight. Send an explicit on before retiring the journal.
            do {
                try managed.setConnected(true, until: end)
            } catch {
                if let fallback = saved.physical.compactMap({ $0.activeID }).first {
                    _ = makePrimary(fallback)
                } else if saved.onlyPhysicalDevice == true && hasOnlyHeadlessFramebuffer(until: now() + 1.6) {
                    // BetterDisplay drops even the offline UUID in this state. Its documented
                    // reconnect-all action can recover an unlisted port. Verify the UUID on retry.
                    _ = try bd(["perform", "-connectAllDisplays"], until: now() + 1.6)
                }
                throw error
            }
        }
        var physical = saved.physical.first { $0.activeID != nil }
        if physical == nil { physical = try physicalDisplays(until: end).first }
        guard let screen = physical, let id = screen.activeID else { throw DisplayError("Waiting for a physical display") }
        if CGMainDisplayID() != id {
            _ = try? bd(["set", "-UUID=\(screen.uuid)", "-objectType=display", "-main=on"], until: end)
            guard makePrimary(id) else { throw DisplayError("Cannot restore physical primary") }
        }
        if pointerRestoredTo != id {
            movePointerIfNeeded(to: id, physical: saved.physical + [screen])
            pointerRestoredTo = id
        }
        let virtual = select(saved.virtualTag, definition: true)
        let connected: String
        do {
            connected = try bd(["get"] + virtual + ["-connected"], until: end)
        } catch {
            // A deleted definition cannot be disconnected. Require a successful full inventory.
            let all = try identifiers([], until: end)
            if !all.contains(where: { $0["tagID"] as? String == String(saved.virtualTag) }),
               screen.activeID == id, CGMainDisplayID() == id {
                try FileManager.default.removeItem(at: journal)
                return
            }
            throw error
        }
        if connected == "on" {
            guard screen.activeID == id && CGMainDisplayID() == id else { throw DisplayError("Physical display went offline") }
            _ = try bd(["set"] + virtual + ["-connected=off"], until: end)
        }
        guard try bd(["get"] + virtual + ["-connected"], until: end) == "off",
              screen.activeID == id, CGMainDisplayID() == id else { throw DisplayError("Display recovery needs a retry") }
        try FileManager.default.removeItem(at: journal)
    }
}
