import AppKit

/// Claude: a native chat tile on top of the installed Claude Code CLI (no terminal). It runs in the
/// focused project's folder with the user's own login, CLAUDE.md, tools and MCP servers. Answers
/// stream in as Markdown; tool calls show as compact lines (diffs for edits, output previews);
/// permission requests get Allow / Always / Deny buttons. Only offered when `claude` is installed.
final class ClaudeApp: NSObject, TileApp {
    let view: NSView
    var title: String { "Claude — " + (cwd == NSHomeDirectory() ? "~" : (cwd as NSString).lastPathComponent) }
    var symbolName: String { "sparkles" }
    var onTitleChange: (() -> Void)?
    var onRequestClose: (() -> Void)?

    static let models: [(String, String?)] = [("Default model", nil), ("Opus", "opus"), ("Sonnet", "sonnet"),
                                               ("Haiku", "haiku"), ("Fable", "fable")]
    static let modes: [(String, String)] = [("Ask before changes", "default"), ("Accept edits", "acceptEdits"),
                                            ("Plan only", "plan"), ("Auto", "auto")]

    private weak var manager: WindowManager?
    private var c: Config { .shared }
    private let cwd: String
    private var sessionID: String?
    /// The session's transcript file, looked up once per session id (Claude Windows polls).
    private var transcriptFile: (id: String, url: URL)?
    private var model: String?
    private var mode: String
    private let process = ClaudeProcess()
    private var restartForModel = false
    private var queued: [String] = []

    // Transcript model: one attributed range per entry, re-rendered in place when it changes.
    private var entries: [ChatEntry] = []
    private var ranges: [NSRange] = []
    private var streaming: Int?
    private var renderScheduled = false
    private var busy = false { didSet { updateStatus() } }
    private var turnStart: Date?
    private var statusText = ""
    private var pending: PermissionRequest?
    private var timer: Timer?
    /// When anything last happened (a message sent or an event from Claude Code), for the panel.
    private var lastEvent: Date?

    private let header = FlippedView()
    private let folderLabel = NSTextField(labelWithString: "")
    private let modelPopup = NSPopUpButton()
    private let modePopup = NSPopUpButton()
    private let newButton = NSButton()
    private let terminalButton = NSButton()
    private let transcriptScroll = NSScrollView()
    private let transcript = NSTextView()
    private let permissionBar = FlippedView()
    private let permissionLabel = NSTextField(wrappingLabelWithString: "")
    private let allowButton = NSButton(title: "Allow  1", target: nil, action: nil)
    private let alwaysButton = NSButton(title: "Always  2", target: nil, action: nil)
    private let denyButton = NSButton(title: "Deny  3", target: nil, action: nil)
    private let statusLabel = NSTextField(labelWithString: "")
    private let inputScroll = NSScrollView()
    let input = ChatInputView()

    init(manager: WindowManager?, cwd: String?, session: String? = nil, model: String? = nil, mode: String = "default") {
        self.manager = manager
        self.cwd = cwd.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil } ?? NSHomeDirectory()
        self.sessionID = session
        self.model = model
        self.mode = Self.modes.contains { $0.1 == mode } ? mode : "default"
        let root = FlippedView()
        view = root
        super.init()
        root.wantsLayer = true
        root.onLayout = { [weak self] in self?.layout() }

        // Header: folder · model · permission mode · new conversation
        folderLabel.lineBreakMode = .byTruncatingHead
        folderLabel.font = c.uiFont(12.5, weight: .medium)
        folderLabel.stringValue = (self.cwd as NSString).abbreviatingWithTildeInPath
        folderLabel.toolTip = self.cwd
        for (title, _) in Self.models { modelPopup.addItem(withTitle: title) }
        modelPopup.selectItem(at: Self.models.firstIndex { $0.1 == model } ?? 0)
        for (title, _) in Self.modes { modePopup.addItem(withTitle: title) }
        modePopup.selectItem(at: Self.modes.firstIndex { $0.1 == self.mode } ?? 0)
        [modelPopup, modePopup].forEach {
            $0.controlSize = .small
            $0.font = c.uiFont(11.5, weight: .regular)
            $0.target = self
        }
        modelPopup.action = #selector(modelChanged)
        modePopup.action = #selector(modeChanged)
        modelPopup.toolTip = "Model (applies from the next message)"
        modePopup.toolTip = "What Claude may do without asking"
        newButton.image = NSImage(systemSymbolName: "square.and.pencil", accessibilityDescription: "New conversation")
        newButton.isBordered = false
        newButton.toolTip = "New conversation"
        newButton.target = self
        newButton.action = #selector(newConversation)
        terminalButton.image = NSImage(systemSymbolName: "apple.terminal", accessibilityDescription: "Continue in Claude Code")
        terminalButton.isBordered = false
        terminalButton.toolTip = "Continue this conversation in Claude Code (terminal)"
        terminalButton.target = self
        terminalButton.action = #selector(continueInClaudeCode)
        [folderLabel, modelPopup, modePopup, terminalButton, newButton].forEach(header.addSubview)
        root.addSubview(header)

