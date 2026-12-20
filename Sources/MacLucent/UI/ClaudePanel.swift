import AppKit

/// Claude Windows: an opaque popup, centred over the stage, that lists the open Claude tiles
/// (chat and Claude Code) — folder first, then what each is doing — most recently used first.
/// Clicking a row switches to its workspace and focuses it; double-click or Enter (↑/↓ select)
/// does the same and closes the popup, Esc closes it. Typing searches the open windows and past
/// conversations (`ClaudeSessionIndex`); with nothing typed the most recent closed ones are listed
/// below the windows. Toggled with Mod+⇧C (registry entry "claude-windows"); dragged by its
/// header. Never becomes first responder: the WM's key monitor passes it unmodified (and Shift)
/// keys while it's shown.
final class ClaudePanelView: NSView {
    weak var manager: WindowManager?
    var onClose: (() -> Void)?
    /// nil = centred on the stage. After a drag: its top-right corner's distance from the
    /// desktop's right edge and from the top of the stage.
    var offset: CGPoint?
    static let maxWidth: CGFloat = 640

    private let header = PanelHeaderView()
    private let titleLabel = NSTextField(labelWithString: "Claude Windows")
    private let countLabel = NSTextField(labelWithString: "")
    private let searchIcon = NSImageView()
    private let searchLabel = NSTextField(labelWithString: "")
    private let closeButton = NSButton()
    private let scroll = NSScrollView()
    private let list = FlippedView()
    private let emptyLabel = NSTextField(wrappingLabelWithString: "")
    /// Today's Claude Code use across all sessions (`ClaudeUsage`).
    private let footer = NSView()
    private let footerLabel = NSTextField(labelWithString: "")
    private var rows: [ClaudeWindowRow] = []
    /// "Recent sessions" / "Past sessions" heading above `pastRows`.
    private let sectionLabel = NSTextField(labelWithString: "")
    private var pastRows: [PastSessionRow] = []
    /// What you've typed (filters windows, searches past conversations).
    private(set) var query = ""
    private var queryChanged = false
    /// The keyboard selection (↑/↓, Enter): an open window, or a past session (by path). Kept by
    /// identity so list rebuilds don't move it.
    private weak var selected: TileWindow?
    private var selectedPast: String?
    private var didInitialSelection = false
    private var c: Config { .shared }

    override var isFlipped: Bool { true }

