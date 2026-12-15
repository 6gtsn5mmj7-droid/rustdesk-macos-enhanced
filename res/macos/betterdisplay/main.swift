// One launchd-managed process owns all display mutations and all connection leases.
import AppKit
import Darwin

let directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".rustdesk-betterdisplay")
let settingsFile = directory.appendingPathComponent("settings.json")
private var stopping: sig_atomic_t = 0

func logFailure(_ error: Error) {
    FileHandle.standardError.write(Data("BetterDisplay: \(error)\n".utf8))
}

func inConsoleSession() -> Bool {
    var info = stat()
    return stat("/dev/console", &info) == 0 && info.st_uid == getuid()
}

func listener() throws -> Int32 {
    var addr = try controlAddress()
    let size = socklen_t(MemoryLayout<sockaddr_un>.size)
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw DisplayError("Cannot create control socket") }
    unlink(socketFile.path)
    let status = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, size) }
    }
    guard status == 0, listen(fd, 8) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
        close(fd)
        throw DisplayError("Cannot listen on control socket")
    }
    return fd
}

final class Client {
    let fd: Int32
    var initial = [UInt8]()
    var active = false
    var dynamic = false
    var deadline = now() + 2
    init(_ fd: Int32) { self.fd = fd }

    // A request can sit in the accept queue while the previous desktop is
    // being restored. Do not switch screens for a receiver that gave up.
    var awaitingReply: Bool {
        var byte: UInt8 = 0
        let result = recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
        return result < 0 && (errno == EWOULDBLOCK || errno == EAGAIN)
    }

    deinit { close(fd) }
}

final class Agent {
    let displays: Displays
    let dynamic = DynamicDisplays(directory: directory)
    var clients = [Int32: Client]()
    var retryAt = 0.0
    var lastError = ""
    private let managed: Bool
    private var receiver: pid_t?
    private var quitting = false

    init(_ displays: Displays, managed: Bool = false, receiver: pid_t? = nil) {
        self.displays = displays
        self.managed = managed
        self.receiver = receiver
    }

    var hasLease: Bool { clients.values.contains { $0.active } }

    private func control(_ client: Client) {
        guard client.initial.count >= 2 else { return }
        defer { remove(client) }
        guard client.initial.count == 2, client.awaitingReply, inConsoleSession(),
              let command = AgentControl.Command(rawValue: client.initial[1]) else { return }
        let busy = hasLease || displays.pending || dynamic.pending
        let status: String
        if command == .quit && !busy {
            quitting = true
            status = "stopped"
        } else if busy {
            status = hasLease ? "active" : "recovering"
        } else {
            do { status = try Settings.load()?.enabled == false ? "disabled" : "running" }
            catch { status = "invalid" }
        }
        if command == .settings {
            DispatchQueue.main.async { (NSApp.delegate as? AgentMenu)?.editSettings() }
        }
        let reply = Array(status.utf8)
        _ = write(client.fd, reply, reply.count)
    }

    func recover() {
        guard !hasLease, displays.pending || dynamic.pending, inConsoleSession(), now() >= retryAt else { return }
        do {
            if dynamic.pending { try dynamic.restore() }
            try displays.restore()
            lastError = ""
        } catch {
            retryAt = now() + 3
            let message = String(describing: error)
            if lastError != message { logFailure(error); lastError = message }
        }
    }

    func remove(_ client: Client, goodbye: Bool = false) {
        clients.removeValue(forKey: client.fd)
        if client.active && !hasLease {
            if goodbye {
                retryAt = 0
                recover()
            } else {
                // Give an already-reconnecting client time to inherit the same display.
                retryAt = now() + (client.dynamic ? 15 : 1.5)
            }
        }
        if goodbye {
            var ack: UInt8 = 1
            _ = write(client.fd, &ack, 1)
        }
    }

