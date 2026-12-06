import AppKit
import UniformTypeIdentifiers
import WebKit

/// Markdown viewer: renders a `.md` file GitHub-style (`MarkdownHTML`) in the theme's colours and
/// re-renders it in place when the file changes, keeping the scroll position. Links to other
/// Markdown files open in the same tile (⌫ goes back), web links in a browser tile, other files
/// like `xdg-open`. `e` opens the file in `$EDITOR`. Opened by `xdg-open file.md`,
/// `mlctl launch markdown <file>`, Enter on a Markdown file in Files, or the launcher (the
/// project's README).
///
/// Pages and the images next to them are served through the `mlmd:` scheme
/// (`mlmd://file/<absolute path>`), so relative links and images resolve against the file's
/// folder. Page JavaScript is off; the app updates the page with `evaluateJavaScript`.
final class MarkdownApp: NSObject, TileApp {
    let view: NSView
    var title: String { url.map { $0.lastPathComponent } ?? "Markdown" }
    var symbolName: String { "doc.richtext" }
    var onTitleChange: (() -> Void)?
    var onRequestClose: (() -> Void)?

    private weak var manager: WindowManager?
    private var c: Config { .shared }
    /// The file on screen (follows links and back/forward).
    private(set) var url: URL?
    private let web: WKWebView
    private let schemeHandler = MarkdownSchemeHandler()
    private var urlObservation: NSKeyValueObservation?
    private var source: DispatchSourceFileSystemObject?
    private var reloadPending = false
    private var rewatchAttempts = 0

    private let toolbar = FlippedView()
    private let backButton = NSButton()
    private let pathLabel = NSTextField(labelWithString: "")
    private let editButton = NSButton()
    private let filesButton = NSButton()

    static let extensions: Set<String> = ["md", "markdown", "mdown", "mkd", "mkdn", "mdx"]
    static func isMarkdown(_ url: URL) -> Bool { extensions.contains(url.pathExtension.lowercased()) }

