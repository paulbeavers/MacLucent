import AppKit
import Quartz
import UniformTypeIdentifiers

/// Files: a folder tree for developers — git status colours, text files open in `$EDITOR` in a
/// terminal tile, Quick Look, trash/rename/new/duplicate, copy paths, drag in and out, live
/// updates (FSEvents). Enter goes into a folder (or opens a file), ⌫ goes up, →/← expand inline.
final class FilesApp: NSObject, TileApp {
    let view: NSView
    var title: String { root.url.path == NSHomeDirectory() ? "Files — ~" : "Files — \(root.name)" }
    var symbolName: String { "folder" }
    var onTitleChange: (() -> Void)?
    var onRequestClose: (() -> Void)?

    private weak var manager: WindowManager?
    private var c: Config { .shared }
    private(set) var root: FileNode
    private var showHidden: Bool
    private var git: GitStatus?
    private var gitTop: String?
    private var gitRunning = false, gitAgain = false, gitScheduled = false
    private var stream: FSEventStreamRef?
    private var watched: [String] = []
    private var pendingPaths = Set<String>()
    private var renaming: FileNode?
    private var cancelRename = false

    private let toolbar = FlippedView()
    private let upButton = NSButton()
    private let homeButton = NSButton()
    private let pathBar = PathBar()
    private let branchLabel = NSTextField(labelWithString: "")
    private let hiddenButton = NSButton()
    private let terminalButton = NSButton()
    private let scroll = NSScrollView()
    let outline = FilesOutlineView()
    private let emptyLabel = NSTextField(wrappingLabelWithString: "")

    init(manager: WindowManager?, path: String?, showHidden: Bool = false, expanded: [String] = []) {
        self.manager = manager
        self.showHidden = showHidden
        root = FileNode(url: URL(fileURLWithPath: Self.canonical(path ?? NSHomeDirectory())), parent: nil)
        let rootView = FlippedView()
        view = rootView
        super.init()
        rootView.wantsLayer = true
        rootView.onLayout = { [weak self] in self?.layout() }

        func toolButton(_ b: NSButton, _ symbol: String, _ tip: String, _ action: Selector) {
            b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
            b.symbolConfiguration = .init(pointSize: 13, weight: .medium)
            b.isBordered = false
            b.toolTip = tip
            b.target = self
            b.action = action
            toolbar.addSubview(b)
        }
        toolButton(upButton, "arrow.up", "Enclosing folder (⌫)", #selector(goUp))
        toolButton(homeButton, "house", "Home folder", #selector(goHome))
        toolButton(hiddenButton, "eye.slash", "Show hidden files (⌃H)", #selector(toggleHidden))
        toolButton(terminalButton, "terminal", "Open a terminal here", #selector(terminalHere))
        pathBar.onSelect = { [weak self] path in self?.setRoot(path) }
        toolbar.addSubview(pathBar)
        branchLabel.font = c.monoUIFont(11.5, weight: .medium)
        branchLabel.lineBreakMode = .byTruncatingTail
        toolbar.addSubview(branchLabel)
        rootView.addSubview(toolbar)

        outline.owner = self
        outline.style = .plain
        outline.headerView = nil
        outline.rowHeight = 24
        outline.indentationPerLevel = 14
        outline.backgroundColor = .clear
        outline.allowsMultipleSelection = true
        outline.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        outline.intercellSpacing = NSSize(width: 0, height: 0)
        for (id, width) in [("name", 300.0), ("git", 22.0), ("size", 76.0), ("date", 118.0)] {
            let col = NSTableColumn(identifier: .init(id))
            col.width = width
            col.resizingMask = id == "name" ? .autoresizingMask : []
            outline.addTableColumn(col)
            if id == "name" { outline.outlineTableColumn = col }
        }
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.doubleAction = #selector(doubleClicked)
        outline.menu = NSMenu()
        outline.menu?.delegate = self
        outline.setDraggingSourceOperationMask(.copy, forLocal: false)
        outline.setDraggingSourceOperationMask([.move, .copy], forLocal: true)
        outline.registerForDraggedTypes([.fileURL])
        scroll.documentView = outline
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        rootView.addSubview(scroll)
        emptyLabel.alignment = .center
        emptyLabel.font = c.uiFont(13, weight: .regular)
        rootView.addSubview(emptyLabel)

        applyColors()
        NotificationCenter.default.addObserver(self, selector: #selector(configChanged), name: .configDidChange, object: nil)
        setRoot(root.url.path, expanded: expanded)
    }

    deinit {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }

    // MARK: Folder model

    /// realpath(3): FSEvents and git report /private/tmp, not /tmp (URL's own resolver strips /private).
    nonisolated static func canonical(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        guard let p = realpath(expanded, nil) else { return expanded }
        defer { free(p) }
        return String(cString: p)
    }

    private static let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .isHiddenKey,
                                                 .fileSizeKey, .contentModificationDateKey, .isExecutableKey]

    /// Lists a folder into `node.children`, keeping the FileNode objects of entries that are still
    /// there (the outline view keeps their expansion and selection).
    private func load(_ node: FileNode) {
        let old = Dictionary((node.children ?? []).map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        do {
            let urls = try FileManager.default.contentsOfDirectory(at: node.url, includingPropertiesForKeys: Self.keys)
            var kids: [FileNode] = []
            for u in urls {
                let n = old[u.lastPathComponent] ?? FileNode(url: u, parent: node)
                n.update(u)
                if showHidden || !n.isHidden { kids.append(n) }
            }
            kids.sort { a, b in
                a.isFolder != b.isFolder ? a.isFolder : a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
            node.children = kids
            node.error = nil
        } catch {
            node.children = []
            node.error = (error as NSError).localizedFailureReason ?? error.localizedDescription
        }
    }

    /// The loaded node for an absolute (canonical) path, if it's in the tree.
    private func node(forPath path: String) -> FileNode? {
        var p = path
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        if p == root.url.path { return root }
        let prefix = root.url.path == "/" ? "/" : root.url.path + "/"
        guard p.hasPrefix(prefix) else { return nil }
        var n = root
        for part in p.dropFirst(prefix.count).split(separator: "/") {
            guard let next = n.children?.first(where: { $0.name == part }) else { return nil }
            n = next
        }
        return n
    }

    func setRoot(_ path: String, expanded: [String] = [], select: String? = nil) {
        let canonical = Self.canonical(path)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: canonical, isDirectory: &isDir), isDir.boolValue else { return }
        if renaming != nil { view.window?.makeFirstResponder(outline) }
        root = FileNode(url: URL(fileURLWithPath: canonical), parent: nil)
        load(root)
        git = nil
        gitTop = nil
        outline.reloadData()
        for rel in expanded.sorted(by: { $0.count < $1.count }) {
            if let n = node(forPath: (canonical as NSString).appendingPathComponent(rel)), n.isFolder {
                outline.expandItem(n)
            }
        }
        if let select, let n = node(forPath: select) { selectNodes([n]) }
        else if outline.numberOfRows > 0 { outline.selectRowIndexes([0], byExtendingSelection: false) }
        pathBar.set(path: canonical)
        upButton.isEnabled = canonical != "/"
        updateEmpty()
        watch([canonical])
        refreshGit()
        onTitleChange?()
        layout()
    }

    private func reload(_ node: FileNode) {
        guard node.children != nil else { return }
        let selected = selectedNodes
        load(node)
        outline.reloadItem(node === root ? nil : node, reloadChildren: true)
        selectNodes(selected.filter { outline.row(forItem: $0) >= 0 })
        if node === root { updateEmpty() }
    }

    private func reloadAll() {
        func walk(_ n: FileNode) {
            guard n.children != nil else { return }
            load(n)
            n.children?.forEach(walk)
        }
        let selected = selectedNodes
        walk(root)
        outline.reloadData()
        selectNodes(selected.filter { outline.row(forItem: $0) >= 0 })
        updateEmpty()
    }

    private func updateEmpty() {
        emptyLabel.stringValue = root.error.map { "Can't read this folder.\n\($0)" }
            ?? (root.children?.isEmpty == true ? (showHidden ? "Empty folder" : "No files (⌃H shows hidden ones)") : "")
        emptyLabel.isHidden = emptyLabel.stringValue.isEmpty
    }

    // MARK: Live updates (FSEvents)

    private func watch(_ paths: [String]) {
        guard paths != watched else { return }
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
        }
        watched = paths
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                       retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, _, _ in
            guard let info else { return }
            let app = Unmanaged<FilesApp>.fromOpaque(info).takeUnretainedValue()
            let list = (unsafeBitCast(paths, to: NSArray.self) as? [String]) ?? []
            MainActor.assumeIsolated { app.filesChanged(list) }
        }
        guard let s = FSEventStreamCreate(nil, callback, &ctx, paths as CFArray,
                                          FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.25,
                                          FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes)) else { return }
        FSEventStreamSetDispatchQueue(s, .main)
        FSEventStreamStart(s)
        stream = s
    }

    private func filesChanged(_ paths: [String]) {
        if !FileManager.default.fileExists(atPath: root.url.path) { // root deleted or moved away
            var p = root.url.deletingLastPathComponent().path
            while !FileManager.default.fileExists(atPath: p) { p = (p as NSString).deletingLastPathComponent }
            setRoot(p)
            return
        }
        let wasEmpty = pendingPaths.isEmpty
        pendingPaths.formUnion(paths)
        if wasEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                MainActor.assumeIsolated { self?.applyPendingChanges() }
            }
        }
        scheduleGit()
    }

