import Foundation
import CoreGraphics
import ColorSync

struct DynamicMode: Decodable, Equatable {
    let width: Int
    let height: Int
    let retina: Bool
    let hz: Int

    var valid: Bool {
        (640...3072).contains(width) && (400...1920).contains(height) && width >= height &&
            width.isMultiple(of: 2) && height.isMultiple(of: 2) && (hz == 30 || hz == 60)
    }

    var pixels: Int { width * height * (retina ? 4 : 1) }

    func matches(_ id: CGDirectDisplayID) -> Bool {
        guard CGDisplayIsActive(id) > 0, CGDisplayIsInMirrorSet(id) == 0,
              let mode = CGDisplayCopyDisplayMode(id) else { return false }
        return matches(mode)
    }

    private func matches(_ mode: CGDisplayMode) -> Bool {
        let factor = retina ? 2 : 1
        return mode.width == width && mode.height == height &&
            mode.pixelWidth == width * factor && mode.pixelHeight == height * factor &&
            abs(mode.refreshRate - Double(hz)) < 0.5
    }

    // WindowServer may keep the old backing size when enabling Retina, e.g.
    // 1440×900 at 1× becomes 720×450 at 2×. Select only the exact new mode.
    func selectIfAvailable(_ id: CGDirectDisplayID) throws -> Bool {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        guard CGDisplayIsActive(id) > 0, CGDisplayIsInMirrorSet(id) == 0,
              let modes = CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode],
              let mode = modes.first(where: { matches($0) }) else { return false }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config
        else { throw DisplayError("Cannot start Retina mode selection") }
        guard CGConfigureDisplayWithDisplayMode(config, id, mode, nil) == .success
        else { CGCancelDisplayConfiguration(config); throw DisplayError("Cannot select exact Retina mode") }
        guard CGCompleteDisplayConfiguration(config, .forSession) == .success
        else { throw DisplayError("WindowServer rejected exact Retina mode") }
        return true
    }
}

struct DynamicRequest: Decodable, Equatable {
    let mode: String
    let screens: [DynamicMode]
    let vertical: Bool
    let disconnect: Bool
    let hdr: Bool
    let reportHDR: Bool?

    var valid: Bool {
        mode == "dynamic" && (1...3).contains(screens.count) && screens.allSatisfy(\.valid) &&
            screens.reduce(0) { $0 + $1.pixels } <= 32_000_000
    }
}

private final class NativeScreen {
    let id: CGDirectDisplayID
    private let handle: UnsafeMutableRawPointer

    init(slot: Int) throws {
        var value: UInt32 = 0
        // Give each slot one stable identity. Random serials accumulate offline
        // monitors in display managers and one ColorSync profile per login.
        let serial = 0x524400 + UInt32(slot)
        guard let object = RDCreateDisplay(UInt32(slot), serial, &value)
        else { throw DisplayError("Native virtual displays unavailable") }
        id = value
        handle = object
    }

    func apply(_ mode: DynamicMode, hdr: Bool) throws {
        guard mode.valid, RDApplyMode(handle, UInt32(mode.width), UInt32(mode.height), mode.retina, UInt32(mode.hz), hdr)
        else { throw DisplayError("Cannot apply requested virtual display mode") }
    }

    deinit { RDReleaseDisplay(handle) }
}

private struct SavedDisplay: Codable {
    let uuid: String
    let x: Int32
    let y: Int32

    var id: CGDirectDisplayID? { Physical(tag: 0, uuid: uuid).activeID }

    init(_ id: CGDirectDisplayID) throws {
        guard CGDisplayIsInMirrorSet(id) == 0, let value = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue()
        else { throw DisplayError("An existing display is mirrored or unidentified") }
        uuid = CFUUIDCreateString(nil, value) as String
        let origin = CGDisplayBounds(id).origin
        x = Int32(origin.x)
        y = Int32(origin.y)
    }
}

private struct DynamicJournal: Codable {
    let original: [SavedDisplay]
    var reconnect: Physical?
    var reconnectGroup: [Physical]?
    var onlyPhysicalDevice = false
    var disconnectBeforeVirtual: Bool?