    /// The README of a project folder, if it has one.
    static func readme(in folder: String?) -> URL? {
        guard let folder, let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return nil }
        let match = names.filter { $0.lowercased().hasPrefix("readme") && isMarkdown(URL(fileURLWithPath: $0)) }.sorted().first
        return match.map { URL(fileURLWithPath: folder).appendingPathComponent($0) }
    }

    init(manager: WindowManager?, url: URL?) {
        self.manager = manager
        let rootView = FlippedView()
        view = rootView

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent() // never the browser's cookies/cache
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.setURLSchemeHandler(schemeHandler, forURLScheme: MarkdownSchemeHandler.scheme)
        web = WKWebView(frame: .zero, configuration: config)
        super.init()

        rootView.wantsLayer = true
        rootView.onLayout = { [weak self] in self?.layout() }
        schemeHandler.css = { [weak self] in self?.css() ?? "" }

        func toolButton(_ b: NSButton, _ symbol: String, _ tip: String, _ action: Selector) {
            b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
            b.symbolConfiguration = .init(pointSize: 13, weight: .medium)
            b.isBordered = false
            b.toolTip = tip
            b.target = self
            b.action = action
            toolbar.addSubview(b)
        }
        toolButton(backButton, "chevron.left", "Back (⌫)", #selector(goBack))
        toolButton(editButton, "pencil", "Edit in $EDITOR (e)", #selector(editFile))
        toolButton(filesButton, "folder", "Show in Files", #selector(showInFiles))
        pathLabel.font = c.monoUIFont(11.5, weight: .medium)
        pathLabel.lineBreakMode = .byTruncatingMiddle
        toolbar.addSubview(pathLabel)
        rootView.addSubview(toolbar)

        web.navigationDelegate = self
        web.allowsBackForwardNavigationGestures = true
        web.setValue(false, forKey: "drawsBackground")
        rootView.addSubview(web)
        urlObservation = web.observe(\.url, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.webURLChanged() }
        }

        applyColors()
        NotificationCenter.default.addObserver(self, selector: #selector(configChanged), name: .configDidChange, object: nil)
        show(url)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: Showing files

    func show(_ file: URL?) {
        guard let file else {
            url = nil
            web.loadHTMLString(Self.page(css: css(), body: Self.emptyState), baseURL: nil)
            updateToolbar()
            return
        }
        web.load(URLRequest(url: MarkdownSchemeHandler.pageURL(for: file.standardizedFileURL.path)))
    }

    /// Navigation changed the page (link, back/forward, first load).
    private func webURLChanged() {
        guard let page = web.url, page.scheme == MarkdownSchemeHandler.scheme else { return }
        let file = URL(fileURLWithPath: page.path)
        guard file != url else { return }
        url = file
        rewatchAttempts = 0
        watch()
        updateToolbar()
        onTitleChange?()
        // Back/forward may show a cached copy: bring it up to date.
        if web.estimatedProgress >= 1 { refresh() }
    }

    /// Re-renders the current file into the page, keeping the scroll position.
    private func refresh() {
        guard let url else { return }
        let body: String
        if let text = Self.read(url) {
            body = MarkdownHTML.render(text)
        } else {
            body = "<p class=\"missing\">\(MarkdownHTML.escape(url.path)) no longer exists.</p>"
        }
        web.evaluateJavaScript("document.getElementById('content').innerHTML = \(Self.jsString(body));")
    }

    static func read(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    }

    private static func jsString(_ s: String) -> String {
        guard let data = try? JSONEncoder().encode(s), let json = String(data: data, encoding: .utf8) else { return "\"\"" }
        // U+2028/9 are line breaks in older JavaScript string literals.
        return json.replacingOccurrences(of: "\u{2028}", with: "\\u2028").replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }

    // MARK: Live reload

    /// Watches the file; editors that save by replacing it (vim, VS Code) delete or rename the
    /// watched inode, so the watch is re-armed after every change.
    private func watch() {
        source?.cancel()
        source = nil
        guard let path = url?.path else { return }
        let fd = Darwin.open(path, O_EVTONLY)
        guard fd >= 0 else {
            // Mid-save: the new file may not be there yet.
            if rewatchAttempts < 10 {
                rewatchAttempts += 1
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.watch()
                        if self.source != nil { self.refresh() }
                    }
                }
            }
            return
        }
        rewatchAttempts = 0
        let s = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename, .attrib], queue: .main)
        s.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.fileChanged() } }
        s.setCancelHandler { close(fd) }
        s.resume()
        source = s
    }

    private func fileChanged() {
        guard !reloadPending else { return }
        reloadPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.reloadPending = false
                self.watch()
                self.refresh()
            }
        }
    }

    // MARK: Actions

    @objc private func goBack() { if web.canGoBack { web.goBack() } }

    @objc private func editFile() {
        guard let url else { return }
        let file = LucentTerminalView.shellQuoted(url.lastPathComponent)
        manager?.openTerminal(in: url.deletingLastPathComponent().path, command: "${VISUAL:-${EDITOR:-nano}} \(file)")
    }

    @objc private func showInFiles() {
        guard let wm = manager else { return }
        let folder = url?.deletingLastPathComponent().path ?? wm.focusedProjectDirectory
        wm.openNew(FilesApp(manager: wm, path: folder), appID: "files")
    }

    private func scroll(_ js: String) { web.evaluateJavaScript(js) }

    // MARK: Appearance

    @objc private func configChanged() {
        applyColors()
        web.evaluateJavaScript("document.getElementById('theme').textContent = \(Self.jsString(css()));")
    }

    private func applyColors() {
        view.appearance = c.appearance
        view.layer?.backgroundColor = c.tileBackground(c.base).cgColor
        toolbar.wantsLayer = true
        toolbar.layer?.backgroundColor = c.tileBackground(c.mantle).cgColor
        [backButton, editButton, filesButton].forEach { $0.contentTintColor = c.subtext }
        pathLabel.textColor = c.subtext
        web.underPageBackgroundColor = .clear // the tile background (window opacity) shows through
    }

    private func updateToolbar() {
        backButton.isEnabled = web.canGoBack
        editButton.isEnabled = url != nil
        if let path = url?.path {
            let home = NSHomeDirectory()
            pathLabel.stringValue = path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
        } else {
            pathLabel.stringValue = ""
        }
    }

    private func layout() {
        let b = view.bounds
        let barH: CGFloat = 32
        toolbar.frame = CGRect(x: 0, y: 0, width: b.width, height: barH)
        backButton.frame = CGRect(x: 8, y: (barH - 24) / 2, width: 26, height: 24)
        var right = b.width - 8
        for btn in [filesButton, editButton] {
            right -= 26
            btn.frame = CGRect(x: right, y: (barH - 24) / 2, width: 26, height: 24)
            right -= 2
        }
        pathLabel.sizeToFit()
        let h = pathLabel.frame.height
        pathLabel.frame = CGRect(x: 40, y: (barH - h) / 2, width: max(0, right - 46), height: h)
        web.frame = CGRect(x: 0, y: barH, width: b.width, height: max(0, b.height - barH))
    }

    private func css() -> String {
        let p = c.palette
        func hex(_ color: NSColor) -> String { color.hexString }
        let mono = c.terminalFont().familyName.map { "\"\($0)\", " } ?? ""
        return """
        :root { color-scheme: \(p.isLight ? "light" : "dark"); }
        html { background: transparent; }
        body { margin: 0; color: \(hex(p.text)); font: 15px/1.6 -apple-system, "SF Pro Text", "Helvetica Neue", sans-serif;
               -webkit-font-smoothing: antialiased; }
        .markdown-body { max-width: 860px; margin: 0 auto; padding: 24px 36px 64px; overflow-wrap: break-word; }
        .markdown-body > :first-child { margin-top: 0; }
        h1, h2, h3, h4, h5, h6 { position: relative; margin: 1.5em 0 0.6em; line-height: 1.25; font-weight: 600; color: \(hex(p.text)); }
        h1 { font-size: 2em; padding-bottom: 0.3em; border-bottom: 1px solid \(hex(p.surface1)); }
        h2 { font-size: 1.5em; padding-bottom: 0.3em; border-bottom: 1px solid \(hex(p.surface1)); }
        h3 { font-size: 1.25em; } h4 { font-size: 1em; } h5 { font-size: 0.875em; }
        h6 { font-size: 0.85em; color: \(hex(p.subtext)); }
        p, ul, ol, blockquote, table, pre, .alert, details { margin: 0 0 1em; }
        a { color: \(hex(p.blue)); text-decoration: none; }
        a:hover { text-decoration: underline; }
        a.anchor { position: absolute; left: -1.1em; padding-right: 0.3em; opacity: 0; }
        a.anchor::before { content: "#"; color: \(hex(p.overlay)); }
        h1:hover a.anchor, h2:hover a.anchor, h3:hover a.anchor, h4:hover a.anchor { opacity: 1; text-decoration: none; }
        strong { font-weight: 600; }
        del { color: \(hex(p.subtext)); }
        hr { height: 2px; border: 0; background: \(hex(p.surface1)); margin: 1.5em 0; }
        img { max-width: 100%; }
        code, pre, kbd { font-family: \(mono)ui-monospace, "SF Mono", Menlo, monospace; font-size: 0.86em; }
        code { background: \(hex(p.surface0)); padding: 0.15em 0.4em; border-radius: 5px; }
        pre { background: \(hex(p.mantle)); border: 1px solid \(hex(p.surface0)); padding: 12px 16px; border-radius: 8px;
              overflow-x: auto; line-height: 1.45; }
        pre code { background: none; padding: 0; font-size: 0.92em; color: \(hex(p.text)); }
        kbd { padding: 0.1em 0.4em; border: 1px solid \(hex(p.surface1)); border-bottom-width: 2px; border-radius: 5px;
              background: \(hex(p.mantle)); }
        blockquote { padding: 0 1em; color: \(hex(p.subtext)); border-left: 0.25em solid \(hex(p.surface1)); }
        ul, ol { padding-left: 2em; }
        li + li { margin-top: 0.25em; }
        li > ul, li > ol { margin: 0.25em 0 0; }
        li > p { margin: 0.5em 0; }
        ul.tasks { padding-left: 1.4em; }
        li.task { list-style: none; }
        li.task > input { margin: 0 0.4em 0 -1.3em; vertical-align: -1px; accent-color: \(hex(p.mauve)); }
        table { border-collapse: collapse; display: block; width: max-content; max-width: 100%; overflow: auto; }
        th, td { padding: 6px 13px; border: 1px solid \(hex(p.surface1)); }
        th { font-weight: 600; background: \(hex(p.mantle)); }
        tr:nth-child(2n) td { background: \(hex(p.mantle.withAlphaComponent(0.5))); }
        .alert { padding: 0.5em 1em; border-left: 0.25em solid; }
        .alert > :last-child { margin-bottom: 0; }
        .alert-title { font-weight: 600; margin-bottom: 0.3em; }
        .alert-note { border-color: \(hex(p.blue)); } .alert-note .alert-title { color: \(hex(p.blue)); }
        .alert-tip { border-color: \(hex(p.green)); } .alert-tip .alert-title { color: \(hex(p.green)); }
        .alert-important { border-color: \(hex(p.mauve)); } .alert-important .alert-title { color: \(hex(p.mauve)); }
        .alert-warning { border-color: \(hex(p.yellow)); } .alert-warning .alert-title { color: \(hex(p.yellow)); }
        .alert-caution { border-color: \(hex(p.red)); } .alert-caution .alert-title { color: \(hex(p.red)); }
        .empty { margin-top: 18vh; text-align: center; color: \(hex(p.subtext)); }
        .empty h2 { border: 0; color: \(hex(p.text)); }
        .missing { color: \(hex(p.red)); }
        ::selection { background: \(hex(p.mauve.withAlphaComponent(0.35))); }
        """
    }

    static func page(css: String, body: String) -> String {
        """
        <!doctype html>
        <html><head><meta charset="utf-8"><style id="theme">\(css)</style></head>
        <body><article id="content" class="markdown-body">\(body)</article></body></html>
        """
    }

    private static let emptyState = """
        <div class="empty"><h2>No file open</h2>
        <p>Open a Markdown file with <code>xdg-open notes.md</code> in a terminal,<br>
        Enter on a <code>.md</code> file in Files, or drop one here.</p></div>
        """

    // MARK: TileApp

    func focus() { view.window?.makeFirstResponder(web) }

    func shutdown() {
        source?.cancel()
        source = nil
        urlObservation = nil
        web.stopLoading()
        web.navigationDelegate = nil
    }

    func handleKey(_ e: NSEvent) -> Bool {
        let flags = e.modifierFlags.intersection([.command, .option, .control, .shift])
        let mod = c.mod
        if flags == mod, let ch = e.charactersIgnoringModifiers {
            if ch == "[" { goBack(); return true }
            if ch == "]" { if web.canGoForward { web.goForward() }; return true }
            return false
        }
        guard flags.isEmpty || flags == .shift else { return false }
        if e.keyCode == 51, flags.isEmpty { goBack(); return true } // ⌫
        switch e.characters {
        case "e": editFile(); return true
        case "g": scroll("window.scrollTo(0, 0)"); return true
        case "G": scroll("window.scrollTo(0, document.body.scrollHeight)"); return true
        case "j": scroll("window.scrollBy(0, 60)"); return true
        case "k": scroll("window.scrollBy(0, -60)"); return true
        default: return false
        }
    }

    var sessionState: JSONValue? {
        guard let url else { return .object([:]) }
        return .object(["path": .string(url.path)])
    }
}