    private func applyPendingChanges() {
        let paths = pendingPaths
        pendingPaths = []
        guard renaming == nil else { return } // a reload would end the inline edit; the rename reloads itself
        if paths.count > 30 { reloadAll(); return }
        let nodes = paths.compactMap { node(forPath: $0) }
        for n in nodes where !nodes.contains(where: { $0 !== n && n.isDescendant(of: $0) }) { reload(n) }
    }

    // MARK: Git

    private func scheduleGit() {
        guard !gitScheduled else { return }
        gitScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            MainActor.assumeIsolated {
                self?.gitScheduled = false
                self?.refreshGit()
            }
        }
    }

    private func refreshGit() {
        guard !gitRunning else { gitAgain = true; return }
        gitRunning = true
        let dir = root.url.path
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let status = GitStatus.read(in: dir)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.gitRunning = false
                    if dir == self.root.url.path { self.applyGit(status) }
                    if self.gitAgain { self.gitAgain = false; self.refreshGit() }
                }
            }
        }
    }

    private func applyGit(_ status: GitStatus?) {
        let changed = status != git
        git = status
        branchLabel.stringValue = status.map { "\u{2387} \($0.branch)" } ?? ""
        branchLabel.toolTip = status.map { "git repository: \($0.top)" }
        if gitTop != status?.top {
            gitTop = status?.top
            // Commits and checkouts touch only .git: watch it too when it's outside this folder.
            var paths = [root.url.path]
            if let top = status?.top, !top.hasPrefix(root.url.path) { paths.append(top + "/.git") }
            watch(paths)
        }
        if changed {
            let selected = selectedNodes
            outline.reloadData()
            selectNodes(selected.filter { outline.row(forItem: $0) >= 0 })
        }
        layout()
    }

    // MARK: Selection & targets

    var selectedNodes: [FileNode] {
        outline.selectedRowIndexes.compactMap { outline.item(atRow: $0) as? FileNode }
    }

    /// What a context-menu action applies to: the right-clicked row, or the selection if it's in it.
    private var targets: [FileNode] {
        let clicked = outline.clickedRow
        if clicked >= 0, !outline.selectedRowIndexes.contains(clicked) {
            return [outline.item(atRow: clicked) as? FileNode].compactMap { $0 }
        }
        return selectedNodes
    }

    /// Where new files and pastes go: a targeted folder, a targeted file's folder, else the root.
    private var destination: FileNode {
        guard let t = targets.first else { return root }
        return t.isFolder ? t : (t.parent ?? root)
    }

    private func selectNodes(_ nodes: [FileNode]) {
        let rows = IndexSet(nodes.map { outline.row(forItem: $0) }.filter { $0 >= 0 })
        outline.selectRowIndexes(rows, byExtendingSelection: false)
        if let first = rows.first { outline.scrollRowToVisible(first) }
    }

    // MARK: Opening

    @objc private func doubleClicked() {
        guard outline.clickedRow >= 0, let n = outline.item(atRow: outline.clickedRow) as? FileNode else { return }
        open(n)
    }

    /// Folders become the root; Markdown opens in the viewer, other text files in the editor;
    /// the rest like `xdg-open`.
    func open(_ n: FileNode) {
        if n.isFolder { setRoot(n.url.path); return }
        if MarkdownApp.isMarkdown(n.url), let wm = manager {
            wm.openNew(MarkdownApp(manager: wm, url: n.url), appID: "markdown")
            return
        }
        if Self.isTextFile(n.url) { edit(n) } else { openDefault(n) }
    }

    private func edit(_ n: FileNode) {
        let file = LucentTerminalView.shellQuoted(n.name)
        manager?.openTerminal(in: n.url.deletingLastPathComponent().path, command: "${VISUAL:-${EDITOR:-nano}} \(file)")
    }

    private func openDefault(_ n: FileNode) {
        if let wm = manager, ["html", "htm", "xhtml", "svg", "pdf"].contains(n.url.pathExtension.lowercased()) {
            wm.openURL(n.url.absoluteString)
        } else if !NSWorkspace.shared.open(n.url) {
            Notifier.shared.post(summary: "No app to open \(n.name)", urgency: .normal)
        }
    }

    private static let textExtensions: Set<String> = [
        "ts", "mts", "cts", "tsx", "jsx", "vue", "svelte", "astro", "go", "rs", "zig", "toml", "lock", "mod", "sum",
        "env", "conf", "cfg", "ini", "gradle", "kt", "kts", "swift", "dart", "ex", "exs", "erl", "hs", "ml", "clj",
        "sql", "prisma", "graphql", "gql", "proto", "tf", "hcl", "nix", "lua", "vim", "fish", "zsh", "bash", "sh",
        "md", "mdx", "rst", "adoc", "csv", "tsv", "log", "diff", "patch", "theme", "entitlements", "plist", "resolved",
    ]

    /// Text and source files open in the editor. Unknown types are sniffed (no NUL in the first 8 KB).
    static func isTextFile(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if textExtensions.contains(ext) { return true }
        if !ext.isEmpty, let t = UTType(filenameExtension: ext), !t.isDynamic {
            if t.conforms(to: .image) || t.conforms(to: .audiovisualContent) || t.conforms(to: .pdf)
                || t.conforms(to: .archive) || t.conforms(to: .application) { return false }
            if t.conforms(to: .text) || t.conforms(to: .sourceCode) || t.conforms(to: .script) { return true }
        }
        guard let h = FileHandle(forReadingAtPath: url.path) else { return false }
        defer { try? h.close() }
        let data = (try? h.read(upToCount: 8192)) ?? Data()
        return !data.contains(0)
    }

    // MARK: Actions

    @objc func goUp() {
        let old = root.url.path
        guard old != "/" else { return }
        setRoot((old as NSString).deletingLastPathComponent, select: old)
    }

    @objc private func goHome() { setRoot(NSHomeDirectory()) }

    @objc func toggleHidden() {
        showHidden.toggle()
        hiddenButton.image = NSImage(systemSymbolName: showHidden ? "eye" : "eye.slash", accessibilityDescription: nil)
        hiddenButton.toolTip = showHidden ? "Hide hidden files (⌃H)" : "Show hidden files (⌃H)"
        reloadAll()
    }

    @objc private func terminalHere() {
        manager?.openTerminal(in: destination.url.path)
    }

    func trash(_ nodes: [FileNode]) {
        let urls = nodes.filter { $0 !== root }.map(\.url)
        guard !urls.isEmpty else { return }
        let row = outline.selectedRowIndexes.first ?? 0
        NSWorkspace.shared.recycle(urls) { [weak self] trashed, error in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { () -> Void in
                    if let error {
                        Notifier.shared.post(summary: "Couldn't move to the Trash", body: error.localizedDescription, urgency: .critical)
                    } else {
                        let what = trashed.count == 1 ? trashed.keys.first!.lastPathComponent : "\(trashed.count) items"
                        Notifier.shared.post(summary: "Moved \(what) to the Trash", urgency: .low, timeout: 2.5)
                    }
                    guard let self else { return }
                    self.reloadAll()
                    let r = min(row, self.outline.numberOfRows - 1)
                    if r >= 0 { self.outline.selectRowIndexes([r], byExtendingSelection: false) }
                }
            }
        }
    }

    func beginRename(_ n: FileNode) {
        guard n !== root else { return }
        let row = outline.row(forItem: n)
        guard row >= 0, let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? FileNameCell,
              let field = cell.textField else { return }
        outline.selectRowIndexes([row], byExtendingSelection: false)
        outline.scrollRowToVisible(row)
        renaming = n
        cancelRename = false
        field.isEditable = true
        field.delegate = self
        view.window?.makeFirstResponder(field)
        let stem = n.isFolder ? n.name : (n.name as NSString).deletingPathExtension
        field.currentEditor()?.selectedRange = NSRange(location: 0, length: (stem.isEmpty ? n.name : stem).utf16.count)
    }

    private func newItem(folder: Bool) {
        let dest = destination
        let url = Self.unique(in: dest.url, name: folder ? "untitled folder" : "untitled")
        do {
            if folder { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false) }
            else if !FileManager.default.createFile(atPath: url.path, contents: nil) { throw CocoaError(.fileWriteUnknown) }
        } catch {
            Notifier.shared.post(summary: "Couldn't create \(url.lastPathComponent)", body: error.localizedDescription, urgency: .critical)
            return
        }
        reload(dest)
        if dest !== root { outline.expandItem(dest) }
        if let n = dest.children?.first(where: { $0.name == url.lastPathComponent }) { beginRename(n) }
    }

    private func duplicate(_ nodes: [FileNode]) {
        copyItems(nodes.map(\.url), into: nil)
    }

    /// Copies (or moves) files in the background. `into` nil: next to each original ("name copy").
    func copyItems(_ urls: [URL], into dest: URL?, move: Bool = false) {
        DispatchQueue.global(qos: .userInitiated).async {
            var failed: [String] = []
            for src in urls {
                let dir = dest ?? src.deletingLastPathComponent()
                if dir.path == src.path || dir.path.hasPrefix(src.path + "/") { failed.append("\(src.lastPathComponent): into itself"); continue }
                if move && dir.path == src.deletingLastPathComponent().path { continue }
                let sameDir = dir.path == src.deletingLastPathComponent().path
                let target = Self.unique(in: dir, name: src.lastPathComponent, copy: sameDir)
                do {
                    if move { try FileManager.default.moveItem(at: src, to: target) }
                    else { try FileManager.default.copyItem(at: src, to: target) }
                } catch { failed.append("\(src.lastPathComponent): \(error.localizedDescription)") }
            }
            guard !failed.isEmpty else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { () -> Void in
                    Notifier.shared.post(summary: move ? "Couldn't move" : "Couldn't copy",
                                         body: failed.joined(separator: "\n"), urgency: .critical)
                }
            }
        }
    }

    /// "name", "name 2", … — or "name copy", "name copy 2", … for duplicates.
    nonisolated static func unique(in dir: URL, name: String, copy: Bool = false) -> URL {
        let ext = (name as NSString).pathExtension
        var stem = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        if copy { stem += " copy" }
        func url(_ i: Int) -> URL {
            let s = i == 1 ? stem : "\(stem) \(i)"
            return dir.appendingPathComponent(ext.isEmpty ? s : "\(s).\(ext)")
        }
        var i = 1
        if !copy, !FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path) {
            return dir.appendingPathComponent(name)
        }
        if !copy { i = 2 }
        while FileManager.default.fileExists(atPath: url(i).path) { i += 1 }
        return url(i)
    }

    /// File URLs plus the paths as text (one per item), so pasting into a terminal or editor works.
    func copyToPasteboard(_ nodes: [FileNode], relative: Bool = false) {
        guard !nodes.isEmpty else { return }
        let base = relative ? (git?.top ?? root.url.path) + "/" : nil
        let pb = NSPasteboard.general
        pb.clearContents()
        if relative {
            pb.setString(nodes.map { n in base.map { n.url.path.hasPrefix($0) ? String(n.url.path.dropFirst($0.count)) : n.url.path } ?? n.url.path }
                .joined(separator: "\n"), forType: .string)
            return
        }
        pb.writeObjects(nodes.map { n in
            let item = NSPasteboardItem()
            item.setString(n.url.absoluteString, forType: .fileURL)
            item.setString(n.url.path, forType: .string)
            return item
        })
    }

    func pasteFromPasteboard() {
        guard let urls = NSPasteboard.general.readObjects(forClasses: [NSURL.self],
                                                          options: [.urlReadingFileURLsOnly: true]) as? [URL],
              !urls.isEmpty else { return }
        copyItems(urls, into: destination.url)
    }

    // MARK: Quick Look

    func toggleQuickLook() {
        if QLPreviewPanel.sharedPreviewPanelExists(), QLPreviewPanel.shared().isVisible {
            QLPreviewPanel.shared().orderOut(nil)
        } else {
            QLPreviewPanel.shared().makeKeyAndOrderFront(nil)
        }
    }

    // MARK: Colours & layout

    @objc private func configChanged() {
        applyColors()
        let selected = selectedNodes
        outline.reloadData()
        selectNodes(selected.filter { outline.row(forItem: $0) >= 0 })
    }

    private func applyColors() {
        view.appearance = c.appearance
        view.layer?.backgroundColor = c.tileBackground(c.mantle).cgColor
        toolbar.wantsLayer = true
        toolbar.layer?.backgroundColor = c.tileBackground(c.base).cgColor
        [upButton, homeButton, hiddenButton, terminalButton].forEach { $0.contentTintColor = c.subtext }
        branchLabel.textColor = c.palette.peach
        emptyLabel.textColor = c.overlay0
        pathBar.applyColors()
    }

    private func layout() {
        let b = view.bounds
        let barH: CGFloat = 36
        toolbar.frame = CGRect(x: 0, y: 0, width: b.width, height: barH)
        var x: CGFloat = 10
        for btn in [upButton, homeButton] {
            btn.frame = CGRect(x: x, y: (barH - 24) / 2, width: 26, height: 24)
            x += 28
        }
        var right = b.width - 10
        for btn in [terminalButton, hiddenButton] {
            right -= 26
            btn.frame = CGRect(x: right, y: (barH - 24) / 2, width: 26, height: 24)
            right -= 2
        }
        branchLabel.sizeToFit()
        let branchW = min(branchLabel.frame.width, max(0, (right - x) * 0.35))
        right -= branchW + (branchW > 0 ? 8 : 0)
        branchLabel.frame = CGRect(x: right + 4, y: (barH - branchLabel.frame.height) / 2, width: branchW, height: branchLabel.frame.height)
        pathBar.frame = CGRect(x: x + 4, y: 0, width: max(0, right - x - 8), height: barH)
        scroll.frame = CGRect(x: 0, y: barH + 4, width: b.width, height: max(0, b.height - barH - 4))
        emptyLabel.frame = CGRect(x: 20, y: barH + 60, width: max(0, b.width - 40), height: 60)
    }

    // MARK: TileApp

    func focus() { view.window?.makeFirstResponder(outline) }

    func shutdown() {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
        }
        if QLPreviewPanel.sharedPreviewPanelExists(), (QLPreviewPanel.shared().currentController as AnyObject?) === outline {
            QLPreviewPanel.shared().orderOut(nil)
        }
        NotificationCenter.default.removeObserver(self)
    }

    var sessionState: JSONValue? {
        var expanded: [JSONValue] = []
        let prefix = root.url.path == "/" ? "/" : root.url.path + "/"
        for row in 0..<outline.numberOfRows {
            if let n = outline.item(atRow: row) as? FileNode, outline.isItemExpanded(n), n.url.path.hasPrefix(prefix) {
                expanded.append(.string(String(n.url.path.dropFirst(prefix.count))))
            }
        }
        return .object(["path": .string(root.url.path), "hidden": .bool(showHidden), "expanded": .array(expanded)])
    }

    /// Enter open · ⇧Enter default app · ⌫ up · Space Quick Look · F2 rename · Mod+⌫ / ⌦ trash ·
    /// ⌃H hidden files · Mod+⇧N new folder. Only while the list has focus (not while renaming).
    func handleKey(_ e: NSEvent) -> Bool {
        guard view.window?.firstResponder === outline else { return false }
        let flags = e.modifierFlags.intersection([.command, .option, .control, .shift])
        let mod = c.mod
        let selected = selectedNodes
        switch e.keyCode {
        case 36 where flags.isEmpty || flags == .shift, 76 where flags.isEmpty || flags == .shift:
            guard let n = selected.first else { return true }
            if flags == .shift && !n.isFolder { openDefault(n) } else if selected.count == 1 || n.isFolder { open(n) }
            else { selected.filter { !$0.isFolder }.forEach(open) }
            return true
        case 51 where flags.isEmpty: goUp(); return true
        case 51 where flags == mod, 117 where flags.isEmpty: trash(selected); return true
        case 49 where flags.isEmpty: toggleQuickLook(); return true
        case 120 where flags.isEmpty: if let n = selected.first { beginRename(n) }; return true
        case 4 where flags == .control: toggleHidden(); return true
        case 45 where flags == [mod, .shift]: newItem(folder: true); return true
        default: return false
        }
    }
}