        // Transcript
        transcript.isEditable = false
        transcript.isSelectable = true
        transcript.drawsBackground = false
        transcript.textContainerInset = NSSize(width: 18, height: 14)
        transcript.isVerticallyResizable = true
        transcript.autoresizingMask = [.width]
        transcript.textContainer?.widthTracksTextView = true
        transcript.delegate = self
        transcriptScroll.documentView = transcript
        transcriptScroll.drawsBackground = false
        transcriptScroll.hasVerticalScroller = true
        transcriptScroll.autohidesScrollers = true
        root.addSubview(transcriptScroll)

        // Permission bar (shown while Claude waits for an answer)
        permissionBar.wantsLayer = true
        permissionBar.layer?.cornerRadius = 10
        permissionBar.layer?.borderWidth = 1
        permissionLabel.font = c.uiFont(12.5, weight: .regular)
        permissionLabel.maximumNumberOfLines = 6
        for (b, sel) in [(allowButton, #selector(allowTapped)), (alwaysButton, #selector(alwaysTapped)), (denyButton, #selector(denyTapped))] {
            b.bezelStyle = .rounded
            b.controlSize = .regular
            b.target = self
            b.action = sel
            permissionBar.addSubview(b)
        }
        allowButton.toolTip = "Allow this once (1)"
        alwaysButton.toolTip = "Allow, and don't ask again for this kind of action in this conversation (2)"
        denyButton.toolTip = "Don't allow (3 or esc)"
        permissionBar.addSubview(permissionLabel)
        permissionBar.isHidden = true
        root.addSubview(permissionBar)

        statusLabel.font = c.uiFont(11.5, weight: .regular)
        statusLabel.lineBreakMode = .byTruncatingTail
        root.addSubview(statusLabel)

        // Input
        input.isRichText = false
        input.allowsUndo = true
        input.font = c.uiFont(13.5, weight: .regular)
        input.textContainerInset = NSSize(width: 8, height: 8)
        input.isVerticallyResizable = true
        input.autoresizingMask = [.width]
        input.textContainer?.widthTracksTextView = true
        input.drawsBackground = false
        input.onSubmit = { [weak self] in self?.submit() }
        input.onTextChange = { [weak self] in self?.layout() }
        inputScroll.documentView = input
        inputScroll.drawsBackground = false
        inputScroll.hasVerticalScroller = true
        inputScroll.autohidesScrollers = true
        inputScroll.wantsLayer = true
        inputScroll.layer?.cornerRadius = 10
        inputScroll.layer?.borderWidth = 1
        root.addSubview(inputScroll)

        process.onEvent = { [weak self] e in self?.handle(e) }
        process.onExit = { [weak self] status, err in self?.processExited(status, err) }

        applyColors()
        NotificationCenter.default.addObserver(self, selector: #selector(configChanged), name: .configDidChange, object: nil)
        if let session {
            loadHistory(session)
            if !entries.isEmpty { append(ChatEntry(.note("Resumed — Claude remembers this conversation."))) }
        }
        if entries.isEmpty {
            append(ChatEntry(.note("Claude Code in \((self.cwd as NSString).abbreviatingWithTildeInPath). It can read and change files here and run commands; it asks first unless you pick another mode above.")))
        }
        updateStatus()
    }

    // MARK: Sending

    func submit() {
        let text = input.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        input.string = ""
        layout()
        append(ChatEntry(.user(text)))
        scrollToBottom(force: true)
        lastEvent = Date()
        send(text)
    }

    private func send(_ text: String) {
        if restartForModel, process.isRunning, !busy {
            // A new model needs a new process (resuming the same conversation); send once it has exited.
            queued.append(text)
            process.stop()
            return
        }
        if !process.isRunning {
            restartForModel = false
            do {
                try process.start(.init(cwd: cwd, resume: sessionID, model: model, mode: mode))
            } catch {
                append(ChatEntry(.note("Couldn't start Claude Code: \(error.localizedDescription)", error: true)))
                return
            }
        }
        process.sendUserMessage(text)
        startTurn()
    }

    private func startTurn() {
        if !busy { turnStart = Date() }
        busy = true
        statusText = "Thinking…"
        timer?.invalidate()
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.updateStatus() } }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        updateStatus()
    }

    private func endTurn(_ summary: String) {
        busy = false
        timer?.invalidate()
        timer = nil
        statusText = summary
        updateStatus()
    }

    private func processExited(_ status: Int32, _ stderr: String) {
        if busy { endTurn(status == 0 ? "Stopped" : "Claude Code exited") }
        clearPermission()
        if status != 0, queued.isEmpty {
            let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            append(ChatEntry(.note("Claude Code stopped (status \(status))" + (detail.isEmpty ? "." : ":\n" + String(detail.suffix(600))), error: true)))
        }
        let waiting = queued
        queued = []
        for text in waiting { send(text) }
    }

    // MARK: Events

    private func handle(_ e: [String: Any]) {
        let type = e["type"] as? String
        lastEvent = Date()
        let sub = e["parent_tool_use_id"] is String // subagent traffic: not shown
        switch type {
        case "system":
            if e["subtype"] as? String == "init", let id = e["session_id"] as? String { sessionID = id }
        case "stream_event":
            guard !sub, let ev = e["event"] as? [String: Any] else { return }
            handleStream(ev)
        case "assistant":
            guard !sub, let msg = e["message"] as? [String: Any], let content = msg["content"] as? [[String: Any]] else { return }
            for block in content where block["type"] as? String == "tool_use" {
                guard let id = block["id"] as? String, !entries.contains(where: { $0.toolID == id }) else { continue }
                let entry = ChatEntry(.tool(name: block["name"] as? String ?? "Tool", input: block["input"] as? [String: Any] ?? [:]))
                entry.toolID = id
                append(entry)
                statusText = "Running \(block["name"] as? String ?? "a tool")…"
                updateStatus()
            }
        case "user":
            guard !sub, let msg = e["message"] as? [String: Any], let content = msg["content"] as? [[String: Any]] else { return }
            for block in content where block["type"] as? String == "tool_result" {
                guard let id = block["tool_use_id"] as? String, let i = entries.firstIndex(where: { $0.toolID == id }) else { continue }
                entries[i].result = Self.text(of: block["content"])
                entries[i].isError = block["is_error"] as? Bool ?? false
                update(i)
            }
            statusText = "Thinking…"
            updateStatus()
        case "control_request":
            guard let id = e["request_id"] as? String, let req = e["request"] as? [String: Any] else { return }
            if req["subtype"] as? String == "can_use_tool" {
                showPermission(PermissionRequest(id: id, request: req))
            } else {
                process.respondError(to: id, "not supported by MacLucent")
            }
        case "result":
            if let id = e["session_id"] as? String { sessionID = id }
            finishStreaming()
            let secs = turnStart.map { Date().timeIntervalSince($0) } ?? 0
            let isError = e["is_error"] as? Bool ?? false
            if isError, let text = e["result"] as? String, !text.isEmpty {
                append(ChatEntry(.note(text, error: true)))
            } else if e["subtype"] as? String != "success", let sub = e["subtype"] as? String {
                append(ChatEntry(.note(sub == "error_max_turns" ? "Stopped: too many turns." : "Stopped (\(sub)).", error: true)))
            }
            endTurn(isError ? "Error" : "Done in \(Self.duration(secs))")
            clearPermission()
            notifyIfHidden(summary: "Claude finished", body: (e["result"] as? String).map { String($0.prefix(140)) } ?? "")
        default:
            break
        }
    }

    private func handleStream(_ ev: [String: Any]) {
        switch ev["type"] as? String {
        case "content_block_start":
            let block = ev["content_block"] as? [String: Any]
            switch block?["type"] as? String {
            case "text":
                append(ChatEntry(.assistant("")))
                streaming = entries.count - 1
            case "thinking":
                statusText = "Thinking…"
                updateStatus()
            default: break
            }
        case "content_block_delta":
            guard let d = ev["delta"] as? [String: Any], d["type"] as? String == "text_delta",
                  let text = d["text"] as? String, let i = streaming else { return }
            entries[i].text += text
            scheduleRender()
        case "content_block_stop":
            finishStreaming()
        default: break
        }
    }

    private func finishStreaming() {
        guard let i = streaming else { return }
        streaming = nil
        if entries[i].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            remove(i)
        } else {
            update(i)
        }
    }

    private func scheduleRender() {
        guard !renderScheduled else { return }
        renderScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.renderScheduled = false
                if let i = self.streaming { self.update(i) }
            }
        }
    }

    static func text(of content: Any?) -> String {
        if let s = content as? String { return s }
        if let blocks = content as? [[String: Any]] {
            return blocks.compactMap { b in b["type"] as? String == "text" ? b["text"] as? String : (b["type"] as? String == "image" ? "[image]" : nil) }
                .joined(separator: "\n")
        }
        return ""
    }

    // MARK: Permissions

    private func showPermission(_ p: PermissionRequest) {
        pending = p
        let c = self.c
        let s = NSMutableAttributedString(string: "Allow \(p.displayName)?  ", attributes: [
            .font: c.uiFont(13, weight: .semibold), .foregroundColor: c.text])
        if p.toolName == "ExitPlanMode" {
            s.setAttributedString(NSAttributedString(string: "Claude's plan is ready (above). Start working on it?", attributes: [
                .font: c.uiFont(13, weight: .semibold), .foregroundColor: c.text]))
            if let plan = p.input["plan"] as? String { append(ChatEntry(.assistant(plan))) }
        } else {
            let detail = ChatEntry.summary(tool: p.toolName, input: p.input, cwd: cwd, full: true)
            s.append(NSAttributedString(string: detail, attributes: [.font: c.terminalFont(size: 12), .foregroundColor: c.subtext]))
        }
        permissionLabel.attributedStringValue = s
        alwaysButton.isHidden = p.suggestions.isEmpty
        permissionBar.isHidden = false
        statusText = "Waiting for your OK"
        updateStatus()
        layout()
        scrollToBottom(force: true)
        notifyIfHidden(summary: "Claude needs your OK", body: "\(p.displayName): " + ChatEntry.summary(tool: p.toolName, input: p.input, cwd: cwd, full: false))
    }

    private func answer(_ behavior: String, always: Bool = false) {
        guard let p = pending else { return }
        var response: [String: Any]
        if behavior == "allow" {
            response = ["behavior": "allow", "updatedInput": p.input]
            if always { response["updatedPermissions"] = p.suggestions }
        } else {
            response = ["behavior": "deny", "message": "The user said no. Ask what they'd like instead."]
        }
        process.respond(to: p.id, response)
        if behavior != "allow", let i = entries.firstIndex(where: { $0.toolID == p.toolUseID }) {
            entries[i].result = "Not allowed"
            entries[i].isError = true
            update(i)
        }
        clearPermission()
        statusText = behavior == "allow" ? "Running \(p.displayName)…" : "Thinking…"
        updateStatus()
    }

    private func clearPermission() {
        guard pending != nil else { return }
        pending = nil
        permissionBar.isHidden = true
        layout()
    }

    @objc private func allowTapped() { answer("allow") }
    @objc private func alwaysTapped() { answer("allow", always: true) }
    @objc private func denyTapped() { answer("deny") }

    // MARK: Header actions

    @objc private func modelChanged() {
        let m = Self.models[modelPopup.indexOfSelectedItem].1
        guard m != model else { return }
        model = m
        if process.isRunning { restartForModel = true }
    }

    @objc private func modeChanged() {
        mode = Self.modes[modePopup.indexOfSelectedItem].1
        if process.isRunning {
            process.send(["type": "control_request", "request_id": UUID().uuidString,
                          "request": ["subtype": "set_permission_mode", "mode": mode]])
        }
    }

    @objc private func newConversation() {
        process.stop()
        queued = []
        sessionID = nil
        streaming = nil
        if busy { endTurn("") }
        clearPermission()
        entries = []
        rebuild()
        append(ChatEntry(.note("New conversation in \((cwd as NSString).abbreviatingWithTildeInPath).")))
        focus()
    }

    // MARK: Transcript rendering

    private func append(_ e: ChatEntry) {
        let wasAtBottom = isAtBottom
        let s = e.render(cwd: cwd)
        let storage = transcript.textStorage!
        ranges.append(NSRange(location: storage.length, length: s.length))
        entries.append(e)
        storage.append(s)
        if wasAtBottom { scrollToBottom(force: true) }
    }

    private func update(_ i: Int) {
        guard i < entries.count else { return }
        let wasAtBottom = isAtBottom
        let s = entries[i].render(cwd: cwd)
        let old = ranges[i]
        transcript.textStorage!.replaceCharacters(in: old, with: s)
        let delta = s.length - old.length
        ranges[i].length = s.length
        for j in (i + 1)..<ranges.count { ranges[j].location += delta }
        if wasAtBottom { scrollToBottom(force: true) }
    }

    private func remove(_ i: Int) {
        let old = ranges[i]
        transcript.textStorage!.deleteCharacters(in: old)
        entries.remove(at: i)
        ranges.remove(at: i)
        for j in i..<ranges.count { ranges[j].location -= old.length }
        if let s = streaming, s > i { streaming = s - 1 }
    }

    private func rebuild() {
        let storage = transcript.textStorage!
        storage.beginEditing()
        storage.setAttributedString(NSAttributedString())
        ranges = []
        for e in entries {
            let s = e.render(cwd: cwd)
            ranges.append(NSRange(location: storage.length, length: s.length))
            storage.append(s)
        }
        storage.endEditing()
    }

    private var isAtBottom: Bool {
        let clip = transcriptScroll.contentView
        return clip.bounds.maxY >= transcript.frame.height - 40
    }

    private func scrollToBottom(force: Bool) {
        transcript.layoutManager?.ensureLayout(for: transcript.textContainer!)
        transcript.sizeToFit()
        transcript.scrollToEndOfDocument(nil)
    }

    private func loadHistory(_ session: String) {
        for o in ClaudeHistory.messages(for: session) {
            guard let msg = o["message"] as? [String: Any] else { continue }
            let role = o["type"] as? String
            if let s = msg["content"] as? String {
                if role == "user", !s.hasPrefix("<") { entries.append(ChatEntry(.user(s))) }
                continue
            }
            for b in msg["content"] as? [[String: Any]] ?? [] {
                switch (role, b["type"] as? String) {
                case ("user", "text"):
                    if let t = b["text"] as? String, !t.hasPrefix("<") { entries.append(ChatEntry(.user(t))) }
                case ("user", "tool_result"):
                    if let id = b["tool_use_id"] as? String, let e = entries.last(where: { $0.toolID == id }) {
                        e.result = Self.text(of: b["content"])
                        e.isError = b["is_error"] as? Bool ?? false
                    }
                case ("assistant", "text"):
                    if let t = b["text"] as? String, !t.isEmpty { entries.append(ChatEntry(.assistant(t))) }
                case ("assistant", "tool_use"):
                    let e = ChatEntry(.tool(name: b["name"] as? String ?? "Tool", input: b["input"] as? [String: Any] ?? [:]))
                    e.toolID = b["id"] as? String
                    entries.append(e)
                default: break
                }
            }
        }
        rebuild()
    }

    // MARK: Status, colours, layout

    private func updateStatus() {
        var s = statusText
        if busy, let start = turnStart { s += "  ·  \(Self.duration(Date().timeIntervalSince(start)))  ·  esc to stop" }
        statusLabel.stringValue = s
        statusLabel.textColor = pending != nil ? c.yellow : busy ? c.accent : c.overlay0
    }

    static func duration(_ s: TimeInterval) -> String {
        s < 60 ? String(format: "%.0f s", max(1, s)) : "\(Int(s) / 60) min \(Int(s) % 60) s"
    }

    private func notifyIfHidden(summary: String, body: String) {
        let visible = NSApp.isActive && view.window != nil && !view.isHiddenOrHasHiddenAncestor
        guard !visible else { return }
        let plain = body.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "\n", with: " ")
        Notifier.shared.post(summary: summary, body: plain, app: "Claude", source: self)
    }

    @objc private func configChanged() {
        applyColors()
        rebuild()
    }

    private func applyColors() {
        view.appearance = c.appearance
        view.layer?.backgroundColor = c.tileBackground(c.mantle).cgColor
        header.wantsLayer = true
        header.layer?.backgroundColor = c.tileBackground(c.base).cgColor
        folderLabel.textColor = c.subtext
        newButton.contentTintColor = c.subtext
        terminalButton.contentTintColor = c.subtext
        transcript.linkTextAttributes = [.foregroundColor: c.palette.blue, .cursor: NSCursor.pointingHand]
        transcript.selectedTextAttributes = [.backgroundColor: c.accent.withAlphaComponent(0.3)]
        permissionBar.layer?.backgroundColor = c.tileBackground(c.base).cgColor
        permissionBar.layer?.borderColor = c.yellow.withAlphaComponent(0.7).cgColor
        inputScroll.layer?.backgroundColor = c.tileBackground(c.base).cgColor
        inputScroll.layer?.borderColor = c.surface1.cgColor
        input.textColor = c.text
        input.insertionPointColor = c.accent
        input.placeholderColor = c.overlay0
        updateStatus()
    }

    private func layout() {
        let b = view.bounds
        let headerH: CGFloat = 36
        header.frame = CGRect(x: 0, y: 0, width: b.width, height: headerH)
        newButton.frame = CGRect(x: b.width - 36, y: (headerH - 24) / 2, width: 26, height: 24)
        terminalButton.frame = newButton.frame.offsetBy(dx: -30, dy: 0)
        modePopup.sizeToFit()
        modelPopup.sizeToFit()
        var x = terminalButton.frame.minX - 6 - modePopup.frame.width
        modePopup.frame.origin = CGPoint(x: x, y: (headerH - modePopup.frame.height) / 2)
        x -= modelPopup.frame.width + 6
        modelPopup.frame.origin = CGPoint(x: x, y: (headerH - modelPopup.frame.height) / 2)
        folderLabel.sizeToFit()
        folderLabel.frame = CGRect(x: 14, y: (headerH - folderLabel.frame.height) / 2,
                                   width: max(0, x - 24), height: folderLabel.frame.height)

        let margin: CGFloat = 14
        let width = max(0, b.width - 2 * margin)
        // Input grows with its text, up to ~8 lines.
        input.layoutManager?.ensureLayout(for: input.textContainer!)
        let used = input.layoutManager?.usedRect(for: input.textContainer!).height ?? 18
        let inputH = min(max(used, 18) + 16, 190)
        var y = b.height - margin - inputH
        inputScroll.frame = CGRect(x: margin, y: y, width: width, height: inputH)
        y -= 22
        statusLabel.frame = CGRect(x: margin + 4, y: y + 2, width: width - 8, height: 16)
        if !permissionBar.isHidden {
            let labelW = width - 28
            permissionLabel.preferredMaxLayoutWidth = labelW
            let labelH = min(permissionLabel.sizeThatFits(NSSize(width: labelW, height: 200)).height, 110)
            let barH = labelH + 56
            y -= barH + 6
            permissionBar.frame = CGRect(x: margin, y: y, width: width, height: barH)
            permissionLabel.frame = CGRect(x: 14, y: 10, width: labelW, height: labelH)
            var bx: CGFloat = 14
            for btn in [allowButton, alwaysButton, denyButton] where !btn.isHidden {
                btn.sizeToFit()
                btn.frame.origin = CGPoint(x: bx, y: barH - btn.frame.height - 8)
                bx += btn.frame.width + 8
            }
        }
        transcriptScroll.frame = CGRect(x: 0, y: headerH, width: b.width, height: max(0, y - headerH - 4))
        transcript.minSize = NSSize(width: 0, height: transcriptScroll.contentSize.height)
        transcript.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        transcript.frame.size.width = transcriptScroll.contentSize.width
    }

    // MARK: TileApp

    func focus() { view.window?.makeFirstResponder(input) }

    /// Hands the conversation to a Claude Code tile (`claude --resume`) and closes this one, so
    /// two processes never write the same session. Without a conversation yet, just opens Claude
    /// Code in this folder.
    @objc private func continueInClaudeCode() {
        guard let manager else { return }
        let resumable = sessionID.flatMap { ClaudeHistory.file(for: $0) != nil ? $0 : nil }
        manager.openNew(ClaudeCodeApp(manager: manager, cwd: cwd, session: resumable), appID: "claude-code")
        if resumable != nil { onRequestClose?() }
    }

    func shutdown() {
        timer?.invalidate()
        process.onExit = nil
        process.stop()
        NotificationCenter.default.removeObserver(self)
    }

    var hasUnsavedState: Bool { busy }

    var sessionState: JSONValue? {
        var o: [String: JSONValue] = ["cwd": .string(cwd), "mode": .string(mode)]
        if let sessionID { o["session"] = .string(sessionID) }
        if let model { o["model"] = .string(model) }
        return .object(o)
    }

    /// 1 / 2 / 3 answer a permission request (when the input is empty); esc denies it, or stops
    /// the running turn.
    func handleKey(_ e: NSEvent) -> Bool {
        let flags = e.modifierFlags.intersection([.command, .option, .control, .shift])
        guard flags.isEmpty else { return false }
        if e.keyCode == 53 { // esc
            if pending != nil { answer("deny"); return true }
            if busy {
                process.interrupt()
                statusText = "Stopping…"
                updateStatus()
                return true
            }
            return false
        }
        if pending != nil, input.string.isEmpty {
            switch e.charactersIgnoringModifiers {
            case "1": answer("allow"); return true
            case "2" where !alwaysButton.isHidden: answer("allow", always: true); return true
            case "3": answer("deny"); return true
            default: break
            }
        }
        return false
    }
}

