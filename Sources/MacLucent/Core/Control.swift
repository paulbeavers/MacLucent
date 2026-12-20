import AppKit

/// The commands behind `mlctl` (and `xdg-open` / `notify-send`), modelled on hyprctl:
/// `dispatch <dispatcher> [arg]` drives the window manager, `clients` / `workspaces` /
/// `activewindow` report state (`-j` for JSON), `open` and `notify` back the Linux commands.
@MainActor
enum Control {
    typealias Request = ControlServer.Request
    typealias Reply = ControlServer.Reply

    static let usage = """
    usage: mlctl [-j] <command> [args…]

    commands:
      open <url | file>            open a URL in a browser tile; Markdown in the viewer; files in their app (also: xdg-open)
      notify [options] <summary> [body]
                                   show a notification (also: notify-send)
                                   -u, --urgency low|normal|critical   -t, --expire-time <ms>
                                   -a, --app-name <name>               -p, --print-id
      dispatch <dispatcher> [arg]  run a window-manager action (see below); `dispatch` may be left out
      clients                      list windows
      workspaces                   list workspaces
      monitors                     list displays (each shows one workspace)
      activewindow                 the focused window
      apps                         app ids for `dispatch launch`
      binds                        keybindings from maclucent.conf
      reload                       reload ~/.config/maclucent/maclucent.conf and list problems
      version                      MacLucent version and build
      help                         this text

      -j                           JSON output (clients, workspaces, monitors, activewindow, apps, version)

    dispatchers:
      exec <command…>              new terminal tile running the command (in the current folder)
      run <command…>               run a command in the background (no tile; log: ~/Library/Logs/MacLucent/run.log)
      launch <app> [arg]           open an app: terminal [command], browser [url], files [folder], markdown [file], …
      workspace <n | +n | -n>      switch workspace (each display has its own 1–9)
      movetoworkspace <n>          move the focused window to workspace n of its display
      movefocus <l|r|u|d>          move focus (past the edge: to the next display)
      focusmonitor <n|l|r|u|d|+1|-1>
                                   focus a display (numbered left to right, see `monitors`)
      movetomonitor <n|l|r|u|d|+1|-1>
                                   move the focused window to a display's current workspace and follow it
      swapwindow <l|r|u|d>         swap the focused window with its neighbour
      focuswindow <id>             focus a window (ids from `clients`)
      closewindow <id>             close a window
      killactive                   close the focused window
      fullscreen                   toggle fullscreen for the focused window
      togglefloating               toggle the workspace between tiled and floating
      togglesplit                  toggle the split direction
      dismissnotify                dismiss all notifications

    In MacLucent's terminals, xdg-open, notify-send, wl-copy and wl-paste are on PATH too.
    """

    static func handle(_ request: Request, wm: WindowManager) -> Reply {
        var args = request.args
        let json = args.contains("-j") || args.contains("--json")
        args.removeAll { $0 == "-j" || $0 == "--json" }
        guard let command = args.first else { return .ok(usage) }
        let rest = Array(args.dropFirst())
        let source = request.terminal.flatMap { token in
            wm.allWindows.first { $0.app.hostedTerminal?.token == token }?.app
        }
        switch command {
        case "help", "-h", "--help": return .ok(usage)
        case "version": return version(json: json)
        case "open": return open(rest, cwd: request.cwd, wm: wm)
        case "notify": return notify(rest, source: source)
        case "dispatch": return dispatch(rest, cwd: request.cwd, wm: wm)
        case "clients": return .ok(json ? encode(wm.allWindows.map { client($0, wm: wm) }) : wm.allWindows.map { describe($0, wm: wm) }.joined(separator: "\n"))
        case "activewindow":
            guard let w = wm.current.focused else { return json ? .ok("{}") : .ok("no focused window") }
            return .ok(json ? encode(client(w, wm: wm)) : describe(w, wm: wm))
        case "workspaces": return workspaces(wm, json: json)
        case "monitors": return monitors(wm, json: json)
        case "reload":
            let errors = UserConfig.shared.load()
            guard UserConfig.path != nil else { return .error("no maclucent.conf for this instance") }
            return errors.isEmpty ? .ok("ok: \(UserConfig.shared.summary)")
                                  : Reply(status: 1, stdout: UserConfig.shared.summary + "\n", stderr: errors.joined(separator: "\n") + "\n")
        case "binds":
            let binds = UserConfig.shared.binds
            if json { return .ok(encode(binds.map { ["keys": $0.label, "dispatcher": $0.dispatcher, "args": $0.args] })) }
            return .ok(binds.map { "\($0.label.padding(toLength: 14, withPad: " ", startingAt: 0)) \($0.dispatcher) \($0.args)" }.joined(separator: "\n"))
        case "apps":
            let apps = AppRegistry.available.filter { $0.make != nil }
            if json { return .ok(encode(apps.map { ["id": $0.id, "name": $0.name] })) }
            return .ok(apps.map { $0.id.padding(toLength: 12, withPad: " ", startingAt: 0) + $0.name }.joined(separator: "\n"))
        default:
            // Shorthand: `mlctl workspace 2` = `mlctl dispatch workspace 2`.
            if dispatchers.contains(command) { return dispatch(args, cwd: request.cwd, wm: wm) }
            return .error("mlctl: unknown command '\(command)' (try: mlctl help)", status: 2)
        }
    }

