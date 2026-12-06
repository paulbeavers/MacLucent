import AppKit

/// `~/.config/maclucent/maclucent.conf`: a hyprland.conf-style file for what Settings doesn't
/// cover — keybindings, startup commands, window rules and environment. Look and feel (gaps,
/// borders, theme, fonts) stays in Settings / settings.json, so the two never set the same value.
///
///     $editor = nvim                                   # variables, used as $editor
///     bind = MOD, G, exec, lazygit                     # MOD = MacLucent's modifier (⌘ or ⌥)
///     bind = MOD SHIFT, Z, run, open -a zoom.us        # run = background command, no tile
///     exec-once = [workspace 2; cwd ~/src/app] npm run dev
///     launch-once = [workspace 3 silent] browser http://localhost:3000
///     run-once = ~/bin/start-agent.sh
///     windowrule = workspace 4, app:containers
///     env = EDITOR, $editor
///     source = ~/.config/maclucent/more.conf
///
/// Bind dispatchers are `mlctl dispatch`'s. The file is watched: saving it reloads bindings,
/// rules and env (startup commands run once per launch). Problems show as a notification and in
/// `mlctl reload` / Settings. Scripted test runs read only `ML_CONFIG_FILE`, never the user's file.
@MainActor
final class UserConfig {
    static let shared = UserConfig()

    @MainActor struct Bind {
        let usesMod: Bool
        let flags: NSEvent.ModifierFlags
        let key: Key
        let dispatcher: String
        let args: String
        /// e.g. "MOD SHIFT, Z" as written, for listings.
        let written: String

        enum Key: Equatable { case char(String), code([UInt16]) }

        var modifierFlags: NSEvent.ModifierFlags {
            usesMod ? flags.union(Config.shared.mod) : flags
        }

        /// "⌥ ⇧ Z" — for the help sheet.
        var label: String {
            let f = modifierFlags
            var parts: [String] = []
            if f.contains(.control) { parts.append("⌃") }
            if f.contains(.option) { parts.append("⌥") }
            if f.contains(.shift) { parts.append("⇧") }
            if f.contains(.command) { parts.append("⌘") }
            parts.append(written.split(separator: ",").last.map { $0.trimmingCharacters(in: .whitespaces).uppercased() } ?? "?")
            return parts.joined(separator: " ")
        }

        func matches(_ e: NSEvent) -> Bool {
            guard e.modifierFlags.intersection([.command, .shift, .option, .control]) == modifierFlags else { return false }
            switch key {
            case .code(let codes): return codes.contains(e.keyCode)
            case .char(let c): return e.charactersIgnoringModifiers?.lowercased() == c
            }
        }
    }

    /// `exec-once` (terminal tile running a command), `launch-once` (an app), `run-once` (background).
    struct Startup {
        enum Kind { case exec, launch, run }
        let kind: Kind
        let command: String
        let workspace: Int?
        let silent: Bool
        let cwd: String?
    }

    struct WindowRule {
        let app: String
        let workspace: Int
        let silent: Bool
    }

    private(set) var binds: [Bind] = []
    private(set) var startup: [Startup] = []
    private(set) var rules: [WindowRule] = []
    private(set) var env: [String: String] = [:]
    private(set) var errors: [String] = []
    private(set) var loaded = false

    private var lastContents: String?
    private var reloadPending = false