// MARK: - Outline data source & delegate

extension FilesApp: NSOutlineViewDataSource, NSOutlineViewDelegate {
    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        let n = (item as? FileNode) ?? root
        if n.children == nil { load(n) }
        return n.children?.count ?? 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        ((item as? FileNode) ?? root).children![index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? FileNode)?.isFolder ?? false
    }

    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? { FileRowView() }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let n = item as? FileNode, let id = tableColumn?.identifier.rawValue else { return nil }
        let mark = git?.mark(n.url.path)
        let dirty = n.isFolder && git?.dirty.contains(n.url.path) == true
        if id == "name" {
            let cell = outlineView.makeView(withIdentifier: .init("name"), owner: nil) as? FileNameCell ?? FileNameCell()
            cell.configure(n, mark: mark)
            return cell
        }
        let cell = outlineView.makeView(withIdentifier: .init(id), owner: nil) as? FileTextCell ?? FileTextCell(id: id)
        switch id {
        case "git":
            cell.set(mark?.letter ?? (dirty ? "•" : ""), color: mark?.color ?? Config.shared.yellow)
            cell.toolTip = mark?.description ?? (dirty ? "Contains changes" : nil)
        case "size":
            cell.set(n.isFolder ? "" : n.size.map { Self.sizeFormatter.string(fromByteCount: $0) } ?? "", color: Config.shared.overlay0)
        default:
            cell.set(n.modified.map(Self.dateString) ?? "", color: Config.shared.overlay0)
            cell.toolTip = n.modified.map { DateFormatter.localizedString(from: $0, dateStyle: .medium, timeStyle: .medium) }
        }
        return cell
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        if QLPreviewPanel.sharedPreviewPanelExists(), QLPreviewPanel.shared().isVisible,
           (QLPreviewPanel.shared().currentController as AnyObject?) === outline {
            QLPreviewPanel.shared().reloadData()
        }
    }

    // Drag out (to a terminal, Finder, another Files tile) …
    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        (item as? FileNode)?.url as NSURL?
    }

    // … and drop in: onto a folder, or onto a file / empty space for its folder. ⌥ copies.
    func outlineView(_ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo, proposedItem item: Any?,
                     proposedChildIndex index: Int) -> NSDragOperation {
        var target = (item as? FileNode) ?? root
        if !target.isFolder { target = target.parent ?? root }
        outlineView.setDropItem(target === root ? nil : target, dropChildIndex: NSOutlineViewDropOnItemIndex)
        let copy = NSEvent.modifierFlags.contains(.option) || (info.draggingSource as? NSOutlineView) !== outlineView
        return copy ? .copy : .move
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        guard let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                             options: [.urlReadingFileURLsOnly: true]) as? [URL],
              !urls.isEmpty else { return false }
        let dest = (item as? FileNode) ?? root
        let move = !NSEvent.modifierFlags.contains(.option) && (info.draggingSource as? NSOutlineView) === outlineView
        copyItems(urls, into: dest.url, move: move)
        return true
    }

    private static let sizeFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f
    }()

    private static let relative: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .short
        return f
    }()

    static func dateString(_ d: Date) -> String {
        let age = Date().timeIntervalSince(d)
        if age < 60 { return "just now" }
        if age < 7 * 86400 { return relative.localizedString(for: d, relativeTo: Date()) }
        return DateFormatter.localizedString(from: d, dateStyle: .medium, timeStyle: .none)
    }
}