    init() throws {
        var count: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        guard CGGetActiveDisplayList(UInt32(ids.count), &ids, &count) == .success,
              count > 0, count < ids.count, ids[0] == CGMainDisplayID()
        else { throw DisplayError("Cannot snapshot current display layout") }
        // The headless placeholder can briefly replace a waking port.
        // Its UUID will not be a usable recovery target once the monitor returns.
        if count == 1 && CGDisplayVendorNumber(ids[0]) == 0x756e6b6e && CGDisplayModelNumber(ids[0]) == 0x76697274 {
            throw DisplayError("Waiting for the physical display to wake")
        }
        original = try ids.prefix(Int(count)).map { try SavedDisplay($0) }
        guard Set(original.map(\.uuid)).count == original.count,
              zip(original, ids).allSatisfy({ $0.id == $1 })
        else { throw DisplayError("Ambiguous display identity") }
    }

    func save(_ file: URL) throws {
        try JSONEncoder().encode(self).write(to: file, options: .atomic)
        let handle = try FileHandle(forWritingTo: file)
        try handle.synchronize()
        try handle.close()
    }
}

private struct Placement {
    let id: CGDirectDisplayID
    let x: Int32
    let y: Int32

    var placed: Bool {
        CGDisplayIsActive(id) > 0 && CGDisplayBounds(id).origin == CGPoint(x: Int(x), y: Int(y))
    }

    static func apply(_ positions: [Placement], until end: Double) throws {
        guard let first = positions.first, now() < end else { throw DisplayError("No desktop to make primary") }
        func ready() -> Bool { CGMainDisplayID() == first.id && positions.allSatisfy(\.placed) }
        if ready() { return }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config
        else { throw DisplayError("Cannot begin virtual display layout") }
        for p in positions {
            guard CGConfigureDisplayOrigin(config, p.id, p.x, p.y) == .success
            else { CGCancelDisplayConfiguration(config); throw DisplayError("Cannot position display") }
        }
        guard CGCompleteDisplayConfiguration(config, .forSession) == .success
        else { throw DisplayError("Cannot commit display layout") }
        repeat {
            if ready() { return }
            usleep(40_000)
        } while now() < end
        throw DisplayError("WindowServer did not confirm the requested layout")
    }
}

// Only Agent's serial socket loop owns this object. Keep the physical fallback in
// the journal until the original desktop can safely outlive the native objects.
final class DynamicDisplays {
    let journal: URL
    private var screens = [NativeScreen]()
    private var current: DynamicRequest?
    private var original = [SavedDisplay]()
    private(set) var owner: String?
    private(set) var disconnected = false
    private var invalid = false
    var ids: [CGDirectDisplayID] { screens.map(\.id) }
    var pending: Bool { FileManager.default.fileExists(atPath: journal.path) }
    var lost: Bool { invalid || screens.contains { CGDisplayIsOnline($0.id) <= 0 } }

    init(directory: URL) { journal = directory.appendingPathComponent("dynamic-recovery.json") }

    private func verified(_ request: DynamicRequest) -> Bool {
        screens.count == request.screens.count && zip(screens, request.screens).allSatisfy { screen, mode in
            mode.matches(screen.id) && (RDDisplayHDRState(screen.id) == 1) == request.hdr
        }
    }

    private func waitForModes(_ request: DynamicRequest, until end: Double) throws {
        let settle = now() + 0.2
        var selected = Set<CGDirectDisplayID>()
        repeat {
            if verified(request) { return }
            if now() >= settle {
                for (screen, mode) in zip(screens, request.screens)
                    where !selected.contains(screen.id) && !mode.matches(screen.id) {
                    if try mode.selectIfAvailable(screen.id) { selected.insert(screen.id) }
                }
            }
            usleep(40_000)
        } while now() < end
        throw DisplayError("Virtual display size, Retina scale, HDR or refresh rate did not match the request")
    }

    private func arrange(_ request: DynamicRequest, until end: Double) throws {
        var x: Int32 = 0, y: Int32 = 0
        var positions = [Placement]()
        for (screen, mode) in zip(screens, request.screens) {
            positions.append(Placement(id: screen.id, x: x, y: y))
            if request.vertical { y += Int32(mode.height) } else { x += Int32(mode.width) }
        }
        // Keep each desktop touching the last one. When a physical screen
        // disappears it can leave a gap that WindowServer would close itself.
        for saved in original {
            if let id = saved.id {
                positions.append(Placement(id: id, x: x, y: y))
                let bounds = CGDisplayBounds(id)
                if request.vertical { y += Int32(bounds.height) } else { x += Int32(bounds.width) }
            }
        }
        try Placement.apply(positions, until: end)
        try waitForModes(request, until: end)
    }

