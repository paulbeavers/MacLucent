import Foundation

/// What a Claude tile is doing, for the Claude Windows panel. Both Claude tiles (the chat tile and
/// the Claude Code terminal tile) report it through `ClaudeActivityReporting`, so the panel needs no
/// per-app code.
struct ClaudeActivity {
    enum State {
        case working, needsInput, idle, notStarted

        var label: String {
            switch self {
            case .working: return "Working"
            case .needsInput: return "Needs your OK"
            case .idle: return "Idle"
            case .notStarted: return "Not started"
            }
        }
    }

    /// The folder Claude works in (nil on Claude Code's start screen).
    var folder: String?
    var state: State
    /// A short name for the conversation (Claude Code's terminal title), if known.
    var topic: String?
    /// The user's latest message.
    var lastPrompt: String?
    /// What Claude did last: a tool call ("Edit  Sources/App.swift") or the start of its reply.
    var lastAction: String?
    /// When the current turn started (working) or when anything last happened.
    var since: Date?
    /// The model of the latest reply (API id, e.g. "claude-opus-5-5").
    var model: String?
    /// Tokens in the context at the latest reply (input incl. cache + output).
    var contextTokens: Int?
    /// The session's transcript, once Claude Code has written one (for `ClaudeUsage`).
    var transcript: URL?

    /// "Opus 5.5" from "claude-opus-5-5" (dated ids lose the date).
    static func modelName(_ id: String) -> String {
        var parts = id.split(separator: "-").map(String.init)
        if parts.first == "claude" { parts.removeFirst() }
        if let last = parts.last, last.count == 8, Int(last) != nil { parts.removeLast() }
        guard let family = parts.first else { return id }
        let version = parts.dropFirst().filter { Int($0) != nil }.joined(separator: ".")
        return family.prefix(1).uppercased() + family.dropFirst() + (version.isEmpty ? "" : " \(version)")
    }

    /// The model's context window: 1M for current models, 200k for the older ones
    /// (Claude 3.x, Opus 4/4.1/4.5, Sonnet 4/4.5, Haiku 4.5 — platform docs, Dec 2026).
    static func contextWindow(_ id: String?, used: Int) -> Int {
        let small = ["claude-3", "claude-opus-4-5", "claude-opus-4-1", "claude-opus-4-2025",
                     "claude-sonnet-4-5", "claude-sonnet-4-2025", "claude-haiku-4-5"]
        let window = id.map { m in small.contains { m.hasPrefix($0) } } == true ? 200_000 : 1_000_000
        return used > window ? 1_000_000 : window
    }
}

@MainActor
protocol ClaudeActivityReporting: AnyObject {
    var claudeActivity: ClaudeActivity { get }
}

/// The tail of a Claude Code transcript (`~/.claude/projects/*/<session>.jsonl`, Claude Code's
/// internal format — read leniently), reduced to what the panel shows. Cached by size and date,
/// so polling it every second costs a `stat` while nothing changes.
@MainActor
enum ClaudeTranscript {
    struct Summary {
        var lastPrompt: String?
        var lastAction: String?
        /// A tool call without a result yet: running, or waiting for the user's OK.
        var pendingTool = false
        var modified: Date?
        /// The last message's own timestamp (resuming a session appends bookkeeping lines, so the
        /// file's date isn't when anything happened).
        var lastMessageAt: Date?
        var model: String?
        var contextTokens: Int?
    }

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static var cache: [String: (size: UInt64, date: Date, summary: Summary)] = [:]