// MARK: - Context menu, rename, Quick Look data

extension FilesApp: NSMenuDelegate, NSTextFieldDelegate, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let t = targets
        func item(_ title: String, _ key: String = "", _ action: @escaping () -> Void) {
            let i = NSMenuItem(title: title, action: #selector(menuAction(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = MenuAction(action)
            if !key.isEmpty { i.toolTip = key }
            menu.addItem(i)
        }
        if let n = t.first {
            if t.count == 1 {
                item(n.isFolder ? "Open Folder" : "Open") { [weak self] in self?.open(n) }
                if !n.isFolder {
                    item("Open in Editor") { [weak self] in self?.edit(n) }
                    item("Open with Default App") { [weak self] in self?.openDefault(n) }
                }
            }
            item("Quick Look") { [weak self] in
                guard let self else { return }
                self.selectNodes(t)
                self.toggleQuickLook()
            }
            menu.addItem(.separator())
            item("Open Terminal Here") { [weak self] in
                self?.manager?.openTerminal(in: n.isFolder ? n.url.path : n.url.deletingLastPathComponent().path)
            }
            if AppRegistry.app("claude-code")?.available == true {
                item("Open Claude Code Here") { [weak self] in
                    self?.manager?.launch("claude-code", argument: n.isFolder ? n.url.path : n.url.deletingLastPathComponent().path)
                }
            }
            item("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting(t.map(\.url)) }
            menu.addItem(.separator())
            item(t.count == 1 ? "Copy Path" : "Copy Paths") { [weak self] in self?.copyToPasteboard(t) }
            item(t.count == 1 ? "Copy Relative Path" : "Copy Relative Paths") { [weak self] in self?.copyToPasteboard(t, relative: true) }
            menu.addItem(.separator())
        }
        item("New File") { [weak self] in self?.newItem(folder: false) }
        item("New Folder") { [weak self] in self?.newItem(folder: true) }
        if NSPasteboard.general.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) {
            item("Paste Here") { [weak self] in self?.pasteFromPasteboard() }
        }
        if let n = t.first {
            if t.count == 1 { item("Rename…") { [weak self] in self?.beginRename(n) } }
            item("Duplicate") { [weak self] in self?.duplicate(t) }
            item("Move to Trash") { [weak self] in self?.trash(t) }
        }
        menu.addItem(.separator())
        item(showHidden ? "Hide Hidden Files" : "Show Hidden Files") { [weak self] in self?.toggleHidden() }
    }

    @objc private func menuAction(_ sender: NSMenuItem) { (sender.representedObject as? MenuAction)?.run() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            cancelRename = true
            view.window?.makeFirstResponder(outline)
            return true
        }
        return false
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, let n = renaming else { return }
        renaming = nil
        field.isEditable = false
        field.delegate = nil
        let name = field.stringValue.trimmingCharacters(in: .whitespaces)
        defer {
            if view.window?.firstResponder !== outline { view.window?.makeFirstResponder(outline) }
        }
        guard !cancelRename, !name.isEmpty, name != n.name, !name.contains("/") else {
            field.stringValue = n.name
            if !pendingPaths.isEmpty { applyPendingChanges() }
            return
        }
        let target = n.url.deletingLastPathComponent().appendingPathComponent(name)
        do {
            try FileManager.default.moveItem(at: n.url, to: target)
        } catch {
            field.stringValue = n.name
            Notifier.shared.post(summary: "Couldn't rename \(n.name)", body: error.localizedDescription, urgency: .critical)
            return
        }
        let parent = n.parent ?? root
        reload(parent)
        if let renamed = parent.children?.first(where: { $0.name == name }) { selectNodes([renamed]) }
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { selectedNodes.count }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        selectedNodes[index].url as NSURL
    }

    /// Arrow keys in the Quick Look panel move the selection in the list.
    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard event.type == .keyDown, [123, 124, 125, 126].contains(event.keyCode) else { return false }
        outline.keyDown(with: event)
        return true
    }
}