    init(manager: WindowManager) {
        self.manager = manager
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true

        titleLabel.font = c.uiFont(12.5, weight: .semibold)
        countLabel.font = c.uiFont(11.5, weight: .regular)
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close")
        closeButton.isBordered = false
        closeButton.imageScaling = .scaleProportionallyDown
        closeButton.target = self
        closeButton.action = #selector(closeTapped)
        closeButton.toolTip = "Hide (\(c.modSymbol)⇧C)"
        searchIcon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Search")
        searchIcon.symbolConfiguration = .init(pointSize: 11, weight: .medium)
        searchLabel.font = c.uiFont(12, weight: .regular)
        searchLabel.lineBreakMode = .byTruncatingHead
        searchLabel.alignment = .right
        [titleLabel, countLabel, searchIcon, searchLabel, closeButton].forEach(header.addSubview)
        header.onDrag = { [weak self] dx, dy in self?.dragged(dx: dx, dy: dy) }
        addSubview(header)

        scroll.documentView = list
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.verticalScrollElasticity = .none
        addSubview(scroll)

        emptyLabel.font = c.uiFont(12, weight: .regular)
        emptyLabel.alignment = .center
        list.addSubview(emptyLabel)
        sectionLabel.font = c.uiFont(11, weight: .semibold)
        list.addSubview(sectionLabel)

        footer.wantsLayer = true
        footerLabel.font = c.uiFont(11, weight: .medium)
        footerLabel.lineBreakMode = .byTruncatingTail
        footer.addSubview(footerLabel)
        addSubview(footer)

        NotificationCenter.default.addObserver(self, selector: #selector(configChanged), name: .configDidChange, object: nil)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
        applyColors()
    }

    override func mouseEntered(with event: NSEvent) { pointerInside = true }
    override func mouseExited(with event: NSEvent) {
        pointerInside = false
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else {
            ClaudeSessionIndex.onUpdate = nil
            return
        }
        ClaudeSessionIndex.onUpdate = { [weak self] in self?.refresh() }
        ClaudeSessionIndex.refresh(force: true)
        refresh() // afterwards the window manager's 1 s Claude tick refreshes it
    }

    // MARK: Content

    private var pointerInside = false

    func refresh() {
        let all = manager?.claudeWindows() ?? []
        ClaudeUsage.refresh(sessions: all.compactMap { $0.activity.transcript })
        ClaudeSessionIndex.refresh()
        let usage = ClaudeUsage.snapshot
        var items = query.isEmpty ? all : all.filter(matches)
        let openPaths = Set(all.compactMap { $0.activity.transcript?.path })
        let past = ClaudeSessionIndex.search(query, excluding: openPaths, limit: query.isEmpty ? 5 : 30)
        // Rows don't move under the pointer: while it's over the panel, keep the shown order.
        if pointerInside, Set(items.map { ObjectIdentifier($0.tile) }) == Set(rows.map { ObjectIdentifier($0.tile) }) {
            items = rows.compactMap { r in items.first { $0.tile === r.tile } }
        }
        if items.map({ ObjectIdentifier($0.tile) }) != rows.map({ ObjectIdentifier($0.tile) }) {
            rows.forEach { $0.removeFromSuperview() }
            rows = items.map { item in
                let tile = item.tile
                let r = ClaudeWindowRow(tile: tile)
                r.onClick = { [weak self, weak tile] in
                    guard let self, let tile else { return }
                    self.select(tile)
                    self.manager?.focus(tile)
                }
                r.onActivate = { [weak self, weak tile] in
                    guard let tile else { return }
                    self?.activate(tile)
                }
                list.addSubview(r)
                return r
            }
            superview?.needsLayout = true
        }
        if past.map(\.session.path) != pastRows.map(\.session.path) {
            pastRows.forEach { $0.removeFromSuperview() }
            pastRows = past.map { m in
                let r = PastSessionRow(session: m.session)
                let path = m.session.path
                r.onClick = { [weak self] in self?.selectPast(path) }
                r.onActivate = { [weak self] in self?.selectPast(path); self?.activateSelection() }
                list.addSubview(r)
                return r
            }
            superview?.needsLayout = true
        }
        for (row, m) in zip(pastRows, past) { row.update(m, words: queryWords) }
        sectionLabel.stringValue = past.isEmpty ? "" : query.isEmpty ? "RECENT SESSIONS"
            : "PAST SESSIONS · \(past.count)\(past.count >= 30 ? "+" : "")"
        sectionLabel.isHidden = past.isEmpty

        let focused = manager?.current.focused
        // First showing: preselect the most recent window other than the focused one (Enter
        // jumps back to where you were before); after typing, the first match; otherwise keep
        // the selection if it's still there.
        if queryChanged {
            queryChanged = false
            selected = items.first?.tile
            selectedPast = selected == nil ? past.first?.session.path : nil
        } else if !didInitialSelection, !items.isEmpty || !past.isEmpty {
            didInitialSelection = true
            selected = items.first { $0.tile !== focused }?.tile ?? items.first?.tile
            selectedPast = selected == nil ? past.first?.session.path : nil
        } else if let s = selected, !items.contains(where: { $0.tile === s }) {
            selected = items.first?.tile
            selectedPast = selected == nil ? past.first?.session.path : nil
        } else if let p = selectedPast, !past.contains(where: { $0.session.path == p }) {
            selectedPast = past.first?.session.path
            if selectedPast == nil { selected = items.first?.tile }
        }
        for r in pastRows { r.isSelected = r.session.path == selectedPast; r.applyColors() }
        for (row, item) in zip(rows, items) {
            row.isSelected = item.tile === selected
            row.update(item.activity, workspace: item.workspace, isFocused: item.tile === focused,
                       unseen: item.unseen, branch: item.activity.folder.flatMap(GitHead.branch(at:)),
                       sessionTokens: item.activity.transcript.flatMap { usage.sessions[$0.path] })
        }
        let today = usage.today
        if today.tokens.total > 0 || today.prompts > 0 {
            let sessions = today.sessions.count
            footerLabel.stringValue = "Today: \(TokenCount.short(today.tokens.total)) tokens · \(today.prompts) prompt\(today.prompts == 1 ? "" : "s")"
                + " · \(sessions) session\(sessions == 1 ? "" : "s")"
            footerLabel.toolTip = "All Claude Code sessions today, open in MacLucent or not\n\(today.tokens.breakdown)"
        } else {
            footerLabel.stringValue = "Today: no Claude use yet"
            footerLabel.toolTip = nil
        }
        countLabel.stringValue = all.isEmpty ? "" : "\(all.count)"
        let m = c.modSymbol
        if !query.isEmpty {
            emptyLabel.stringValue = "Nothing matches “\(query)”."
            emptyLabel.isHidden = !items.isEmpty || !past.isEmpty
        } else {
            emptyLabel.stringValue = "No Claude windows open.\n\(m)G  Claude chat  ·  \(m)⇧G  Claude Code"
            emptyLabel.isHidden = !items.isEmpty
        }
        searchLabel.stringValue = query.isEmpty ? "Type to search conversations" : query
        searchLabel.textColor = query.isEmpty ? c.overlay0 : c.text
        needsLayout = true
    }

    // MARK: Selection

    private func select(_ tile: TileWindow) {
        selected = tile
        selectedPast = nil
        applySelection()
    }

    private func selectPast(_ path: String) {
        selected = nil
        selectedPast = path
        applySelection()
    }

    private func applySelection() {
        for r in rows { r.isSelected = r.tile === selected; r.applyColors() }
        for r in pastRows { r.isSelected = r.session.path == selectedPast; r.applyColors() }
        scrollToSelection()
    }

    /// Focuses the tile and closes the popup.
    private func activate(_ tile: TileWindow) {
        manager?.focus(tile)
        onClose?()
    }

    /// Enter: the selected window, or resume the selected past conversation; closes the popup.
    private func activateSelection() {
        if let t = selected {
            activate(t)
        } else if let p = selectedPast, let r = pastRows.first(where: { $0.session.path == p }) {
            manager?.resumeClaudeSession(r.session)
            onClose?()
        } else {
            onClose?()
        }
    }

    private func scrollToSelection() {
        let frame = rows.first(where: { $0.tile === selected })?.frame
            ?? pastRows.first(where: { $0.session.path == selectedPast })?.frame
        guard let frame else { return }
        list.scrollToVisible(frame.insetBy(dx: 0, dy: -4))
    }

    private var queryWords: [String] {
        query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
    }

    /// An open window matches when every word is in its folder, branch, topic, prompt or last
    /// action — or anywhere in its conversation.
    private func matches(_ item: ClaudeWindowItem) -> Bool {
        let words = queryWords
        let a = item.activity
        let hay = [a.folder, a.folder.flatMap(GitHead.branch(at:)), a.topic, a.lastPrompt, a.lastAction]
            .compactMap { $0?.lowercased() }.joined(separator: "\n")
        if words.allSatisfy(hay.contains) { return true }
        guard let path = a.transcript?.path,
              let s = ClaudeSessionIndex.sessions.first(where: { $0.path == path }) else { return false }
        return s.match(words) != nil
    }

    private func setQuery(_ q: String) {
        guard q != query else { return }
        query = q
        queryChanged = true
        refresh()
        list.scroll(.zero)
    }

    /// ↑/↓ move the selection, Enter opens it, Esc closes. Returns whether the key was used.
    func handleKey(_ e: NSEvent) -> Bool {
        switch e.keyCode {
        case 53: // Esc clears the search first
            if query.isEmpty { onClose?() } else { setQuery("") }
            return true
        case 36, 76:
            activateSelection()
            return true
        case 125, 126:
            // One list: open windows, then past sessions.
            let keys: [Either] = rows.map { .tile($0.tile) } + pastRows.map { .past($0.session.path) }
            guard !keys.isEmpty else { return true }
            let i = keys.firstIndex { k in
                switch k {
                case .tile(let t): return t === selected
                case .past(let p): return p == selectedPast
                }
            } ?? -1
            let n = e.keyCode == 125 ? min(keys.count - 1, i + 1) : max(0, i - 1)
            switch keys[n] {
            case .tile(let t): select(t)
            case .past(let p): selectPast(p)
            }
            return true
        case 51: // ⌫
            if !query.isEmpty { setQuery(String(query.dropLast())) }
            return true
        case 48, 123, 124: // Tab, ←, → mean nothing here
            return true
        default:
            guard let ch = e.characters, !ch.isEmpty,
                  ch.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F && !(0xF700...0xF8FF).contains($0.value) })
            else { return false }
            setQuery(query + ch)
            return true
        }
    }

    private let headerH: CGFloat = 36
    private let footerH: CGFloat = 28
    private let rowH: CGFloat = 86
    private let sectionH: CGFloat = 28
    private let pastRowH: CGFloat = 66

    private var contentHeight: CGFloat {
        (emptyLabel.isHidden ? 0 : 64) + CGFloat(rows.count) * rowH + (rows.isEmpty ? 0 : 6)
            + (pastRows.isEmpty ? 0 : sectionH + CGFloat(pastRows.count) * pastRowH)
    }

    /// Sets the frame from `offset` inside `bounds` (desktop coordinates), below `top`.
    func place(in bounds: CGRect, top: CGFloat) {
        let margin = c.gapsOut
        let stageH = bounds.height - top
        let maxH = max(120, min(stageH * 0.8, stageH - margin * 2))
        let h = min(headerH + max(contentHeight, 200) + footerH, maxH)
        let w = min(Self.maxWidth, bounds.width - margin * 2)
        var x: CGFloat, y: CGFloat
        if let offset {
            x = bounds.width - margin - offset.x - w
            y = top + margin + offset.y
        } else {
            x = (bounds.width - w) / 2
            y = top + (stageH - h) * 0.4 // a little above the middle
        }
        x = min(max(margin, x), bounds.width - margin - w)
        y = min(max(top + margin, y), bounds.height - margin - h)
        frame = CGRect(x: x.rounded(), y: y.rounded(), width: w, height: h)
    }

    override func layout() {
        super.layout()
        let b = bounds
        header.frame = CGRect(x: 0, y: 0, width: b.width, height: headerH)
        titleLabel.sizeToFit()
        countLabel.sizeToFit()
        titleLabel.frame.origin = CGPoint(x: 14, y: (headerH - titleLabel.frame.height) / 2)
        countLabel.frame.origin = CGPoint(x: titleLabel.frame.maxX + 6, y: (headerH - countLabel.frame.height) / 2)
        closeButton.frame = CGRect(x: b.width - 30, y: (headerH - 18) / 2, width: 18, height: 18)
        searchLabel.sizeToFit()
        let searchMinX = countLabel.frame.maxX + 40
        let sw = min(searchLabel.frame.width, max(0, closeButton.frame.minX - 12 - searchMinX))
        searchLabel.frame = CGRect(x: closeButton.frame.minX - 12 - sw, y: (headerH - searchLabel.frame.height) / 2,
                                   width: sw, height: searchLabel.frame.height)
        searchIcon.frame = CGRect(x: searchLabel.frame.minX - 19, y: (headerH - 14) / 2, width: 14, height: 14)
        scroll.frame = CGRect(x: 0, y: headerH, width: b.width, height: b.height - headerH - footerH)
        footer.frame = CGRect(x: 0, y: b.height - footerH, width: b.width, height: footerH)
        footerLabel.sizeToFit()
        footerLabel.frame = CGRect(x: 14, y: (footerH - footerLabel.frame.height) / 2,
                                   width: b.width - 28, height: footerLabel.frame.height)
        let w = scroll.contentSize.width
        list.frame = CGRect(x: 0, y: 0, width: w, height: max(contentHeight, scroll.contentSize.height))
        var y: CGFloat = 0
        if !emptyLabel.isHidden {
            emptyLabel.frame = CGRect(x: 16, y: 12, width: w - 32, height: 40)
            y = 64
        }
        for r in rows {
            r.frame = CGRect(x: 6, y: y, width: w - 12, height: rowH - 4)
            y += rowH
        }
        if !rows.isEmpty { y += 6 }
        sectionLabel.sizeToFit()
        sectionLabel.frame = CGRect(x: 16, y: y + (sectionH - sectionLabel.frame.height) / 2 + 2,
                                    width: w - 32, height: sectionLabel.frame.height)
        y += sectionH
        for r in pastRows {
            r.frame = CGRect(x: 6, y: y, width: w - 12, height: pastRowH - 4)
            y += pastRowH
        }
    }

    private func dragged(dx: CGFloat, dy: CGFloat) {
        guard let sv = superview as? DesktopView else { return }
        let margin = c.gapsOut
        let o = offset ?? CGPoint(x: sv.bounds.width - margin - frame.maxX, y: frame.minY - sv.stage.frame.minY - margin)
        offset = CGPoint(x: o.x - dx, y: o.y + dy)
        place(in: sv.bounds, top: sv.stage.frame.minY)
        // Keep what's actually shown, so the next drag starts from the clamped place.
        offset = CGPoint(x: sv.bounds.width - margin - frame.maxX, y: frame.minY - sv.stage.frame.minY - margin)
    }

    @objc private func closeTapped() { onClose?() }

    @objc private func configChanged() {
        applyColors()
        rows.forEach { $0.applyColors() }
        superview?.needsLayout = true
    }

    private func applyColors() {
        appearance = c.appearance
        // Opaque (not the window-opacity setting): it sits over tiles and must stay readable.
        layer?.backgroundColor = c.mantle.withAlphaComponent(1).cgColor
        layer?.cornerRadius = c.rounding + 2
        layer?.borderWidth = max(1, c.borderSize)
        layer?.borderColor = c.accent.withAlphaComponent(0.6).cgColor
        header.layer?.backgroundColor = c.crust.withAlphaComponent(1).cgColor
        titleLabel.textColor = c.text
        countLabel.textColor = c.overlay0
        closeButton.contentTintColor = c.overlay0
        emptyLabel.textColor = c.overlay0
        sectionLabel.textColor = c.overlay0
        searchIcon.contentTintColor = c.overlay0
        searchLabel.textColor = query.isEmpty ? c.overlay0 : c.text
        pastRows.forEach { $0.applyColors() }
        footer.layer?.backgroundColor = c.crust.withAlphaComponent(1).cgColor
        footerLabel.textColor = c.subtext
    }
}

