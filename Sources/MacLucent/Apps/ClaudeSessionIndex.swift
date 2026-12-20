import Foundation

/// One Claude Code conversation on disk (`~/.claude/projects/<project>/<session>.jsonl`), reduced
/// to what the Claude Windows search shows and matches: folder, branch, title, times, and the
/// searchable text — your prompts, Claude's replies and the files it touched (no tool output or
/// bookkeeping lines).
struct PastSession: Sendable {
    enum Kind: Sendable { case prompt, reply, file }
    struct Text: Sendable {
        let kind: Kind
        let text: String
        let lower: String
    }

    let path: String
    var id: String { ((path as NSString).lastPathComponent as NSString).deletingPathExtension }
    var cwd: String?
    var branch: String?
    var title: String?
    /// A title set with /rename wins over Claude Code's generated one.
    var hasCustomTitle = false
    var lastPrompt: String?
    var first: Date?
    var last: Date?
    var prompts = 0
    var texts: [Text] = []

    /// A match: the text to show (nil = the whole session matched on folder/title only).
    struct Match {
        let session: PastSession
        let snippet: Text?
    }

    /// Every word must appear somewhere (folder, branch, title or text); the snippet is the newest
    /// text containing the most words.
    func match(_ words: [String]) -> Match? {
        let meta = [cwd, branch, title].compactMap { $0?.lowercased() }.joined(separator: "\n")
        var found = Set<String>()
        for w in words where meta.contains(w) { found.insert(w) }
        var best: Text?
        var bestHits = 0
        for t in texts.reversed() {
            let hits = words.filter { t.lower.contains($0) }
            guard !hits.isEmpty else { continue }
            found.formUnion(hits)
            if hits.count > bestHits { best = t; bestHits = hits.count }
            if found.count == words.count && bestHits == words.count { break }
        }
        return found.count == words.count ? Match(session: self, snippet: best) : nil
    }
}

/// The searchable index of all Claude Code sessions. Built and kept up to date on a background
/// queue (files are read incrementally, like `ClaudeUsage`); `sessions` holds the latest result,
/// newest first. Claude Code keeps transcripts for 30 days by default (`cleanupPeriodDays`).
@MainActor
enum ClaudeSessionIndex {
    private(set) static var sessions: [PastSession] = []
    /// Called on the main thread when `sessions` changed.
    static var onUpdate: (() -> Void)?
    private static let builder = IndexBuilder()
    private static var running = false
    private static var last = Date.distantPast

    /// Rescans (at most every 5 s, unless `force`).
    static func refresh(force: Bool = false) {
        let now = Date()
        guard !running, force || now.timeIntervalSince(last) >= 5 else { return }
        running = true
        last = now
        let builder = builder
        DispatchQueue.global(qos: .userInitiated).async {
            let (list, changed) = builder.scan()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    running = false
                    guard changed else { return }
                    sessions = list
                    onUpdate?()
                }
            }
        }
    }

    /// Sessions matching every word of `query` (case-insensitive), newest first.
    static func search(_ query: String, excluding: Set<String>, limit: Int = 30) -> [PastSession.Match] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        var out: [PastSession.Match] = []
        for s in sessions where s.prompts > 0 && !excluding.contains(s.path) {
            if words.isEmpty {
                out.append(.init(session: s, snippet: nil))
            } else if let m = s.match(words) {
                out.append(m)
            }
            if out.count >= limit { break }
        }
        return out
    }
}

/// Scanning state; used from one background task at a time (`ClaudeSessionIndex.running`).
private final class IndexBuilder: @unchecked Sendable {
    private struct FileState {
        var offset: UInt64 = 0
        var session: PastSession
    }

    private var files: [String: FileState] = [:]
    private let projects = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude/projects")
    private let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private let isoPlain = ISO8601DateFormatter()

