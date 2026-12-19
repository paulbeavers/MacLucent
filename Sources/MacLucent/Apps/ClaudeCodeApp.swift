import AppKit

/// Claude Code: the real `claude` terminal UI in a tile (unlike the Claude chat tile, which drives
/// Claude Code in stream-json mode with its own UI). A new tile shows a start screen: the focused
/// terminal's / Files tile's folder first (selected, so ↩ starts there), then recent Claude Code
/// projects, a filter / path field and a folder picker. A folder given by Files' menu or `mlctl`
/// starts straight away. Each tile passes its own
/// `--session-id`, so session restore resumes the same conversation (`--resume`).
final class ClaudeCodeApp: NSObject, TileApp {
    let view: NSView
    var symbolName: String { "apple.terminal" }
    var onTitleChange: (() -> Void)?
    var onRequestClose: (() -> Void)?

    private weak var manager: WindowManager?
    private var c: Config { .shared }
    private let root = FlippedView()
    private(set) var cwd: String?
    private(set) var sessionID: String?
    private(set) var terminal: TerminalApp?
    /// For the Claude Windows panel: the session's transcript once it exists, and when the
    /// current turn started.
    fileprivate var transcriptURL: URL?
    fileprivate var workingSince: Date?

    // Start screen
    private let panel = FlippedView()
    private let heading = NSTextField(labelWithString: "Claude Code")
    private let subheading = NSTextField(labelWithString: "Choose a folder to start in")
    let field = NSTextField()
    private let chooseButton = NSButton(title: "Choose Folder…", target: nil, action: nil)
    private let hint = NSTextField(labelWithString: "↑↓ select · ↩ start")
    private let emptyLabel = NSTextField(labelWithString: "No recent Claude Code projects — choose a folder.")
    private var recents: [RecentFolder] = []
    private var shown: [RecentFolder] = []
    private var rows: [FolderRow] = []
    private(set) var selected = 0

    var title: String {
        guard let cwd else { return "Claude Code" }
        let name = cwd == NSHomeDirectory() ? "~" : (cwd as NSString).lastPathComponent
        let t = terminal?.title ?? ""
        return t.isEmpty || t == "bash" || t.hasPrefix("bash ") ? "Claude Code — \(name)" : "\(t) — \(name)"
    }

    /// Listed first on the start screen (the focused tile's folder).
    private let suggested: String?

    /// `cwd` nil (or missing) shows the start screen, with `suggested` first. `session` resumes
    /// that conversation.
    init(manager: WindowManager?, cwd: String?, session: String? = nil, suggested: String? = nil) {
        self.manager = manager
        self.suggested = suggested.flatMap { Self.isFolder($0) ? $0 : nil }
        view = root
        super.init()
        root.wantsLayer = true
        root.onLayout = { [weak self] in self?.layout() }
        NotificationCenter.default.addObserver(self, selector: #selector(configChanged), name: .configDidChange, object: nil)
        if let cwd, Self.isFolder(cwd) {
            start(in: cwd, session: session)
        } else {
            buildStartScreen()
        }
    }

    // MARK: - Running

    private func start(in folder: String, session: String? = nil) {
        guard terminal == nil else { return }
        let id = session ?? UUID().uuidString.lowercased()
        cwd = folder
        sessionID = id
        panel.removeFromSuperview()

        let exe = ClaudeCLI.path ?? "claude"
        // A conversation is only written once it has a message; until then start it under the same id.
        let flags = ClaudeHistory.file(for: id) != nil ? ["--resume", id] : ["--session-id", id]
        let claude = ([exe] + flags).map(Self.shellQuote).joined(separator: " ")
        // Normal exits close the tile; a failure stays visible until Enter.
        let script = """
        \(claude); __s=$?
        if [ $__s -ne 0 ] && [ $__s -ne 130 ]; then printf '\\n[Claude Code exited with status %d — press Enter to close]' $__s; read -r _; fi
        """
        let t = TerminalApp(directory: folder, run: script)
        t.owner = self
        t.onTitleChange = { [weak self] in self?.onTitleChange?() }
        t.onRequestClose = { [weak self] in self?.onRequestClose?() }
        terminal = t
        root.addSubview(t.view)
        t.view.frame = root.bounds
        t.view.autoresizingMask = [.width, .height]
        applyColors()
        onTitleChange?()
        if root.window != nil { t.focus() }
    }

    static func shellQuote(_ s: String) -> String {
        s.allSatisfy { $0.isLetter || $0.isNumber || "-_./=:@".contains($0) } ? s : "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    nonisolated static func isFolder(_ path: String) -> Bool {
        var dir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &dir) && dir.boolValue
    }

