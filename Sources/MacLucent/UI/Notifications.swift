import AppKit

/// In-app notifications, like mako/dunst on Hyprland: toasts stacked in the top-right corner
/// under the bar. Posted by `notify-send` / `mlctl notify` and by terminal programs
/// (OSC 9 and OSC 777). Clicking a toast focuses the terminal it came from and dismisses it.
/// Timeouts only count down while MacLucent is the active app, so nothing expires unseen.
@MainActor
final class Notifier {
    static let shared = Notifier()

    enum Urgency: String, CaseIterable { case low, normal, critical }

    struct Item {
        let id: Int
        let app: String
        let summary: String
        let body: String
        let urgency: Urgency
        /// Seconds on screen (counted while MacLucent is active); nil = until clicked.
        let timeout: TimeInterval?
        weak var source: TileApp?
    }

    static let defaultTimeout: TimeInterval = 6
    private static let maxVisible = 5

    /// Set by the WindowManager: focus the tile a notification came from.
    var onActivate: ((TileApp) -> Void)?
    weak var stack: NotificationStackView?
    private var nextID = 1

    /// `timeout`: nil = default (critical ones stay), 0 = stay until clicked.
    @discardableResult
    func post(summary: String, body: String = "", app: String = Config.appName, urgency: Urgency = .normal,
              timeout: TimeInterval? = nil, source: TileApp? = nil) -> Int {
        let id = nextID
        nextID += 1
        let t: TimeInterval?
        switch timeout {
        case .some(let v): t = v > 0 ? v : nil
        case .none: t = urgency == .critical ? nil : Self.defaultTimeout
        }
        let item = Item(id: id, app: app, summary: summary, body: body, urgency: urgency, timeout: t, source: source)
        stack?.add(item, maxVisible: Self.maxVisible)
        if urgency == .critical, !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
        return id
    }

    func dismissAll() { stack?.removeAll() }

    var count: Int { stack?.toasts.count ?? 0 }

    fileprivate func activated(_ item: Item) {
        if let source = item.source { onActivate?(source) }
    }
}

/// Hosts the toasts. Covers the desktop but only the toasts themselves take mouse events.
final class NotificationStackView: NSView {
    private(set) var toasts: [ToastView] = []
    static let width: CGFloat = 360
    private let spacing: CGFloat = 8

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let p = convert(point, from: superview)
        for t in toasts.reversed() where t.frame.contains(p) { return t }
        return nil
    }

    func add(_ item: Notifier.Item, maxVisible: Int) {
        let t = ToastView(item: item)
        t.onClose = { [weak self, weak t] activated in
            guard let self, let t else { return }
            if activated { Notifier.shared.activated(t.item) }
            self.remove(t)
        }
        toasts.insert(t, at: 0) // newest on top
        addSubview(t)
        while toasts.count > maxVisible, let old = toasts.last(where: { $0.item.urgency != .critical }) ?? toasts.last {
            remove(old, animated: false)
        }
        layoutToasts(animated: true, appearing: t)
        t.startTimer()
    }

    func removeAll() {
        for t in toasts { remove(t, animated: false) }
    }

    private func remove(_ t: ToastView, animated: Bool = true) {
        guard let i = toasts.firstIndex(where: { $0 === t }) else { return }
        toasts.remove(at: i)
        t.stopTimer()
        if animated && Config.shared.animationsEnabled {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.15
                t.animator().alphaValue = 0
            }, completionHandler: { t.removeFromSuperview() })
        } else {
            t.removeFromSuperview()
        }
        layoutToasts(animated: animated, appearing: nil)
    }

    override func layout() {
        super.layout()
        layoutToasts(animated: false, appearing: nil)
    }

    private func layoutToasts(animated: Bool, appearing: ToastView?) {
        let c = Config.shared
        var y = c.barMargin + c.barHeight + c.gapsOut
        let x = bounds.width - c.gapsOut - Self.width
        let animate = animated && c.animationsEnabled
        for t in toasts {
            let h = t.height(forWidth: Self.width)
            let f = CGRect(x: x, y: y, width: Self.width, height: h)
            if t === appearing {
                t.frame = f.offsetBy(dx: 24, dy: 0)
                t.alphaValue = 0
            }
            if animate {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.2
                    ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1, 0.3, 1)
                    t.animator().frame = f
                    t.animator().alphaValue = 1
                }
            } else {
                t.frame = f
                t.alphaValue = 1
            }
            y += h + spacing
        }
    }
}