    func receive(_ client: Client) {
        var data = [UInt8](repeating: 0, count: 128)
        let count = read(client.fd, &data, data.count)
        if count < 0 && (errno == EWOULDBLOCK || errno == EINTR) { return }
        guard count > 0 else { remove(client); return }
        let bytes = data.prefix(count)
        if !client.active {
            client.initial.append(contentsOf: bytes)
            if client.initial.first == AgentControl.prefix { control(client); return }
            guard !managed || receiver != nil else { remove(client); return }
            if client.initial.first == 0 {
                guard client.initial.count >= 2 else { return }
                let length = Int(client.initial[1])
                guard length <= 128, client.initial.count <= length + 2 else { remove(client); return }
                guard client.initial.count == length + 2 else { return }
                if inConsoleSession() {
                    let id = String(bytes: client.initial.dropFirst(2), encoding: .utf8) ?? ""
                    do { try RecentController.record(id) } catch { logFailure(error) }
                }
                remove(client)
                return
            }
            guard let header = client.initial.first else { remove(client); return }
            if header == 0xfe { receiveDisplayRequest(client); return }
            let checkAutoSwitch = header == 0xff
            let prefix = checkAutoSwitch ? 2 : 1
            guard client.initial.count >= prefix else { return }
            let length = checkAutoSwitch ? client.initial[1] : header & 0x7f
            guard length > 0, length <= 64,
                  client.initial.count <= Int(length) + prefix else { remove(client); return }
            guard client.initial.count == Int(length) + prefix else { return }
            do {
                let controller = String(decoding: client.initial.dropFirst(prefix), as: UTF8.self)
                guard inConsoleSession(), ControllerProfile.validID(controller),
                      let settings = try Settings.load(), settings.enabled,
                      let profile = settings.profiles.first(where: { $0.controller == controller }),
                      !dynamic.pending, profile.dynamicOnly != true,
                      !checkAutoSwitch || profile.autoSwitch == true
                else { remove(client); return }
                guard client.awaitingReply else { remove(client); return }
                let layout = DisplayLayout(virtualTag: profile.virtualTag,
                                           disconnectPhysical: settings.disconnectPhysical,
                                           resolution: header & 0x80 == 0 ? "1728x1080" : nil)
                let id = try displays.acquire(layout) { inConsoleSession() && client.awaitingReply }
                client.active = true
                client.deadline = now() + 36
                var reply = id.bigEndian
                if write(client.fd, &reply, 4) != 4 { remove(client) }
            } catch { logFailure(error); remove(client); recover() }
            return
        }
        if client.dynamic {
            client.initial.append(contentsOf: bytes)
            receiveDynamicCommands(client)
            return
        }
        for byte in bytes {
            switch byte {
            case 72: client.deadline = now() + 36 // H
            case 82: remove(client, goodbye: true); return // R
            default: remove(client); return
            }
        }
    }

