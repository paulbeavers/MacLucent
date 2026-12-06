import AppKit

/// Finds the Claude Code CLI. Checked on demand, so installing it while MacLucent runs works.
enum ClaudeCLI {
    static var path: String? {
        let home = NSHomeDirectory()
        var candidates = ["\(home)/.local/bin/claude", "\(home)/.claude/local/claude", "/opt/homebrew/bin/claude",
                          "/usr/local/bin/claude", "\(home)/.npm-global/bin/claude", "\(home)/.bun/bin/claude"]
        for dir in (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":") {
            candidates.append("\(dir)/claude")
        }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static var isInstalled: Bool { path != nil }
}

/// One Claude Code process in streaming mode (`claude -p --input-format stream-json
/// --output-format stream-json`): user messages go in on stdin, events come out on stdout one
/// JSON object per line. Permission prompts arrive as `control_request` / `can_use_tool` and are
/// answered with `control_response` (`--permission-prompt-tool stdio`).
@MainActor
final class ClaudeProcess {
    struct Options {
        var cwd: String
        var resume: String?
        var model: String?
        var mode: String
    }

    var onEvent: (([String: Any]) -> Void)?
    var onExit: ((_ status: Int32, _ stderr: String) -> Void)?
    private(set) var isRunning = false

    private var process: Process?
    private var stdin: FileHandle?
    private var buffer = Data()
    private var errors = Data()

    func start(_ o: Options) throws {
        guard let exe = ClaudeCLI.path else { throw CocoaError(.fileNoSuchFile) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        var args = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                    "--include-partial-messages", "--permission-prompt-tool", "stdio", "--permission-mode", o.mode,
                    // Questions come back as plain text instead of a picker this tile doesn't draw.
                    "--disallowedTools", "AskUserQuestion"]
        if let m = o.model { args += ["--model", m] }
        if let r = o.resume { args += ["--resume", r] }
        p.arguments = args
        p.currentDirectoryURL = URL(fileURLWithPath: o.cwd)
        // The same environment as MacLucent's terminals (PATH, mlctl, maclucent.conf env).
        var env: [String: String] = [:]
        for kv in TerminalApp.environment(shell: TerminalApp.shellPath, token: "claude") {
            if let eq = kv.firstIndex(of: "=") { env[String(kv[..<eq])] = String(kv[kv.index(after: eq)...]) }
        }
        for k in ["MACLUCENT_TERMINAL", "CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT", "CLAUDE_CODE_SSE_PORT"] { env[k] = nil }
        p.environment = env

        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.received(data) } }
        }
        errPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.errors.append(data) } }
        }
        p.terminationHandler = { [weak self] proc in
            let status = proc.terminationStatus
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.process === proc else { return }
                    outPipe.fileHandleForReading.readabilityHandler = nil
                    errPipe.fileHandleForReading.readabilityHandler = nil
                    self.isRunning = false
                    self.process = nil
                    self.stdin = nil
                    let err = String(decoding: self.errors, as: UTF8.self)
                    self.errors = Data()
                    self.onExit?(status, err)
                }
            }
        }
        try p.run()
        process = p
        stdin = inPipe.fileHandleForWriting
        isRunning = true
    }

    private func received(_ data: Data) {
        buffer.append(data)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<nl]
            buffer.removeSubrange(buffer.startIndex...nl)
            guard !line.isEmpty,
                  let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { continue }
            onEvent?(obj)
        }
    }

    func send(_ obj: [String: Any]) {
        guard let stdin, let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        try? stdin.write(contentsOf: data + Data([0x0A]))
    }

    func sendUserMessage(_ text: String) {
        send(["type": "user", "message": ["role": "user", "content": text]])
    }

    func respond(to requestID: String, _ response: [String: Any]) {
        send(["type": "control_response",
              "response": ["subtype": "success", "request_id": requestID, "response": response]])
    }

    func respondError(to requestID: String, _ message: String) {
        send(["type": "control_response", "response": ["subtype": "error", "request_id": requestID, "error": message]])
    }

    /// Stops the current turn (like Esc in Claude Code); the process keeps running.
    func interrupt() {
        send(["type": "control_request", "request_id": UUID().uuidString, "request": ["subtype": "interrupt"]])
    }

    func stop() {
        guard let p = process else { return }
        try? stdin?.close()
        if p.isRunning { p.terminate() }
    }
}

/// Earlier messages of a session, read from Claude Code's own session file
/// (`~/.claude/projects/<folder>/<session id>.jsonl`) so a restored tile shows its conversation.
/// The file format is Claude Code's internal one: anything unexpected is skipped.
enum ClaudeHistory {
    static func file(for session: String) -> URL? {
        let projects = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude/projects")
        guard let dirs = try? FileManager.default.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil) else { return nil }
        for d in dirs {
            let f = d.appendingPathComponent("\(session).jsonl")
            if FileManager.default.fileExists(atPath: f.path) { return f }
        }
        return nil
    }

    /// The `user`/`assistant` messages of the main conversation (no subagent or meta lines).
    static func messages(for session: String, limit: Int = 400) -> [[String: Any]] {
        guard let url = file(for: session), let data = try? Data(contentsOf: url) else { return [] }
        var out: [[String: Any]] = []
        for line in data.split(separator: 0x0A) {
            guard let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  let type = o["type"] as? String, type == "user" || type == "assistant",
                  o["isSidechain"] as? Bool != true, o["isMeta"] as? Bool != true, o["message"] is [String: Any]
            else { continue }
            out.append(o)
        }
        return Array(out.suffix(limit))
    }
}

