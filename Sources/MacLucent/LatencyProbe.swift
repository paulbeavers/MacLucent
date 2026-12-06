import AppKit
import SwiftTerm

/// Terminal view that filters PTY output (see `TerminalOutputFilter`) and exposes an output hook.
final class LucentTerminalView: LocalProcessTerminalView {
    var onData: (() -> Void)?
    private var outputFilter = TerminalOutputFilter()
    /// Debug aid: `ML_PTY_LOG=<file>` records the raw shell output.
    static let ptyLog: FileHandle? = ProcessInfo.processInfo.environment["ML_PTY_LOG"].flatMap { p in
        FileManager.default.createFile(atPath: p, contents: nil); return FileHandle(forWritingAtPath: p) }

    override func dataReceived(slice: ArraySlice<UInt8>) {
        Self.ptyLog?.write(Data(slice))
        if outputFilter.onWindowOp == nil {
            outputFilter.onWindowOp = { [weak self] params in
                MainActor.assumeIsolated { self?.answerWindowOp(params) }
            }
        }
        let filtered = outputFilter.filter(slice)
        if !filtered.isEmpty { super.dataReceived(slice: filtered) }
        onData?()
    }

    // MARK: Copy & paste
    //
    // SwiftTerm 1.10.1 pastes the clipboard verbatim. Terminals must send line breaks as CR (the
    // Return key): a pasted LF is ^J, which nano/pico treat as "justify" and many raw-mode programs
    // ignore, so multi-line pastes lost their newlines.

    override func paste(_ sender: Any) {
        guard let text = Self.pasteboardText(NSPasteboard.general) else { return }
        pasteText(text)
    }

    /// Sends `text` as a paste: line breaks → CR, wrapped in bracketed-paste markers when the
    /// program asked for them (with any end marker inside the text removed, so pasted text can't
    /// end the paste early and be run as typed input).
    func pasteText(_ text: String) {
        guard !text.isEmpty else { return }
        var s = text.replacingOccurrences(of: "\r\n", with: "\r").replacingOccurrences(of: "\n", with: "\r")
        if getTerminal().bracketedPasteMode {
            s = s.replacingOccurrences(of: "\u{1B}[201~", with: "")
            send(txt: "\u{1B}[200~" + s + "\u{1B}[201~")
        } else {
            send(txt: s)
        }
    }