// MARK: - Navigation

extension MarkdownApp: WKNavigationDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard let target = navigationAction.request.url, let scheme = target.scheme?.lowercased() else {
            decisionHandler(.allow)
            return
        }
        switch scheme {
        case MarkdownSchemeHandler.scheme:
            let file = URL(fileURLWithPath: target.path)
            if Self.isMarkdown(file) { decisionHandler(.allow); return }
            decisionHandler(.cancel)
            openElsewhere(file.path)
        case "about":
            decisionHandler(.allow)
        case "file": // a file dropped on the page
            decisionHandler(.cancel)
            if Self.isMarkdown(target) { show(target) } else { openElsewhere(target.path) }
        case "http", "https":
            decisionHandler(.cancel)
            manager?.openURL(target.absoluteString)
        default:
            decisionHandler(.cancel)
            NSWorkspace.shared.open(target)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        updateToolbar()
    }

    /// Links to non-Markdown files open like `xdg-open` (folders in Files, the rest in their app).
    private func openElsewhere(_ path: String) {
        guard let wm = manager else { return }
        let reply = Control.open([path], cwd: nil, wm: wm)
        if reply.status != 0 {
            Notifier.shared.post(summary: "Can't open \((path as NSString).lastPathComponent)", urgency: .normal)
        }
    }
}