    // MARK: - Start screen

    private func buildStartScreen() {
        heading.font = c.uiFont(22, weight: .semibold)
        subheading.font = c.uiFont(13, weight: .regular)
        field.placeholderString = "Filter, or type a path (~/…)"
        field.font = c.uiFont(13.5, weight: .regular)
        field.isBordered = false
        field.focusRingType = .none
        field.drawsBackground = false
        field.wantsLayer = true
        field.delegate = self
        let fieldBox = FlippedView()
        fieldBox.wantsLayer = true
        fieldBox.layer?.cornerRadius = 8
        fieldBox.layer?.borderWidth = 1
        fieldBox.addSubview(field)
        fieldBox.identifier = NSUserInterfaceItemIdentifier("fieldBox")
        chooseButton.bezelStyle = .rounded
        chooseButton.target = self
        chooseButton.action = #selector(chooseFolder)
        hint.font = c.uiFont(11.5, weight: .regular)
        emptyLabel.font = c.uiFont(12.5, weight: .regular)
        [heading, subheading, fieldBox, chooseButton, hint, emptyLabel].forEach(panel.addSubview)
        root.addSubview(panel)
        recents = RecentFolder.load()
        if let suggested {
            recents.removeAll { $0.path == suggested }
            recents.insert(RecentFolder(path: suggested, date: Date(), note: "current folder"), at: 0)
        }
        filter()
        applyColors()
    }

    private func filter() {
        let q = field.stringValue.trimmingCharacters(in: .whitespaces).lowercased()
        shown = q.isEmpty ? recents : recents.filter { $0.path.lowercased().contains(q) }
        rows.forEach { $0.removeFromSuperview() }
        rows = shown.enumerated().map { i, r in
            let row = FolderRow(folder: r)
            row.onClick = { [weak self] in self?.start(in: r.path) }
            row.onHover = { [weak self] in self?.select(i) }
            panel.addSubview(row)
            return row
        }
        selected = 0
        updateSelection()
        layout()
    }

    private func select(_ i: Int) {
        guard !rows.isEmpty else { return }
        selected = max(0, min(rows.count - 1, i))
        updateSelection()
    }

    private func updateSelection() {
        for (i, r) in rows.enumerated() { r.isSelected = i == selected }
    }

    /// Enter: a typed folder path wins, else the selected recent folder.
    func confirm() {
        let typed = field.stringValue.trimmingCharacters(in: .whitespaces)
        if !typed.isEmpty {
            let e = (typed as NSString).expandingTildeInPath
            let path = e.hasPrefix("/") ? e : (NSHomeDirectory() as NSString).appendingPathComponent(e)
            if Self.isFolder(path) { start(in: (path as NSString).standardizingPath); return }
        }
        if shown.indices.contains(selected) {
            start(in: shown[selected].path)
        } else if !typed.isEmpty {
            NSSound.beep()
        }
    }