    /// Clipboard text; files copied in Finder paste as their shell-quoted paths (like Terminal.app).
    static func pasteboardText(_ pb: NSPasteboard) -> String? {
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            return urls.map { shellQuoted($0.path) }.joined(separator: " ")
        }
        return pb.string(forType: .string)
    }

    static func shellQuoted(_ s: String) -> String {
        let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "/._-+,:@%="))
        if !s.isEmpty, s.unicodeScalars.allSatisfy({ safe.contains($0) }) { return s }
        return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    override func copy(_ sender: Any) {
        guard selectionActive else { return }
        let text = Self.cleanedSelection(getSelection() ?? "")
        guard !text.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    /// Selected text without trailing blanks on each line (cells a program cleared to spaces) and
    /// without trailing empty lines.
    static func cleanedSelection(_ s: String) -> String {
        var lines = s.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n").map { line in
            String(line.reversed().drop(while: { $0 == " " || $0 == "\u{A0}" }).reversed())
        }
        while lines.count > 1, lines.last?.isEmpty == true { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    // Right-click menu.
    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.addItem(withTitle: "Copy", action: #selector(copy(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "Paste", action: #selector(paste(_:)), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Select All", action: #selector(selectAll(_:)), keyEquivalent: "")
        menu.items.forEach { $0.target = self }
        return menu
    }

    // MARK: Notifications from programs (OSC 9, OSC 777)
    //
    // SwiftTerm 1.10.1 parses OSC 777 but its Mac view drops it, and uses OSC 9 only for
    // ConEmu's progress bar (`9;4;state;pct`). `OSC 9 ; text` (iTerm2/Ghostty/kitty style) and
    // `OSC 777 ; notify ; title ; body` (urxvt/foot style) become MacLucent notifications.
    // OSC 9 payloads that start with a number are ConEmu commands: 4 (progress) still goes to
    // SwiftTerm's progress bar, the rest (e.g. 9;9 = working directory) are ignored.
    var onNotify: ((_ title: String, _ body: String) -> Void)?

    func installNotificationHandlers() {
        let t = getTerminal()
        t.registerOscHandler(code: 777) { [weak self] data in
            guard let s = String(bytes: data, encoding: .utf8) else { return }
            let parts = s.components(separatedBy: ";")
            guard parts.count >= 2, parts[0] == "notify", !parts[1].isEmpty else { return }
            let body = parts.dropFirst(2).joined(separator: ";")
            MainActor.assumeIsolated { self?.onNotify?(parts[1], body) }
        }
        t.registerOscHandler(code: 9) { [weak self] data in
            guard let s = String(bytes: data, encoding: .utf8), !s.isEmpty else { return }
            MainActor.assumeIsolated {
                guard let self else { return }
                if s.range(of: #"^[0-9]+(;|$)"#, options: .regularExpression) != nil {
                    if let report = Self.progressReport(s) { self.progressReport(source: self.getTerminal(), report: report) }
                    return
                }
                self.onNotify?(s, "")
            }
        }
    }

    /// `4;state[;percent]`, as SwiftTerm parses it.
    static func progressReport(_ s: String) -> Terminal.ProgressReport? {
        let parts = s.split(separator: ";", omittingEmptySubsequences: false)
        guard parts.count >= 2, parts[0] == "4", parts[1].count == 1, let raw = Int(parts[1]),
              let state = Terminal.ProgressReportState(rawValue: raw) else { return nil }
        var progress: UInt8?
        if parts.count >= 3, !parts[2].isEmpty {
            guard let p = Int(parts[2]) else { return nil }
            progress = UInt8(max(0, min(p, 100)))
        } else if state == .set {
            progress = 0
        }
        return Terminal.ProgressReport(state: state, progress: state == .remove ? nil : progress)
    }

    // MARK: Scroll wheel / trackpad for full-screen programs
    //
    // SwiftTerm 1.10.1's scrollWheel only moves its own scrollback. Programs on the alternate
    // screen have none, so scrolling did nothing in Claude Code (alternate screen + SGR mouse
    // reporting: it scrolls its transcript on wheel events), vim `mouse=a`, htop, less, man.
    // Like other terminals: with mouse reporting on, wheel events go to the program as buttons
    // 64/65; on the alternate screen without it, they become ↑/↓ keys (xterm's "alternate scroll").
    // Shift+scroll and the normal screen keep SwiftTerm's scrollback scrolling. scrollWheel is
    // `public`, not `open`, so a local monitor does this.

    private var wheelAccumulator: CGFloat = 0
    private static var wheelMonitor: Any?

    static func installWheelOverride() {
        guard wheelMonitor == nil else { return }
        wheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { e in
            guard let t = terminal(under: e) else { return e }
            return t.handleWheel(e) ? nil : e
        }
    }

    /// The terminal under the pointer. `hitTest` takes a point in the *superview's* coordinates —
    /// for the content view that's the window's, i.e. `locationInWindow` as is. Converting it into
    /// the (flipped) content view first mirrored it vertically: the wheel went to the tile above or
    /// below the pointer, or to nothing near the top of a tile, and resizing changed which.
    static func terminal(under e: NSEvent) -> LucentTerminalView? {
        guard let content = e.window?.contentView,
              let hit = content.hitTest(content.superview?.convert(e.locationInWindow, from: nil) ?? e.locationInWindow)
        else { return nil }
        return sequence(first: hit, next: { $0.superview }).lazy.compactMap { $0 as? LucentTerminalView }.first
    }

    /// True when the event was sent to the program (and must not reach SwiftTerm).
    func handleWheel(_ e: NSEvent) -> Bool {
        let term = getTerminal()
        let reporting = allowMouseReporting && term.mouseMode != .off
        guard reporting || term.isCurrentBufferAlternate,
              !e.modifierFlags.contains(.shift), term.rows > 0, term.cols > 0 else { return false }
        let cellHeight = bounds.height / CGFloat(term.rows)
        // Trackpads report points; mouse wheels report lines (one per notch).
        let delta = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY / max(cellHeight, 1) : e.scrollingDeltaY
        if delta == 0 { return true }
        if (delta > 0) != (wheelAccumulator > 0) && wheelAccumulator != 0 { wheelAccumulator = 0 } // turned around
        wheelAccumulator += delta
        let lines = Int(wheelAccumulator) // toward zero
        wheelAccumulator -= CGFloat(lines)
        guard lines != 0 else { return true }
        let count = min(abs(lines), 20)
        if reporting {
            let p = convert(e.locationInWindow, from: nil)
            let col = min(max(0, Int(p.x / (bounds.width / CGFloat(term.cols)))), term.cols - 1)
            let row = min(max(0, Int((bounds.height - p.y) / cellHeight)), term.rows - 1)
            let flags = term.encodeButton(button: lines > 0 ? 4 : 5, release: false, shift: false,
                                          meta: e.modifierFlags.contains(.option),
                                          control: e.modifierFlags.contains(.control))
            for _ in 0..<count { term.sendEvent(buttonFlags: flags, x: col, y: row) }
        } else {
            let key = term.applicationCursor ? (lines > 0 ? "\u{1B}OA" : "\u{1B}OB") : (lines > 0 ? "\u{1B}[A" : "\u{1B}[B")
            send(txt: String(repeating: key, count: count))
        }
        return true
    }

    // MARK: Selecting while a program captures the mouse
    //
    // Programs with mouse reporting on (vim `mouse=a`, htop, tmux, less --mouse) receive every
    // click, so text couldn't be selected at all. Shift-drag selects anyway (foot/xterm/kitty
    // convention; Option too when it isn't MacLucent's modifier). SwiftTerm's mouse handlers aren't
    // overridable, so a monitor switches mouse reporting off for that one gesture.

    private static var forcingSelection: LucentTerminalView?

    private static var selectionMonitor: Any?

    static func installSelectionOverride() {
        guard selectionMonitor == nil else { return }
        selectionMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { e in
            if e.type == .leftMouseUp {
                if let t = forcingSelection {
                    forcingSelection = nil
                    // After the view has handled this mouse-up.
                    DispatchQueue.main.async { t.allowMouseReporting = true }
                }
                return e
            }
            let flags = e.modifierFlags.intersection([.command, .shift, .option, .control])
            guard flags == .shift || (flags == .option && Config.shared.mod != .option),
                  let t = terminal(under: e),
                  t.getTerminal().mouseMode != .off else { return e }
            t.allowMouseReporting = false
            forcingSelection = t
            return e
        }
    }
}

extension TerminalView {
    /// Answer XTWINOPS size queries ourselves (SwiftTerm 1.10.1 crashes on window operations —
    /// see TerminalOutputFilter). Everything else (move/resize/iconify, title stack) is ignored.
    func answerWindowOp(_ p: [Int]) {
        let t = getTerminal()
        let scale = window?.backingScaleFactor ?? 2
        let cellW = font.advancement(forGlyph: font.glyph(withName: "W")).width
        let cellH = ceil(font.ascender - font.descender + font.leading)
        let cw = Int((cellW * scale).rounded()), ch = Int((cellH * scale).rounded())
        let esc = "\u{1B}["
        switch p.first ?? 0 {
        case 14: send(txt: "\(esc)4;\(ch * t.rows);\(cw * t.cols)t")        // text area, pixels
        case 15:
            let s = (window?.screen ?? NSScreen.main)?.frame.size ?? .zero
            send(txt: "\(esc)5;\(Int(s.height * scale));\(Int(s.width * scale))t") // screen, pixels
        case 16: send(txt: "\(esc)6;\(ch);\(cw)t")                          // cell size, pixels
        case 18: send(txt: "\(esc)8;\(t.rows);\(t.cols)t")                  // text area, characters
        case 19: send(txt: "\(esc)9;\(t.rows);\(t.cols)t")                  // screen, characters
        case 20: send(txt: "\u{1B}]L\u{1B}\\")                              // icon label (empty, by design)
        case 21: send(txt: "\u{1B}]l\u{1B}\\")                              // title (empty, by design)
        default: break
        }
    }
}

/// Debug aid: with `ML_LATENCY_LOG=1` (or `--bench-typing`), measures every key press in a terminal:
///  - deliver: hardware key event → app receives it
///  - echo:    app receives it → shell output arrives from the PTY
///  - drawn:   app receives it → the main run loop has drawn and committed that output
/// Lines go to ~/Library/Logs/MacLucent/latency.log.
@MainActor
enum LatencyProbe {
    static var enabled = ProcessInfo.processInfo.environment["ML_LATENCY_LOG"] != nil
    private(set) static var samples: [(deliver: Double, echo: Double, drawn: Double)] = []

    private static var keyAt: Double = 0
    private static var deliver: Double = 0
    private static var chars = ""
    private static var echoAt: Double = 0
    private static var hooked = Set<ObjectIdentifier>()
    private static var observer: CFRunLoopObserver?
    private static let handle: FileHandle? = {
        let dir = NSHomeDirectory() + "/Library/Logs/MacLucent"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let path = dir + "/latency.log"
        FileManager.default.createFile(atPath: path, contents: nil)
        return FileHandle(forWritingAtPath: path)
    }()

    private static var now: Double { ProcessInfo.processInfo.systemUptime }

    static func keyReceived(_ e: NSEvent, terminal: LucentTerminalView?) {
        guard let terminal else { return }
        installObserver()
        if hooked.insert(ObjectIdentifier(terminal)).inserted {
            terminal.onData = {
                MainActor.assumeIsolated {
                    if keyAt > 0 && echoAt == 0 { echoAt = now }
                }
            }
        }
        flush(drawn: -1) // previous key never produced output
        keyAt = now
        deliver = (keyAt - e.timestamp) * 1000
        chars = (e.charactersIgnoringModifiers ?? "?").debugDescription
        echoAt = 0
    }

    /// Runs after Core Animation's commit in each run-loop pass: by then any output received
    /// earlier in the pass has been drawn and handed to the window server.
    private static func installObserver() {
        guard observer == nil else { return }
        let obs = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 3_000_000) { _, _ in
            MainActor.assumeIsolated {
                if keyAt > 0 && echoAt > 0 { flush(drawn: (now - keyAt) * 1000) }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), obs, .commonModes)
        observer = obs
    }

    private static func flush(drawn: Double) {
        guard keyAt > 0 else { return }
        let echo = echoAt > 0 ? (echoAt - keyAt) * 1000 : -1
        samples.append((deliver, echo, drawn))
        let line = String(format: "key=%@ deliver=%.1fms echo=%.1fms drawn=%.1fms\n", chars, deliver, echo, drawn)
        handle?.write(line.data(using: .utf8)!)
        keyAt = 0
        echoAt = 0
    }
}