/// Markdown → attributed text for the transcript: headings, bullets, quotes, fenced code, tables
/// (monospaced), and inline code / bold / italic / links via Foundation's inline parser.
@MainActor
enum ChatMarkdown {
    static func render(_ md: String) -> NSAttributedString {
        let c = Config.shared
        let out = NSMutableAttributedString()
        let body = c.uiFont(13.5, weight: .regular)
        let mono = c.terminalFont(size: 12.5)
        var inFence = false
        var fenceLines: [String] = []
        let lines = md.components(separatedBy: "\n")

        func para(indent: CGFloat = 0, head: CGFloat? = nil, spacing: CGFloat = 4) -> NSParagraphStyle {
            let p = NSMutableParagraphStyle()
            p.lineSpacing = 2
            p.paragraphSpacing = spacing
            p.firstLineHeadIndent = head ?? indent
            p.headIndent = indent
            return p
        }
        func flushFence() {
            // One paragraph per line: no gaps inside the block, space after its last line.
            for (n, line) in fenceLines.enumerated() {
                out.append(NSAttributedString(string: line + "\n", attributes: [
                    .font: mono, .foregroundColor: c.text, .backgroundColor: c.crust.withAlphaComponent(0.55),
                    .paragraphStyle: para(indent: 12, spacing: n == fenceLines.count - 1 ? 8 : 0)]))
            }
            fenceLines = []
        }

        for (i, raw) in lines.enumerated() {
            let last = i == lines.count - 1
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                if inFence { flushFence() }
                inFence.toggle()
                continue
            }
            if inFence { fenceLines.append(raw); continue }
            let nl = last ? "" : "\n"
            if trimmed.hasPrefix("|") {
                out.append(NSAttributedString(string: raw + nl, attributes: [.font: mono, .foregroundColor: c.text, .paragraphStyle: para(spacing: 0)]))
            } else if let m = trimmed.range(of: #"^#{1,6}\s+"#, options: .regularExpression) {
                let level = trimmed[m].filter { $0 == "#" }.count
                let f = c.uiFont(level <= 1 ? 17 : level == 2 ? 15.5 : 14, weight: .bold)
                out.append(inline(String(trimmed[m.upperBound...]), font: f, color: c.text, para: para(spacing: 6)))
                out.append(NSAttributedString(string: nl))
            } else if trimmed == "---" || trimmed == "***" {
                out.append(NSAttributedString(string: "────────" + nl, attributes: [.font: body, .foregroundColor: c.overlay0]))
            } else if let m = raw.range(of: #"^\s*([-*+])\s+"#, options: .regularExpression) {
                let depth = CGFloat(raw.prefix(while: { $0 == " " }).count / 2)
                let s = NSMutableAttributedString(string: "•  ", attributes: [.font: body, .foregroundColor: c.accent])
                s.append(inline(String(raw[m.upperBound...]), font: body, color: c.text, para: nil))
                s.addAttribute(.paragraphStyle, value: para(indent: 18 + depth * 16, head: 4 + depth * 16, spacing: 2),
                               range: NSRange(location: 0, length: s.length))
                out.append(s)
                out.append(NSAttributedString(string: nl))
            } else if let m = raw.range(of: #"^\s*\d+[.)]\s+"#, options: .regularExpression) {
                let s = NSMutableAttributedString(string: raw[m].trimmingCharacters(in: .whitespaces) + " ",
                                                  attributes: [.font: body, .foregroundColor: c.accent])
                s.append(inline(String(raw[m.upperBound...]), font: body, color: c.text, para: nil))
                s.addAttribute(.paragraphStyle, value: para(indent: 22, head: 4, spacing: 2), range: NSRange(location: 0, length: s.length))
                out.append(s)
                out.append(NSAttributedString(string: nl))
            } else if trimmed.hasPrefix(">") {
                out.append(inline(String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces), font: body, color: c.subtext,
                                  para: para(indent: 14)))
                out.append(NSAttributedString(string: nl))
            } else {
                out.append(inline(raw, font: body, color: c.text, para: para()))
                out.append(NSAttributedString(string: nl))
            }
        }
        if inFence { flushFence() } // still streaming a code block
        return out
    }

    static func inline(_ text: String, font: NSFont, color: NSColor, para: NSParagraphStyle?) -> NSAttributedString {
        let c = Config.shared
        let out = NSMutableAttributedString()
        var base: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        if let para { base[.paragraphStyle] = para }
        guard let parsed = try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) else {
            return NSAttributedString(string: text, attributes: base)
        }
        for run in parsed.runs {
            var a = base
            let intent = run.inlinePresentationIntent ?? []
            if intent.contains(.code) {
                a[.font] = c.terminalFont(size: font.pointSize - 1)
                a[.foregroundColor] = c.palette.peach
            } else {
                var f = font
                if intent.contains(.stronglyEmphasized) { f = NSFontManager.shared.convert(f, toHaveTrait: .boldFontMask) }
                if intent.contains(.emphasized) { f = NSFontManager.shared.convert(f, toHaveTrait: .italicFontMask) }
                a[.font] = f
            }
            if intent.contains(.strikethrough) { a[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let link = run.link {
                a[.link] = link
                a[.foregroundColor] = c.palette.blue
            }
            out.append(NSAttributedString(string: String(parsed[run.range].characters), attributes: a))
        }
        return out
    }
}