    @objc private func chooseFolder() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.allowsMultipleSelection = false
        p.prompt = "Start Claude Code"
        p.message = "Choose the folder Claude Code works in"
        p.directoryURL = URL(fileURLWithPath: NSHomeDirectory())
        let done: (NSApplication.ModalResponse) -> Void = { [weak self] r in
            guard r == .OK, let url = p.url else { return }
            self?.start(in: url.path)
        }
        if let w = root.window { p.beginSheetModal(for: w, completionHandler: done) } else { done(p.runModal()) }
    }

    private func layout() {
        guard terminal == nil else { return }
        let b = root.bounds
        let w = min(600, b.width - 48)
        heading.sizeToFit()
        subheading.sizeToFit()
        hint.sizeToFit()
        emptyLabel.sizeToFit()
        chooseButton.sizeToFit()
        var y: CGFloat = 0
        heading.frame.origin = CGPoint(x: 0, y: y)
        y += heading.frame.height + 2
        subheading.frame.origin = CGPoint(x: 0, y: y)
        y += subheading.frame.height + 14
        if let box = panel.subviews.first(where: { $0.identifier?.rawValue == "fieldBox" }) {
            box.frame = CGRect(x: 0, y: y, width: w, height: 32)
            field.sizeToFit()
            field.frame = CGRect(x: 10, y: (32 - field.frame.height) / 2, width: w - 20, height: field.frame.height)
            y += 32 + 10
        }
        // As many rows as fit; the filter narrows the rest.
        let rowH: CGFloat = 46
        let room = max(1, Int((b.height - 48 - y - 60) / rowH))
        for (i, r) in rows.enumerated() {
            r.isHidden = i >= room
            r.frame = CGRect(x: 0, y: y + CGFloat(i) * rowH, width: w, height: rowH - 4)
        }
        emptyLabel.isHidden = !rows.isEmpty
        if rows.isEmpty {
            emptyLabel.frame.origin = CGPoint(x: 4, y: y + 6)
            y += emptyLabel.frame.height + 16
        } else {
            y += CGFloat(min(rows.count, room)) * rowH + 8
        }
        chooseButton.frame.origin = CGPoint(x: -4, y: y)
        hint.frame.origin = CGPoint(x: w - hint.frame.width, y: y + (chooseButton.frame.height - hint.frame.height) / 2)
        y += chooseButton.frame.height
        let top = max(24, (b.height - y) / 2.6)
        panel.frame = CGRect(x: ((b.width - w) / 2).rounded(), y: top.rounded(), width: w, height: y)
    }

    private func applyColors() {
        root.appearance = c.appearance
        root.layer?.backgroundColor = terminal == nil ? c.tileBackground(c.mantle).cgColor : nil
        guard terminal == nil else { return }
        heading.textColor = c.text
        subheading.textColor = c.subtext
        hint.textColor = c.overlay0
        emptyLabel.textColor = c.overlay0
        field.textColor = c.text
        if let box = panel.subviews.first(where: { $0.identifier?.rawValue == "fieldBox" }) {
            box.layer?.backgroundColor = c.tileBackground(c.base).cgColor
            box.layer?.borderColor = c.surface1.cgColor
        }
        rows.forEach { $0.applyColors() }
    }

    @objc private func configChanged() { applyColors() }

    // MARK: - TileApp

    func focus() {
        if let terminal { terminal.focus() } else { root.window?.makeFirstResponder(field) }
    }

    func shutdown() {
        NotificationCenter.default.removeObserver(self)
        terminal?.shutdown()
    }

    func handleKey(_ e: NSEvent) -> Bool {
        if let terminal { return terminal.handleKey(e) }
        let flags = e.modifierFlags.intersection([.command, .shift, .option, .control])
        guard flags.isEmpty else { return false }
        switch e.keyCode {
        case 36, 76: confirm()
        case 125: select(selected + 1)
        case 126: select(selected - 1)
        default: return false
        }
        return true
    }

    var hostedTerminal: TerminalApp? { terminal }

    var sessionState: JSONValue? {
        guard let cwd, let sessionID else { return .object([:]) } // start screen again
        return .object(["cwd": .string(cwd), "session": .string(sessionID)])
    }
}

extension ClaudeCodeApp: ClaudeActivityReporting {
    /// From Claude Code's terminal title ("✳ Topic" idle, "◐ Topic" / "◑ Topic" while working —
    /// checked against Claude Code 2.1) and the session transcript (prompt, last action, a tool
    /// call still waiting for its result).
    var claudeActivity: ClaudeActivity {
        guard let cwd, let terminal else { return ClaudeActivity(folder: nil, state: .notStarted, lastAction: "Choosing a folder") }
        var a = ClaudeActivity(folder: cwd, state: .idle)
        var title = terminal.title.trimmingCharacters(in: .whitespaces)
        if let first = title.unicodeScalars.first {
            let spinner = "◐◓◑◒".unicodeScalars.contains(first) || (0x2800...0x28FF).contains(first.value)
            if spinner { a.state = .working }
            if spinner || first == "✳" || first == "*" {
                title = String(title.unicodeScalars.dropFirst()).trimmingCharacters(in: .whitespaces)
                if title != "Claude Code" && !title.isEmpty { a.topic = title }
            }
        }
        if transcriptURL == nil, let id = sessionID { transcriptURL = ClaudeHistory.file(for: id) }
        if let url = transcriptURL, let t = ClaudeTranscript.summary(of: url, cwd: cwd) {
            a.lastPrompt = t.lastPrompt
            a.lastAction = t.lastAction
            a.since = t.lastMessageAt ?? t.modified
            a.model = t.model
            a.contextTokens = t.contextTokens
            a.transcript = url
            // Idle title but a tool call without a result: Claude Code is asking for permission.
            if a.state == .idle, t.pendingTool, let m = t.lastMessageAt ?? t.modified, Date().timeIntervalSince(m) > 2 { a.state = .needsInput }
        } else if a.state == .idle {
            a.state = .notStarted // no message yet
        }
        if a.state == .working {
            if workingSince == nil { workingSince = Date() }
            a.since = workingSince
        } else {
            workingSince = nil
        }
        return a
    }
}