    // 0xfe, ID length, ID, big-endian payload length, payload. Older helpers
    // reject the reserved prefix without accidentally requesting a preset.
    private func receiveDisplayRequest(_ client: Client) {
        let bytes = client.initial
        guard bytes.count >= 2 else { return }
        let length = Int(bytes[1])
        guard (1...64).contains(length) else { remove(client); return }
        let start = 4 + length
        guard bytes.count >= start else { return }
        let size = Int(bytes[start - 2]) * 256 + Int(bytes[start - 1])
        guard (1...1024).contains(size), bytes.count <= start + size else { remove(client); return }
        guard bytes.count == start + size else { return }
        let rawID = bytes[2..<(2 + length)]
        guard rawID.allSatisfy({ (48...57).contains($0) }) else { remove(client); return }
        let id = String(decoding: rawID, as: UTF8.self)
        func decline(_ code: UInt8) {
            let reply: [UInt8] = [0, 0, 0, 0, code]
            _ = write(client.fd, reply, reply.count)
            remove(client)
        }
        do {
            let settings = try Settings.load() ?? Settings()
            guard inConsoleSession(), settings.enabled, client.awaitingReply else { decline(1); return }
            let payload = Data(bytes[start...])
            if payload == Data("physical".utf8) {
                guard let target = DynamicDisplays.physicalTarget(waitForWake: !hasLease && !displays.pending && !dynamic.pending)
                else { decline(2); return }
                var value = target.bigEndian
                _ = write(client.fd, &value, 4)
                remove(client)
                return
            }
            guard !displays.pending, dynamic.owner == nil || dynamic.owner == id
            else { decline(2); return }
            guard let request = try? JSONDecoder().decode(DynamicRequest.self, from: payload), request.valid
            else { decline(3); return }
            if request.hdr && !RDCanRequestHDR() { decline(5); return }
            // Pairings select presets. Dynamic sessions use the actual online
            // hardware inventory, never a list supplied by the controller.
            try dynamic.acquire(request, controller: id, allowDisconnect: settings.disconnectPhysical,
                                rejoining: !hasLease) { inConsoleSession() && client.awaitingReply }
            var reply = [UInt8]()
            for screen in dynamic.ids {
                withUnsafeBytes(of: screen.bigEndian) { reply.append(contentsOf: $0) }
            }
            // Keep the old SDR response bytes. Bit 1 confirms HDR only after
            // the actual mode was verified on every requested display.
            var flags: UInt8 = dynamic.disconnected ? 1 : 0
            if request.hdr { flags |= 2 }
            if request.reportHDR == true && RDCanRequestHDR() { flags |= 4 }
            reply.append(flags)
            client.initial.removeAll()
            client.active = true
            client.dynamic = true
            client.deadline = now() + 36
            if write(client.fd, reply, reply.count) != reply.count { remove(client, goodbye: true) }
        } catch {
            logFailure(error)
            // Do not tell the receiver to enumerate a half-created desktop.
            if !hasLease && dynamic.pending && dynamic.owner == nil { retryAt = 0; recover() }
            decline(4)
        }
    }

    private func receiveDynamicCommands(_ client: Client) {
        while let command = client.initial.first {
            switch command {
            case 72: // H
                client.initial.removeFirst()
                client.deadline = now() + 36
            case 82: // R
                remove(client, goodbye: true)
                return
            case 85: // U, big-endian length, JSON
                guard client.initial.count >= 3 else { return }
                let size = Int(client.initial[1]) * 256 + Int(client.initial[2])
                guard (1...1024).contains(size) else { remove(client, goodbye: true); return }
                guard client.initial.count >= 3 + size else { return }
                let data = Data(client.initial[3..<(3 + size)])
                client.initial.removeFirst(3 + size)
                var reply: UInt8 = 0
                do {
                    let settings = try Settings.load() ?? Settings()
                    if inConsoleSession(), settings.enabled, dynamic.owner != nil,
                       clients.values.filter({ $0.active }).count == 1 {
                        let request = try JSONDecoder().decode(DynamicRequest.self, from: data)
                        try dynamic.update(request)
                        reply = request.hdr ? 3 : 1
                    }
                } catch { logFailure(error) }
                if write(client.fd, &reply, 1) != 1 { remove(client, goodbye: true); return }
            default: remove(client, goodbye: true); return
            }
        }
    }

