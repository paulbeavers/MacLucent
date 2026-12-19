import AppKit

/// Claude Windows: a small panel pinned above every workspace that lists the open Claude tiles
/// (chat and Claude Code) — folder first, then what each is doing — most recently used first.
/// Clicking a row switches to its workspace and focuses it; the panel stays. Toggled with
/// Mod+⇧C (registry entry "claude-windows"); dragged by its header. Never takes keyboard focus.
final class ClaudePanelView: NSView {
    weak var manager: WindowManager?
    var onClose: (() -> Void)?
    /// Where the panel sits: its top-right corner's distance from the desktop's right edge and
    /// from the top of the stage, so it keeps its place when the screen size changes.
    var offset = CGPoint(x: 0, y: 0)
    static let width: CGFloat = 360

    private let header = PanelHeaderView()
    private let titleLabel = NSTextField(labelWithString: "Claude Windows")
    private let countLabel = NSTextField(labelWithString: "")
    private let closeButton = NSButton()
    private let scroll = NSScrollView()
    private let list = FlippedView()
    private let emptyLabel = NSTextField(wrappingLabelWithString: "")
    private var rows: [ClaudeWindowRow] = []
    private var timer: Timer?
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
        [titleLabel, countLabel, closeButton].forEach(header.addSubview)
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
        timer?.invalidate()
        timer = nil
        guard window != nil else { return }
        refresh()
        // Elapsed times and Claude Code's state (terminal title, transcript) change on their own.
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    // MARK: Content

    /// The Claude tiles, most recently used first.
    private func claudeWindows() -> [(TileWindow, Int)] {
        guard let wm = manager else { return [] }
        let now = Date()
        return wm.workspaces.flatMap { ws in ws.windows.filter { $0.app is ClaudeActivityReporting }.map { ($0, ws.index) } }
            .sorted { a, b in
                let ua = a.0.lastUsed(now: now), ub = b.0.lastUsed(now: now)
                return ua != ub ? ua > ub : a.1 < b.1
            }
    }

    private var pointerInside = false

    func refresh() {
        var items = claudeWindows()
        // Rows don't move under the pointer: while it's over the panel, keep the shown order.
        if pointerInside, Set(items.map { ObjectIdentifier($0.0) }) == Set(rows.map { ObjectIdentifier($0.tile) }) {
            items = rows.compactMap { r in items.first { $0.0 === r.tile } }
        }
        if items.map({ ObjectIdentifier($0.0) }) != rows.map({ ObjectIdentifier($0.tile) }) {
            rows.forEach { $0.removeFromSuperview() }
            rows = items.map { tile, _ in
                let r = ClaudeWindowRow(tile: tile)
                r.onClick = { [weak self, weak tile] in
                    guard let self, let tile else { return }
                    self.manager?.focus(tile)
                }
                list.addSubview(r)
                return r
            }
            superview?.needsLayout = true
        }
        let focused = manager?.current.focused
        for (row, (tile, ws)) in zip(rows, items) {
            guard let reporter = tile.app as? ClaudeActivityReporting else { continue }
            row.update(reporter.claudeActivity, workspace: ws, isFocused: tile === focused)
        }
        countLabel.stringValue = items.isEmpty ? "" : "\(items.count)"
        let m = c.modSymbol
        emptyLabel.stringValue = "No Claude windows open.\n\(m)G  Claude chat  ·  \(m)⇧G  Claude Code"
        emptyLabel.isHidden = !items.isEmpty
        needsLayout = true
    }

    private let headerH: CGFloat = 32
    private let rowH: CGFloat = 86

    private var contentHeight: CGFloat { rows.isEmpty ? 64 : CGFloat(rows.count) * rowH + 6 }

    /// Sets the frame from `offset` inside `bounds` (desktop coordinates), below `top`.
    func place(in bounds: CGRect, top: CGFloat) {
        let margin = c.gapsOut
        let maxH = max(120, bounds.height - top - margin * 2)
        let h = min(headerH + contentHeight, maxH)
        let w = Self.width
        var x = bounds.width - margin - offset.x - w
        var y = top + margin + offset.y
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
        scroll.frame = CGRect(x: 0, y: headerH, width: b.width, height: b.height - headerH)
        let w = scroll.contentSize.width
        list.frame = CGRect(x: 0, y: 0, width: w, height: max(contentHeight, scroll.contentSize.height))
        for (i, r) in rows.enumerated() {
            r.frame = CGRect(x: 6, y: CGFloat(i) * rowH, width: w - 12, height: rowH - 4)
        }
        emptyLabel.frame = CGRect(x: 16, y: 12, width: w - 32, height: 40)
    }

