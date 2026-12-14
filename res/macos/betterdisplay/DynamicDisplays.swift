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

    var valid: Bool {
        mode == "dynamic" && !hdr && (1...3).contains(screens.count) && screens.allSatisfy(\.valid) &&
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

    func apply(_ mode: DynamicMode) throws {
        guard mode.valid, RDApplyMode(handle, UInt32(mode.width), UInt32(mode.height), mode.retina, UInt32(mode.hz))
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
    var onlyPhysicalDevice = false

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
        screens.count == request.screens.count && zip(screens, request.screens).allSatisfy { $1.matches($0.id) }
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
        throw DisplayError("Virtual mode, Retina scale or refresh rate did not match the request")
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

    static func physicalTarget(_ tag: Int) -> CGDirectDisplayID? {
        guard tag > 0 else { return nil }
        let end = now() + 4.5
        repeat {
            if let target = try? physicalDisplays(until: end).first(where: { $0.tag == tag })?.activeID {
                return target
            }
            usleep(200_000)
        } while now() < end
        return nil
    }

    private func prepare(physicalTag: Int?, until end: Double) throws -> (DynamicJournal, Physical?) {
        while true {
            do {
                var state = try DynamicJournal()
                guard let tag = physicalTag else { return (state, nil) }
                guard let screen = try physicalDisplays(until: end).first(where: { $0.tag == tag }),
                      let id = screen.activeID, state.original.contains(where: { $0.id == id }),
                      try bd(["get"] + screen.selector + ["-connected"], until: end) == "on"
                else { throw DisplayError("Configured physical screen not ready") }
                state.onlyPhysicalDevice = (try? bd(["get", "-type=Display", "-objectType=display",
                                                     "-identifier=tagID"], until: end)) == String(tag)
                return (state, screen)
            } catch {
                guard now() + 0.25 < end else { throw error }
                usleep(250_000)
            }
        }
    }

    func acquire(_ request: DynamicRequest, profile: ControllerProfile, allowDisconnect: Bool,
                 rejoining: Bool) throws {
        guard request.valid else { throw DisplayError("Unsupported dynamic layout") }
        let turnOff = request.disconnect && allowDisconnect && profile.physicalTag > 0
        if let current {
            guard owner == profile.controller, disconnected == turnOff,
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
        var (state, managed) = try prepare(physicalTag: turnOff ? profile.physicalTag : nil, until: start + 4.5)
        guard inConsoleSession() else { throw DisplayError("Console user changed") }
        try state.save(journal)
        original = state.original
        for (index, mode) in request.screens.enumerated() {
            let screen = try NativeScreen(slot: index + 1)
            screens.append(screen)
            try screen.apply(mode)
        }
        try waitForModes(request, until: end)
        try arrange(request, until: end)
        if let managed {
            guard let id = managed.activeID, !ids.contains(id), CGMainDisplayID() == screens.first?.id,
                  inConsoleSession() else { throw DisplayError("Cannot verify physical fallback") }
            state.reconnect = managed
            try state.save(journal)
            try managed.setConnected(false, until: end, dynamic: true)
            try arrange(request, until: end)
        }
        disconnected = turnOff
        owner = profile.controller
        current = request
    }

    func update(_ request: DynamicRequest) throws {
        guard let previous = current, request.valid, request.screens.count == screens.count,
              request.disconnect == previous.disconnect, !invalid, CGMainDisplayID() == screens.first?.id
        else { throw DisplayError("Display count or physical policy requires reconnecting") }
        if previous == request && verified(previous) { return }
        do {
            for (screen, mode) in zip(screens, request.screens) where !mode.matches(screen.id) {
                try screen.apply(mode)
            }
            let end = now() + 2
            try waitForModes(request, until: end)
            try arrange(request, until: end)
            current = request
        } catch {
            do {
                for (screen, mode) in zip(screens, previous.screens) { try screen.apply(mode) }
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

    func restore() throws {
        guard pending else { return }
        current = nil
        owner = nil
        let state = try JSONDecoder().decode(DynamicJournal.self, from: Data(contentsOf: journal))
        let end = now() + 8.5
        if let screen = state.reconnect {
            do { try screen.setConnected(true, until: end, dynamic: true) }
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
        let old = ids
        screens.removeAll()
        while old.contains(where: { CGDisplayIsOnline($0) > 0 }) && now() < removalEnd { usleep(40_000) }
        guard !old.contains(where: { CGDisplayIsOnline($0) > 0 }), CGDisplayIsActive(first) > 0
        else { throw DisplayError("Waiting for virtual display removal") }
        if originals.count == state.original.count {
            try Placement.apply(originals, until: removalEnd)
        }
        guard CGMainDisplayID() == first else { throw DisplayError("Physical primary changed during recovery") }
        if !originals.isEmpty {
            movePointerIfNeeded(to: first, physical: state.original.map { Physical(tag: 0, uuid: $0.uuid) })
        }
        try FileManager.default.removeItem(at: journal)
        original.removeAll()
        invalid = false
        disconnected = false
    }
}