    func run() throws -> Never {
        // Also prevents a second manually launched instance replacing the live socket.
        let lockFD = open(directory.appendingPathComponent("agent.lock").path, O_CREAT | O_RDWR, 0o600)
        guard lockFD >= 0, flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { throw DisplayError("Agent already running") }
        let server = try listener()
        signal(SIGPIPE, SIG_IGN)
        signal(SIGTERM) { _ in stopping = 1 }
        while stopping == 0 && !quitting {
            autoreleasepool {
                if let pid = receiver, kill(pid, 0) != 0 {
                    receiver = nil
                    clients.removeAll()
                    retryAt = 0
                }
                if hasLease && (displays.lostVirtualDisplay || dynamic.lost) {
                    // A manual virtual disconnect must also give the local user their monitor back.
                    clients = clients.filter { !$0.value.active }
                    retryAt = 0
                }
                for client in Array(clients.values) where now() >= client.deadline || (client.active && !inConsoleSession()) {
                    remove(client, goodbye: client.dynamic)
                }
                recover()
                if managed && receiver == nil && !displays.pending && !dynamic.pending {
                    // A replacement server may have started while restoring.
                    // Its kickstart won't relaunch an already running job.
                    receiver = AgentControl.receiverPID()
                    if receiver == nil { quitting = true; return }
                }
                var fds = [pollfd(fd: server, events: Int16(POLLIN), revents: 0)] +
                    clients.keys.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
                let count = poll(&fds, nfds_t(fds.count), 250)
                if count > 0 {
                    // Accept before processing EOF, so a replacement can join the running layout.
                    if fds[0].revents & Int16(POLLIN) != 0 {
                        let fd = accept(server, nil, nil)
                        if fd >= 0 {
                            var uid: uid_t = 0, gid: gid_t = 0
                            if clients.count < 32 && getpeereid(fd, &uid, &gid) == 0 &&
                                (uid == getuid() || uid == 0) && fcntl(fd, F_SETFL, O_NONBLOCK) == 0 {
                                clients[fd] = Client(fd)
                            } else { close(fd) }
                        }
                    }
                    for item in fds.dropFirst() where item.revents != 0 {
                        if quitting || stopping != 0 { break }
                        if let client = clients[item.fd] { receive(client) }
                    }
                }
            }
        }
        if dynamic.pending && inConsoleSession() {
            do { try dynamic.restore() } catch { logFailure(error) }
        }
        if displays.pending && inConsoleSession() {
            do { try displays.restore() } catch { logFailure(error) }
        }
        unlink(socketFile.path)
        // launchd retries abnormal termination or incomplete recovery only.
        exit(displays.pending || dynamic.pending ? 1 : 0)
    }
}

do {
    umask(0o077)
    guard getuid() != 0 else { throw DisplayError("Run in the logged-in user's account") }
    let args = Array(CommandLine.arguments.dropFirst())
    if args.count == 1, ["--status", "--start", "--settings", "--quit"].contains(args[0]) {
        print(try AgentControl.manage(args[0]))
        exit(0)
    }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                           attributes: [.posixPermissions: 0o700])
    if args.first == "--configure" {
        guard (3...5).contains(args.count), let v = Int(args[2]), v > 0,
              let p = Int(args.count >= 4 ? args[3] : "0"), p >= 0
        else { throw DisplayError("Expected --configure CONTROLLER_ID VIRTUAL_TAG [0 [NAME]]") }
        guard try bd(["get", "-type=VirtualScreen"] + select(v, definition: true) + ["-identifier=tagID"], until: now()+2) == String(v)
        else { throw DisplayError("Check the virtual definition tag ID") }
        if p > 0 {
            FileHandle.standardError.write(Data("Legacy physical tag retained only for older helpers.\n".utf8))
        }
        try Settings.savePairing(controller: args[1], virtualTag: v, physicalTag: p, name: args.count == 5 ? args[4] : nil)
    } else if args.isEmpty || args == ["--managed"] {
        let managed = !args.isEmpty
        let receiver = managed ? AgentControl.receiverPID() : nil
        if managed && receiver == nil && !AgentControl.hasJournal { exit(0) }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let menu = AgentMenu()
        app.delegate = menu
        DispatchQueue.global(qos: .userInitiated).async {
            do { try Agent(Displays(directory: directory), managed: managed, receiver: receiver).run() }
            catch { logFailure(error); exit(1) }
        }
        withExtendedLifetime(menu) { app.run() }
    } else { throw DisplayError("Unknown agent argument") }
} catch { logFailure(error); exit(1) }