    private func dragged(dx: CGFloat, dy: CGFloat) {
        offset.x -= dx
        offset.y += dy
        guard let sv = superview as? DesktopView else { return }
        place(in: sv.bounds, top: sv.stage.frame.minY)
        // Keep what's actually shown, so the next drag starts from the clamped place.
        let margin = c.gapsOut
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
        layer?.backgroundColor = c.tileBackground(c.mantle).cgColor
        layer?.cornerRadius = c.rounding + 2
        layer?.borderWidth = max(1, c.borderSize)
        layer?.borderColor = c.accent.withAlphaComponent(0.6).cgColor
        header.layer?.backgroundColor = c.tileBackground(c.crust).cgColor
        titleLabel.textColor = c.text
        countLabel.textColor = c.overlay0
        closeButton.contentTintColor = c.overlay0
        emptyLabel.textColor = c.overlay0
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
    private let icon = NSImageView()
    private let dot = NSView()
    private let name = NSTextField(labelWithString: "")
    private let state = NSTextField(labelWithString: "")
    private let path = NSTextField(labelWithString: "")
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
        [icon, dot, name, state, path, workspace, prompt, action].forEach(addSubview)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
        applyColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    func update(_ a: ClaudeActivity, workspace ws: Int, isFocused: Bool) {
        activity = a
        self.isFocused = isFocused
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
            case .idle: s += " · " + Self.ago(secs)
            default: break
            }
        }
        state.stringValue = s
        workspace.stringValue = "Workspace \(ws)"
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
        [name, state, path, workspace, prompt, action].forEach { $0.sizeToFit() }
        dot.frame = CGRect(x: pad, y: 11, width: 8, height: 8)
        state.frame = CGRect(x: w - pad - state.frame.width, y: 7, width: state.frame.width, height: state.frame.height)
        let nameX = dot.frame.maxX + 8
        icon.frame = CGRect(x: nameX, y: 7, width: 14, height: 16)
        name.frame = CGRect(x: icon.frame.maxX + 5, y: 4, width: max(40, state.frame.minX - icon.frame.maxX - 13),
                            height: name.frame.height)
        var y = name.frame.maxY
        workspace.frame = CGRect(x: w - pad - workspace.frame.width, y: y, width: workspace.frame.width, height: workspace.frame.height)
        path.frame = CGRect(x: nameX, y: y, width: max(40, workspace.frame.minX - nameX - 8), height: path.frame.height)
        y = path.frame.maxY + 3
        prompt.frame = CGRect(x: nameX, y: y, width: w - nameX - pad, height: prompt.frame.height)
        y = prompt.frame.maxY + 1
        action.frame = CGRect(x: nameX, y: y, width: w - nameX - pad, height: action.frame.height)
    }

    func applyColors() {
        let c = Config.shared
        let color: NSColor
        switch activity.state {
        case .working: color = c.accent
        case .needsInput: color = c.yellow
        case .idle: color = c.palette.green
        case .notStarted: color = c.overlay0
        }
        dot.layer?.backgroundColor = color.cgColor
        state.textColor = activity.state == .notStarted ? c.overlay0 : color
        layer?.backgroundColor = isFocused ? c.surface0.withAlphaComponent(0.85).cgColor
            : hovered ? c.surface0.withAlphaComponent(0.45).cgColor : nil
        layer?.borderWidth = activity.state == .needsInput ? 1 : 0
        layer?.borderColor = c.yellow.withAlphaComponent(0.6).cgColor
        name.textColor = isFocused ? c.accent : c.text
        icon.contentTintColor = c.subtext
        path.textColor = c.subtext
        workspace.textColor = c.overlay0
        prompt.textColor = c.text
        action.textColor = c.overlay0
    }

    override func mouseEntered(with event: NSEvent) { hovered = true; applyColors() }
    override func mouseExited(with event: NSEvent) { hovered = false; applyColors() }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
}