private final class MenuAction {
    let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
}

// MARK: - Model

final class FileNode: NSObject {
    private(set) var url: URL
    let name: String
    weak var parent: FileNode?
    var children: [FileNode]?
    var error: String?
    private(set) var isFolder = false
    private(set) var isPackage = false
    private(set) var isLink = false
    private(set) var isHidden = false
    private(set) var isExecutable = false
    private(set) var size: Int64?
    private(set) var modified: Date?

    init(url: URL, parent: FileNode?) {
        self.url = url
        self.name = url.lastPathComponent
        self.parent = parent
        super.init()
        if parent == nil { isFolder = true }
    }

    func update(_ u: URL) {
        url = u
        let v = try? u.resourceValues(forKeys: Set([.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .isHiddenKey,
                                                    .fileSizeKey, .contentModificationDateKey, .isExecutableKey]))
        isLink = v?.isSymbolicLink ?? false
        isPackage = v?.isPackage ?? false
        var dir = v?.isDirectory ?? false
        if isLink { // a link to a folder behaves like one
            var isDir: ObjCBool = false
            dir = FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir) && isDir.boolValue
        }
        isFolder = dir && !isPackage
        isHidden = name.hasPrefix(".") || (v?.isHidden ?? false)
        isExecutable = !dir && (v?.isExecutable ?? false)
        size = v?.fileSize.map(Int64.init)
        modified = v?.contentModificationDate
    }

    func isDescendant(of other: FileNode) -> Bool {
        var p = parent
        while let n = p { if n === other { return true }; p = n.parent }
        return false
    }
}