    static func summary(of url: URL, cwd: String) -> Summary? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.uint64Value,
              let date = attrs[.modificationDate] as? Date else { return nil }
        if let c = cache[url.path], c.size == size, c.date == date { return c.summary }
        var s = parse(url: url, size: size, cwd: cwd)
        s.modified = date
        cache[url.path] = (size, date, s)
        return s
    }

    private static func parse(url: URL, size: UInt64, cwd: String) -> Summary {
        var s = Summary()
        guard let h = try? FileHandle(forReadingFrom: url) else { return s }
        defer { try? h.close() }
        let window: UInt64 = 512 * 1024
        let start = size > window ? size - window : 0
        try? h.seek(toOffset: start)
        guard let data = try? h.readToEnd() else { return s }
        var lines = data.split(separator: 0x0A)
        if start > 0, !lines.isEmpty { lines.removeFirst() } // partial line
        var pending = Set<String>()
        for line in lines {
            guard let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  let type = o["type"] as? String, type == "user" || type == "assistant",
                  o["isSidechain"] as? Bool != true, o["isMeta"] as? Bool != true,
                  let msg = o["message"] as? [String: Any] else { continue }
            if let t = o["timestamp"] as? String, let d = iso.date(from: t) { s.lastMessageAt = d }
            if type == "assistant", let m = msg["model"] as? String, m.hasPrefix("claude"),
               let u = msg["usage"] as? [String: Any] {
                s.model = m
                s.contextTokens = ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens", "output_tokens"]
                    .reduce(0) { $0 + ((u[$1] as? NSNumber)?.intValue ?? 0) }
            }
            if let text = msg["content"] as? String {
                if type == "user", let p = prompt(text) { s.lastPrompt = p; s.lastAction = nil }
                continue
            }
            for b in msg["content"] as? [[String: Any]] ?? [] {
                switch (type, b["type"] as? String) {
                case ("user", "text"):
                    if let p = prompt(b["text"] as? String ?? "") { s.lastPrompt = p; s.lastAction = nil }
                case ("user", "tool_result"):
                    if let id = b["tool_use_id"] as? String { pending.remove(id) }
                case ("assistant", "tool_use"):
                    let name = b["name"] as? String ?? "Tool"
                    let detail = ChatEntry.summary(tool: name, input: b["input"] as? [String: Any] ?? [:], cwd: cwd, full: false)
                    s.lastAction = detail.isEmpty ? name : "\(name)  \(detail)"
                    if let id = b["id"] as? String { pending.insert(id) }
                case ("assistant", "text"):
                    if let t = firstLine(b["text"] as? String ?? "") { s.lastAction = t }
                default: break
                }
            }
        }
        s.pendingTool = !pending.isEmpty
        return s
    }

    /// A real prompt (not a slash-command wrapper, hook output or interruption marker), one line.
    static func prompt(_ text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !t.hasPrefix("<"), !t.hasPrefix("[Request interrupted") else { return nil }
        return firstLine(t)
    }

    static func firstLine(_ text: String) -> String? {
        let line = text.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        guard !line.isEmpty else { return nil }
        let plain = line.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
        return plain.count > 200 ? String(plain.prefix(200)) + "…" : plain
    }
}

/// The checked-out branch of the repository containing a folder, read straight from `.git/HEAD`
/// (no git subprocess; cheap enough for the panel's 1 s refresh). Handles worktrees and
/// submodules (`.git` file with `gitdir:`); a detached HEAD gives the short commit.
enum GitHead {
    static func branch(at folder: String) -> String? {
        let fm = FileManager.default
        var dir = URL(fileURLWithPath: folder).standardizedFileURL
        while true {
            let git = dir.appendingPathComponent(".git")
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: git.path, isDirectory: &isDir) {
                var gitDir = git
                if !isDir.boolValue {
                    guard let text = try? String(contentsOf: git, encoding: .utf8),
                          let line = text.split(whereSeparator: \.isNewline).first, line.hasPrefix("gitdir:") else { return nil }
                    let path = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
                    gitDir = path.hasPrefix("/") ? URL(fileURLWithPath: path) : dir.appendingPathComponent(path)
                }
                guard let head = try? String(contentsOf: gitDir.appendingPathComponent("HEAD"), encoding: .utf8)
                    .trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
                if head.hasPrefix("ref: refs/heads/") { return String(head.dropFirst("ref: refs/heads/".count)) }
                return head.count >= 7 ? String(head.prefix(7)) : nil
            }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { return nil }
            dir = parent
        }
    }
}
