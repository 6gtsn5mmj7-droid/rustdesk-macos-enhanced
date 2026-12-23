import Foundation
import CoreGraphics
import ColorSync
import IOKit
import CryptoKit

// The public online list drops disabled outputs. CoreDisplay may still describe
// their hardware, and a fully headless WindowServer may expose only unkn/virt.
private struct OutputDevice: Codable, Equatable {
    let vendor: UInt32
    let product: UInt32
    let serial: UInt32
    let transport: Int
    let location: String
    let builtin: Bool
}

private struct OutputLink: Codable, Equatable {
    let registryID: UInt64
    let path: String
    let vendor: UInt32
    let product: UInt32
    let edid: Data
}

private enum PortSystem {
    private typealias Enumerate = @convention(c) (UInt32, UnsafeMutablePointer<UInt32>, UnsafeMutablePointer<UInt32>) -> Int32
    private typealias SetEnabled = @convention(c) (CGDisplayConfigRef, UInt32, Bool) -> Int32
    private static let library = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY | RTLD_LOCAL)
    private static let enumerate: Enumerate? = {
        guard let library, let p = dlsym(library, "CGSGetDisplayList") else { return nil }
        return unsafeBitCast(p, to: Enumerate.self)
    }()
    private static let setEnabled: SetEnabled? = {
        guard let library, let p = dlsym(library, "CGSConfigureDisplayEnabled") else { return nil }
        return unsafeBitCast(p, to: SetEnabled.self)
    }()

    static var session: String? {
        guard let info = CGSessionCopyCurrentDictionary() as? [String: Any],
              let key = info["CGSSessionUniqueSessionUUID"] as? String, UUID(uuidString: key) != nil
        else { return nil }
        return key
    }

    static func known() -> Set<UInt32>? {
        var ids = [UInt32](repeating: 0, count: 32), count: UInt32 = 0
        guard let enumerate, setEnabled != nil, enumerate(32, &ids, &count) == 0,
              count > 0, count < 32 else { return nil }
        let result = Set(ids.prefix(Int(count)))
        return result.count == count && !result.contains(0) ? result : nil
    }

    static func uuid(_ id: UInt32) -> String? {
        guard let value = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, value) as String
    }

    static func device(_ id: UInt32) -> OutputDevice? {
        guard let info = outputInfo(id),
              (info["kCGDisplayIsVirtualDevice"] as? NSNumber)?.boolValue == false,
              (info["kCGDisplayIsAirPlay"] as? NSNumber)?.boolValue == false,
              let vendor = (info["DisplayVendorID"] as? NSNumber)?.uint32Value, vendor > 0,
              let product = (info["DisplayProductID"] as? NSNumber)?.uint32Value, product > 0
        else { return nil }
        return OutputDevice(vendor: vendor, product: product,
                            serial: (info["DisplaySerialNumber"] as? NSNumber)?.uint32Value ?? 0,
                            transport: (info["kDisplayTransportType"] as? NSNumber)?.intValue ?? 0,
                            location: info["IODisplayLocation"] as? String ?? "",
                            builtin: CGDisplayIsBuiltin(id) != 0)
    }

    static func links() -> [OutputLink]? {
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOPortTransportStateDisplayPort"),
                                           &it) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(it) }
        var result = [OutputLink]()
        while case let port = IOIteratorNext(it), port != 0 {
            defer { IOObjectRelease(port) }
            func property(_ key: String) -> Any? {
                IORegistryEntryCreateCFProperty(port, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
            }
            let bytes = property("EDID") as? Data
            let active = (property("Active") as? NSNumber)?.boolValue == true
            if !active && bytes == nil { continue }
            var registryID: UInt64 = 0
            guard active, let bytes, bytes.count >= 128,
                  property("HPD_StateDescription") as? String == "High",
                  let path = property("TransportDescription") as? String, !path.isEmpty,
                  IORegistryEntryGetRegistryEntryID(port, &registryID) == KERN_SUCCESS, registryID != 0
            else { return nil }
            result.append(OutputLink(registryID: registryID, path: path,
                                     vendor: UInt32(bytes[8]) << 8 | UInt32(bytes[9]),
                                     product: UInt32(bytes[11]) << 8 | UInt32(bytes[10]),
                                     edid: Data(SHA256.hash(data: bytes))))
        }
        return IOIteratorIsValid(it) != 0 ? result.sorted { $0.registryID < $1.registryID } : nil
    }

    static func change(_ ids: [UInt32], on: Bool, valid: () -> Bool) throws {
        var transaction: CGDisplayConfigRef?
        guard !ids.isEmpty, let setEnabled, valid(),
              CGBeginDisplayConfiguration(&transaction) == .success, let transaction
        else { throw DisplayError("Cannot begin native display change") }
        for id in ids {
            guard setEnabled(transaction, id, on) == 0 else {
                CGCancelDisplayConfiguration(transaction)
                throw DisplayError("Native display change rejected for \(id)")
            }
        }
        guard valid() else {
            CGCancelDisplayConfiguration(transaction)
            throw DisplayError("Display configuration changed before commit")
        }
        guard CGCompleteDisplayConfiguration(transaction, on ? .forSession : .forAppOnly) == .success
        else { throw DisplayError("WindowServer rejected native display change") }
    }
}