enum GitMark: Equatable {
    case modified, added, untracked, deleted, renamed, conflict, ignored

    var letter: String {
        switch self {
        case .modified: "M"
        case .added: "A"
        case .untracked: "U"
        case .deleted: "D"
        case .renamed: "R"
        case .conflict: "!"
        case .ignored: ""
        }
    }

    @MainActor var color: NSColor {
        let c = Config.shared
        switch self {
        case .modified: return c.yellow
        case .added, .untracked: return c.accent2
        case .deleted, .conflict: return c.red
        case .renamed: return c.palette.blue
        case .ignored: return c.overlay0
        }
    }

    var description: String {
        switch self {
        case .modified: "Modified"
        case .added: "Added to the index"
        case .untracked: "Untracked"
        case .deleted: "Deleted"
        case .renamed: "Renamed"
        case .conflict: "Merge conflict"
        case .ignored: "Ignored by git"
        }
    }
}

/// `git status` for the repository containing a folder: a mark per changed path, untracked and
/// ignored folders (everything inside inherits their mark), and the folders that contain changes.
struct GitStatus: Equatable {
    var top: String
    var branch: String
    var marks: [String: GitMark] = [:]
    var folderMarks: [String: GitMark] = [:] // "path/" → mark
    var dirty: Set<String> = []

    func mark(_ path: String) -> GitMark? {
        if let m = marks[path] { return m }
        for (prefix, m) in folderMarks where path.hasPrefix(prefix) { return m }
        return nil
    }

