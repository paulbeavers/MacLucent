import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var menuModifier = Config.shared.modifierKey
    private var sessionTimer: Timer?
    private(set) var manager: WindowManager!
    private var controlServer: ControlServer?
    /// The focused display's window and desktop (debug aids, menu actions).
    private var window: NSWindow { manager.focusedMonitor.window }
    private var desktop: DesktopView { manager.focusedMonitor.desktop }
    /// `--borderless`: windows cover their display's Space instead of native full screen.
    private var covering = false
    private var nativeFullScreen = true
    /// `--monitors N` (with `--windowed`): N side-by-side windows on the main display that act as
    /// separate displays, for testing multi-monitor behaviour without a second screen.
    private var fakeMonitors = 0
    private var useAllDisplays = Config.shared.useAllDisplays
    private var background: Bool { ProcessInfo.processInfo.environment["ML_BACKGROUND"] != nil }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Config.migrateLegacyDirectory() // before loading settings/session from the new folder
        BundledFonts.register() // before any terminal picks its font
        Config.shared.load()
        useAllDisplays = Config.shared.useAllDisplays
        NSApp.applicationIconImage = AppIcon.image(size: 512)
        NSApp.mainMenu = buildMenu()
        NotificationCenter.default.addObserver(forName: .configDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let manager = self.manager else { return }
                for m in manager.monitors {
                    m.window.appearance = Config.shared.appearance // follow light / dark themes
                    m.window.backgroundColor = Config.shared.crust
                }
                if Config.shared.useAllDisplays != self.useAllDisplays {
                    self.useAllDisplays = Config.shared.useAllDisplays
                    self.syncMonitors()
                }
            }
        }
        NotificationCenter.default.addObserver(forName: .configDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, Config.shared.modifierKey != self.menuModifier else { return }
                self.menuModifier = Config.shared.modifierKey
                NSApp.mainMenu = self.buildMenu() // shortcuts follow the modifier key
            }
        }

        let screen = NSScreen.main ?? NSScreen.screens[0]
        let args = CommandLine.arguments
        // Default: macOS native full screen, so MacLucent gets its own Space (a page in Mission
        // Control / ⌃↑, swipeable like any full-screen app). `--borderless` instead covers the
        // current Space with a borderless window (menu bar and Dock auto-hidden); `--windowed`
        // opens a normal window. With several displays, each gets its own window (see syncMonitors).
        covering = args.contains("--borderless")
        nativeFullScreen = !covering && !args.contains("--windowed")
        if !nativeFullScreen, !covering, let i = args.firstIndex(of: "--monitors"), i + 1 < args.count {
            fakeMonitors = max(0, min(4, Int(args[i + 1]) ?? 0))
        }
        let frame = fakeMonitors > 1 ? Self.fakeMonitorFrame(1, of: fakeMonitors, in: screen) : windowFrame(on: screen)
        let (window, desktop) = makeWindow(frame: frame)
        manager = WindowManager(window: window, desktop: desktop,
                                displayID: fakeMonitors > 1 ? "fake-1" : Monitor.displayID(of: screen))
        Notifier.shared.onActivate = { [weak self] app in
            guard let self, let w = self.manager.allWindows.first(where: { $0.app === app }) else { return }
            self.manager.focus(w)
        }
        startControlServer() // before any terminal starts: they get its path

        window.setFrame(frame, display: true)
        if covering {
            NSApp.presentationOptions = [.autoHideMenuBar, .autoHideDock]
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.screensChanged() }
        }
        if background {
            window.orderBack(nil) // test runs: don't take keyboard focus from the user
        } else {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        if nativeFullScreen {
            enterFullScreen(window)
        }
        if fakeMonitors > 1 {
            for n in 2...fakeMonitors { addMonitor(frame: Self.fakeMonitorFrame(n, of: fakeMonitors, in: screen), displayID: "fake-\(n)") }
        } else {
            syncMonitors()
        }
        if !manager.restoreSession() {
            manager.launch("terminal")
        }
        // maclucent.conf: bindings, rules and env are read here; startup lines run once.
        let configErrors = UserConfig.shared.load()
        if !configErrors.isEmpty { Self.reportConfigProblems(configErrors) }
        UserConfig.shared.runStartup(wm: manager)
        UserConfig.shared.startWatching { errors in
            if errors.isEmpty {
                Notifier.shared.post(summary: "maclucent.conf reloaded", body: UserConfig.shared.summary,
                                     urgency: .low, timeout: 2.5)
            } else {
                Self.reportConfigProblems(errors)
            }
        }
        // Autosave so a crash or force-quit loses at most a few seconds of layout.
        sessionTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.manager.saveSession() }
        }
        runDebugArguments()
    }

    // MARK: Displays

    private func windowFrame(on screen: NSScreen) -> CGRect {
        covering ? screen.frame : screen.visibleFrame
    }

    /// Slot `n` (1-based) of `count` side-by-side test "displays" on one screen.
    private static func fakeMonitorFrame(_ n: Int, of count: Int, in screen: NSScreen) -> CGRect {
        let v = screen.visibleFrame
        let w = (v.width / CGFloat(count)).rounded(.down)
        return CGRect(x: v.minX + CGFloat(n - 1) * w, y: v.minY, width: w, height: v.height)
    }

    /// A MacLucent window with its desktop (wallpaper, stage, bar).
    private func makeWindow(frame: CGRect) -> (NSWindow, DesktopView) {
        let window = MainWindow(contentRect: frame,
                                styleMask: covering ? [.borderless, .miniaturizable]
                                                    : [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                backing: .buffered, defer: false)
        window.title = Config.appName
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.titlebarSeparatorStyle = .none
        window.collectionBehavior = [.fullScreenPrimary]
        window.backgroundColor = Config.shared.crust
        window.appearance = Config.shared.appearance
        window.acceptsMouseMovedEvents = true
        window.isReleasedWhenClosed = false
        window.isRestorable = false // MacLucent restores its own session
        window.minSize = NSSize(width: 640, height: 400)
        window.delegate = self
        let desktop = DesktopView(frame: window.contentLayoutRect)
        window.contentView = desktop
        return (window, desktop)
    }

    /// A window for another display, shown without taking focus.
    private func addMonitor(frame: CGRect, displayID: String) {
        let (window, desktop) = makeWindow(frame: frame)
        window.setFrame(frame, display: true)
        manager.addMonitor(window: window, desktop: desktop, displayID: displayID)
        if background { window.orderBack(nil) } else { window.orderFront(nil) }
        if nativeFullScreen { enterFullScreen(window) }
    }

    /// One window per connected display (or only the first, with "Use all displays" off).
    /// Test runs in `--windowed` mode never open windows on other displays.
    private func syncMonitors() {
        guard fakeMonitors < 2, nativeFullScreen || covering, !NSScreen.screens.isEmpty else { return }
        let screens = NSScreen.screens
        let ids = screens.map(Monitor.displayID(of:))
        // A window whose display went away: macOS moved it to another display.
        for m in manager.monitors where !ids.contains(m.displayID) {
            if manager.monitors.count > 1 {
                manager.removeMonitor(m)
                m.window.orderOut(nil)
                m.window.close()
            } else if let s = m.window.screen ?? NSScreen.main {
                m.displayID = Monitor.displayID(of: s) // the last window adopts its new display
            }
        }
        let wanted = useAllDisplays ? Set(ids) : Set([manager.monitors[0].displayID])
        for m in manager.monitors where !wanted.contains(m.displayID) && manager.monitors.count > 1 {
            manager.removeMonitor(m)
            m.window.orderOut(nil)
            m.window.close()
        }
        for (screen, id) in zip(screens, ids) where wanted.contains(id) && !manager.monitors.contains(where: { $0.displayID == id }) {
            addMonitor(frame: windowFrame(on: screen), displayID: id)
        }
        if covering {
            for m in manager.monitors {
                if let s = screens.first(where: { Monitor.displayID(of: $0) == m.displayID }) { m.window.setFrame(s.frame, display: true) }
            }
        }
    }

    private var screensWork: DispatchWorkItem?

    /// Displays plugged in / unplugged / rearranged. Several notifications can arrive in a row;
    /// act once things have settled.
    private func screensChanged() {
        screensWork?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.syncMonitors() } }
        screensWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    // Native full screen: AppKit runs one transition at a time, so windows go full screen in turn.
    private var fullScreenQueue: [NSWindow] = []
    private var fullScreenBusy = false

    private func enterFullScreen(_ w: NSWindow) {
        fullScreenQueue.append(w)
        pumpFullScreen()
    }

    private func pumpFullScreen() {
        guard !fullScreenBusy, !fullScreenQueue.isEmpty else { return }
        let w = fullScreenQueue.removeFirst()
        guard manager.monitor(for: w) != nil, !w.styleMask.contains(.fullScreen) else { return pumpFullScreen() }
        fullScreenBusy = true
        w.toggleFullScreen(nil)
        // In case AppKit never reports back (e.g. the window was closed meanwhile).
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.fullScreenBusy else { return }
                self.fullScreenBusy = false
                self.pumpFullScreen()
            }
        }
    }

    private func fullScreenTransitionEnded() {
        fullScreenBusy = false
        pumpFullScreen()
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        fullScreenTransitionEnded()
    }

    /// A display's window closed by hand (windowed mode): drop that display, keep the rest.
    func windowWillClose(_ notification: Notification) {
        guard let w = notification.object as? NSWindow, let m = manager.monitor(for: w), manager.monitors.count > 1 else { return }
        manager.removeMonitor(m)
    }

    static func reportConfigProblems(_ errors: [String]) {
        let shown = errors.prefix(6).joined(separator: "\n") + (errors.count > 6 ? "\n… (mlctl reload lists all)" : "")
        Notifier.shared.post(summary: "maclucent.conf: \(errors.count) problem\(errors.count == 1 ? "" : "s")",
                             body: shown, urgency: .critical)
    }

    /// `mlctl`'s socket. Scripted test runs get their own socket but don't take over
    /// `default.sock`, which belongs to the user's instance.
    private func startControlServer() {
        let env = ProcessInfo.processInfo.environment
        let isMain = env["ML_BACKGROUND"] == nil && !CommandLine.arguments.contains("--snapshot")
        controlServer = ControlServer(isMainInstance: isMain) { [weak self] request in
            guard let manager = self?.manager else { return .error("MacLucent is starting") }
            return Control.handle(request, wm: manager)
        }
        TerminalApp.controlSocket = controlServer?.path
    }

    /// Developer aids: `--open terminal,browser` opens extra windows, `--snapshot <png>` renders
    /// the desktop to a file after a short delay and quits.
    private func runDebugArguments() {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--open"), i + 1 < args.count {
            for id in args[i + 1].split(separator: ",") { manager.launch(String(id)) }
        }
        if let i = args.firstIndex(of: "--type"), i + 1 < args.count {
            let text = args[i + 1].replacingOccurrences(of: "\\n", with: "\n")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                for w in self?.manager.allWindows ?? [] { (w.app as? TerminalApp)?.terminal.send(txt: text) }
            }
        }
        if let i = args.firstIndex(of: "--workspace"), i + 1 < args.count, let n = Int(args[i + 1]) {
            manager.switchTo(n)
        }
        if args.contains("--bench-typing") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
                guard let self else { return }
                TypingBenchmark.run(window: self.window)
            }
        }
        if args.contains("--launcher") { manager.showLauncher() }
        if args.contains("--help-overlay") { desktop.showOverlay(HelpOverlay()) }
        if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
            let path = args[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                guard let self, let layer = self.desktop.layer else { return }
                self.desktop.display()
                let scale = self.window.backingScaleFactor
                let size = self.desktop.bounds.size
                let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
                                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
                let ctx = NSGraphicsContext(bitmapImageRep: rep)!.cgContext
                ctx.scaleBy(x: scale, y: scale)
                layer.render(in: ctx)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                // Other displays (`--monitors N`): out-2.png, out-3.png …
                for (n, m) in self.manager.monitorsLeftToRight.enumerated() where m.desktop !== self.desktop {
                    Self.render(m.desktop, scale: scale, to: (path as NSString).deletingPathExtension + "-\(n + 1).png")
                }
                NSApp.terminate(nil)
            }
        }
    }

    private static func render(_ view: NSView, scale: CGFloat, to path: String) {
        guard let layer = view.layer else { return }
        view.display()
        let size = view.bounds.size
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let ctx = NSGraphicsContext(bitmapImageRep: rep)?.cgContext else { return }
        ctx.scaleBy(x: scale, y: scale)
        layer.render(in: ctx)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let terminals = manager.allWindows.filter { $0.app is TerminalApp }.count
        let vms = VMManager.shared.running.count
        if terminals + vms > 0, !CommandLine.arguments.contains("--no-confirm-quit") {
            var parts: [String] = []
            if terminals > 0 { parts.append("\(terminals) terminal\(terminals == 1 ? "" : "s") will be closed.") }
            if vms > 0 { parts.append("\(vms) running VM\(vms == 1 ? "" : "s") will be shut down.") }
            let alert = NSAlert()
            alert.messageText = "Quit \(Config.appName)?"
            alert.informativeText = parts.joined(separator: " ")
            alert.addButton(withTitle: "Quit")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        }
        guard vms > 0 else { return .terminateNow }
        // VMs run inside this process: shut them down cleanly before it exits.
        VMManager.shared.stopAll {
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        manager.saveSession() // before shutting windows down
        controlServer?.stop()
        manager.allWindows.forEach { $0.app.shutdown() }
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        guard let w = notification.object as? NSWindow else { return }
        observeTitlebarWindows()
        setTitlebarHidden(true, for: w)
        manager.monitor(for: w)?.desktop.needsLayout = true
        fullScreenTransitionEnded()
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        guard let w = notification.object as? NSWindow else { return }
        setTitlebarHidden(false, for: w)
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        guard let w = notification.object as? NSWindow else { return }
        setTitlebarHidden(false, for: w)
        manager.monitor(for: w)?.desktop.needsLayout = true
    }

    /// In native full screen, moving the pointer to the top reveals the menu bar *and* the
    /// window's title bar (traffic lights) under it. We only want the menu bar, so hide the
    /// title-bar container while in full screen and bring it back when leaving.
    ///
    /// AppKit moves the title bar into a separate window (NSToolbarFullScreenWindow) that slides
    /// down with the menu bar; that window's edge/shadow shows as a faint line even when its
    /// contents are hidden, so we make it fully transparent too — when entering full screen and
    /// again whenever it moves (it is created/moved lazily on the first reveal). With several
    /// displays each window has its own; they're matched by display.
    private func setTitlebarHidden(_ hidden: Bool, for window: NSWindow) {
        if let container = window.standardWindowButton(.closeButton)?.superview?.superview {
            container.isHidden = hidden
            container.alphaValue = hidden ? 0 : 1
        }
        for w in NSApp.windows where manager.monitor(for: w) == nil && Self.isFullScreenTitlebarWindow(w)
            && Self.sameDisplay(w, window) {
            w.hasShadow = !hidden
            w.alphaValue = hidden ? 0 : 1
        }
        logWindows(hidden ? "hide" : "show")
    }

    private static func isFullScreenTitlebarWindow(_ w: NSWindow) -> Bool {
        let name = NSStringFromClass(type(of: w))
        return name.contains("FullScreen") || name.contains("Titlebar")
    }

    private static func sameDisplay(_ a: NSWindow, _ b: NSWindow) -> Bool {
        guard let sa = a.screen, let sb = b.screen else { return true }
        return Monitor.displayID(of: sa) == Monitor.displayID(of: sb)
    }

    private var observingTitlebarWindows = false

    private func observeTitlebarWindows() {
        guard !observingTitlebarWindows else { return }
        observingTitlebarWindows = true
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification, NSWindow.didUpdateNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] n in
                MainActor.assumeIsolated {
                    guard let self, let w = n.object as? NSWindow, self.manager.monitor(for: w) == nil,
                          Self.isFullScreenTitlebarWindow(w), w.alphaValue != 0 || w.hasShadow,
                          let owner = self.manager.monitors.first(where: {
                              $0.window.styleMask.contains(.fullScreen) && Self.sameDisplay($0.window, w)
                          })?.window else { return }
                    w.hasShadow = false
                    w.alphaValue = 0
                    if let container = owner.standardWindowButton(.closeButton)?.superview?.superview {
                        container.isHidden = true
                    }
                    self.logWindows("hid \(NSStringFromClass(type(of: w)))")
                }
            }
        }
    }

    /// Debug aid: `ML_WINDOW_LOG=1` records our windows to ~/Library/Logs/MacLucent/windows.log.
    private func logWindows(_ event: String) {
        guard ProcessInfo.processInfo.environment["ML_WINDOW_LOG"] != nil else { return }
        let dir = NSHomeDirectory() + "/Library/Logs/MacLucent"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let path = dir + "/windows.log"
        if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
        var text = "== \(event)\n"
        for w in NSApp.windows {
            text += "  \(NSStringFromClass(type(of: w))) frame=\(w.frame) level=\(w.level.rawValue) alpha=\(w.alphaValue) shadow=\(w.hasShadow) visible=\(w.isVisible)\n"
        }
        if let h = FileHandle(forWritingAtPath: path) { h.seekToEndOfFile(); h.write(text.data(using: .utf8)!); h.closeFile() }
    }

    // MARK: Menu

    private func buildMenu() -> NSMenu {
        let main = NSMenu()

        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About \(Config.appName)", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(item("Settings…", #selector(openSettings), ","))
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide \(Config.appName)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let others = appMenu.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        others.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit \(Config.appName)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        main.addItem(submenu(appMenu, title: Config.appName))

        let file = NSMenu(title: "File")
        // One entry per registered app (Settings… lives in the app menu, as on macOS).
        for d in AppRegistry.available where d.id != "settings" && (d.make != nil || d.action != nil) {
            let title = d.singleInstance || d.action != nil ? d.name : "New \(d.name)"
            let i = item(title, #selector(launchFromMenu(_:)), d.shortcut?.keyEquivalent ?? "")
            if d.shortcut?.shift == true { i.keyEquivalentModifierMask.insert(.shift) }
            i.representedObject = d.id
            file.addItem(i)
        }
        file.addItem(.separator())
        file.addItem(item("Launcher…", #selector(showLauncher), "d"))
        main.addItem(submenu(file, title: "File"))

        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        main.addItem(submenu(edit, title: "Edit"))

        let win = NSMenu(title: "Window")
        let fs = win.addItem(withTitle: "Toggle Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fs.keyEquivalentModifierMask = [.command, .control]
        win.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        win.addItem(.separator())
        win.addItem(item("Keybindings", #selector(showHelp), "/"))
        main.addItem(submenu(win, title: "Window"))
        NSApp.windowsMenu = win
        return main
    }

    private func submenu(_ menu: NSMenu, title: String) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.submenu = menu
        return i
    }

    /// A MacLucent menu item; its shortcut uses the configured modifier key (⌘ or ⌥).
    private func item(_ title: String, _ action: Selector, _ key: String) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.keyEquivalentModifierMask = Config.shared.mod
        i.target = self
        return i
    }

    @objc private func launchFromMenu(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { manager.launch(id) }
    }
    @objc private func showLauncher() { manager.showLauncher() }
    @objc private func openSettings() { manager.launch("settings") }
    @objc private func showHelp() { desktop.showOverlay(HelpOverlay()) }
}

/// Borderless windows can't become key by default; ours must, to receive keyboard input.
final class MainWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// Programmatic app icon: three gradient-bordered tiles on a dark squircle.
@MainActor
enum AppIcon {
    static func image(size: CGFloat) -> NSImage {
        NSImage(size: NSSize(width: size, height: size), flipped: true) { rect in
            let s = rect.width
            let inset = s * 0.1
            let body = rect.insetBy(dx: inset, dy: inset)
            let bg = NSBezierPath(roundedRect: body, xRadius: s * 0.18, yRadius: s * 0.18)
            NSGradient(colors: [NSColor(hex: 0x1E1E2E), NSColor(hex: 0x11111B)])?.draw(in: bg, angle: 90)

            let pad = s * 0.075, gap = s * 0.035
            let inner = body.insetBy(dx: pad, dy: pad)
            let leftW = (inner.width - gap) * 0.55
            let rightW = inner.width - gap - leftW
            let halfH = (inner.height - gap) / 2
            let tiles = [
                CGRect(x: inner.minX, y: inner.minY, width: leftW, height: inner.height),
                CGRect(x: inner.minX + leftW + gap, y: inner.minY, width: rightW, height: halfH),
                CGRect(x: inner.minX + leftW + gap, y: inner.minY + halfH + gap, width: rightW, height: halfH),
            ]
            let border = NSGradient(colors: [NSColor(hex: 0x33CCFF), NSColor(hex: 0x00FF99)])!
            for (i, t) in tiles.enumerated() {
                let r = s * 0.045
                let outer = NSBezierPath(roundedRect: t, xRadius: r, yRadius: r)
                if i == 0 {
                    border.draw(in: outer, angle: -45)
                } else {
                    NSColor(hex: 0x595959, alpha: 0.8).setFill()
                    outer.fill()
                }
                let bw = s * 0.012
                NSColor(hex: 0x181825).setFill()
                NSBezierPath(roundedRect: t.insetBy(dx: bw, dy: bw), xRadius: r - bw, yRadius: r - bw).fill()
            }
            // prompt glyph in the main tile
            let glyph = NSAttributedString(string: "❯_", attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: s * 0.11, weight: .bold),
                .foregroundColor: NSColor(hex: 0xA6E3A1),
            ])
            glyph.draw(at: CGPoint(x: tiles[0].minX + s * 0.04, y: tiles[0].minY + s * 0.04))
            return true
        }
    }

    static func writePNG(to path: String, size: CGFloat) {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image(size: size).draw(in: NSRect(x: 0, y: 0, width: size, height: size))
        NSGraphicsContext.restoreGraphicsState()
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
}