    // MARK: open (xdg-open)

    static func open(_ args: [String], cwd: String?, wm: WindowManager) -> Reply {
        guard args.count == 1, let target = args.first, !target.isEmpty else {
            return .error("usage: xdg-open { file | URL }", status: 1)
        }
        if let url = URL(string: target), let scheme = url.scheme?.lowercased(), scheme.count > 1 {
            switch scheme {
            case "http", "https": wm.openURL(target)
            case "file": return openFile(url, wm: wm)
            default:
                guard NSWorkspace.shared.open(url) else { return .error("xdg-open: no app for \(scheme): URLs", status: 3) }
            }
            return .ok()
        }
        let expanded = (target as NSString).expandingTildeInPath
        let path = expanded.hasPrefix("/") ? expanded : ((cwd ?? NSHomeDirectory()) as NSString).appendingPathComponent(expanded)
        if FileManager.default.fileExists(atPath: path) {
            return openFile(URL(fileURLWithPath: path).standardizedFileURL, wm: wm)
        }
        // `xdg-open localhost:3000` / `example.com`: treat as a web address, like the address bar.
        let host = target.split(separator: "/").first.map(String.init) ?? target
        if !target.contains(" "), host.hasPrefix("localhost") || host.contains(".") {
            wm.openURL(target)
            return .ok()
        }
        return .error("xdg-open: no such file or URL: \(target)", status: 2)
    }