struct NativeOutputs: Codable {
    private struct Port: Codable, Equatable {
        let id: UInt32
        let uuid: String
        let device: OutputDevice

        var screen: Physical { Physical(tag: Int(id), uuid: uuid) }
    }

    private let session: String
    private let ports: [Port]
    private let links: [OutputLink]

    var count: Int { ports.count }

    // A numeric ID has no authority in a subsequent WindowServer session.
    // Retire stale work only once the new user desktop has usable hardware.
    func ownsSession(journal: URL) throws -> Bool {
        guard let current = PortSystem.session else { throw DisplayError("Waiting for the display session") }
        if current == session { return true }
        guard let hardware = Physical.onlineHardware(), hardware.contains(where: { CGDisplayIsActive($0) > 0 })
        else { throw DisplayError("Waiting for hardware in the new display session") }
        try FileManager.default.moveItem(at: journal, to: journal.appendingPathExtension("expired-" + UUID().uuidString))
        return false
    }

    // Removing the last virtual desktop hides offline ports from the private
    // list. Preserve that identity evidence if a cable changed during a lease.
    var linksIntact: Bool { PortSystem.links() == links }

    static func inventory() throws -> [Physical] {
        guard let hardware = Physical.onlineHardware() else { throw DisplayError("Unknown display type") }
        return try hardware.sorted().map { id in
            guard let uuid = PortSystem.uuid(id), !uuid.isEmpty, CGDisplayIsInMirrorSet(id) == 0,
                  CGDisplayIsActive(id) > 0, CGDisplayIsAsleep(id) == 0
            else { throw DisplayError("Physical display is not ready") }
            let origin = CGDisplayBounds(id).origin
            let screen = Physical(tag: Int(id), uuid: uuid, x: Int32(origin.x), y: Int32(origin.y))
            guard screen.activeID == id else { throw DisplayError("Ambiguous display identity") }
            return screen
        }
    }

    // Save all information needed to reconnect before changing the first output.
    // Never read display modes here. Doing so can cache a stale mode list in
    // the process that is about to create a CGVirtualDisplay.
    static func capture(_ physical: [Physical]) throws -> NativeOutputs {
        guard !physical.isEmpty, let session = PortSystem.session, let known = PortSystem.known(),
              let links = PortSystem.links() else { throw DisplayError("Native display control unavailable") }
        let ports = try physical.map { screen -> Port in
            guard let id = screen.activeID, known.contains(id), let device = PortSystem.device(id),
                  PortSystem.uuid(id) == screen.uuid, isPhysicalOutput(id) == true,
                  CGDisplayIsInMirrorSet(id) == 0, CGDisplayIsAsleep(id) == 0
            else { throw DisplayError("Physical display identity changed") }
            return Port(id: id, uuid: screen.uuid, device: device)
        }
        let external = ports.filter { !$0.device.builtin }
        let attached = links.map { UInt64($0.vendor) << 32 | UInt64($0.product) }
        let expected = external.map { UInt64($0.device.vendor) << 32 | UInt64($0.device.product) }
        guard Set(ports.map(\.id)).count == ports.count, Set(ports.map(\.uuid)).count == ports.count,
              Set(links.map(\.registryID)).count == links.count, links.count == external.count,
              attached.sorted() == expected.sorted()
        else { throw DisplayError("Cannot confirm physical cable inventory") }
        return NativeOutputs(session: session, ports: ports, links: links)
    }

    private func unchanged() -> Bool {
        guard PortSystem.session == session, PortSystem.links() == links,
              Physical.onlineHardware() == Set(ports.map(\.id)) else { return false }
        return ports.allSatisfy { port in
            port.screen.activeID == port.id && PortSystem.uuid(port.id) == port.uuid &&
                CGDisplayIsAsleep(port.id) == 0 && CGDisplayIsInMirrorSet(port.id) == 0 &&
                PortSystem.device(port.id) == port.device
        }
    }

    var disconnected: Bool {
        // A headless WindowServer returns -1 for a no-longer-listed ID.
        // Require a successful online inventory as well as the per-ID checks.
        ports.allSatisfy { CGDisplayIsOnline($0.id) <= 0 && $0.screen.onlineID == nil } &&
            Physical.onlineHardware()?.isEmpty == true
    }