    static var isTestRun: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["ML_BACKGROUND"] != nil || CommandLine.arguments.contains("--snapshot")
    }

    /// nil = no user config for this run (a scripted test without ML_CONFIG_FILE).
    static var path: String? {
        if let p = ProcessInfo.processInfo.environment["ML_CONFIG_FILE"], !p.isEmpty { return p }
        if isTestRun { return nil }
        return Config.directory.appendingPathComponent("maclucent.conf").path
    }

    // MARK: Loading

    /// Reads the file (writing the commented template first if there is none). Returns the
    /// problems found; whatever parsed is used either way.
    @discardableResult
    func load() -> [String] {
        guard let path = Self.path else { return [] }
        if !FileManager.default.fileExists(atPath: path), !Self.isTestRun {
            try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                     withIntermediateDirectories: true)
            try? Self.template.write(toFile: path, atomically: true, encoding: .utf8)
        }
        var parser = Parser()
        parser.parse(file: path, depth: 0)
        binds = parser.binds
        startup = parser.startup
        rules = parser.rules
        env = parser.env
        errors = parser.errors
        lastContents = parser.contents
        loaded = true
        return errors
    }

    /// Reloads when the file changes. Editors either replace the file (seen on the folder) or
    /// write into it (seen on the file, e.g. nano, `>>`), so both are watched; the file watcher
    /// is re-armed after each change because a replaced file is a new inode. Contents are
    /// compared, so settings.json/session.json writes in the same folder don't reload.
    func startWatching(onReload: @escaping @MainActor ([String]) -> Void) {
        guard let path = Self.path, dirWatcher == nil else { return }
        self.onReload = onReload
        dirWatcher = watch((path as NSString).deletingLastPathComponent, events: [.write, .rename, .delete])
        fileWatcher = watch(path, events: [.write, .extend, .rename, .delete, .attrib])
    }

    private var dirWatcher: DispatchSourceFileSystemObject?
    private var fileWatcher: DispatchSourceFileSystemObject?
    private var onReload: (@MainActor ([String]) -> Void)?

    private func watch(_ path: String, events: DispatchSource.FileSystemEvent) -> DispatchSourceFileSystemObject? {
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: events, queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.changed() } }
        source.setCancelHandler { close(fd) }
        source.resume()
        return source
    }

    private func changed() {
        guard !reloadPending, let path = Self.path else { return }
        reloadPending = true
        // Let the editor finish writing.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.reloadPending = false
                self.fileWatcher?.cancel()
                self.fileWatcher = self.watch(path, events: [.write, .extend, .rename, .delete, .attrib])
                var probe = Parser()
                probe.parse(file: path, depth: 0)
                guard probe.contents != self.lastContents else { return }
                self.onReload?(self.load())
            }
        }
    }

    func binding(for e: NSEvent) -> Bind? {
        binds.last { $0.matches(e) } // later lines win, like Hyprland
    }

    func rule(for appID: String) -> WindowRule? {
        rules.last { $0.app == appID }
    }

    var summary: String {
        guard loaded else { return "not loaded" }
        var parts: [String] = []
        parts.append("\(binds.count) binding\(binds.count == 1 ? "" : "s")")
        parts.append("\(startup.count) startup command\(startup.count == 1 ? "" : "s")")
        if !rules.isEmpty { parts.append("\(rules.count) window rule\(rules.count == 1 ? "" : "s")") }
        if !errors.isEmpty { parts.append("\(errors.count) problem\(errors.count == 1 ? "" : "s")") }
        return parts.joined(separator: " · ")
    }

    // MARK: Parsing

    @MainActor private struct Parser {
        var binds: [Bind] = []
        var startup: [Startup] = []
        var rules: [WindowRule] = []
        var env: [String: String] = [:]
        var errors: [String] = []
        var vars: [String: String] = [:]
        /// All text read (main file + sources), to tell real changes from unrelated folder writes.
        var contents = ""

        mutating func parse(file: String, depth: Int) {
            let name = (file as NSString).lastPathComponent
            guard depth < 5 else { errors.append("\(name): source nested too deeply"); return }
            guard let text = try? String(contentsOfFile: file, encoding: .utf8) else {
                if depth > 0 || FileManager.default.fileExists(atPath: file) { errors.append("can't read \(file)") }
                return
            }
            contents += text
            var inSection = false
            for (i, raw) in text.components(separatedBy: .newlines).enumerated() {
                let at = "\(name):\(i + 1)"
                let line = Self.stripComment(raw).trimmingCharacters(in: .whitespaces)
                if line.isEmpty { continue }
                if inSection { if line.hasSuffix("}") || line == "}" { inSection = false }; continue }
                if line.hasSuffix("{") {
                    errors.append("\(at): sections like '\(line)' aren't supported — gaps, borders and colours are set in Settings")
                    inSection = true
                    continue
                }
                guard let eq = line.firstIndex(of: "=") else { errors.append("\(at): expected 'keyword = value'"); continue }
                let key = line[..<eq].trimmingCharacters(in: .whitespaces)
                let value = substitute(line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces))
                if key.hasPrefix("$") {
                    vars[String(key.dropFirst())] = value
                    continue
                }
                switch key {
                case "bind", "binde", "bindr":
                    if let b = Self.parseBind(value, at: at, errors: &errors) { binds.append(b) }
                case "exec-once", "launch-once", "run-once":
                    let kind: Startup.Kind = key == "exec-once" ? .exec : key == "launch-once" ? .launch : .run
                    if let s = Self.parseStartup(value, kind: kind, at: at, errors: &errors) { startup.append(s) }
                case "windowrule", "windowrulev2":
                    if let r = Self.parseRule(value, at: at, errors: &errors) { rules.append(r) }
                case "env":
                    let parts = value.split(separator: ",", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                    guard parts.count == 2, !parts[0].isEmpty else { errors.append("\(at): env = NAME, value"); continue }
                    env[parts[0]] = parts[1]
                case "source":
                    var p = (value as NSString).expandingTildeInPath
                    if !p.hasPrefix("/") { p = ((file as NSString).deletingLastPathComponent as NSString).appendingPathComponent(p) }
                    parse(file: p, depth: depth + 1)
                default:
                    errors.append("\(at): unknown keyword '\(key)' (bind, exec-once, launch-once, run-once, windowrule, env, source; appearance is in Settings)")
                }
            }
        }

        /// `#` starts a comment; `##` is a literal `#` (as in hyprland.conf).
        static func stripComment(_ s: String) -> String {
            let chars = Array(s)
            var out = ""
            var i = 0
            while i < chars.count {
                if chars[i] == "#" {
                    guard i + 1 < chars.count, chars[i + 1] == "#" else { break }
                    out.append("#")
                    i += 2
                    continue
                }
                out.append(chars[i])
                i += 1
            }
            return out
        }

        func substitute(_ s: String) -> String {
            guard s.contains("$") else { return s }
            var r = s
            for (k, v) in vars.sorted(by: { $0.key.count > $1.key.count }) {
                r = r.replacingOccurrences(of: "$" + k, with: v)
            }
            return r
        }

        static func parseBind(_ value: String, at: String, errors: inout [String]) -> Bind? {
            let parts = value.split(separator: ",", maxSplits: 3, omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count >= 3 else {
                errors.append("\(at): bind = MODS, KEY, dispatcher[, args]")
                return nil
            }
            var flags: NSEvent.ModifierFlags = []
            var usesMod = false
            for token in parts[0].uppercased().split(whereSeparator: { " _+".contains($0) }) {
                switch token {
                case "MOD", "MAINMOD": usesMod = true
                case "SUPER", "CMD", "COMMAND", "WIN", "LOGO": flags.insert(.command)
                case "ALT", "OPT", "OPTION", "META": flags.insert(.option)
                case "CTRL", "CONTROL": flags.insert(.control)
                case "SHIFT": flags.insert(.shift)
                default:
                    errors.append("\(at): unknown modifier '\(token)' (MOD, SUPER/CMD, ALT/OPTION, CTRL, SHIFT)")
                    return nil
                }
            }
            guard let key = parseKey(parts[1]) else {
                errors.append("\(at): unknown key '\(parts[1])'")
                return nil
            }
            let isFKey: Bool = { if case .code(let c) = key { return c.allSatisfy { fKeyCodes.contains($0) } }; return false }()
            if !usesMod, flags.subtracting(.shift).isEmpty, !isFKey {
                errors.append("\(at): a binding needs MOD, CMD, ALT or CTRL (otherwise it would swallow typing)")
                return nil
            }
            let dispatcher = parts[2].lowercased()
            guard Control.dispatchers.contains(dispatcher) else {
                errors.append("\(at): unknown dispatcher '\(parts[2])' (see mlctl help)")
                return nil
            }
            let args = parts.count > 3 ? parts[3] : ""
            return Bind(usesMod: usesMod, flags: flags, key: key, dispatcher: dispatcher, args: args,
                        written: parts[0] + ", " + parts[1])
        }

        static let fKeyCodes: Set<UInt16> = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]

        /// Letters match the typed character (any layout); other keys their US key code.
        static func parseKey(_ raw: String) -> Bind.Key? {
            let k = raw.uppercased()
            if k.count == 1, let c = k.first, c.isLetter { return .char(k.lowercased()) }
            let named: [String: [UInt16]] = [
                "1": [18], "2": [19], "3": [20], "4": [21], "5": [23], "6": [22], "7": [26], "8": [28], "9": [25], "0": [29],
                "RETURN": [36, 76], "ENTER": [36, 76], "TAB": [48], "SPACE": [49], "BACKSPACE": [51], "ESCAPE": [53], "ESC": [53],
                "DELETE": [117], "LEFT": [123], "RIGHT": [124], "DOWN": [125], "UP": [126],
                "HOME": [115], "END": [119], "PAGEUP": [116], "PAGE_UP": [116], "PAGEDOWN": [121], "PAGE_DOWN": [121],
                "F1": [122], "F2": [120], "F3": [99], "F4": [118], "F5": [96], "F6": [97], "F7": [98], "F8": [100],
                "F9": [101], "F10": [109], "F11": [103], "F12": [111],
                "MINUS": [27], "-": [27], "EQUAL": [24], "=": [24], "BRACKETLEFT": [33], "[": [33], "BRACKETRIGHT": [30], "]": [30],
                "SEMICOLON": [41], ";": [41], "APOSTROPHE": [39], "'": [39], "COMMA": [43], "PERIOD": [47], ".": [47],
                "SLASH": [44], "/": [44], "BACKSLASH": [42], "\\": [42], "GRAVE": [50], "`": [50],
            ]
            return named[k].map { .code($0) }
        }

        /// `[workspace 2 silent; cwd ~/src] command`
        static func parseStartup(_ value: String, kind: Startup.Kind, at: String, errors: inout [String]) -> Startup? {
            var rest = value
            var workspace: Int?, silent = false, cwd: String?
            if rest.hasPrefix("["), let close = rest.firstIndex(of: "]") {
                let inner = rest[rest.index(after: rest.startIndex)..<close]
                rest = String(rest[rest.index(after: close)...]).trimmingCharacters(in: .whitespaces)
                for rule in inner.split(separator: ";").map({ $0.trimmingCharacters(in: .whitespaces) }) where !rule.isEmpty {
                    let words = rule.split(separator: " ", maxSplits: 1).map(String.init)
                    switch words[0] {
                    case "workspace":
                        let args = words.count > 1 ? words[1].split(separator: " ").map(String.init) : []
                        guard let n = args.first.flatMap(Int.init), (1...9).contains(n) else {
                            errors.append("\(at): workspace needs a number 1–9")
                            return nil
                        }
                        workspace = n
                        silent = args.contains("silent")
                    case "silent": silent = true
                    case "cwd":
                        guard words.count > 1 else { errors.append("\(at): cwd needs a folder"); return nil }
                        cwd = (words[1] as NSString).expandingTildeInPath
                    default:
                        errors.append("\(at): unknown rule '\(rule)' (workspace N [silent], cwd PATH)")
                        return nil
                    }
                }
            }
            if kind == .launch {
                let app = rest.split(separator: " ").first.map(String.init) ?? ""
                guard AppRegistry.app(app)?.make != nil else {
                    errors.append("\(at): unknown app '\(app)' (see mlctl apps)")
                    return nil
                }
            }
            if kind == .run, rest.isEmpty { errors.append("\(at): run-once needs a command"); return nil }
            return Startup(kind: kind, command: rest, workspace: workspace, silent: silent, cwd: cwd)
        }

        /// `workspace N [silent], app:ID` (also `class:ID`).
        static func parseRule(_ value: String, at: String, errors: inout [String]) -> WindowRule? {
            let parts = value.split(separator: ",", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2 else { errors.append("\(at): windowrule = workspace N [silent], app:ID"); return nil }
            let words = parts[0].split(separator: " ").map(String.init)
            guard words.first == "workspace", words.count >= 2, let n = Int(words[1]), (1...9).contains(n) else {
                errors.append("\(at): only 'workspace N [silent]' rules are supported")
                return nil
            }
            let matcher = parts[1]
            guard let colon = matcher.firstIndex(of: ":"), ["app", "class"].contains(String(matcher[..<colon])) else {
                errors.append("\(at): match windows with app:ID (see mlctl apps)")
                return nil
            }
            let app = String(matcher[matcher.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            guard AppRegistry.app(app)?.make != nil else {
                errors.append("\(at): unknown app '\(app)' (see mlctl apps)")
                return nil
            }
            return WindowRule(app: app, workspace: n, silent: words.contains("silent"))
        }
    }

    // MARK: Startup

    /// Runs the `*-once` lines, in order. Call once, after session restore.
    func runStartup(wm: WindowManager) {
        for s in startup {
            switch s.kind {
            case .exec:
                wm.openTerminal(in: s.cwd, command: s.command.isEmpty ? nil : s.command, workspace: s.workspace, silent: s.silent)
            case .launch:
                let parts = s.command.split(separator: " ", maxSplits: 1).map(String.init)
                wm.launch(parts[0], argument: parts.count > 1 ? parts[1] : nil, cwd: s.cwd, workspace: s.workspace, silent: s.silent)
            case .run:
                Control.runInBackground(s.command, cwd: s.cwd)
            }
        }
    }

    // MARK: Template

    static let template = """
    # MacLucent config — ~/.config/maclucent/maclucent.conf
    #
    # Like hyprland.conf, for keybindings, startup commands, window rules and environment.
    # Look and feel (gaps, borders, theme, fonts) is set in Settings (Mod+,).
    # Saving this file reloads it; problems show as a notification and in `mlctl reload`.
    # Lines starting with # are comments (## is a literal #).

    # Variables
    # $editor = nvim

    # Keybindings: bind = MODS, KEY, dispatcher, args
    #   MODS: MOD (MacLucent's modifier, ⌘ or ⌥ — see Settings), CMD, ALT, CTRL, SHIFT
    #   KEY:  a letter, 0–9, F1–F12, RETURN, SPACE, TAB, LEFT/RIGHT/UP/DOWN, COMMA, PERIOD, SLASH, MINUS, …
    #   dispatchers (see `mlctl help`): exec (terminal tile running a command), run (background
    #   command, no tile), launch, workspace, movetoworkspace, movefocus, swapwindow, killactive,
    #   fullscreen, togglefloating, togglesplit, dismissnotify
    # Your bindings take precedence over MacLucent's own.
    #
    # bind = MOD, G, exec, lazygit
    # bind = MOD SHIFT, E, exec, $editor .
    # bind = MOD SHIFT, Z, run, open -a zoom.us
    # bind = CTRL ALT, B, launch, browser https://github.com

    # Startup (run once when MacLucent starts; [workspace N silent; cwd PATH] is optional):
    #   exec-once   = a terminal tile running a command
    #   launch-once = a MacLucent app (terminal, browser URL, scratchpad, ports, …)
    #   run-once    = a background command (no tile; output in ~/Library/Logs/MacLucent/run.log)
    # With "Restore windows on launch" on, these open in addition to the restored windows.
    #
    # exec-once = [workspace 2; cwd ~/src/myapp] npm run dev
    # launch-once = [workspace 2 silent] browser http://localhost:3000

    # Window rules: where an app opens
    # windowrule = workspace 3, app:browser
    # windowrule = workspace 9 silent, app:stats

    # Environment for terminals and commands
    # env = EDITOR, $editor

    # More files
    # source = ~/.config/maclucent/local.conf

    """
}
