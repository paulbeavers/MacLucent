import Foundation

/// Tokens of Claude replies, as Claude Code records them in each assistant message's `usage`.
struct TokenCount: Equatable, Sendable {
    var input = 0, cacheWrite = 0, cacheRead = 0, output = 0

    var total: Int { input + cacheWrite + cacheRead + output }

    init() {}

    init(usage u: [String: Any]) {
        func n(_ k: String) -> Int { (u[k] as? NSNumber)?.intValue ?? 0 }
        input = n("input_tokens")
        cacheWrite = n("cache_creation_input_tokens")
        cacheRead = n("cache_read_input_tokens")
        output = n("output_tokens")
    }

    static func += (a: inout TokenCount, b: TokenCount) {
        a.input += b.input; a.cacheWrite += b.cacheWrite; a.cacheRead += b.cacheRead; a.output += b.output
    }

    /// "12k input · 340k cache write · 2.1M cache read · 45k output"
    var breakdown: String {
        [(input, "input"), (cacheWrite, "cache write"), (cacheRead, "cache read"), (output, "output")]
            .map { "\(Self.short($0.0)) \($0.1)" }.joined(separator: " · ")
    }

    static func short(_ n: Int) -> String {
        n >= 1_000_000 ? String(format: "%.1fM", Double(n) / 1_000_000) : n >= 1000 ? "\(n / 1000)k" : "\(n)"
    }
}

/// One day of Claude Code use, across every session (windows open or not).
struct DayUsage: Equatable, Sendable {
    var tokens = TokenCount()
    /// Messages you typed (not tool results, slash-command wrappers or interruptions).
    var prompts = 0
    var sessions = Set<String>()
}

/// Token usage read from Claude Code's transcripts (`~/.claude/projects/*/<session>.jsonl`, and
/// subagent runs in `<session>/subagents/*.jsonl`). Claude Code writes a reply once per content
/// block with the same message id and usage, so each id counts once. Files are read
/// incrementally (only the bytes added since the last pass) on a background queue; `refresh`
/// is throttled, and the latest results are in `snapshot`.
@MainActor
enum ClaudeUsage {
    struct Snapshot: Sendable {
        /// Per session transcript (by path): its own replies plus its subagents'.
        var sessions: [String: TokenCount] = [:]
        var today = DayUsage()
    }

    private(set) static var snapshot = Snapshot()
    private static let scanner = UsageScanner()
    private static var running = false
    private static var last = Date.distantPast

    /// Rescans (at most every 3 s) the given session transcripts and every transcript touched today.
    static func refresh(sessions: [URL]) {
        let now = Date()
        guard !running, now.timeIntervalSince(last) >= 3 else { return }
        running = true
        last = now
        let paths = sessions.map(\.path)
        let scanner = scanner
        DispatchQueue.global(qos: .utility).async {
            let s = scanner.scan(sessions: paths)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    snapshot = s
                    running = false
                }
            }
        }
    }
}

/// The scanning state; used from one background task at a time (`ClaudeUsage.running`).
private final class UsageScanner: @unchecked Sendable {
    private struct FileState {
        var offset: UInt64 = 0
        var ids = Set<String>()
        var total = TokenCount()
    }

    private var files: [String: FileState] = [:]
    /// Message ids and prompt uuids already counted in a day (a forked or resumed session can
    /// repeat earlier lines in a new file).
    private var countedIDs = Set<String>()
    private var countedPrompts = Set<String>()
    private var days: [String: DayUsage] = [:]

    private let projects = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude/projects")
    private let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private let isoPlain = ISO8601DateFormatter()
    private let dayFormat: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    func scan(sessions: [String]) -> ClaudeUsage.Snapshot {
        let fm = FileManager.default
        let startOfToday = Calendar.current.startOfDay(for: Date())
        var paths = Set<String>()
        // Everything touched today, for the day's total.
        for dir in (try? fm.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil)) ?? [] {
            for f in transcripts(in: dir) + subagentFiles(of: dir) where modified(f) >= startOfToday { paths.insert(f) }
        }
        // The open windows' sessions, whenever they last changed.
        for s in sessions {
            paths.insert(s)
            subagents(ofSession: s).forEach { paths.insert($0) }
        }
        for p in paths.sorted() { read(p) }