final class ToastView: NSView {
    let item: Notifier.Item
    var onClose: ((_ activated: Bool) -> Void)?
    private let appLabel = NSTextField(labelWithString: "")
    private let summaryLabel = NSTextField(wrappingLabelWithString: "")
    private let bodyLabel = NSTextField(wrappingLabelWithString: "")
    private var timer: Timer?
    private var remaining: TimeInterval
    private let pad: CGFloat = 12

    override var isFlipped: Bool { true }

    init(item: Notifier.Item) {
        self.item = item
        remaining = item.timeout ?? 0
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerCurve = .continuous
        appLabel.stringValue = item.app
        summaryLabel.stringValue = item.summary
        bodyLabel.stringValue = item.body
        summaryLabel.maximumNumberOfLines = 3
        bodyLabel.maximumNumberOfLines = 8
        for l in [appLabel, summaryLabel, bodyLabel] {
            l.isSelectable = false
            l.lineBreakMode = .byTruncatingTail
            l.cell?.truncatesLastVisibleLine = true
            addSubview(l)
        }
        bodyLabel.isHidden = item.body.isEmpty
        applyColors()
        NotificationCenter.default.addObserver(self, selector: #selector(applyColors), name: .configDidChange, object: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func applyColors() {
        let c = Config.shared
        let p = c.palette
        layer?.cornerRadius = c.rounding
        layer?.backgroundColor = p.mantle.withAlphaComponent(0.96).cgColor
        layer?.borderWidth = max(1, c.borderSize)
        let border: NSColor
        switch item.urgency {
        case .low: border = p.overlay
        case .normal: border = c.accent
        case .critical: border = p.red
        }
        layer?.borderColor = border.cgColor
        appLabel.font = c.uiFont(10.5, weight: .medium)
        appLabel.textColor = p.subtext
        summaryLabel.font = c.uiFont(13, weight: .semibold)
        summaryLabel.textColor = p.text
        bodyLabel.font = c.uiFont(12, weight: .regular)
        bodyLabel.textColor = p.subtext
        needsLayout = true
    }

    func height(forWidth w: CGFloat) -> CGFloat {
        let inner = w - 2 * pad
        var h = pad + appLabel.intrinsicContentSize.height + 3
        summaryLabel.preferredMaxLayoutWidth = inner
        h += summaryLabel.fittingSize.height
        if !item.body.isEmpty {
            bodyLabel.preferredMaxLayoutWidth = inner
            h += 4 + bodyLabel.fittingSize.height
        }
        return ceil(h + pad)
    }

    override func layout() {
        super.layout()
        let inner = bounds.width - 2 * pad
        var y = pad
        let ah = appLabel.intrinsicContentSize.height
        appLabel.frame = CGRect(x: pad, y: y, width: inner, height: ah)
        y += ah + 3
        summaryLabel.preferredMaxLayoutWidth = inner
        let sh = summaryLabel.fittingSize.height
        summaryLabel.frame = CGRect(x: pad, y: y, width: inner, height: sh)
        y += sh + 4
        bodyLabel.preferredMaxLayoutWidth = inner
        bodyLabel.frame = CGRect(x: pad, y: y, width: inner, height: max(0, bounds.height - pad - y))
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        frame.contains(point) ? self : nil // the labels don't take clicks; the toast does
    }

    override func mouseDown(with event: NSEvent) {
        onClose?(true)
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    /// Counts down in 0.5 s steps, only while MacLucent is the active app.
    func startTimer() {
        guard item.timeout != nil, timer == nil else { return }
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, NSApp.isActive else { return }
                self.remaining -= 0.5
                if self.remaining <= 0 { self.onClose?(false) }
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stopTimer() {
        timer?.invalidate()
        timer = nil
    }
}
