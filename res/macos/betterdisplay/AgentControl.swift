import Foundation
import Darwin

let socketFile = directory.appendingPathComponent("control.sock")

func controlAddress() throws -> sockaddr_un {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let path = socketFile.path.utf8CString
    let capacity = MemoryLayout.size(ofValue: addr.sun_path)
    guard path.count <= capacity else { throw DisplayError("Control socket path is too long") }
    withUnsafeMutableBytes(of: &addr.sun_path) { dest in dest.copyBytes(from: path.map { UInt8(bitPattern: $0) }) }
    addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    return addr
}

// Only installed, per-user helpers follow the background receiver. A copy run
// directly (e.g. from a development directory) has its own lifetime.
enum AgentControl {
    static let label = "org.rustdesk.enhanced.betterdisplay"
    static let job = "gui/\(getuid())/\(label)"
    static let plist = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    static let prefix: UInt8 = 0xfd  // rejected as an oversized ID by older agents

    enum Command: UInt8 { case status = 1, settings, quit }

    static var hasJournal: Bool {
        ["recovery.json", "dynamic-recovery.json"].contains {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
        }
    }

    private static func launchctl(_ args: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    // A registered job, a stale pid file or a foreground RustDesk window alone
    // does not mean the user's --server process is running.
    static func receiverPID() -> pid_t? {
        guard let info = launchctl(["print", "gui/\(getuid())/com.carriez.RustDesk_server"]) else { return nil }
        for line in info.split(separator: "\n") {
            let words = line.split(whereSeparator: \.isWhitespace)
            if words.count == 3, words[0] == "pid", words[1] == "=",
               let pid = pid_t(words[2]), pid > 1, kill(pid, 0) == 0 { return pid }
        }
        return nil
    }

    // Bounded, local-only controls. A timed-out quit must never execute later
    // when a slow display operation finally completes.
    static func send(_ command: Command) throws -> String {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw DisplayError("无法连接显示助手。") }
        defer { close(fd) }
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        var yes: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes))) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw DisplayError("无法设置显示助手连接。") }
        var addr = try controlAddress()
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if result != 0 && (errno == ENOENT || errno == ECONNREFUSED) { return "stopped" }
        var uid: uid_t = 0, gid: gid_t = 0
        let request = [prefix, command.rawValue]
        guard result == 0, getpeereid(fd, &uid, &gid) == 0, uid == getuid(),
              write(fd, request, request.count) == request.count, fcntl(fd, F_SETFL, 0) == 0
        else { throw DisplayError("无法连接当前账户的显示助手。") }
        var buffer = [UInt8](repeating: 0, count: 32)
        let length = read(fd, &buffer, buffer.count)
        guard length > 0 else { throw DisplayError("显示助手正在切换或恢复屏幕，请稍后重试。") }
        return String(decoding: buffer.prefix(length), as: UTF8.self)
    }

    static func manage(_ action: String) throws -> String {
        guard FileManager.default.fileExists(atPath: plist.path) else { return "missing" }
        guard let propertyList = try? PropertyListSerialization.propertyList(from: Data(contentsOf: plist),
                                                                              options: [], format: nil),
              let values = propertyList as? [String: Any], values["Label"] as? String == label,
              let arguments = values["ProgramArguments"] as? [String],
              arguments.first == directory.appendingPathComponent("display-agent").path,
              FileManager.default.isExecutableFile(atPath: arguments[0])
        else { return hasJournal ? "recovering" : "repair" }
        guard arguments.last == "--managed" else { return hasJournal ? "active" : "upgrade" }
        if action == "--start" {
            guard receiverPID() != nil else { return "waiting" }
            guard launchctl(["kickstart", job]) != nil else { throw DisplayError("启动失败，请重新安装显示助手。") }
            let end = now() + 6
            while now() < end {
                if let state = try? send(.status), state != "stopped" { return state }
                usleep(100_000)
            }
            throw DisplayError("显示助手启动超时，请检查登录项与后台项目。")
        }
        let command: Command = action == "--quit" ? .quit : (action == "--settings" ? .settings : .status)
        let state: String
        do { state = try send(command) }
        catch {
            if hasJournal { return "recovering" }
            throw error
        }
        if state == "stopped", hasJournal { return "recovering" }
        if action == "--status", !hasJournal, state != "active", state != "recovering",
           let installed = CFBundleCopyInfoDictionaryForURL(directory.appendingPathComponent("display-agent") as CFURL)
                as? [String: Any], installed["CFBundleIdentifier"] as? String == label,
           let old = installed["CFBundleVersion"] as? String, let previous = Int(old),
           let latest = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
           let bundled = Int(latest), previous < bundled { return "upgrade" }
        if state == "stopped", receiverPID() == nil { return "waiting" }
        return state
    }
}