extension ClaudeCodeApp: NSTextFieldDelegate {
    func controlTextDidChange(_ obj: Notification) { filter() }
}

/// A folder Claude Code has worked in, from its transcripts in `~/.claude/projects/<encoded>/*.jsonl`
/// (the folder names are lossy encodings of the path, so the path comes from the `cwd` field).
struct RecentFolder {
    let path: String
    let date: Date
    var note: String? = nil

    static func load(limit: Int = 30) -> [RecentFolder] {
        let fm = FileManager.default
        let projects = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude/projects")
        guard let dirs = try? fm.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil) else { return [] }
        var best: [String: Date] = [:]
        for d in dirs {
            let files = (try? fm.contentsOfDirectory(at: d, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            let newest = files.filter { $0.pathExtension == "jsonl" }
                .map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
                .max { $0.1 < $1.1 }
            guard let (file, date) = newest, let cwd = Self.cwd(in: file), ClaudeCodeApp.isFolder(cwd) else { continue }
            if date > best[cwd] ?? .distantPast { best[cwd] = date }
        }
        return best.map { RecentFolder(path: $0.key, date: $0.value) }.sorted { $0.date > $1.date }.prefix(limit).map { $0 }
    }

    /// The first `cwd` in a transcript (read leniently: Claude Code's internal format).
    private static func cwd(in file: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? h.close() }
        guard let data = try? h.read(upToCount: 256 * 1024) else { return nil }
        for line in data.split(separator: 0x0A) {
            if let o = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any], let cwd = o["cwd"] as? String {
                return cwd
            }
        }
        return nil
    }
}

/// One recent folder on the start screen: name, path, when it was last used.
final class FolderRow: NSView {
    let folder: RecentFolder
    var onClick: (() -> Void)?
    var onHover: (() -> Void)?
    var isSelected = false { didSet { applyColors() } }
    private let name = NSTextField(labelWithString: "")
    private let path = NSTextField(labelWithString: "")
    private let when = NSTextField(labelWithString: "")
    private static let relative = RelativeDateTimeFormatter()

    init(folder: RecentFolder) {
        self.folder = folder
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        let c = Config.shared
        name.stringValue = folder.path == NSHomeDirectory() ? "Home" : (folder.path as NSString).lastPathComponent
        name.font = c.uiFont(13.5, weight: .medium)
        path.stringValue = (folder.path as NSString).abbreviatingWithTildeInPath
        path.font = c.uiFont(11.5, weight: .regular)
        path.lineBreakMode = .byTruncatingHead
        when.stringValue = folder.note ?? (Date().timeIntervalSince(folder.date) < 60 ? "just now"
            : Self.relative.localizedString(for: folder.date, relativeTo: Date()))
        when.font = c.uiFont(11.5, weight: .regular)
        [name, path, when].forEach(addSubview)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                       owner: self, userInfo: nil))
        applyColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override var isFlipped: Bool { true }
    override func layout() {
        super.layout()
        [name, path, when].forEach { $0.sizeToFit() }
        when.frame.origin = CGPoint(x: bounds.width - when.frame.width - 12, y: 6)
        name.frame = CGRect(x: 12, y: 4, width: min(name.frame.width, when.frame.minX - 20), height: name.frame.height)
        path.frame = CGRect(x: 12, y: name.frame.maxY, width: bounds.width - 24, height: path.frame.height)
    }

    func applyColors() {
        let c = Config.shared
        layer?.backgroundColor = isSelected ? c.surface0.withAlphaComponent(0.8).cgColor : nil
        name.textColor = isSelected ? c.accent : c.text
        path.textColor = c.subtext
        when.textColor = c.overlay0
    }

    override func mouseEntered(with event: NSEvent) { onHover?() }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
}