/// The panel's title strip: dragging it moves the panel.
final class PanelHeaderView: NSView {
    var onDrag: ((CGFloat, CGFloat) -> Void)?
    private var last: CGPoint?

    override var isFlipped: Bool { true }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override func mouseDown(with event: NSEvent) { last = event.locationInWindow }
    override func mouseDragged(with event: NSEvent) {
        guard let l = last else { return }
        let p = event.locationInWindow
        onDrag?(p.x - l.x, -(p.y - l.y)) // window coordinates are y-up
        last = p
    }
    override func mouseUp(with event: NSEvent) { last = nil }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
}

/// One Claude tile in the panel: folder (name, then path), state, the latest prompt or topic,
/// and what Claude did last.
final class ClaudeWindowRow: NSView {
    let tile: TileWindow
    var onClick: (() -> Void)?
    /// Double-click: open and close the popup.
    var onActivate: (() -> Void)?
    var isSelected = false
    private let icon = NSImageView()
    private let dot = NSView()
    private let name = NSTextField(labelWithString: "")
    private let state = NSTextField(labelWithString: "")
    private let path = NSTextField(labelWithString: "")
    private let branchIcon = NSImageView()
    private let branch = NSTextField(labelWithString: "")
    private let context = NSTextField(labelWithString: "")
    /// Tokens the whole session has used (left of the context figure).
    private let usage = NSTextField(labelWithString: "")
    private var unseen = false
    private var contextFraction: Double = 0
    private let workspace = NSTextField(labelWithString: "")
    private let prompt = NSTextField(labelWithString: "")
    private let action = NSTextField(labelWithString: "")
    private var activity = ClaudeActivity(state: .notStarted)
    private var isFocused = false
    private var hovered = false