        var snap = ClaudeUsage.Snapshot()
        for s in sessions {
            var t = files[s]?.total ?? TokenCount()
            for sub in subagents(ofSession: s) { t += files[sub]?.total ?? TokenCount() }
            snap.sessions[s] = t
        }
        snap.today = days[dayFormat.string(from: Date())] ?? DayUsage()
        return snap
    }

    private func transcripts(in dir: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { $0.hasSuffix(".jsonl") }.map { dir.appendingPathComponent($0).path }
    }

    /// `<project>/<session>/subagents/*.jsonl` for every session folder in a project.
    private func subagentFiles(of dir: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { !$0.hasSuffix(".jsonl") }
            .flatMap { transcripts(in: dir.appendingPathComponent($0).appendingPathComponent("subagents")) }
    }

    private func subagents(ofSession path: String) -> [String] {
        let dir = URL(fileURLWithPath: String(path.dropLast(".jsonl".count))).appendingPathComponent("subagents")
        return transcripts(in: dir)
    }

    private func modified(_ path: String) -> Date {
        ((try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date) ?? .distantPast
    }

    /// Reads what was added since the last pass, up to the last complete line.
    private func read(_ path: String) {
        guard let size = ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.uint64Value
        else { return }
        var st = files[path] ?? FileState()
        if size < st.offset { st = FileState() } // rewritten
        guard size > st.offset, let h = FileHandle(forReadingAtPath: path) else { return }
        defer { try? h.close() }
        try? h.seek(toOffset: st.offset)
        guard let data = try? h.readToEnd(), let end = data.lastIndex(of: 0x0A) else { return }
        let isSubagent = path.contains("/subagents/")
        for line in data[data.startIndex..<end].split(separator: 0x0A) {
            process(line, &st, isSubagent: isSubagent)
        }
        st.offset += UInt64(end - data.startIndex + 1)
        files[path] = st
    }

    private static let assistantTag = Data(#""type":"assistant""#.utf8)
    private static let userTag = Data(#""type":"user""#.utf8)

    private func process(_ line: Data.SubSequence, _ st: inout FileState, isSubagent: Bool) {
        // Most lines are bookkeeping (request blobs, snapshots): skip them without parsing.
        let isAssistant = line.range(of: Self.assistantTag) != nil
        guard isAssistant || (!isSubagent && line.range(of: Self.userTag) != nil),
              let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let type = o["type"] as? String, let msg = o["message"] as? [String: Any] else { return }
        let day = (o["timestamp"] as? String).flatMap { iso.date(from: $0) ?? isoPlain.date(from: $0) }
            .map { dayFormat.string(from: $0) }
        if type == "assistant" {
            guard let id = msg["id"] as? String, let u = msg["usage"] as? [String: Any],
                  st.ids.insert(id).inserted else { return }
            let t = TokenCount(usage: u)
            st.total += t
            if let day, countedIDs.insert(id).inserted {
                days[day, default: DayUsage()].tokens += t
                if let s = o["sessionId"] as? String { days[day, default: DayUsage()].sessions.insert(s) }
            }
        } else if type == "user", o["isSidechain"] as? Bool != true, o["isMeta"] as? Bool != true,
                  let day, let uuid = o["uuid"] as? String, Self.isPrompt(msg["content"]),
                  countedPrompts.insert(uuid).inserted {
            days[day, default: DayUsage()].prompts += 1
        }
    }

    /// Typed text — not tool results, slash-command wrappers, hook output or interruption markers.
    private static func isPrompt(_ content: Any?) -> Bool {
        func ok(_ s: String) -> Bool {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return !t.isEmpty && !t.hasPrefix("<") && !t.hasPrefix("[Request interrupted")
        }
        if let s = content as? String { return ok(s) }
        return (content as? [[String: Any]] ?? []).contains { $0["type"] as? String == "text" && ok($0["text"] as? String ?? "") }
    }
}