extension ClaudeApp: ClaudeActivityReporting {
    var claudeActivity: ClaudeActivity {
        if let id = sessionID, transcriptFile?.id != id, let url = ClaudeHistory.file(for: id) { transcriptFile = (id, url) }
        let summary = transcriptFile.flatMap { ClaudeTranscript.summary(of: $0.url, cwd: cwd) }
        // After a restore nothing has happened yet: the transcript says when the conversation was last active.
        let last = lastEvent ?? summary?.lastMessageAt
        var a = ClaudeActivity(folder: cwd, state: .idle, since: busy ? turnStart : last)
        a.model = summary?.model
        a.contextTokens = summary?.contextTokens
        a.transcript = transcriptFile?.url
        if pending != nil { a.state = .needsInput } else if busy { a.state = .working }
        else if !entries.contains(where: { if case .user = $0.kind { return true }; return false }) { a.state = .notStarted }
        // The latest prompt, and what Claude did since (newest first).
        scan: for e in entries.reversed() {
            switch e.kind {
            case .user(let t):
                a.lastPrompt = ClaudeTranscript.firstLine(t)
                break scan
            case .assistant(let t):
                if a.lastAction == nil { a.lastAction = ClaudeTranscript.firstLine(t) }
            case .tool(let name, let input):
                if a.lastAction == nil {
                    let d = ChatEntry.summary(tool: name, input: input, cwd: cwd, full: false)
                    a.lastAction = d.isEmpty ? name : "\(name)  \(d)"
                }
            case .note: break
            }
        }
        if let p = pending {
            let d = ChatEntry.summary(tool: p.toolName, input: p.input, cwd: cwd, full: false)
            a.lastAction = "Asks: \(p.displayName)" + (d.isEmpty ? "" : "  \(d)")
        }
        return a
    }
}

