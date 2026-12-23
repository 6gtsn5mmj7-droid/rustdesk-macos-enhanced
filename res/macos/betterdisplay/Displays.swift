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
    // Kept for downgrades. A preset never chooses which hardware to use or restore.
    var physicalTag = 0
    var autoSwitch: Bool?
    var dynamicOnly: Bool?
    var automaticPhysical: Bool?

    static func validID(_ value: String) -> Bool {
        (1...64).contains(value.utf8.count) && value.utf8.allSatisfy { (48...57).contains($0) }
    }

    var complete: Bool {
        !controller.isEmpty && (dynamicOnly == true || (virtualTag > 0 && !unconfirmedDraft))
    }

    // In older releases a draft with both visible fields might still await a
    // physical tag. Never activate one on load or a global settings change.
    var unconfirmedDraft: Bool {
        virtualTag > 0 && physicalTag == 0 && automaticPhysical != true
    }

    mutating func preserveLegacyFormat() {
        if virtualTag == physicalTag { physicalTag = 0 }
        if physicalTag == 0 && dynamicOnly != true { automaticPhysical = true }
    }

    func validate(draft: Bool) throws {
        // Older versions accepted non-numeric IDs. Preserve them for editing,
        // but never use them to authorize switching on the receiver.
        guard (controller.isEmpty && draft) || (!controller.isEmpty && controller.utf8.count <= 128 &&
                controller.rangeOfCharacter(from: CharacterSet.whitespacesAndNewlines.union(.controlCharacters)) == nil) else {
            throw DisplayError("RustDesk ID 不能包含空白或控制字符，最长为 128 字节。")
        }
        guard dynamicOnly != true || (virtualTag == 0 && autoSwitch != true) else {
            throw DisplayError("仅动态建屏的主控不能自动切换到预设屏。")
        }
        guard virtualTag >= 0, physicalTag >= 0, draft != complete else {
            throw DisplayError("预设屏配对记录不完整，请检查设置文件。")
        }
    }

}

extension ControllerProfile {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        controller = try values.decode(String.self, forKey: .controller)
        name = try values.decodeIfPresent(String.self, forKey: .name) ?? ""
        virtualTag = try values.decode(Int.self, forKey: .virtualTag)
        physicalTag = try values.decodeIfPresent(Int.self, forKey: .physicalTag) ?? 0
        autoSwitch = try values.decodeIfPresent(Bool.self, forKey: .autoSwitch)
        dynamicOnly = try values.decodeIfPresent(Bool.self, forKey: .dynamicOnly)
        automaticPhysical = try values.decodeIfPresent(Bool.self, forKey: .automaticPhysical)
    }
}

struct Settings: Codable {
    var profiles: [ControllerProfile] = []
    var drafts: [ControllerProfile] = []
    var enabled = true
    var disconnectPhysical = true

    init() {}