    override var isFlipped: Bool { true }

    init(tile: TileWindow) {
        self.tile = tile
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        let c = Config.shared
        icon.image = NSImage(systemSymbolName: tile.app.symbolName, accessibilityDescription: nil)
        icon.symbolConfiguration = .init(pointSize: 11, weight: .medium)
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 4
        name.font = c.uiFont(13.5, weight: .semibold)
        name.lineBreakMode = .byTruncatingTail
        state.font = c.uiFont(11.5, weight: .medium)
        state.alignment = .right
        path.font = c.uiFont(11, weight: .regular)
        path.lineBreakMode = .byTruncatingHead
        workspace.font = c.uiFont(11, weight: .medium)
        workspace.alignment = .right
        prompt.font = c.uiFont(12, weight: .regular)
        prompt.lineBreakMode = .byTruncatingTail
        action.font = c.terminalFont(size: 11)
        action.lineBreakMode = .byTruncatingTail
        branchIcon.image = NSImage(systemSymbolName: "arrow.triangle.branch", accessibilityDescription: "Branch")
        branchIcon.symbolConfiguration = .init(pointSize: 10, weight: .medium)
        branch.font = c.uiFont(11, weight: .medium)
        branch.lineBreakMode = .byTruncatingTail
        context.font = c.uiFont(11, weight: .medium)
        context.alignment = .right
        usage.font = c.uiFont(11, weight: .medium)
        usage.alignment = .right
        [icon, dot, name, state, path, branchIcon, branch, workspace, prompt, action, usage, context].forEach(addSubview)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
        applyColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    func update(_ a: ClaudeActivity, workspace ws: Int, isFocused: Bool, unseen: Bool, branch br: String?,
                sessionTokens: TokenCount?) {

        activity = a
        self.isFocused = isFocused
        self.unseen = unseen
        branch.stringValue = br ?? ""
        branch.isHidden = br == nil
        branchIcon.isHidden = br == nil
        if let used = a.contextTokens, used > 0 {
            let window = ClaudeActivity.contextWindow(a.model, used: used)
            contextFraction = Double(used) / Double(window)
            let model = a.model.map { ClaudeActivity.modelName($0) + " · " } ?? ""
            context.stringValue = "\(model)\(Self.tokens(used)) · \(Int((contextFraction * 100).rounded()))% context"
            context.toolTip = "\(used.formatted()) of \(window.formatted()) tokens in the context"
        } else {
            contextFraction = 0
            context.stringValue = ""
        }
        if let t = sessionTokens, t.total > 0 {
            usage.stringValue = "\(TokenCount.short(t.total)) this session" + (context.stringValue.isEmpty ? "" : " ·")
            usage.toolTip = "Tokens this session has used (subagents included)\n\(t.breakdown)"
        } else {
            usage.stringValue = ""
            usage.toolTip = nil
        }
        if let folder = a.folder {
            name.stringValue = folder == NSHomeDirectory() ? "Home" : (folder as NSString).lastPathComponent
            path.stringValue = (folder as NSString).abbreviatingWithTildeInPath
        } else {
            name.stringValue = "Claude Code"
            path.stringValue = "No folder yet"
        }
        var s = a.state.label
        if let since = a.since {
            let secs = Date().timeIntervalSince(since)
            switch a.state {
            case .working: s += " · " + Self.elapsed(secs)
            case .idle: s = unseen ? "Finished · not seen" : s + " · " + Self.ago(secs)
            default: break
            }
        }
        state.stringValue = s
        workspace.stringValue = isFocused ? "Workspace \(ws) · current" : "Workspace \(ws)"
        let kind = tile.app is ClaudeCodeApp ? "Claude Code" : "Claude chat"
        if let topic = a.topic, let p = a.lastPrompt {
            prompt.stringValue = "\(topic) — \(p)"
        } else {
            prompt.stringValue = a.topic ?? a.lastPrompt.map { "“\($0)”" } ?? kind
        }
        action.stringValue = a.lastAction ?? ""
        toolTip = [a.folder, a.topic, a.lastPrompt.map { "You: \($0)" }, a.lastAction, "\(kind) · workspace \(ws)"]
            .compactMap { $0 }.joined(separator: "\n")
        applyColors()
        needsLayout = true
    }

    static func tokens(_ n: Int) -> String {
        n >= 1_000_000 ? String(format: "%.1fM", Double(n) / 1_000_000) : n >= 1000 ? "\(n / 1000)k" : "\(n)"
    }

    static func elapsed(_ s: TimeInterval) -> String {
        s < 60 ? "\(Int(max(0, s))) s" : s < 3600 ? "\(Int(s) / 60) min \(Int(s) % 60) s" : "\(Int(s) / 3600) h \(Int(s) % 3600 / 60) min"
    }

    static func ago(_ s: TimeInterval) -> String {
        s < 60 ? "just now" : s < 3600 ? "\(Int(s) / 60) min ago" : s < 86400 ? "\(Int(s) / 3600) h ago" : "\(Int(s) / 86400) d ago"
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let pad: CGFloat = 10
        [name, state, path, branch, workspace, prompt, action, usage, context].forEach { $0.sizeToFit() }
        dot.frame = CGRect(x: pad, y: 11, width: 8, height: 8)
        state.frame = CGRect(x: w - pad - state.frame.width, y: 7, width: state.frame.width, height: state.frame.height)
        let nameX = dot.frame.maxX + 8
        icon.frame = CGRect(x: nameX, y: 7, width: 14, height: 16)
        name.frame = CGRect(x: icon.frame.maxX + 5, y: 4, width: max(40, state.frame.minX - icon.frame.maxX - 13),
                            height: name.frame.height)
        var y = name.frame.maxY
        workspace.frame = CGRect(x: w - pad - workspace.frame.width, y: y, width: workspace.frame.width, height: workspace.frame.height)
        // Path, then the branch right after it; the path gives way first when space runs out.
        let lineMax = workspace.frame.minX - 8
        let branchW = branch.isHidden ? 0 : min(branch.frame.width, max(60, (lineMax - nameX) * 0.4)) + 18
        let pathW = min(path.frame.width, max(40, lineMax - nameX - branchW))
        path.frame = CGRect(x: nameX, y: y, width: pathW, height: path.frame.height)
        branchIcon.frame = CGRect(x: path.frame.maxX + 8, y: y + 1, width: 12, height: path.frame.height - 2)
        branch.frame = CGRect(x: branchIcon.frame.maxX + 3, y: y, width: max(0, branchW - 18), height: branch.frame.height)
        y = path.frame.maxY + 3
        prompt.frame = CGRect(x: nameX, y: y, width: w - nameX - pad, height: prompt.frame.height)
        y = prompt.frame.maxY + 1
        context.frame = CGRect(x: w - pad - context.frame.width, y: y, width: context.frame.width, height: context.frame.height)
        let usageRight = context.stringValue.isEmpty ? w - pad : context.frame.minX - 4
        usage.frame = CGRect(x: usageRight - usage.frame.width, y: y, width: usage.frame.width, height: usage.frame.height)
        let rightEdge = usage.stringValue.isEmpty ? usageRight + (context.stringValue.isEmpty ? 0 : 4) : usage.frame.minX
        let actionMax = rightEdge >= w - pad ? w - pad : rightEdge - 10
        action.frame = CGRect(x: nameX, y: y, width: max(40, actionMax - nameX), height: action.frame.height)
    }

    func applyColors() {
        let c = Config.shared
        let color: NSColor
        switch activity.state {
        case .working: color = c.accent
        case .needsInput: color = c.yellow
        case .idle: color = unseen ? c.accent : c.palette.green
        case .notStarted: color = c.overlay0
        }
        dot.layer?.backgroundColor = color.cgColor
        state.textColor = activity.state == .notStarted ? c.overlay0 : color
        state.font = c.uiFont(11.5, weight: unseen ? .bold : .medium)
        branchIcon.contentTintColor = c.subtext
        branch.textColor = c.subtext
        // Context: plain until it fills up — yellow from 60 %, red from 85 %.
        context.textColor = contextFraction >= 0.85 ? c.palette.red : contextFraction >= 0.6 ? c.yellow
            : isSelected ? c.subtext : c.overlay0
        // Only the selection is highlighted (user: two highlighted rows looked odd); the focused
        // window is marked by "· current" next to its workspace, hover by a faint outline.
        layer?.backgroundColor = isSelected ? c.surface1.cgColor : nil
        if isSelected {
            layer?.borderWidth = 1.5
            layer?.borderColor = c.accent.cgColor
        } else if activity.state == .needsInput {
            layer?.borderWidth = 1
            layer?.borderColor = c.yellow.withAlphaComponent(0.6).cgColor
        } else {
            layer?.borderWidth = hovered ? 1 : 0
            layer?.borderColor = c.surface1.cgColor
        }
        name.textColor = c.text
        icon.contentTintColor = c.subtext
        path.textColor = c.subtext
        // overlay0 is too faint on the selection's surface1 background.
        let faint = isSelected ? c.subtext : c.overlay0
        workspace.textColor = faint
        usage.textColor = faint
        prompt.textColor = c.text
        action.textColor = faint
    }

    override func mouseEntered(with event: NSEvent) { hovered = true; applyColors() }
    override func mouseExited(with event: NSEvent) { hovered = false; applyColors() }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        if event.clickCount >= 2 { onActivate?() } else { onClick?() }
    }
}