    // Read-only mode. No pairing, BetterDisplay lookup or hot-plug operation.
    static func physicalTarget(waitForWake: Bool = false) -> CGDirectDisplayID? {
        let end = now() + 4.5
        repeat {
            let main = CGMainDisplayID()
            // RustDesk enumerates online displays. A sleeping monitor remains
            // online even when Quartz temporarily omits it from the active list.
            let hardware = PresetIdentity.online()?.filter {
                (CGDisplayIsActive($0) > 0 || (CGDisplayIsAsleep($0) > 0 && CGDisplayIsInMirrorSet($0) == 0))
                    && isPhysicalOutput($0) == true
            } ?? []
            if hardware.contains(main) { return main }
            if !hardware.isEmpty { return hardware.first { CGDisplayIsActive($0) > 0 } ?? hardware.first }
            guard waitForWake else { return nil }
            usleep(200_000)
        } while now() < end
        return nil
    }

    private func prepare(disconnect: Bool, until end: Double) throws -> (DynamicJournal, [Physical]) {
        while true {
            let state: DynamicJournal
            do { state = try DynamicJournal() }
            catch {
                guard now() + 0.25 < end else { throw error }
                usleep(250_000)
                continue
            }
            guard disconnect, FileManager.default.isExecutableFile(atPath: betterDisplay.path)
            else { return (state, []) }
            do {
                let ports = try physicalDisplays(until: end)
                guard ports.allSatisfy({ port in
                    guard let id = port.activeID else { return false }
                    return state.original.contains { $0.id == id }
                }) else { throw DisplayError("Physical screen list changed") }
                return (state, ports)
            } catch {
                if now() + 0.25 >= end {
                    // Native desktops still work without a usable port manager.
                    NSLog("BetterDisplay: keeping current outputs after %@", String(describing: error))
                    return (state, [])
                }
                usleep(250_000)
            }
        }
    }

