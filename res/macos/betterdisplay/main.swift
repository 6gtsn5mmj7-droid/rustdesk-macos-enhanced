// One launchd-managed process owns all display mutations and all connection leases.
import AppKit
import Darwin

let directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".rustdesk-betterdisplay")
let settingsFile = directory.appendingPathComponent("settings.json")
let socketFile = directory.appendingPathComponent("control.sock")
private var stopping: sig_atomic_t = 0

func logFailure(_ error: Error) {
    FileHandle.standardError.write(Data("BetterDisplay: \(error)\n".utf8))
}

func inConsoleSession() -> Bool {
    var info = stat()
    return stat("/dev/console", &info) == 0 && info.st_uid == getuid()
}

func listener() throws -> Int32 {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let path = socketFile.path.utf8CString
    let capacity = MemoryLayout.size(ofValue: addr.sun_path)
    guard path.count <= capacity else { throw DisplayError("Control socket path is too long") }
    withUnsafeMutableBytes(of: &addr.sun_path) { dest in dest.copyBytes(from: path.map { UInt8(bitPattern: $0) }) }
    let size = socklen_t(MemoryLayout<sockaddr_un>.size)
    addr.sun_len = UInt8(size)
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
    var deadline = now() + 2
    init(_ fd: Int32) { self.fd = fd }
    deinit { close(fd) }
}

final class Agent {
    let displays: Displays
    var clients = [Int32: Client]()
    var retryAt = 0.0
    var lastError = ""

    init(_ displays: Displays) { self.displays = displays }

    var hasLease: Bool { clients.values.contains { $0.active } }

    func recover() {
        guard !hasLease, displays.pending, inConsoleSession(), now() >= retryAt else { return }
        do {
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
                retryAt = now() + 1.5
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
            let checkAutoSwitch = header == 0xff
            let prefix = checkAutoSwitch ? 2 : 1
            guard client.initial.count >= prefix else { return }
            let length = checkAutoSwitch ? client.initial[1] : header & 0x7f
            guard length > 0, length <= 64,
                  client.initial.count <= Int(length) + prefix else { remove(client); return }
            guard client.initial.count == Int(length) + prefix else { return }
            do {
                let controller = String(decoding: client.initial.dropFirst(prefix), as: UTF8.self)
                guard inConsoleSession(), let settings = try Settings.load(), settings.enabled,
                      let profile = settings.profiles.first(where: { $0.controller == controller }),
                      !checkAutoSwitch || profile.autoSwitch == true
                else { remove(client); return }
                let id = try displays.acquire(DisplayLayout(virtualTag: profile.virtualTag, physicalTag: profile.physicalTag,
                                                           disconnectPhysical: settings.disconnectPhysical,
                                                           resolution: header & 0x80 == 0 ? "1728x1080" : nil))
                client.active = true
                client.deadline = now() + 36
                var reply = id.bigEndian
                if write(client.fd, &reply, 4) != 4 { remove(client) }
            } catch { logFailure(error); remove(client); recover() }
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

    func run() throws -> Never {
        // Also prevents a second manually launched instance replacing the live socket.
        let lockFD = open(directory.appendingPathComponent("agent.lock").path, O_CREAT | O_RDWR, 0o600)
        guard lockFD >= 0, flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { throw DisplayError("Agent already running") }
        let server = try listener()
        signal(SIGPIPE, SIG_IGN)
        signal(SIGTERM) { _ in stopping = 1 }
        while stopping == 0 {
            autoreleasepool {
                if hasLease && displays.lostVirtualDisplay {
                    // A manual virtual disconnect must also give the local user their monitor back.
                    clients = clients.filter { !$0.value.active }
                    retryAt = 0
                }
                for client in Array(clients.values) where now() >= client.deadline || (client.active && !inConsoleSession()) {
                    remove(client)
                }
                recover()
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
                        if let client = clients[item.fd] { receive(client) }
                    }
                }
            }
        }
        if displays.pending && inConsoleSession() {
            do { try displays.restore() } catch { logFailure(error) }
        }
        unlink(socketFile.path)
        exit(0)
    }
}

do {
    umask(0o077)
    guard getuid() != 0 else { throw DisplayError("Run in the logged-in user's account") }
    let args = Array(CommandLine.arguments.dropFirst())
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                           attributes: [.posixPermissions: 0o700])
    if args.first == "--configure" {
        guard (4...5).contains(args.count), let v = Int(args[2]), let p = Int(args[3])
        else { throw DisplayError("Expected --configure CONTROLLER_ID VIRTUAL_TAG PHYSICAL_TAG [NAME]") }
        guard try bd(["get", "-type=VirtualScreen"] + select(v, definition: true) + ["-identifier=tagID"], until: now()+2) == String(v),
              try physicalDisplays(until: now()+2).contains(where: { $0.tag == p })
        else { throw DisplayError("Check the virtual definition and connected physical display tag IDs") }
        try Settings.savePairing(controller: args[1], virtualTag: v, physicalTag: p, name: args.count == 5 ? args[4] : nil)
    } else if args.isEmpty {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let menu = AgentMenu()
        app.delegate = menu
        DispatchQueue.global(qos: .userInitiated).async {
            do { try Agent(Displays(directory: directory)).run() }
            catch { logFailure(error); exit(1) }
        }
        withExtendedLifetime(menu) { app.run() }
    } else { throw DisplayError("Unknown agent argument") }
} catch { logFailure(error); exit(1) }