    private static let gitPath: String? = {
        let fm = FileManager.default
        for p in ["/opt/homebrew/bin/git", "/usr/local/bin/git"] where fm.isExecutableFile(atPath: p) { return p }
        // /usr/bin/git is a shim that pops up an install dialog when the developer tools are missing.
        let tools = fm.fileExists(atPath: "/Library/Developer/CommandLineTools/usr/bin/git")
            || fm.fileExists(atPath: "/Applications/Xcode.app")
        return tools ? "/usr/bin/git" : nil
    }()

    private static func run(_ args: [String], in dir: String) -> Data? {
        guard let git = gitPath else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: git)
        p.arguments = ["-C", dir] + args
        var env = ProcessInfo.processInfo.environment
        env["GIT_OPTIONAL_LOCKS"] = "0" // don't rewrite the index (its change would trigger another refresh)
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return p.terminationStatus == 0 ? data : nil
    }

    static func read(in dir: String) -> GitStatus? {
        guard let topData = run(["rev-parse", "--show-toplevel"], in: dir),
              case let top = String(decoding: topData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines),
              !top.isEmpty,
              let data = run(["status", "--porcelain=v1", "-z", "-b", "--ignored"], in: dir) else { return nil }
        let top2 = FilesApp.canonical(top)
        var s = GitStatus(top: top2, branch: "")
        let entries = String(decoding: data, as: UTF8.self).split(separator: "\0", omittingEmptySubsequences: true)
        var skipNext = false
        for e in entries {
            if skipNext { skipNext = false; continue }
            if e.hasPrefix("## ") {
                s.branch = branchText(String(e.dropFirst(3)))
                continue
            }
            guard e.count > 3 else { continue }
            let xy = Array(e.prefix(2))
            let rel = String(e.dropFirst(3))
            let mark: GitMark
            switch (xy[0], xy[1]) {
            case ("?", "?"): mark = .untracked
            case ("!", "!"): mark = .ignored
            case ("U", _), (_, "U"), ("A", "A"), ("D", "D"): mark = .conflict
            case ("R", _), ("C", _): mark = .renamed; skipNext = true // the original path follows
            case ("D", _), (_, "D"): mark = .deleted
            case ("A", _): mark = .added
            default: mark = .modified
            }
            let path = top2 + "/" + rel
            if rel.hasSuffix("/") {
                s.folderMarks[path] = mark
                s.marks[String(path.dropLast())] = mark
            } else {
                s.marks[path] = mark
            }
            guard mark != .ignored else { continue }
            var p = (path.hasSuffix("/") ? String(path.dropLast()) : path) as NSString
            while true {
                p = p.deletingLastPathComponent as NSString
                guard (p as String).count >= top2.count else { break }
                s.dirty.insert(p as String)
            }
        }
        return s
    }

    /// "main...origin/main [ahead 1, behind 2]" → "main ↑1 ↓2".
    private static func branchText(_ line: String) -> String {
        if line.hasPrefix("No commits yet on ") { return String(line.dropFirst(18)) }
        var name = line.components(separatedBy: " [").first ?? line
        if let r = name.range(of: "...") { name = String(name[..<r.lowerBound]) }
        if name.hasPrefix("HEAD") { name = "detached" }
        var text = name
        if let open = line.range(of: " ["), let close = line.range(of: "]", range: open.upperBound..<line.endIndex) {
            for part in line[open.upperBound..<close.lowerBound].components(separatedBy: ", ") {
                if part.hasPrefix("ahead ") { text += " ↑" + part.dropFirst(6) }
                if part.hasPrefix("behind ") { text += " ↓" + part.dropFirst(7) }
            }
        }
        return text
    }
}

// MARK: - Views

/// The list; forwards Copy/Paste (Edit menu) and Quick Look control to the app.
final class FilesOutlineView: NSOutlineView {
    weak var owner: FilesApp?

    @objc func copy(_ sender: Any?) { owner.map { $0.copyToPasteboard($0.selectedNodes) } }
    @objc func paste(_ sender: Any?) { owner?.pasteFromPasteboard() }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = owner
        panel.delegate = owner
    }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil
        panel.delegate = nil
    }
}

final class FileRowView: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        let c = Config.shared
        c.accent.withAlphaComponent(isEmphasized ? 0.28 : 0.16).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 1), xRadius: 5, yRadius: 5).fill()
    }
}

final class FileNameCell: NSTableCellView {
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        identifier = .init("name")
        icon.imageScaling = .scaleProportionallyDown
        label.lineBreakMode = .byTruncatingMiddle
        label.cell?.isScrollable = false
        label.isBordered = false
        label.drawsBackground = false
        addSubview(icon)
        addSubview(label)
        imageView = icon
        textField = label
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(_ n: FileNode, mark: GitMark?) {
        let c = Config.shared
        label.stringValue = n.name
        label.font = c.uiFont(12.5, weight: n.isFolder ? .medium : .regular)
        var color = n.isHidden ? c.subtext : c.text
        if let mark, mark != .ignored { color = mark.color }
        if mark == .ignored { color = c.overlay0 }
        label.textColor = color
        let (symbol, tint) = Self.symbol(for: n)
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12.5, weight: .regular))
        icon.contentTintColor = mark == .ignored ? c.overlay0 : tint
        toolTip = n.isLink ? (try? FileManager.default.destinationOfSymbolicLink(atPath: n.url.path)).map { "→ \($0)" } : nil
        needsLayout = true
    }

    override func layout() {
        super.layout()
        icon.frame = CGRect(x: 2, y: (bounds.height - 16) / 2, width: 18, height: 16)
        label.sizeToFit()
        label.frame = CGRect(x: 24, y: (bounds.height - label.frame.height) / 2,
                             width: max(0, bounds.width - 28), height: label.frame.height)
    }

    @MainActor static func symbol(for n: FileNode) -> (String, NSColor) {
        let p = Config.shared.palette
        if n.isFolder {
            return (n.isLink ? "folder.badge.questionmark" : n.name == ".git" ? "folder" : "folder.fill",
                    n.name == ".git" ? p.overlay : p.blue)
        }
        if n.isPackage { return ("shippingbox", p.peach) }
        let ext = n.url.pathExtension.lowercased()
        if n.isLink { return ("arrow.turn.up.right", p.teal) }
        switch ext {
        case "png", "jpg", "jpeg", "gif", "webp", "heic", "tiff", "bmp", "ico", "icns", "svg": return ("photo", p.pink)
        case "zip", "gz", "tgz", "xz", "bz2", "zst", "tar", "7z", "rar", "dmg", "iso", "raw", "img", "qcow2": return ("doc.zipper", p.peach)
        case "pdf": return ("doc.richtext", p.red)
        case "md", "mdx", "txt", "rst", "adoc": return ("doc.text", p.subtext)
        case "json", "yaml", "yml", "toml", "ini", "conf", "cfg", "env", "plist", "xml", "lock", "resolved": return ("gearshape", p.yellow)
        case "mp3", "wav", "aiff", "m4a", "flac", "mp4", "mov", "mkv", "webm": return ("play.rectangle", p.lavender)
        case "": if n.isExecutable { return ("terminal", p.green) }
        default:
            if FilesApp.textExtensionsForIcons.contains(ext) { return ("chevron.left.forwardslash.chevron.right", p.teal) }
        }
        return ("doc", p.subtext)
    }
}