    func acquire(_ request: DynamicRequest, controller: String,
                 allowDisconnect: Bool, rejoining: Bool, stillRequested: () -> Bool) throws {
        guard request.valid, !request.hdr || RDCanRequestHDR() else { throw DisplayError("Unsupported dynamic layout") }
        let turnOff = request.disconnect && allowDisconnect
        if let current {
            guard owner == controller, !disconnected || (turnOff && Physical.onlineHardware(excluding: ids)?.isEmpty == true),
                  !invalid, verified(current), screens.first?.id == CGMainDisplayID()
            else { throw DisplayError("A different display layout is already active") }
            // A transient canvas update is not persisted as the next login size.
            if current != request {
                guard rejoining else { throw DisplayError("Display in use") }
                try update(request)
            }
            return
        }
        guard !pending else { throw DisplayError("Dynamic recovery is pending") }
        let start = now()
        let end = start + (turnOff ? 12.5 : 8.5)
        var (state, ports) = try prepare(disconnect: turnOff, until: start + 4.5)
        if ports.count == 1 {
            state.onlyPhysicalDevice = (try? bd(["get", "-type=Display", "-objectType=display",
                                                 "-identifier=tagID"], until: end)) == String(ports[0].tag)
        }
        // Adding a virtual desktop first can make WindowServer load an SDR
        // link mode for the mixed display set, before we even change primary.
        // Only cross a headless interval for a single, recoverable HDR port
        // when BetterDisplay already allows disconnecting the last display.
        if state.onlyPhysicalDevice, state.original.count == 1, let port = ports.first,
           let id = port.activeID, id == CGMainDisplayID(), PresetIdentity.online() == [id],
           CGDisplayIsBuiltin(id) == 0, RDDisplayHDRState(id) == 1,
           CFPreferencesCopyAppValue("displayAllowDisconnectAll" as CFString,
                                     "pro.betterdisplay.BetterDisplay" as CFString) as? Bool == true {
            state.reconnect = port
            state.disconnectBeforeVirtual = true
        }
        guard stillRequested() else { throw DisplayError("Display request ended") }
        try state.save(journal)
        original = state.original
        if let port = state.reconnect {
            guard stillRequested(), now() + 2 < end, let id = port.activeID,
                  id == CGMainDisplayID(), PresetIdentity.online() == [id],
                  isPhysicalOutput(id) == true, CGDisplayIsInMirrorSet(id) == 0
            else { throw DisplayError("Physical desktop changed before disconnect") }
            try Physical.switchGroup([port], on: false, until: end - 2)
            guard stillRequested(), port.onlineID == nil, Physical.onlineHardware()?.isEmpty == true
            else { throw DisplayError("Cannot confirm physical disconnect before virtual activation") }
        }
        for (index, mode) in request.screens.enumerated() {
            let screen = try NativeScreen(slot: index + 1)
            screens.append(screen)
            try screen.apply(mode, hdr: request.hdr)
        }
        try waitForModes(request, until: end)
        try arrange(request, until: end)
        if state.disconnectBeforeVirtual == true {
            guard stillRequested(), verified(request), CGMainDisplayID() == screens.first?.id
            else { throw DisplayError("Virtual desktop unavailable after physical disconnect") }
        } else if !ports.isEmpty {
            guard ports.allSatisfy({ port in
                guard let id = port.activeID else { return false }
                return !ids.contains(id) && isPhysicalOutput(id) == true && CGDisplayIsInMirrorSet(id) == 0
            }), CGMainDisplayID() == screens.first?.id, verified(request), stillRequested()
            else { throw DisplayError("Cannot verify virtual primary and physical fallbacks") }
            if ports.count == 1 { state.reconnect = ports[0] }
            else { state.reconnectGroup = ports }
            try state.save(journal)
            guard stillRequested(), verified(request), CGMainDisplayID() == screens.first?.id
            else { throw DisplayError("Display request or topology changed before disconnect") }
            if ports.count == 1 {
                try ports[0].setConnected(false, until: end, dynamic: true)
            } else {
                try Physical.switchGroup(ports, on: false, until: end)
            }
            try arrange(request, until: end)
        }
        if !ports.isEmpty {
            guard ports.allSatisfy({ $0.onlineID == nil }),
                  Physical.onlineHardware(excluding: ids)?.isEmpty == true
            else { throw DisplayError("Physical output still online or type unknown") }
        }
        disconnected = !ports.isEmpty
        NSLog("RustDesk: verified %d dynamic screens, HDR=%d, disconnected %d physical displays",
              screens.count, request.hdr ? 1 : 0, ports.count)
        owner = controller
        current = request
    }

    func update(_ request: DynamicRequest) throws {
        guard let previous = current, request.valid, !request.hdr || RDCanRequestHDR(),
              request.screens.count == screens.count,
              request.disconnect == previous.disconnect, !invalid, CGMainDisplayID() == screens.first?.id
        else { throw DisplayError("Display count or physical policy requires reconnecting") }
        if previous == request && verified(previous) { return }
        do {
            for (screen, mode) in zip(screens, request.screens)
                where !mode.matches(screen.id) || (RDDisplayHDRState(screen.id) == 1) != request.hdr {
                try screen.apply(mode, hdr: request.hdr)
            }
            let end = now() + 2
            try waitForModes(request, until: end)
            try arrange(request, until: end)
            current = request
        } catch {
            do {
                for (screen, mode) in zip(screens, previous.screens) { try screen.apply(mode, hdr: previous.hdr) }
                let end = now() + 2
                try waitForModes(previous, until: end)
                try arrange(previous, until: end)
            } catch { invalid = true }
            throw error
        }
    }

    // If the operator replaced the only original display, the old UUID will
    // never return. This is safe only when we did not disconnect a port.
    private func replacementPrimary() -> CGDirectDisplayID? {
        var count: UInt32 = 0
        var active = [CGDirectDisplayID](repeating: 0, count: 16)
        guard CGGetActiveDisplayList(UInt32(active.count), &active, &count) == .success else { return nil }
        return active.prefix(Int(count)).first { id in
            !ids.contains(id) && CGDisplayIsInMirrorSet(id) == 0 &&
                !(CGDisplayVendorNumber(id) == 0x756e6b6e && CGDisplayModelNumber(id) == 0x76697274)
        }
    }