extension ClaudeApp: NSTextViewDelegate {
    /// Links: web pages in a browser tile, the rest like xdg-open.
    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:))
        guard let url, let wm = manager else { return false }
        _ = Control.open([url.absoluteString], cwd: cwd, wm: wm)
        return true
    }
}

/// A permission request from Claude Code (`can_use_tool`).
struct PermissionRequest {
    let id: String
    let toolName: String
    let displayName: String
    let input: [String: Any]
    let suggestions: [Any]
    let toolUseID: String?

    init(id: String, request r: [String: Any]) {
        self.id = id
        toolName = r["tool_name"] as? String ?? "Tool"
        displayName = r["display_name"] as? String ?? toolName
        input = r["input"] as? [String: Any] ?? [:]
        suggestions = r["permission_suggestions"] as? [Any] ?? []
        toolUseID = r["tool_use_id"] as? String
    }
}

/// One item in the transcript.
final class ChatEntry {
    enum Kind {
        case user(String)
        case assistant(String)
        case tool(name: String, input: [String: Any])
        case note(String, error: Bool = false)
    }

    var kind: Kind
    var toolID: String?
    var result: String?
    var isError = false

    init(_ kind: Kind) { self.kind = kind }

    var text: String {
        get { if case .assistant(let t) = kind { return t }; return "" }
        set { if case .assistant = kind { kind = .assistant(newValue) } }
    }