/// One Claude tile as the Claude Windows popup and the bar's Claude indicator see it.
struct ClaudeWindowItem {
    let tile: TileWindow
    let workspace: Int
    let activity: ClaudeActivity
    /// Finished after the user last looked at the window.
    let unseen: Bool
    /// Wants the user: waiting for an OK, or finished and not seen yet.
    var rank: Int { activity.state == .needsInput ? 0 : unseen ? 1 : 2 }
}

extension WindowManager {
    /// The Claude tiles: the ones that want you first (needs your OK, then finished but not
    /// seen), then most recently used.
    func claudeWindows() -> [ClaudeWindowItem] {
        let now = Date()
        let items: [ClaudeWindowItem] = workspaces.flatMap { ws in
            ws.windows.compactMap { tile -> ClaudeWindowItem? in
                guard let reporter = tile.app as? ClaudeActivityReporting else { return nil }
                let a = reporter.claudeActivity
                let unseen = a.state == .idle && a.lastPrompt != nil && (a.since.map { $0 > tile.lastSeen(now: now) } ?? false)
                return ClaudeWindowItem(tile: tile, workspace: ws.index, activity: a, unseen: unseen)
            }
        }
        return items.sorted { a, b in
            if a.rank != b.rank { return a.rank < b.rank }
            let ua = a.tile.lastUsed(now: now), ub = b.tile.lastUsed(now: now)
            return ua != ub ? ua > ub : a.workspace < b.workspace
        }
    }
}