    /// Web pages and things WebKit shows well open in a browser tile; folders in a Files tile; the
    /// rest in their default Mac app.
    private static func openFile(_ url: URL, wm: WindowManager) -> Reply {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            return .error("xdg-open: no such file: \(url.path)", status: 2)
        }
        if isDir.boolValue, !NSWorkspace.shared.isFilePackage(atPath: url.path) {
            wm.openNew(FilesApp(manager: wm, path: url.path), appID: "files")
            return .ok()
        }
        if !isDir.boolValue, MarkdownApp.isMarkdown(url) {
            wm.openNew(MarkdownApp(manager: wm, url: url), appID: "markdown")
            return .ok()
        }
        if !isDir.boolValue, ["html", "htm", "xhtml", "svg", "pdf"].contains(url.pathExtension.lowercased()) {
            wm.openURL(url.absoluteString)
            return .ok()
        }
        guard NSWorkspace.shared.open(url) else { return .error("xdg-open: no app to open \(url.path)", status: 3) }
        return .ok()
    }

    // MARK: notify (notify-send)

    static func notify(_ args: [String], source: TileApp?) -> Reply {
        var urgency = Notifier.Urgency.normal
        var timeout: TimeInterval?
        var app: String?
        var printID = false
        var words: [String] = []
        var i = 0
        func value(_ opt: String) -> String? {
            if let eq = opt.firstIndex(of: "="), opt.hasPrefix("--") { return String(opt[opt.index(after: eq)...]) }
            i += 1
            return i < args.count ? args[i] : nil
        }
        while i < args.count {
            let a = args[i]
            let name = a.hasPrefix("--") ? String(a.split(separator: "=", maxSplits: 1)[0]) : a
            if !words.isEmpty || !a.hasPrefix("-") || a == "-" {
                words.append(a)
            } else if a == "--" {
                words.append(contentsOf: args[(i + 1)...])
                break
            } else {
                switch name {
                case "-u", "--urgency":
                    guard let v = value(a), let u = Notifier.Urgency(rawValue: v.lowercased()) else {
                        return .error("notify-send: urgency must be low, normal or critical", status: 1)
                    }
                    urgency = u
                case "-t", "--expire-time":
                    guard let v = value(a), let ms = Double(v) else { return .error("notify-send: -t needs milliseconds", status: 1) }
                    timeout = ms < 0 ? nil : ms / 1000 // -1 = default; 0 = until dismissed
                case "-a", "--app-name":
                    app = value(a)
                case "-i", "--icon", "-c", "--category", "-h", "--hint", "-r", "--replace-id", "-A", "--action":
                    _ = value(a) // accepted for compatibility; not shown
                case "-e", "--transient", "-w", "--wait":
                    break
                case "-p", "--print-id":
                    printID = true
                case "-?", "--help":
                    return .ok("usage: notify-send [-u low|normal|critical] [-t ms] [-a app-name] [-p] <summary> [body]")
                default:
                    return .error("notify-send: unknown option \(a)", status: 1)
                }
            }
            i += 1
        }
        guard let summary = words.first, !summary.isEmpty else {
            return .error("usage: notify-send [options] <summary> [body]", status: 1)
        }
        let body = words.dropFirst().joined(separator: " ")
        let id = Notifier.shared.post(summary: summary, body: body, app: app ?? "notify-send",
                                      urgency: urgency, timeout: timeout, source: source)
        return .ok(printID ? "\(id)" : "")
    }

    // MARK: dispatch

    /// Dispatcher names (for `mlctl dispatch` and maclucent.conf `bind` lines).
    static let dispatchers: Set<String> = [
        "exec", "run", "launch", "workspace", "movetoworkspace", "movefocus", "swapwindow", "focuswindow",
        "closewindow", "killactive", "fullscreen", "togglefloating", "togglesplit", "dismissnotify",
        "focusmonitor", "movetomonitor",
    ]

    /// Runs a shell command without a tile, with the same environment as MacLucent's terminals
    /// (mlctl on PATH, maclucent.conf env). Output is appended to ~/Library/Logs/MacLucent/run.log.
    static func runInBackground(_ command: String, cwd: String?) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: TerminalApp.shellPath)
        // A login-like bash so PATH matches the user's terminals; -c runs the command.
        p.arguments = ["--rcfile", TerminalApp.startupFile, "-i", "-c", command]
        var env: [String: String] = [:]
        for kv in TerminalApp.environment(shell: TerminalApp.shellPath, token: "run") {
            if let eq = kv.firstIndex(of: "=") { env[String(kv[..<eq])] = String(kv[kv.index(after: eq)...]) }
        }
        env["MACLUCENT_TERMINAL"] = nil
        p.environment = env
        let dir = cwd.map { ($0 as NSString).expandingTildeInPath } ?? NSHomeDirectory()
        p.currentDirectoryURL = URL(fileURLWithPath: FileManager.default.fileExists(atPath: dir) ? dir : NSHomeDirectory())
        let logDir = NSHomeDirectory() + "/Library/Logs/MacLucent"
        try? FileManager.default.createDirectory(atPath: logDir, withIntermediateDirectories: true)
        let logPath = logDir + "/run.log"
        if !FileManager.default.fileExists(atPath: logPath) { FileManager.default.createFile(atPath: logPath, contents: nil) }
        if let log = FileHandle(forWritingAtPath: logPath) {
            log.seekToEndOfFile()
            log.write("== \(Date()) $ \(command)\n".data(using: .utf8)!)
            p.standardOutput = log
            p.standardError = log
        }
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch {
            Notifier.shared.post(summary: "Couldn't run command", body: "\(command): \(error.localizedDescription)", urgency: .critical)
        }
    }

    static func dispatch(_ args: [String], cwd: String?, wm: WindowManager) -> Reply {
        guard let name = args.first else { return .error("usage: mlctl dispatch <dispatcher> [arg] (see mlctl help)", status: 2) }
        let rest = Array(args.dropFirst())
        let arg = rest.joined(separator: " ")
        func direction() -> Direction? {
            switch arg.lowercased() {
            case "l", "left": return .left
            case "r", "right": return .right
            case "u", "up", "t", "top": return .up
            case "d", "down", "b", "bottom": return .down
            default: return nil
            }
        }
        func window() -> TileWindow? { Int(arg).flatMap { id in wm.allWindows.first { $0.id == id } } }
        let badArg = Reply.error("mlctl: \(name): bad argument '\(arg)'", status: 2)

        switch name {
        case "exec":
            guard !arg.isEmpty else { return .error("usage: mlctl dispatch exec <command…>", status: 2) }
            wm.openTerminal(in: cwd, command: arg)
        case "run":
            guard !arg.isEmpty else { return .error("usage: mlctl dispatch run <command…>", status: 2) }
            runInBackground(arg, cwd: cwd)
        case "launch":
            let parts = arg.split(separator: " ", maxSplits: 1).map(String.init)
            guard let id = parts.first, AppRegistry.app(id) != nil else {
                return .error("mlctl: unknown app '\(arg)' (see mlctl apps)", status: 2)
            }
            wm.launch(id, argument: parts.count > 1 ? parts[1] : nil, cwd: cwd)
        case "workspace":
            if arg.hasPrefix("+") || arg.hasPrefix("-") {
                guard let d = Int(arg) else { return badArg }
                wm.switchRelative(d)
            } else {
                guard let n = Int(arg), wm.focusedMonitor.workspace(n) != nil else { return badArg }
                wm.switchTo(n)
            }
        case "movetoworkspace":
            guard let n = Int(arg), wm.focusedMonitor.workspace(n) != nil else { return badArg }
            wm.moveFocused(to: n)
        case "movefocus":
            guard let d = direction() else { return badArg }
            wm.focus(d)
        case "focusmonitor", "movetomonitor":
            let target: Monitor?
            if let d = direction() { target = wm.monitor(toward: d) }
            else if arg.hasPrefix("+") || arg.hasPrefix("-"), let n = Int(arg) { target = wm.monitor(relative: n) }
            else if let n = Int(arg), n >= 1, n <= wm.monitors.count { target = wm.monitorsLeftToRight[n - 1] }
            else { return badArg }
            guard let m = target else { return .ok() } // no display in that direction
            if name == "focusmonitor" { wm.focusMonitor(m) } else { wm.moveFocused(toMonitor: m) }
        case "swapwindow":
            guard let d = direction() else { return badArg }
            wm.swap(d)
        case "focuswindow":
            guard let w = window() else { return badArg }
            wm.focus(w)
        case "closewindow":
            guard let w = window() else { return badArg }
            wm.close(w)
        case "killactive": wm.closeFocused()
        case "fullscreen": wm.toggleFullscreen()
        case "togglefloating": wm.toggleFloating()
        case "togglesplit": wm.toggleSplit()
        case "dismissnotify": Notifier.shared.dismissAll()
        default:
            return .error("mlctl: unknown dispatcher '\(name)' (see mlctl help)", status: 2)
        }
        return .ok()
    }

    // MARK: State

    private static func client(_ w: TileWindow, wm: WindowManager) -> [String: Any] {
        let ws = wm.workspace(of: w)
        var o: [String: Any] = [
            "id": w.id, "app": w.appID ?? "", "title": w.app.title,
            "workspace": ws?.index ?? 0, "monitor": ws.flatMap { monitorNumber(wm.owner(of: $0), wm) } ?? 0,
            "focused": ws === wm.current && ws?.focused === w,
            "floating": ws?.mode == .floating, "fullscreen": ws?.fullscreen === w,
            "at": [Int(w.frame.minX), Int(w.frame.minY)], "size": [Int(w.frame.width), Int(w.frame.height)],
        ]
        if let t = w.app.hostedTerminal, let dir = t.currentDirectory { o["directory"] = dir }
        return o
    }

    private static func describe(_ w: TileWindow, wm: WindowManager) -> String {
        let c = client(w, wm: wm)
        var s = "Window \(w.id) -> \(w.app.title):\n"
        s += "\tapp: \(c["app"]!)\n\tworkspace: \(c["workspace"]!)\n"
        s += "\tfocused: \(c["focused"] as! Bool ? "yes" : "no")\n"
        s += "\tfloating: \(c["floating"] as! Bool ? "yes" : "no")\n"
        s += "\tfullscreen: \(c["fullscreen"] as! Bool ? "yes" : "no")\n"
        if let d = c["directory"] { s += "\tdirectory: \(d)\n" }
        return s
    }

    private static func monitorNumber(_ m: Monitor?, _ wm: WindowManager) -> Int? {
        m.flatMap { m in wm.monitorsLeftToRight.firstIndex { $0 === m } }.map { $0 + 1 }
    }

    /// Each display's workspaces that have windows or are shown (numbers repeat per display).
    private static func workspaces(_ wm: WindowManager, json: Bool) -> Reply {
        let many = wm.monitors.count > 1
        let list = wm.monitorsLeftToRight.flatMap { m in m.workspaces.filter { !$0.isEmpty || $0 === m.current } }
        let objs: [[String: Any]] = list.map { ws in
            var o: [String: Any] = ["id": ws.index, "windows": ws.windows.count,
                                    "mode": ws.mode == .floating ? "floating" : "tiled", "active": ws === wm.current,
                                    "shown": wm.isVisible(ws), "monitor": monitorNumber(wm.owner(of: ws), wm) ?? 0]
            if let f = ws.focused { o["focusedWindow"] = f.id }
            return o
        }
        if json { return .ok(encode(objs)) }
        return .ok(zip(list, objs).map { ws, o in
            let place = many ? " on monitor \(o["monitor"]!)" : ""
            let state = ws === wm.current ? " (active)" : (many && wm.isVisible(ws) ? " (shown)" : "")
            return "Workspace \(ws.index)\(place)\(state):\n\twindows: \(o["windows"]!)\n\tmode: \(o["mode"]!)\n"
        }.joined(separator: "\n"))
    }

    private static func monitors(_ wm: WindowManager, json: Bool) -> Reply {
        let list = wm.monitorsLeftToRight
        let objs: [[String: Any]] = list.enumerated().map { n, m in
            let f = m.window.frame
            return ["id": n + 1, "display": m.displayID, "workspace": m.current.index, "focused": m === wm.focusedMonitor,
                    "at": [Int(f.minX), Int(f.minY)], "size": [Int(f.width), Int(f.height)]]
        }
        if json { return .ok(encode(objs)) }
        return .ok(zip(list, objs).map { m, o in
            "Monitor \(o["id"]!)\(m === wm.focusedMonitor ? " (focused)" : ""):\n\tworkspace: \(o["workspace"]!)\n\tsize: \(Int(m.window.frame.width))x\(Int(m.window.frame.height))\n\tdisplay: \(m.displayID)\n"
        }.joined(separator: "\n"))
    }

    private static func version(json: Bool) -> Reply {
        let info = Bundle.main.infoDictionary ?? [:]
        let v = info["CFBundleShortVersionString"] as? String ?? "dev"
        let commit = info["MLGitCommit"] as? String ?? "dev build"
        if json { return .ok(encode(["version": v, "commit": commit, "pid": Int(getpid())])) }
        return .ok("\(Config.appName) \(v) (\(commit))")
    }

    private static func encode(_ obj: Any) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) else { return "null" }
        return String(decoding: d, as: UTF8.self)
    }
}