    @MainActor
    func render(cwd: String) -> NSAttributedString {
        let c = Config.shared
        let out = NSMutableAttributedString()
        func p(top: CGFloat, indent: CGFloat = 0) -> NSParagraphStyle {
            let s = NSMutableParagraphStyle()
            s.paragraphSpacingBefore = top
            s.paragraphSpacing = 2
            s.lineSpacing = 2
            s.headIndent = indent
            s.firstLineHeadIndent = indent == 0 ? 0 : indent - 14
            return s
        }
        switch kind {
        case .user(let t):
            let s = NSMutableAttributedString(string: "❯  ", attributes: [.font: c.uiFont(13.5, weight: .bold), .foregroundColor: c.accent])
            s.append(NSAttributedString(string: t, attributes: [.font: c.uiFont(13.5, weight: .semibold), .foregroundColor: c.text]))
            s.addAttribute(.paragraphStyle, value: p(top: 14, indent: 20), range: NSRange(location: 0, length: s.length))
            out.append(s)
            out.append(NSAttributedString(string: "\n"))
        case .assistant(let t):
            let s = NSMutableAttributedString(attributedString: ChatMarkdown.render(t))
            if s.length > 0 {
                // A little air above each answer.
                let first = (s.string as NSString).paragraphRange(for: NSRange(location: 0, length: 0))
                if let ps = (s.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle {
                    ps.paragraphSpacingBefore = 8
                    s.addAttribute(.paragraphStyle, value: ps, range: first)
                }
            }
            out.append(s)
            out.append(NSAttributedString(string: "\n"))
        case .tool(let name, let input):
            let mono = c.terminalFont(size: 12)
            let dot = result == nil ? c.overlay0 : isError ? c.red : c.accent2
            let line = NSMutableAttributedString(string: "⏺ ", attributes: [.font: mono, .foregroundColor: dot])
            line.append(NSAttributedString(string: name, attributes: [.font: c.uiFont(12.5, weight: .semibold), .foregroundColor: c.text]))
            let summary = Self.summary(tool: name, input: input, cwd: cwd, full: false)
            if !summary.isEmpty {
                line.append(NSAttributedString(string: "  " + summary, attributes: [.font: mono, .foregroundColor: c.subtext]))
            }
            line.addAttribute(.paragraphStyle, value: p(top: 6), range: NSRange(location: 0, length: line.length))
            out.append(line)
            out.append(NSAttributedString(string: "\n"))
            for (text, color) in details(name: name, input: input, cwd: cwd) {
                out.append(NSAttributedString(string: "    " + text + "\n", attributes: [
                    .font: c.terminalFont(size: 11.5), .foregroundColor: color, .paragraphStyle: p(top: 0)]))
            }
        case .note(let t, let error):
            out.append(NSAttributedString(string: t + "\n", attributes: [
                .font: c.uiFont(12, weight: .regular), .foregroundColor: error ? c.red : c.overlay0, .paragraphStyle: p(top: 10)]))
        }
        return out
    }

    /// Lines under a tool call: a diff for edits, the start of new files, the todo list, and a
    /// short preview of the result.
    @MainActor
    private func details(name: String, input: [String: Any], cwd: String) -> [(String, NSColor)] {
        let c = Config.shared
        var lines: [(String, NSColor)] = []
        func clip(_ s: String, _ max: Int) -> [String] {
            let all = s.components(separatedBy: "\n")
            var out = Array(all.prefix(max))
            if all.count > max { out.append("… +\(all.count - max) lines") }
            return out
        }
        switch name {
        case "Edit":
            let old = clip(input["old_string"] as? String ?? "", 8), new = clip(input["new_string"] as? String ?? "", 8)
            lines += old.map { ("- " + $0, c.red) } + new.map { ("+ " + $0, c.accent2) }
        case "Write":
            lines += clip(input["content"] as? String ?? "", 6).map { ("+ " + $0, c.accent2) }
        case "TodoWrite":
            for t in input["todos"] as? [[String: Any]] ?? [] {
                let status = t["status"] as? String
                let mark = status == "completed" ? "☑" : status == "in_progress" ? "◐" : "☐"
                lines.append(("\(mark) \(t["content"] as? String ?? "")", status == "completed" ? c.overlay0 : c.text))
            }
            return lines
        default: break
        }
        guard let result, !result.isEmpty else { return lines }
        func preview(_ text: String, _ color: NSColor) -> [(String, NSColor)] {
            clip(text.trimmingCharacters(in: .whitespacesAndNewlines), 4).enumerated().map { (i, l) in ((i == 0 ? "⎿ " : "  ") + l, color) }
        }
        if isError {
            lines += preview(result, c.red)
        } else if name == "Read" {
            lines.append(("⎿ Read \(result.components(separatedBy: "\n").count) lines", c.overlay0))
        } else if !["Edit", "Write", "MultiEdit", "NotebookEdit"].contains(name) {
            lines += preview(result, c.overlay0)
        }
        return lines
    }

    /// One line describing a tool call: the command, file, pattern or URL.
    static func summary(tool: String, input: [String: Any], cwd: String, full: Bool) -> String {
        func rel(_ p: String?) -> String {
            guard let p else { return "" }
            if p.hasPrefix(cwd + "/") { return String(p.dropFirst(cwd.count + 1)) }
            return (p as NSString).abbreviatingWithTildeInPath
        }
        let s: String
        switch tool {
        case "Bash": s = input["command"] as? String ?? ""
        case "Read", "Write", "Edit", "MultiEdit": s = rel(input["file_path"] as? String)
        case "NotebookEdit": s = rel(input["notebook_path"] as? String)
        case "Glob": s = input["pattern"] as? String ?? ""
        case "Grep": s = (input["pattern"] as? String ?? "") + ((input["path"] as? String).map { "  in " + rel($0) } ?? "")
        case "WebFetch": s = input["url"] as? String ?? ""
        case "WebSearch": s = input["query"] as? String ?? ""
        case "Task", "Agent": s = input["description"] as? String ?? ""
        case "TodoWrite", "ExitPlanMode": s = ""
        default:
            let data = (try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys])) ?? Data()
            s = String(decoding: data, as: UTF8.self)
        }
        if full { return String(s.prefix(600)) }
        let first = s.components(separatedBy: "\n").first ?? s
        return first.count > 140 ? String(first.prefix(140)) + "…" : first + (s.contains("\n") ? " …" : "")
    }
}

/// The message box: ↩ sends, ⇧↩ adds a line; a placeholder while empty.
final class ChatInputView: NSTextView {
    var onSubmit: (() -> Void)?
    var onTextChange: (() -> Void)?
    var placeholderColor: NSColor = .secondaryLabelColor
    var placeholder = "Ask Claude…   ↩ send · ⇧↩ new line · esc stop"

    override func doCommand(by selector: Selector) {
        if selector == #selector(insertNewline(_:)) {
            if NSApp.currentEvent?.modifierFlags.contains(.shift) == true || NSApp.currentEvent?.modifierFlags.contains(.option) == true {
                insertNewlineIgnoringFieldEditor(nil)
            } else {
                onSubmit?()
            }
            return
        }
        super.doCommand(by: selector)
    }

    override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
        onTextChange?()
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty else { return }
        let origin = NSPoint(x: textContainerInset.width + (textContainer?.lineFragmentPadding ?? 5), y: textContainerInset.height)
        (placeholder as NSString).draw(at: origin, withAttributes: [.font: font ?? NSFont.systemFont(ofSize: 13), .foregroundColor: placeholderColor])
    }
}