    /// All sessions newest first, and whether anything changed since the last scan.
    func scan() -> ([PastSession], Bool) {
        let fm = FileManager.default
        var present = Set<String>()
        var changed = false
        for dir in (try? fm.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil)) ?? [] {
            for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where name.hasSuffix(".jsonl") {
                let path = dir.appendingPathComponent(name).path
                present.insert(path)
                if read(path) { changed = true }
            }
        }
        for gone in Set(files.keys).subtracting(present) { files[gone] = nil; changed = true }
        let list = files.values.map(\.session).sorted { ($0.last ?? .distantPast) > ($1.last ?? .distantPast) }
        return (list, changed)
    }

    private static let tags = [#""type":"user""#, #""type":"assistant""#, #""type":"ai-title""#, #""type":"custom-title""#]
        .map { Data($0.utf8) }

    /// Reads what was added since the last pass, up to the last complete line. Returns whether
    /// the file changed.
    private func read(_ path: String) -> Bool {
        guard let size = ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.uint64Value
        else { return false }
        var st = files[path] ?? FileState(session: PastSession(path: path))
        if size < st.offset { st = FileState(session: PastSession(path: path)) } // rewritten
        guard size > st.offset || files[path] == nil else { return false }
        defer { files[path] = st }
        guard size > st.offset, let h = FileHandle(forReadingAtPath: path) else { return true }
        defer { try? h.close() }
        try? h.seek(toOffset: st.offset)
        guard let data = try? h.readToEnd(), let end = data.lastIndex(of: 0x0A) else { return false }
        for line in data[data.startIndex..<end].split(separator: 0x0A)
        where Self.tags.contains(where: { line.range(of: $0) != nil }) {
            if let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] { process(o, &st.session) }
        }
        st.offset += UInt64(end - data.startIndex + 1)
        return true
    }

    private func process(_ o: [String: Any], _ s: inout PastSession) {
        guard let type = o["type"] as? String else { return }
        switch type {
        case "ai-title":
            if let t = o["aiTitle"] as? String, !t.isEmpty, !s.hasCustomTitle { s.title = t }
            return
        case "custom-title":
            if let t = o["customTitle"] as? String ?? o["title"] as? String, !t.isEmpty { s.title = t; s.hasCustomTitle = true }
            return
        case "user", "assistant":
            break
        default:
            return
        }
        guard o["isSidechain"] as? Bool != true, o["isMeta"] as? Bool != true,
              let msg = o["message"] as? [String: Any] else { return }
        if s.cwd == nil, let c = o["cwd"] as? String { s.cwd = c }
        if let b = o["gitBranch"] as? String, !b.isEmpty, b != "HEAD" { s.branch = b }
        if let t = o["timestamp"] as? String, let d = iso.date(from: t) ?? isoPlain.date(from: t) {
            if s.first == nil { s.first = d }
            s.last = d
        }
        func add(_ kind: PastSession.Kind, _ text: String) {
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { return }
            s.texts.append(.init(kind: kind, text: t, lower: t.lowercased()))
        }
        if type == "user" {
            let content = msg["content"]
            let typed = (content as? String).map { [$0] }
                ?? (content as? [[String: Any]] ?? []).filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }
            for p in typed where Self.isPrompt(p) {
                add(.prompt, p)
                s.prompts += 1
                s.lastPrompt = p.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return
        }
        for b in msg["content"] as? [[String: Any]] ?? [] {
            switch b["type"] as? String {
            case "text":
                add(.reply, b["text"] as? String ?? "")
            case "tool_use":
                // Files it changed (reads would drown the results).
                let name = b["name"] as? String ?? ""
                let input = b["input"] as? [String: Any] ?? [:]
                if ["Edit", "Write", "MultiEdit", "NotebookEdit"].contains(name),
                   let f = input["file_path"] as? String ?? input["notebook_path"] as? String {
                    add(.file, "\(name)  \(f)")
                }
            default: break
            }
        }
    }

    /// Typed text — not tool results, slash-command wrappers, hook output or interruption markers.
    private static func isPrompt(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return !t.isEmpty && !t.hasPrefix("<") && !t.hasPrefix("[Request interrupted")
    }
}