extension WindowManager {
    /// Opens a past Claude conversation: its window if one is open, else a Claude Code tile
    /// resuming it. `claude --resume` only finds a session from the folder it ran in.
    func resumeClaudeSession(_ s: PastSession) {
        if let open = claudeWindows().first(where: { $0.activity.transcript?.path == s.path }) {
            focus(open.tile)
            return
        }
        guard let cwd = s.cwd, FileManager.default.fileExists(atPath: cwd) else {
            Notifier.shared.post(summary: "Can't resume this conversation",
                                 body: "Its folder \((s.cwd ?? "?") as NSString) no longer exists.")
            return
        }
        _ = openNew(ClaudeCodeApp(manager: self, cwd: cwd, session: s.id), appID: "claude-code")
    }
}

private enum Either {
    case tile(TileWindow)
    case past(String)
}

/// A past (closed) conversation in Claude Windows: folder and branch, title, when, and the text
/// that matched the search with the words highlighted. Enter / double-click resumes it.
final class PastSessionRow: NSView {
    private(set) var session: PastSession
    var onClick: (() -> Void)?
    var onActivate: (() -> Void)?
    var isSelected = false
    private let icon = NSImageView()
    private let name = NSTextField(labelWithString: "")
    private let path = NSTextField(labelWithString: "")
    private let when = NSTextField(labelWithString: "")
    private let title = NSTextField(labelWithString: "")
    private let snippet = NSTextField(labelWithString: "")
    private var match: PastSession.Text?
    private var words: [String] = []
    private var hovered = false