// MARK: - mlmd: scheme

/// Serves `mlmd://file/<absolute path>`: Markdown files as rendered pages, anything else (images,
/// SVGs…) as the file's bytes, so relative references in a document resolve next to it.
final class MarkdownSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "mlmd"
    /// The current theme's stylesheet, for pages.
    var css: (@MainActor () -> String)?

    static func pageURL(for path: String) -> URL {
        var parts = URLComponents()
        parts.scheme = scheme
        parts.host = "file"
        parts.path = path
        return parts.url!
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        MainActor.assumeIsolated {
            guard let url = urlSchemeTask.request.url else { return }
            let file = URL(fileURLWithPath: url.path)
            let data: Data
            let mime: String
            if MarkdownApp.isMarkdown(file) {
                guard let text = MarkdownApp.read(file) else {
                    urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
                    return
                }
                data = Data(MarkdownApp.page(css: css?() ?? "", body: MarkdownHTML.render(text)).utf8)
                mime = "text/html"
            } else {
                guard let bytes = try? Data(contentsOf: file) else {
                    urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
                    return
                }
                data = bytes
                mime = UTType(filenameExtension: file.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            }
            let response = URLResponse(url: url, mimeType: mime, expectedContentLength: data.count,
                                       textEncodingName: mime == "text/html" ? "utf-8" : nil)
            urlSchemeTask.didReceive(response)
            urlSchemeTask.didReceive(data)
            urlSchemeTask.didFinish()
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
}