extension FilesApp {
    static let textExtensionsForIcons: Set<String> = [
        "swift", "c", "h", "m", "mm", "cpp", "hpp", "cc", "rs", "go", "py", "rb", "js", "mjs", "cjs", "ts", "tsx",
        "jsx", "vue", "svelte", "astro", "java", "kt", "kts", "scala", "cs", "fs", "php", "lua", "sh", "bash", "zsh",
        "fish", "pl", "r", "dart", "ex", "exs", "erl", "hs", "ml", "clj", "zig", "nim", "sql", "html", "htm", "css",
        "scss", "sass", "less", "graphql", "proto", "tf", "nix", "vim", "el", "gradle", "cmake", "mk", "dockerfile",
    ]
}

final class FileTextCell: NSTableCellView {
    private let label = NSTextField(labelWithString: "")

    init(id: String) {
        super.init(frame: .zero)
        identifier = .init(id)
        label.alignment = id == "git" ? .center : .right
        label.lineBreakMode = .byClipping
        label.font = id == "git" ? Config.shared.monoUIFont(11.5, weight: .bold) : Config.shared.monoUIFont(11, weight: .regular)
        addSubview(label)
        textField = label
    }

    required init?(coder: NSCoder) { fatalError() }

    func set(_ text: String, color: NSColor) {
        label.stringValue = text
        label.textColor = color
        needsLayout = true
    }

    override func layout() {
        super.layout()
        label.sizeToFit()
        label.frame = CGRect(x: 0, y: (bounds.height - label.frame.height) / 2,
                             width: max(0, bounds.width - (label.alignment == .right ? 10 : 0)), height: label.frame.height)
    }
}

/// Breadcrumbs: one button per folder; the leading ones are hidden when they don't fit.
final class PathBar: NSView {
    var onSelect: ((String) -> Void)?
    private var buttons: [NSButton] = []
    private var separators: [NSTextField] = []
    private var path = "/"

    override var isFlipped: Bool { true }

    func set(path: String) {
        self.path = path
        buttons.forEach { $0.removeFromSuperview() }
        separators.forEach { $0.removeFromSuperview() }
        buttons = []
        separators = []
        let home = NSHomeDirectory()
        var parts: [(String, String)] = [] // (title, full path)
        var p = path
        while true {
            let title = p == home ? "~" : p == "/" ? "/" : (p as NSString).lastPathComponent
            parts.insert((title, p), at: 0)
            if p == home || p == "/" { break }
            p = (p as NSString).deletingLastPathComponent
        }
        for (i, (title, full)) in parts.enumerated() {
            let b = NSButton(title: title, target: self, action: #selector(tapped(_:)))
            b.isBordered = false
            b.identifier = .init(full)
            b.font = Config.shared.uiFont(12.5, weight: i == parts.count - 1 ? .semibold : .regular)
            addSubview(b)
            buttons.append(b)
            if i < parts.count - 1 {
                let s = NSTextField(labelWithString: "›")
                s.font = Config.shared.uiFont(12.5, weight: .regular)
                addSubview(s)
                separators.append(s)
            }
        }
        applyColors()
        needsLayout = true
    }

    func applyColors() {
        let c = Config.shared
        for (i, b) in buttons.enumerated() {
            b.contentTintColor = i == buttons.count - 1 ? c.text : c.subtext
            b.attributedTitle = NSAttributedString(string: b.title, attributes: [
                .font: b.font ?? c.uiFont(12.5), .foregroundColor: i == buttons.count - 1 ? c.text : c.subtext])
        }
        separators.forEach { $0.textColor = c.overlay0 }
    }

    @objc private func tapped(_ sender: NSButton) {
        if let p = sender.identifier?.rawValue { onSelect?(p) }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        buttons.forEach { $0.sizeToFit() }
        separators.forEach { $0.sizeToFit() }
        let sepW = (separators.first?.frame.width ?? 6) + 4
        // Show as many trailing components as fit.
        var used: CGFloat = 0
        var first = buttons.count
        for i in stride(from: buttons.count - 1, through: 0, by: -1) {
            let w = buttons[i].frame.width + (i < buttons.count - 1 ? sepW : 0)
            if used + w > bounds.width && i < buttons.count - 1 { break }
            used += w
            first = i
        }
        var x: CGFloat = 0
        for (i, b) in buttons.enumerated() {
            let shown = i >= first
            b.isHidden = !shown
            if i < separators.count { separators[i].isHidden = !shown }
            guard shown else { continue }
            b.frame.origin = CGPoint(x: x, y: (bounds.height - b.frame.height) / 2)
            b.frame.size.width = min(b.frame.width, max(0, bounds.width - x))
            x += b.frame.width
            if i < separators.count {
                separators[i].frame.origin = CGPoint(x: x + 2, y: (bounds.height - separators[i].frame.height) / 2)
                x += sepW
            }
        }
        if first > 0, first < buttons.count {
            buttons[first].toolTip = buttons[first].identifier?.rawValue
        }
    }
}