    override var isFlipped: Bool { true }

    init(session: PastSession) {
        self.session = session
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        let c = Config.shared
        icon.image = NSImage(systemSymbolName: "clock.arrow.circlepath", accessibilityDescription: "Past conversation")
        icon.symbolConfiguration = .init(pointSize: 11, weight: .medium)
        name.font = c.uiFont(13, weight: .semibold)
        name.lineBreakMode = .byTruncatingTail
        path.font = c.uiFont(11, weight: .regular)
        path.lineBreakMode = .byTruncatingHead
        when.font = c.uiFont(11, weight: .medium)
        when.alignment = .right
        title.font = c.uiFont(12, weight: .regular)
        title.lineBreakMode = .byTruncatingTail
        snippet.font = c.uiFont(11.5, weight: .regular)
        snippet.lineBreakMode = .byTruncatingTail
        snippet.maximumNumberOfLines = 1
        snippet.usesSingleLineMode = true
        [icon, name, path, when, title, snippet].forEach(addSubview)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { fatalError() }

    func update(_ m: PastSession.Match, words: [String]) {
        session = m.session
        match = m.snippet
        self.words = words
        let s = m.session
        if let cwd = s.cwd {
            name.stringValue = cwd == NSHomeDirectory() ? "Home" : (cwd as NSString).lastPathComponent
            path.stringValue = (cwd as NSString).abbreviatingWithTildeInPath + (s.branch.map { "  ·  \($0)" } ?? "")
        } else {
            name.stringValue = "Unknown folder"
            path.stringValue = s.branch ?? ""
        }
        var w = s.last.map { ClaudeWindowRow.ago(Date().timeIntervalSince($0)) } ?? ""
        if let a = s.first, let b = s.last, b.timeIntervalSince(a) >= 60 {
            w += " · ran " + Self.duration(b.timeIntervalSince(a))
        }
        when.stringValue = w
        title.stringValue = s.title ?? s.lastPrompt.map { "“\(ClaudeTranscript.firstLine($0) ?? $0)”" } ?? "Conversation"
        toolTip = [s.cwd, s.title, s.lastPrompt.map { "Last prompt: \($0)" },
                   "\(s.prompts) prompt\(s.prompts == 1 ? "" : "s") · Enter resumes it in a Claude Code window"]
            .compactMap { $0 }.joined(separator: "\n")
        applyColors()
        needsLayout = true
    }

    static func duration(_ s: TimeInterval) -> String {
        s < 3600 ? "\(Int(s) / 60) min" : s < 86400 ? "\(Int(s) / 3600) h \(Int(s) % 3600 / 60) min" : "\(Int(s) / 86400) d"
    }

    /// The matched text on one line, cut so the first match is visible, words highlighted.
    private func snippetText() -> NSAttributedString {
        let c = Config.shared
        // An attributed value drops the field's truncation: keep it on one line here.
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        let base: [NSAttributedString.Key: Any] = [.font: c.uiFont(11.5, weight: .regular),
                                                   .foregroundColor: isSelected ? c.subtext : c.overlay0,
                                                   .paragraphStyle: para]
        guard let m = match else {
            let last = session.lastPrompt.map { "You: " + (ClaudeTranscript.firstLine($0) ?? $0) } ?? ""
            return NSAttributedString(string: session.title == nil ? "" : last, attributes: base)
        }
        let prefix: String
        switch m.kind {
        case .prompt: prefix = "You: "
        case .reply: prefix = "Claude: "
        case .file: prefix = ""
        }
        var text = m.text.replacingOccurrences(of: "\n", with: " ")
        let lower = text.lowercased()
        if let r = words.compactMap({ lower.range(of: $0) }).min(by: { $0.lowerBound < $1.lowerBound }) {
            let start = lower.distance(from: lower.startIndex, to: r.lowerBound)
            if start > 40 { text = "…" + String(text.dropFirst(start - 30)) }
        }
        let out = NSMutableAttributedString(string: prefix + text, attributes: base)
        let full = (prefix + text).lowercased() as NSString
        for w in words where !w.isEmpty {
            var range = NSRange(location: 0, length: full.length)
            while true {
                let r = full.range(of: w, options: [], range: range)
                guard r.location != NSNotFound else { break }
                out.addAttributes([.foregroundColor: c.accent, .font: c.uiFont(11.5, weight: .bold)], range: r)
                range = NSRange(location: NSMaxRange(r), length: full.length - NSMaxRange(r))
            }
        }
        return out
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let pad: CGFloat = 10
        [name, path, when, title].forEach { $0.sizeToFit() }
        icon.frame = CGRect(x: pad + 2, y: 6, width: 14, height: 16)
        let x = icon.frame.maxX + 8
        when.frame = CGRect(x: w - pad - when.frame.width, y: 5, width: when.frame.width, height: when.frame.height)
        let nameW = min(name.frame.width, max(40, when.frame.minX - 10 - x))
        name.frame = CGRect(x: x, y: 3, width: nameW, height: name.frame.height)
        path.frame = CGRect(x: name.frame.maxX + 8, y: 5, width: max(0, when.frame.minX - 10 - name.frame.maxX - 8),
                            height: path.frame.height)
        title.frame = CGRect(x: x, y: name.frame.maxY + 1, width: w - x - pad, height: title.frame.height)
        snippet.sizeToFit()
        snippet.frame = CGRect(x: x, y: title.frame.maxY + 1, width: w - x - pad, height: snippet.frame.height)
    }

    func applyColors() {
        let c = Config.shared
        layer?.backgroundColor = isSelected ? c.surface1.cgColor : nil
        layer?.borderWidth = isSelected ? 1.5 : hovered ? 1 : 0
        layer?.borderColor = (isSelected ? c.accent : c.surface1).cgColor
        icon.contentTintColor = c.subtext
        name.textColor = c.text
        path.textColor = c.subtext
        when.textColor = isSelected ? c.subtext : c.overlay0
        title.textColor = c.text
        snippet.attributedStringValue = snippetText()
    }

    override func mouseEntered(with event: NSEvent) { hovered = true; applyColors() }
    override func mouseExited(with event: NSEvent) { hovered = false; applyColors() }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        if event.clickCount >= 2 { onActivate?() } else { onClick?() }
    }
}