    func disconnect(until end: Double, stillRequested: () -> Bool) throws {
        try PortSystem.change(ports.map(\.id), on: false) {
            now() < end && stillRequested() && unchanged()
        }
        repeat {
            guard stillRequested() else { throw DisplayError("Display request ended during native disconnect") }
            if disconnected { return }
            usleep(40_000)
        } while now() < end
        throw DisplayError("Could not verify all physical displays offline")
    }

    private func restoreIDs() -> [UInt32] {
        guard PortSystem.session == session, let known = PortSystem.known(),
              let online = PresetIdentity.online() else { return [] }
        let headless = online.count == 1 && CGDisplayVendorNumber(online[0]) == 0x756e6b6e &&
            CGDisplayModelNumber(online[0]) == 0x76697274
        let activeLinks = PortSystem.links()
        let sameLinks = activeLinks == links
        return ports.compactMap { port in
            guard port.screen.onlineID == nil, !online.contains(port.id), CGDisplayIsOnline(port.id) <= 0,
                  !known.contains(where: { $0 != port.id && PortSystem.uuid($0) == port.uuid }) else { return nil }
            // When only the synthetic framebuffer remains, even the private
            // inventory loses the old ID. Never use a naked ID across sessions,
            // on another cable, or with a different display plugged in.
            if !known.contains(port.id) { return headless && sameLinks ? port.id : nil }
            let key = PortSystem.uuid(port.id)
            if let key, key != port.uuid { return nil }
            guard let device = PortSystem.device(port.id), device.vendor == port.device.vendor,
                  device.product == port.device.product, device.transport == port.device.transport,
                  device.builtin == port.device.builtin,
                  device.serial == 0 || port.device.serial == 0 || device.serial == port.device.serial,
                  device.location.isEmpty || port.device.location.isEmpty || device.location == port.device.location
            else { return nil }
            if !sameLinks {
                guard device == port.device else { return nil }
                if key == nil && !device.builtin {
                    let matching = links.filter { $0.vendor == device.vendor && $0.product == device.product }
                    guard matching.count == 1, let link = matching.first, activeLinks?.contains(link) == true
                    else { return nil }
                }
            }
            return port.id
        }
    }

    // A locked session can put a freshly reconnected screen back to sleep
    // before the stability window ends. Sleep is online, not a failed hot-plug.
    var sleepingPrimary: UInt32? {
        guard ports.count == 1, let port = ports.first, let id = port.screen.onlineID,
              CGMainDisplayID() == id, CGDisplayIsAsleep(id) > 0,
              PresetIdentity.online() == [id], PortSystem.uuid(id) == port.uuid,
              CGDisplayIsInMirrorSet(id) == 0, isPhysicalOutput(id) == true else { return nil }
        return id
    }

    var restored: Bool {
        ports.allSatisfy { p in
            guard let id = p.screen.activeID else { return sleepingPrimary != nil }
            return CGDisplayIsOnline(id) > 0 && isPhysicalOutput(id) == true &&
                CGDisplayIsInMirrorSet(id) == 0 && PortSystem.uuid(id) == p.uuid
        }
    }

    func restore(until end: Double) throws {
        var attempted = Set<UInt32>()
        var readySince: Double?
        repeat {
            // WindowServer may publish the placeholder a little after the
            // virtual desktop disappears. Re-evaluate until it can be identified.
            if !restored && attempted.count < ports.count {
                let ids = restoreIDs().filter { !attempted.contains($0) }
                if !ids.isEmpty {
                    attempted.formUnion(ids)
                    do { try PortSystem.change(ids, on: true) { Set(ids).isSubset(of: restoreIDs()) } }
                    catch {
                        guard ids.count > 1 else { throw error }
                        // If one port rejects the group, restore other verified
                        // ports individually. Never repeat an off request.
                        for id in ids where restoreIDs().contains(id) {
                            do { try PortSystem.change([id], on: true) { restoreIDs().contains(id) } }
                            catch { NSLog("RustDesk: cannot reconnect port %u: %@", id, String(describing: error)) }
                        }
                    }
                }
            }
            if restored && ports.allSatisfy({ port in
                guard let id = port.screen.onlineID, let mode = CGDisplayCopyDisplayMode(id) else { return false }
                return mode.width > 0 && mode.height > 0
            }) {
                if let readySince {
                    if now() - readySince >= 0.8 { return }
                } else { readySince = now() }
            } else { readySince = nil }
            usleep(40_000)
        } while now() < end
        if let fallback = ports.compactMap({ $0.screen.activeID }).first { _ = makePrimary(fallback) }
        throw DisplayError("Waiting for the original hardware to return")
    }
}