    private func reconnectOriginal(_ screen: Physical, state: DynamicJournal, until end: Double) throws {
        // A pending unplug still needs a confirmed on. Otherwise avoid
        // waiting for BetterDisplay's profile scan once Quartz is ready.
        let direct = state.disconnectBeforeVirtual == true
        guard state.original.count == 1, state.original[0].uuid == screen.uuid,
              direct || (screen.activeID == nil && !screens.isEmpty) else {
            try screen.setConnected(true, until: end, dynamic: true)
            return
        }
        // Restore the same single-display configuration in reverse. Never
        // wait indefinitely to reconnect if WindowServer delays removal.
        if direct, screen.onlineID == nil,
           let online = PresetIdentity.online(), Set(online) == Set(ids) {
            let deadline = now() + 1
            screens.removeAll()
            while online.contains(where: { CGDisplayIsOnline($0) > 0 }) && now() < deadline {
                usleep(20_000)
            }
        }
        _ = try bd(["set"] + screen.selector + ["-connected=on"], until: end, commandLimit: 7)
        var readySince: Double?
        repeat {
            if let id = screen.activeID, !ids.contains(id), CGDisplayIsOnline(id) > 0,
               CGDisplayIsInMirrorSet(id) == 0, let mode = CGDisplayCopyDisplayMode(id),
               mode.width > 0, mode.height > 0 {
                // HDMI can come back for half a second, then re-enumerate
                // after leaving the headless framebuffer. Keep the journal.
                if !direct { return }
                if let readySince {
                    if now() - readySince >= 0.8 { return }
                } else {
                    readySince = now()
                }
            } else {
                readySince = nil
            }
            usleep(40_000)
        } while now() < end
        throw DisplayError("Waiting for original physical display mode")
    }

    func restore() throws {
        guard pending else { return }
        current = nil
        owner = nil
        let state = try JSONDecoder().decode(DynamicJournal.self, from: Data(contentsOf: journal))
        let old = ids
        let end = now() + 8.5
        if let group = state.reconnectGroup {
            // A lost link must not strand other restored screens as secondaries.
            // Keep retrying the exact original UUIDs, never wake unrelated ports.
            try Physical.switchGroup(group, on: true, until: end)
        }
        if let screen = state.reconnect {
            do { try reconnectOriginal(screen, state: state, until: end) }
            catch {
                if let fallback = state.original.compactMap({ $0.id }).first {
                    _ = makePrimary(fallback)
                } else if state.onlyPhysicalDevice && hasOnlyHeadlessFramebuffer(until: now() + 1.6) {
                    _ = try bd(["perform", "-connectAllDisplays"], until: now() + 1.6)
                }
                throw error
            }
        }
        let originals = state.original.compactMap { screen in
            screen.id.map { Placement(id: $0, x: screen.x, y: screen.y) }
        }
        guard let first = originals.first?.id ?? (state.reconnect == nil ? replacementPrimary() : nil)
        else { throw DisplayError("Waiting for the original displays to return") }
        guard makePrimary(first) else { throw DisplayError("Cannot restore original primary") }
        // A successful BetterDisplay reconnect and readback can consume nearly
        // the entire CLI budget. WindowServer removal is a separate operation.
        let removalEnd = now() + 2.5
        if state.reconnectGroup?.allSatisfy({ $0.activeID != nil }) == false ||
            (state.reconnect != nil && state.reconnect?.activeID == nil) {
            throw DisplayError("Physical display changed before virtual display removal")
        }
        screens.removeAll()
        while old.contains(where: { CGDisplayIsOnline($0) > 0 }) && now() < removalEnd { usleep(40_000) }
        guard !old.contains(where: { CGDisplayIsOnline($0) > 0 }), CGDisplayIsActive(first) > 0
        else { throw DisplayError("Waiting for virtual display removal") }
        if originals.count == state.original.count {
            try Placement.apply(originals, until: removalEnd)
        }
        guard CGMainDisplayID() == first,
              state.reconnectGroup?.allSatisfy({ $0.activeID != nil }) != false,
              state.reconnect == nil || state.reconnect?.activeID != nil
        else { throw DisplayError("Physical primary changed during recovery") }
        if !originals.isEmpty {
            movePointerIfNeeded(to: first, physical: state.original.map { Physical(tag: 0, uuid: $0.uuid) })
        }
        try FileManager.default.removeItem(at: journal)
        original.removeAll()
        invalid = false
        disconnected = false
    }
}