    private enum CodingKeys: String, CodingKey { case profiles, drafts, enabled, disconnectPhysical, dynamicProfiles, automaticProfiles }
    private enum LegacyKeys: String, CodingKey { case controller, virtualTag, physicalTag }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try values.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        disconnectPhysical = try values.decodeIfPresent(Bool.self, forKey: .disconnectPhysical) ?? true
        let legacy = try decoder.container(keyedBy: LegacyKeys.self)
        if values.contains(.profiles) || !legacy.contains(.controller) {
            profiles = try values.decodeIfPresent([ControllerProfile].self, forKey: .profiles) ?? []
            profiles += try values.decodeIfPresent([ControllerProfile].self, forKey: .dynamicProfiles) ?? []
            profiles += try values.decodeIfPresent([ControllerProfile].self, forKey: .automaticProfiles) ?? []
        } else {
            profiles = [try ControllerProfile(controller: legacy.decode(String.self, forKey: .controller),
                                              virtualTag: legacy.decode(Int.self, forKey: .virtualTag),
                                              physicalTag: legacy.decodeIfPresent(Int.self, forKey: .physicalTag) ?? 0)]
        }
        for index in profiles.indices { profiles[index].preserveLegacyFormat() }
        drafts = try values.decodeIfPresent([ControllerProfile].self, forKey: .drafts) ?? []
        try validate()
    }

    // Older agents require two positive tags for every complete pairing.
    // Separate new row types so a rollback can still read existing presets.
    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        let dynamic = profiles.filter { $0.dynamicOnly == true }
        let automatic = profiles.filter { $0.dynamicOnly != true && $0.physicalTag == 0 }
        try values.encode(profiles.filter { $0.dynamicOnly != true && $0.physicalTag > 0 }, forKey: .profiles)
        if !automatic.isEmpty { try values.encode(automatic, forKey: .automaticProfiles) }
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

    static func savePairing(controller: String, virtualTag: Int, physicalTag: Int, name: String?) throws {
        guard ControllerProfile.validID(controller) else {
            throw DisplayError("请输入 1 至 64 位数字的 RustDesk ID。")
        }
        try update { previous in
            var settings = previous ?? Settings()
            let draft = settings.drafts.firstIndex { $0.controller == controller }.map { settings.drafts.remove(at: $0) }
            if let index = settings.profiles.firstIndex(where: { $0.controller == controller }) {
                settings.profiles[index].dynamicOnly = nil
                settings.profiles[index].automaticPhysical = physicalTag == 0 ? true : nil
                settings.profiles[index].virtualTag = virtualTag
                settings.profiles[index].physicalTag = physicalTag
                if let name { settings.profiles[index].name = name }
            } else {
                settings.profiles.append(ControllerProfile(controller: controller, name: name ?? draft?.name ?? "",
                                                          virtualTag: virtualTag, physicalTag: physicalTag,
                                                          autoSwitch: draft?.autoSwitch,
                                                          automaticPhysical: physicalTag == 0 ? true : nil))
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
        var updated = try change(load())
        for index in updated.profiles.indices { updated.profiles[index].preserveLegacyFormat() }
        try updated.validate()
        try JSONEncoder().encode(updated).write(to: settingsFile, options: .atomic)
    }
}

struct Physical: Codable {
    let tag: Int
    let uuid: String
    var x: Int32?
    var y: Int32?

    var selector: [String] { ["-type=Display", "-objectType=display", "-UUID=\(uuid)"] }

    func setConnected(_ connected: Bool, until end: Double, dynamic: Bool = false) throws {
        let value = connected ? "on" : "off"
        let args = ["set"] + selector + ["-connected=\(value)"]
        do {
            _ = try bd(args, until: dynamic ? end - 0.8 : end, commandLimit: dynamic ? 7 : 3.5)
        } catch {
            // A CLI timeout does not cancel a request already sent to the app.
            // Never repeat a disconnect. Check both observers before accepting it.
            guard dynamic, now() < end else { throw error }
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

// BetterDisplay also lists third-party virtual devices under type=Display.
// Never disconnect an output unless CoreDisplay positively identifies hardware.
private typealias CopyDisplayInfo = @convention(c) (UInt32) -> Unmanaged<CFDictionary>?
private let copyDisplayInfo: CopyDisplayInfo? = {
    guard let library = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY | RTLD_LOCAL),
          let fn = dlsym(library, "CoreDisplay_DisplayCreateInfoDictionary") else { return nil }
    return unsafeBitCast(fn, to: CopyDisplayInfo.self)
}()

func outputInfo(_ id: CGDirectDisplayID) -> [String: Any]? {
    copyDisplayInfo?(id)?.takeRetainedValue() as? [String: Any]
}

func isPhysicalOutput(_ id: CGDirectDisplayID) -> Bool? {
    guard let info = outputInfo(id),
          let virtual = info["kCGDisplayIsVirtualDevice"] as? NSNumber,
          let airPlay = info["kCGDisplayIsAirPlay"] as? NSNumber else { return nil }
    if virtual.boolValue || airPlay.boolValue { return false }
    if CGDisplayVendorNumber(id) == 0x756e6b6e && CGDisplayModelNumber(id) == 0x76697274 { return false }
    let transport = (info["kDisplayTransportType"] as? NSNumber)?.intValue ?? 0
    guard CGDisplayIsBuiltin(id) > 0 || info["IODisplayLocation"] != nil || transport > 0 else { return nil }
    return true
}

extension Physical {
    static func onlineHardware(excluding virtual: [CGDirectDisplayID] = []) -> Set<CGDirectDisplayID>? {
        guard let online = PresetIdentity.online() else { return nil }
        var result = Set<CGDirectDisplayID>()
        for id in online where !virtual.contains(id) {
            guard let hardware = isPhysicalOutput(id) else { return nil }
            if hardware { result.insert(id) }
        }
        return result
    }

    var onlineID: CGDirectDisplayID? {
        guard UUID(uuidString: uuid) != nil, let key = CFUUIDCreateFromString(nil, uuid as CFString),
              CGMainDisplayID() != 0 else { return nil }
        let id = CGDisplayGetDisplayIDFromUUID(key)
        return id != 0 && CGDisplayIsOnline(id) > 0 ? id : nil
    }

    // One scoped write per original UUID. Dispatch together so multiple
    // monitors share one deadline rather than queuing a full rescan per port.
    static func switchGroup(_ screens: [Physical], on: Bool, until end: Double) throws {
        guard !screens.isEmpty, Set(screens.map(\.uuid)).count == screens.count,
              screens.allSatisfy({ UUID(uuidString: $0.uuid) != nil }),
              on || screens.allSatisfy({ screen in
                  guard let id = screen.activeID else { return false }
                  return isPhysicalOutput(id) == true && CGDisplayIsInMirrorSet(id) == 0
              }) else { throw DisplayError("Physical display inventory changed") }
        let target = on ? "on" : "off"
        let writes = DispatchGroup()
        let queue = DispatchQueue(label: "org.rustdesk.displays.group-results")
        let failed = NSMutableArray()
        for screen in screens {
            DispatchQueue.global(qos: .userInitiated).async(group: writes) {
                do {
                    _ = try bd(["set"] + screen.selector + ["-connected=\(target)"],
                               until: end - 0.3, commandLimit: 7)
                } catch {
                    queue.sync { failed.add(screen.tag) }
                }
            }
        }
        writes.wait()
        // An outstanding unplug can outlive a timed-out CLI process. Do not
        // accept a failed reconnect solely because the old state still reads on.
        repeat {
            if screens.allSatisfy({ on ? $0.activeID != nil : $0.onlineID == nil }) {
                if on && failed.count > 0 { break }
                return
            }
            usleep(60_000)
        } while now() < end
        if on, let fallback = screens.compactMap({ $0.activeID }).first {
            // Preserve the full journal for retry, but don't leave the local
            // user on a secondary display while waiting for an unplugged cable.
            _ = makePrimary(fallback)
        }
        throw DisplayError("Could not verify all physical ports \(target)")
    }

    static func restorePositions(_ screens: [Physical]) throws {
        guard screens.count > 1, screens.allSatisfy({ $0.x != nil && $0.y != nil }) else { return }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config
        else { throw DisplayError("Cannot start physical layout recovery") }
        for screen in screens {
            guard let id = screen.activeID, let x = screen.x, let y = screen.y,
                  CGConfigureDisplayOrigin(config, id, x, y) == .success
            else { CGCancelDisplayConfiguration(config); throw DisplayError("Original display missing") }
        }
        guard CGCompleteDisplayConfiguration(config, .forSession) == .success
        else { throw DisplayError("Cannot restore original display positions") }
    }
}

// BetterDisplay's definition UUID and the live Quartz UUID can differ. Read
// the identity before hot-plug, when the CLI can still answer promptly.
struct PresetIdentity: Codable, Equatable {
    let vendor: UInt32
    let model: UInt32
    let serial: UInt32

    init?(_ record: [String: Any], tag: Int) {
        guard record["deviceType"] as? String == "VirtualScreen",
              record["tagID"] as? String == String(tag),
              let v = UInt32(record["vendor"] as? String ?? ""), v != 0,
              let m = UInt32(record["model"] as? String ?? ""), m != 0,
              let s = UInt32(record["serial"] as? String ?? ""), s != 0
        else { return nil }
        vendor = v
        model = m
        serial = s
    }

    // A write can take effect before the CLI replies. Keep the command
    // bounded and join it before returning or starting a recovery.
    static func connect(_ selector: [String], until end: Double) -> DispatchGroup {
        let group = DispatchGroup()
        DispatchQueue.global(qos: .userInitiated).async(group: group) {
            do { _ = try bd(["set"] + selector + ["-connected=on"], until: end, commandLimit: 6.5) }
            catch { NSLog("BetterDisplay: checking actual connection after %@", String(describing: error)) }
        }
        return group
    }

    func matches(_ id: CGDirectDisplayID) -> Bool {
        CGDisplayVendorNumber(id) == vendor && CGDisplayModelNumber(id) == model &&
            CGDisplaySerialNumber(id) == serial
    }

    static func online() -> [CGDirectDisplayID]? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success,
              count > 0, count < ids.count else { return nil }
        return Array(ids.prefix(Int(count)))
    }

    func activeBeside(_ physical: CGDirectDisplayID) -> CGDirectDisplayID? {
        guard let ids = Self.online(), ids.count == 2, ids.contains(physical),
              let id = ids.first(where: { $0 != physical }), matches(id),
              CGDisplayIsActive(id) > 0, CGDisplayIsInMirrorSet(id) == 0,
              let mode = CGDisplayCopyDisplayMode(id), mode.width > 0, mode.height > 0
        else { return nil }
        return id
    }

}

struct Recovery: Codable {
    let virtualTag: Int
    let physical: [Physical] // The original physical primary (or configured fallback) comes first.
    var native: NativeOutputs?
    var reconnect: Physical? // Absent in older journals and until a disconnect is about to be issued.
    var onlyPhysicalDevice: Bool?
    var preset: PresetIdentity?
    var reconnectGroup: [Physical]?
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

func identifiers(_ args: [String], until end: Double, allowEmpty: Bool = false) throws -> [[String: Any]] {
    let records = try bd(["get"] + args + ["-identifiers"], until: end)
    // The installed CLI emits comma-separated JSON objects without the containing array.
    let array = records.hasPrefix("[") ? records : "[\(records)]"
    guard let objects = try JSONSerialization.jsonObject(with: Data(array.utf8)) as? [[String: Any]],
          (allowEmpty || !objects.isEmpty), objects.allSatisfy({ $0["tagID"] is String && $0["deviceType"] is String })
    else { throw DisplayError("Cannot read BetterDisplay inventory") }
    return objects
}

func physicalDisplays(until end: Double) throws -> [Physical] {
    let objects = try identifiers(["-type=Display", "-objectType=display"], until: end)
    var screens = [Physical]()
    for record in objects {
        guard let tag = Int(record["tagID"] as? String ?? ""), tag > 0,
              let uuid = record["UUID"] as? String else { continue }
        var screen = Physical(tag: tag, uuid: uuid)
        guard let id = screen.activeID, isPhysicalOutput(id) == true else { continue }
        let origin = CGDisplayBounds(id).origin
        screen.x = Int32(origin.x)
        screen.y = Int32(origin.y)
        screens.append(screen)
    }
    guard let online = Physical.onlineHardware(),
          online == Set(screens.compactMap(\.activeID)), online.count == screens.count,
          Set(screens.map(\.uuid)).count == screens.count
    else { throw DisplayError("Incomplete physical display inventory") }
    return screens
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
                let screens = try NativeOutputs.inventory()
                guard let managed = screens.first(where: { $0.activeID == CGMainDisplayID() }) ?? screens.first
                else { throw DisplayError("No online physical display available for recovery") }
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

    private func presetIdentity(_ tag: Int, until end: Double) -> PresetIdentity? {
        guard let rows = try? identifiers(["-type=VirtualScreen"] + select(tag, definition: true), until: end),
              rows.count == 1 else { return nil }
        return PresetIdentity(rows[0], tag: tag)
    }

    // Resolve the BetterDisplay definition before taking any hardware offline.
    // Mark the preset as ours only when we are about to request its activation.
    private func switchToPreset(_ settings: DisplayLayout, preset: PresetIdentity, native: NativeOutputs,
                                recovery: inout Recovery, until end: Double,
                                stillRequested: () -> Bool) throws -> CGDirectDisplayID {
        guard let original = PresetIdentity.online(), !original.contains(where: preset.matches)
        else { throw DisplayError("Preset already online or ambiguous") }
        recovery.native = native
        try save(recovery)
        try native.disconnect(until: end - 2, stillRequested: stillRequested)
        guard stillRequested(), now() < end, native.disconnected else { throw DisplayError("Preset request ended") }
        recovery.preset = preset
        try save(recovery)
        let activation = PresetIdentity.connect(select(settings.virtualTag, definition: true), until: end)
        defer { activation.wait() }
        repeat {
            guard stillRequested() else { throw DisplayError("Preset request ended during activation") }
            if let displays = PresetIdentity.online() {
                let matches = displays.filter(preset.matches)
                if matches.count == 1, let id = matches.first, CGDisplayIsActive(id) > 0,
                   CGDisplayIsInMirrorSet(id) == 0, isPhysicalOutput(id) == false,
                   let mode = CGDisplayCopyDisplayMode(id), mode.width > 0, mode.height > 0 {
                    if let resolution = settings.resolution, "\(mode.width)x\(mode.height)" != resolution {
                        let target = select(settings.virtualTag)
                        _ = try bd(["set"] + target + ["-resolution=\(resolution)"], until: end)
                        guard try bd(["get"] + target + ["-resolution"], until: end) == resolution
                        else { throw DisplayError("Preset resolution unavailable") }
                    }
                    guard makePrimary(id), CGMainDisplayID() == id, native.disconnected,
                          preset.matches(id), CGDisplayIsActive(id) > 0, stillRequested()
                    else { throw DisplayError("Cannot confirm paired preset as sole hardware replacement") }
                    return id
                }
            }
            usleep(40_000)
        } while now() < end
        throw DisplayError("Waiting for the paired preset")
    }

    private func restoreNative(_ saved: Recovery, native: NativeOutputs) throws {
        guard try native.ownsSession(journal: journal) else { return }
        let releaseFirst = native.linksIntact
        if !releaseFirst { try native.restore(until: now() + 8.5) }
        // A missing BetterDisplay or a refusal to remove the last display must
        // never prevent the native on request. The journal retains preset cleanup.
        if let preset = saved.preset, PresetIdentity.online()?.contains(where: preset.matches) == true {
            let end = now() + 3
            if presetIdentity(saved.virtualTag, until: end) == preset {
                let virtual = select(saved.virtualTag, definition: true)
                do { _ = try bd(["set", "-type=VirtualScreen"] + virtual + ["-connected=off"], until: end) }
                catch { NSLog("RustDesk: checking paired preset release after %@", String(describing: error)) }
                while now() < end, PresetIdentity.online()?.contains(where: preset.matches) == true { usleep(40_000) }
            }
        }
        if releaseFirst { try native.restore(until: now() + 8.5) }
        guard let first = saved.physical.first?.activeID ?? native.sleepingPrimary, makePrimary(first)
        else { throw DisplayError("Cannot restore the physical primary") }
        try Physical.restorePositions(saved.physical)
        if CGDisplayIsActive(first) > 0 { movePointerIfNeeded(to: first, physical: saved.physical) }
        if let preset = saved.preset {
            guard PresetIdentity.online()?.contains(where: preset.matches) == false
            else { throw DisplayError("Waiting for preset release") }
            // A queued activation can outlive a CLI timeout. Only trust an
            // off readback from the same definition or its confirmed deletion.
            let end = now() + 3.5
            if presetIdentity(saved.virtualTag, until: end) == preset {
                let virtual = select(saved.virtualTag, definition: true)
                guard try bd(["get"] + virtual + ["-connected"], until: end) == "off"
                else { throw DisplayError("Waiting for the paired preset to retire") }
            } else {
                let all = try identifiers(["-type=VirtualScreen", "-objectType=virtualScreen"], until: end, allowEmpty: true)
                guard !all.contains(where: { PresetIdentity($0, tag: saved.virtualTag) == preset })
                else { throw DisplayError("Cannot confirm preset cleanup") }
            }
        }
        guard native.restored, CGMainDisplayID() == first else { throw DisplayError("Physical desktop changed") }
        try FileManager.default.removeItem(at: journal)
    }

    private func activatePreset(_ preset: PresetIdentity, managed: Physical, settings: DisplayLayout,
                                recovery: inout Recovery, until end: Double,
                                stillRequested: () -> Bool) throws -> CGDirectDisplayID? {
        guard let physical = managed.activeID, stillRequested(), PresetIdentity.online() == [physical]
        else { throw DisplayError("Physical fallback or request lost") }

        // The virtual screen becomes usable before the CLI returns. Waiting
        // for its process first can put the next command behind a long
        // ColorSync rescan. Join the bounded command before leaving this scope.
        let activation = PresetIdentity.connect(select(recovery.virtualTag, definition: true), until: end)
        defer { activation.wait() }
        var target: CGDirectDisplayID?
        repeat {
            guard stillRequested() else { throw DisplayError("Preset request ended during activation") }
            if let id = preset.activeBeside(physical) {
                target = id
                break
            }
            usleep(40_000)
        } while now() < end
        // The only other active desktop is the verified, non-mirrored preset.
        // Unplugging the physical port promotes it atomically. A separate main
        // change triggers a second HDR rescan and used to consume the login.
        guard let id = target, now() < end, preset.activeBeside(physical) == id,
              managed.activeID == physical, stillRequested()
        else { throw DisplayError("Cannot confirm paired preset and physical fallback") }
        if let resolution = settings.resolution {
            // Earlier Mac controllers require a particular logical size.
            // Let the original path select it if the current mode differs.
            guard let mode = CGDisplayCopyDisplayMode(id),
                  "\(mode.width)x\(mode.height)" == resolution else { return nil }
        }
        recovery.preset = preset
        try save(recovery)
        guard stillRequested(), managed.activeID == physical, preset.activeBeside(physical) == id, makePrimary(id)
        else { throw DisplayError("Cannot promote paired preset") }
        return id
    }

    private func restorePreset(_ preset: PresetIdentity, physical: Physical, tag: Int, reconnectPort: Bool = true) throws {
        // Wait for the same physical UUID before touching the temporary desktop.
        // A successful write may complete after its client has timed out.
        let end = now() + 8.5
        let reconnect: DispatchGroup?
        if !reconnectPort {
            reconnect = nil
        } else if physical.activeID != nil {
            // An unplug could still be in flight. Do not mistake the old
            // online state for a confirmed reconnect if this write fails.
            _ = try bd(["set"] + physical.selector + ["-connected=on"], until: end, commandLimit: 7)
            reconnect = nil
        } else {
            reconnect = PresetIdentity.connect(physical.selector, until: end)
        }
        defer { reconnect?.wait() }
        while physical.activeID == nil && now() < end { usleep(40_000) }
        guard let id = physical.activeID else { throw DisplayError("Waiting for configured physical primary") }
        movePointerIfNeeded(to: id, physical: [physical])
        guard let ids = PresetIdentity.online() else { throw DisplayError("Cannot read restored layout") }
        if ids.contains(where: preset.matches) {
            guard ids.contains(id), !preset.matches(id), (ids.count == 2 || makePrimary(id)),
                  physical.activeID == id else { throw DisplayError("Cannot restore primary") }
            let virtual = select(tag, definition: true)
            do {
                _ = try bd(["set", "-type=VirtualScreen"] + virtual + ["-connected=off"],
                           until: now() + 8, commandLimit: 7.5)
            } catch {
                NSLog("BetterDisplay: checking preset removal after %@", String(describing: error))
            }
        }
        reconnect?.wait()
        let removedBy = now() + 3
        repeat {
            if let online = PresetIdentity.online(), online.contains(id), !online.contains(where: preset.matches),
               physical.activeID == id, makePrimary(id), CGMainDisplayID() == id {
                try FileManager.default.removeItem(at: journal)
                return
            }
            usleep(80_000)
        } while now() < removedBy
        throw DisplayError("Waiting for preset removal")
    }

    func acquire(_ settings: DisplayLayout, stillRequested: () -> Bool) throws -> CGDirectDisplayID {
        if let current {
            guard current.settings == settings else { throw DisplayError("Display settings changed during the current lease") }
            let id = current.id
            guard CGDisplayIsActive(id) > 0, CGMainDisplayID() == id
            else { throw DisplayError("The linked display was manually disconnected or changed") }
            return id
        }
        guard !pending else { throw DisplayError("Physical display recovery is pending") }
        // Keep activation within the 9s deadline of existing receivers.
        let start = now()
        // ColorSync enumeration from a previous release can overlap a new login.
        let checkBudget = settings.disconnectPhysical ? 5.9 : 4.5
        let (screens, managed) = try readyDisplays(settings, until: start + checkBudget)
        let end = start + 8.5
        let virtual = select(settings.virtualTag, definition: true)
        let original = managed
        pointerRestoredTo = nil
        var recovery = Recovery(virtualTag: settings.virtualTag,
                                physical: [original] + screens.filter { $0.tag != original.tag })
        let preset = presetIdentity(settings.virtualTag, until: end)
        // Only retire a preset that we connected. A failed read must never put
        // a desktop already in use by the local user into our recovery journal.
        guard try bd(["get"] + virtual + ["-connected"], until: end) == "off"
        else { throw DisplayError("Preset already connected or unavailable. Keeping the current desktop.") }
        guard stillRequested() else { throw DisplayError("Display request ended before activation") }
        if settings.disconnectPhysical {
            guard let preset else { throw DisplayError("Cannot identify the paired virtual screen") }
            let native = try NativeOutputs.capture(recovery.physical)
            let id = try switchToPreset(settings, preset: preset, native: native, recovery: &recovery,
                                        until: end, stillRequested: stillRequested)
            guard stillRequested(), native.disconnected, CGDisplayIsActive(id) > 0, CGMainDisplayID() == id
            else { throw DisplayError("Preset changed before acknowledgment") }
            current = (id, settings)
            return id
        }
        try save(recovery)

        if let preset, let primary = managed.activeID, PresetIdentity.online() == [primary],
           CGMainDisplayID() == primary, !preset.matches(primary) {
            if let id = try activatePreset(preset, managed: managed, settings: settings,
                                           recovery: &recovery, until: end, stillRequested: stillRequested) {
                let confirmed = managed.activeID.flatMap(preset.activeBeside) == id && CGMainDisplayID() == id
                guard confirmed, stillRequested()
                else { throw DisplayError("Preset changed before acknowledgment") }
                current = (id, settings)
                NSLog("BetterDisplay: verified preset primary %u in %.2fs", id, now() - start)
                return id
            }
        } else {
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
        guard stillRequested() else { throw DisplayError("Preset request ended") }
        current = (id, settings)
        return id
    }

    // Idempotent after a partial activation, helper crash, CLI failure or wake.
    func restore() throws {
        current = nil
        guard pending else { return }
        let saved = try JSONDecoder().decode(Recovery.self, from: Data(contentsOf: journal))
        if let native = saved.native {
            try restoreNative(saved, native: native)
            return
        }
        if saved.reconnect == nil, saved.reconnectGroup == nil,
           let preset = saved.preset, let kept = saved.physical.first, kept.activeID != nil {
            try restorePreset(preset, physical: kept, tag: saved.virtualTag, reconnectPort: false)
            return
        }
        if let group = saved.reconnectGroup {
            try Physical.switchGroup(group, on: true, until: now() + 10)
        }
        let end = now() + (saved.reconnectGroup == nil ? 6 : 10)
        if let managed = saved.reconnect {
            // A timed-out set may still be in flight. Send an explicit on before retiring the journal.
            do {
                if let preset = saved.preset {
                    try restorePreset(preset, physical: managed, tag: saved.virtualTag)
                    return
                }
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
            guard screen.activeID == id && CGMainDisplayID() == id,
                  saved.reconnectGroup?.allSatisfy({ $0.activeID != nil }) != false
            else { throw DisplayError("Physical display went offline") }
            _ = try bd(["set"] + virtual + ["-connected=off"], until: end)
        }
        guard try bd(["get"] + virtual + ["-connected"], until: end) == "off",
              screen.activeID == id, CGMainDisplayID() == id else { throw DisplayError("Display recovery needs a retry") }
        if let group = saved.reconnectGroup { try Physical.restorePositions(group) }
        try FileManager.default.removeItem(at: journal)
    }
}
