import Foundation

/// MacLucent's control socket (like Hyprland's `.socket.sock`), used by `mlctl`.
///
/// Each instance listens on `<user temp dir>/maclucent/<pid>.sock` and hands its path to its
/// terminals as `MACLUCENT_SOCKET`, so a command always reaches the instance it was typed in —
/// test instances never take over the user's. The main instance (not a scripted test run) also
/// points `default.sock` at its socket, for `mlctl` run from outside MacLucent.
///
/// Protocol: the client sends one JSON object `{"args": [...], "cwd": "...", "terminal": "..."}`
/// and closes its write side; the reply is `{"status": n, "stdout": "...", "stderr": "..."}`.
/// Connections are accepted and read off the main thread; commands run on the main actor.
final class ControlServer: @unchecked Sendable {
    struct Request {
        let args: [String]
        let cwd: String?
        /// `MACLUCENT_TERMINAL` of the terminal the command ran in, if any.
        let terminal: String?
    }

    struct Reply {
        var status: Int32 = 0
        var stdout = ""
        var stderr = ""

        static func ok(_ out: String = "") -> Reply { Reply(stdout: out.isEmpty || out.hasSuffix("\n") ? out : out + "\n") }
        static func error(_ message: String, status: Int32 = 1) -> Reply { Reply(status: status, stderr: message + "\n") }
    }

    let path: String
    private let defaultLink: String?
    private let fd: Int32
    private let source: DispatchSourceRead
    private let queue = DispatchQueue(label: "maclucent.control", attributes: .concurrent)
    private let handler: @MainActor (Request) -> Reply

    static var directory: String {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        let tmp = confstr(_CS_DARWIN_USER_TEMP_DIR, &buf, buf.count) > 0 ? String(cString: buf) : NSTemporaryDirectory()
        return (tmp as NSString).appendingPathComponent("maclucent")
    }

    /// Starts listening; nil (and logged) if the socket can't be created.
    init?(isMainInstance: Bool, handler: @escaping @MainActor (Request) -> Reply) {
        let dir = Self.directory
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        Self.removeStaleSockets(in: dir)
        path = (dir as NSString).appendingPathComponent("\(getpid()).sock")
        unlink(path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
            NSLog("MacLucent: control socket path too long: \(path)")
            close(fd)
            return nil
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { dst in bytes.withUnsafeBytes { dst.copyBytes(from: $0) } }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, chmod(path, 0o600) == 0, listen(fd, 16) == 0 else {
            NSLog("MacLucent: control socket failed: \(String(cString: strerror(errno)))")
            close(fd)
            return nil
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        self.fd = fd
        self.handler = handler

        if isMainInstance {
            let link = (dir as NSString).appendingPathComponent("default.sock")
            unlink(link)
            symlink(path, link)
            defaultLink = link
        } else {
            defaultLink = nil
        }

        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptAll() }
        source.resume()
    }

    /// Removes the socket (and the default link if it is ours). Call when quitting.
    func stop() {
        source.cancel()
        close(fd)
        unlink(path)
        if let link = defaultLink,
           let target = try? FileManager.default.destinationOfSymbolicLink(atPath: link), target == path {
            unlink(link)
        }
    }

    /// Sockets left behind by instances that crashed or were killed.
    private static func removeStaleSockets(in dir: String) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] {
            guard name.hasSuffix(".sock"), let pid = Int32(name.dropLast(5)) else { continue }
            if kill(pid, 0) != 0 && errno == ESRCH { unlink((dir as NSString).appendingPathComponent(name)) }
        }
        let link = (dir as NSString).appendingPathComponent("default.sock")
        if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: link),
           !FileManager.default.fileExists(atPath: target) {
            unlink(link)
        }
    }

    private func acceptAll() {
        while true {
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            // Only this user's processes (the directory is private too).
            var uid: uid_t = 0, gid: gid_t = 0
            guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else { close(client); continue }
            queue.async { [weak self] in self?.serve(client) }
        }
    }

    private func serve(_ client: Int32) {
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var nosigpipe: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, socklen_t(MemoryLayout<Int32>.size))

        var data = Data()
        var buf = [UInt8](repeating: 0, count: 16384)
        while data.count < 4 << 20 {
            let n = read(client, &buf, buf.count)
            if n <= 0 { break }
            data.append(buf, count: n)
            if buf[n - 1] == 0x0A { break } // one request per line
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let args = obj["args"] as? [String] else {
            Self.respond(client, .error("mlctl: malformed request"))
            return
        }
        let request = Request(args: args, cwd: obj["cwd"] as? String, terminal: obj["terminal"] as? String)
        let handler = self.handler, queue = self.queue
        DispatchQueue.main.async {
            let reply = MainActor.assumeIsolated { handler(request) }
            queue.async { Self.respond(client, reply) }
        }
    }

    private static func respond(_ client: Int32, _ reply: Reply) {
        let obj: [String: Any] = ["status": Int(reply.status), "stdout": reply.stdout, "stderr": reply.stderr]
        if let data = try? JSONSerialization.data(withJSONObject: obj) {
            data.withUnsafeBytes { raw in
                var off = 0
                while off < raw.count {
                    let n = write(client, raw.baseAddress! + off, raw.count - off)
                    if n <= 0 { break }
                    off += n
                }
            }
        }
        close(client)
    }
}
