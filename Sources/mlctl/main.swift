// mlctl — MacLucent's command-line control, like Hyprland's hyprctl.
//
// One binary, several names (busybox style; the app bundle links them in Contents/Resources/bin,
// which MacLucent's terminals have on PATH):
//   mlctl <command> …   sent to MacLucent over its control socket
//   xdg-open <url|file>        → mlctl open …   (falls back to macOS `open`)
//   notify-send [opts] s [b]   → mlctl notify …
//   wl-copy [text…]            clipboard, via pbcopy (works without MacLucent running)
//   wl-paste [-n]              clipboard, via pbpaste
//
// The socket: $MACLUCENT_SOCKET (set in MacLucent's terminals, so a command always reaches the
// instance it runs in), else the main instance's link at <user temp dir>/maclucent/default.sock.
// Protocol: one JSON request {"args", "cwd", "terminal"} per connection, one JSON reply
// {"status", "stdout", "stderr"}.
import Foundation

let name = (CommandLine.arguments[0] as NSString).lastPathComponent
var args = Array(CommandLine.arguments.dropFirst())

func fail(_ message: String, _ code: Int32 = 1) -> Never {
    FileHandle.standardError.write((name + ": " + message + "\n").data(using: .utf8)!)
    exit(code)
}

/// Runs a tool with our stdin/stdout and exits with its status.
func run(_ path: String, _ arguments: [String] = [], input: Data? = nil) -> Never {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = arguments
    if let input {
        let pipe = Pipe()
        p.standardInput = pipe
        do { try p.run() } catch { fail("can't run \(path): \(error.localizedDescription)") }
        pipe.fileHandleForWriting.write(input)
        try? pipe.fileHandleForWriting.close()
    } else {
        do { try p.run() } catch { fail("can't run \(path): \(error.localizedDescription)") }
    }
    p.waitUntilExit()
    exit(p.terminationStatus)
}

func userTempDirectory() -> String {
    var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
    if confstr(_CS_DARWIN_USER_TEMP_DIR, &buf, buf.count) > 0 { return String(cString: buf) }
    return NSTemporaryDirectory()
}

var socketPath: String {
    if let s = ProcessInfo.processInfo.environment["MACLUCENT_SOCKET"], !s.isEmpty { return s }
    return (userTempDirectory() as NSString).appendingPathComponent("maclucent/default.sock")
}

/// Sends the request; nil when MacLucent isn't reachable.
func send(_ args: [String]) -> (status: Int32, stdout: String, stderr: String)? {
    var request: [String: Any] = ["args": args, "cwd": FileManager.default.currentDirectoryPath]
    if let t = ProcessInfo.processInfo.environment["MACLUCENT_TERMINAL"] { request["terminal"] = t }
    guard var payload = try? JSONSerialization.data(withJSONObject: request) else { return nil }
    payload.append(0x0A)

    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let path = Array(socketPath.utf8CString)
    guard path.count <= MemoryLayout.size(ofValue: addr.sun_path) else { fail("socket path too long: \(socketPath)") }
    withUnsafeMutableBytes(of: &addr.sun_path) { dst in
        path.withUnsafeBytes { dst.copyBytes(from: $0) }
    }
    let connected = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard connected == 0 else { return nil }

    var sent = 0
    while sent < payload.count {
        let n = payload.withUnsafeBytes { write(fd, $0.baseAddress! + sent, payload.count - sent) }
        if n <= 0 { return nil }
        sent += n
    }
    shutdown(fd, SHUT_WR)

    var reply = Data()
    var buf = [UInt8](repeating: 0, count: 65536)
    while true {
        let n = read(fd, &buf, buf.count)
        if n <= 0 { break }
        reply.append(buf, count: n)
    }
    guard let obj = try? JSONSerialization.jsonObject(with: reply) as? [String: Any] else {
        fail("no reply from MacLucent")
    }
    return (Int32(obj["status"] as? Int ?? 1), obj["stdout"] as? String ?? "", obj["stderr"] as? String ?? "")
}

func forward(_ args: [String]) -> Never {
    guard let r = send(args) else {
        fail("MacLucent isn't running (no control socket at \(socketPath))")
    }
    FileHandle.standardOutput.write(r.stdout.data(using: .utf8)!)
    FileHandle.standardError.write(r.stderr.data(using: .utf8)!)
    exit(r.status)
}

switch name {
case "xdg-open":
    guard args.count == 1 else { fail("usage: xdg-open { file | URL }", 1) }
    guard let r = send(["open"] + args) else { run("/usr/bin/open", args) } // outside MacLucent: macOS open
    FileHandle.standardError.write(r.stderr.data(using: .utf8)!)
    exit(r.status)
case "notify-send":
    forward(["notify"] + args)
case "wl-copy":
    // wl-copy TEXT… copies the arguments; otherwise stdin. -n / --trim-newline drops one trailing newline.
    var trim = false
    var words: [String] = []
    for a in args {
        switch a {
        case "-n", "--trim-newline": trim = true
        case "-o", "--paste-once", "-f", "--foreground", "-p", "--primary": break // no Mac equivalent
        case "-c", "--clear": run("/usr/bin/pbcopy", input: Data())
        default: words.append(a)
        }
    }
    var data = words.isEmpty ? FileHandle.standardInput.readDataToEndOfFile()
                             : words.joined(separator: " ").data(using: .utf8)!
    if trim, data.last == 0x0A { data.removeLast() }
    run("/usr/bin/pbcopy", input: data)
case "wl-paste":
    // pbpaste prints the text as is; wl-paste adds a newline unless -n / --no-newline.
    let noNewline = args.contains("-n") || args.contains("--no-newline")
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/pbpaste")
    let pipe = Pipe()
    p.standardOutput = pipe
    do { try p.run() } catch { fail("can't run pbpaste") }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    FileHandle.standardOutput.write(data)
    if !noNewline, data.last != 0x0A { FileHandle.standardOutput.write(Data([0x0A])) }
    exit(p.terminationStatus)
default:
    if args.isEmpty { args = ["help"] }
    forward(args)
}
