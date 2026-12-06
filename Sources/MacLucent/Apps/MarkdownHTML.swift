import Foundation

/// GitHub-flavoured Markdown → HTML for the Markdown viewer. Foundation only (no dependency).
///
/// Covers what READMEs and notes use: ATX/setext headings (with GitHub-style ids for `#anchor`
/// links), paragraphs and hard breaks, fenced and indented code, block quotes and GitHub alerts
/// (`> [!NOTE]`), nested ordered/bullet/task lists (tight and loose), tables with alignment,
/// rules, raw HTML blocks and inline tags, front matter (hidden), emphasis/strong/strikethrough,
/// code spans, links and images (inline, reference, autolinks and bare URLs), escapes and
/// entities. `<script>`/`<style>`/`<iframe>` from the document are dropped (the viewer also runs
/// with page JavaScript off).
struct MarkdownHTML {
    private var references: [String: (url: String, title: String?)] = [:]
    private var slugs: [String: Int] = [:]

    static func render(_ source: String) -> String {
        var r = MarkdownHTML()
        var lines = source.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n").map(expandTabs)
        if lines.first?.trimmingCharacters(in: .whitespaces) == "---",
           let end = lines.dropFirst().firstIndex(where: { ["---", "..."].contains($0.trimmingCharacters(in: .whitespaces)) }) {
            lines.removeSubrange(0...end)
        }
        lines = r.collectReferences(lines)
        return r.blocks(lines, tight: false)
    }

    // MARK: Blocks

    private mutating func blocks(_ lines: [String], tight: Bool) -> String {
        var out = ""
        var para: [String] = []
        var i = 0
        func flush(_ out: inout String, _ r: inout MarkdownHTML) {
            guard !para.isEmpty else { return }
            let body = r.inline(para.map { $0.trimmingCharacters(in: .whitespaces) == "" ? $0 : String($0.drop(while: { $0 == " " })) }
                .joined(separator: "\n"))
            out += tight ? body + "\n" : "<p>\(body)</p>\n"
            para = []
        }
        while i < lines.count {
            let line = lines[i]
            let t = line.trimmingCharacters(in: .whitespaces)
            let indent = Self.leadingSpaces(line)
            if t.isEmpty { flush(&out, &self); i += 1; continue }

            if indent >= 4 && para.isEmpty {
                var code: [String] = []
                while i < lines.count, Self.leadingSpaces(lines[i]) >= 4 || lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
                    code.append(String(lines[i].dropFirst(min(4, lines[i].count))))
                    i += 1
                }
                while code.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { code.removeLast() }
                out += "<pre><code>\(Self.escape(code.joined(separator: "\n")))\n</code></pre>\n"
                continue
            }
            if indent < 4 {
                if let fence = Self.fence(t) {
                    flush(&out, &self)
                    var code: [String] = []
                    i += 1
                    while i < lines.count {
                        let c = lines[i].trimmingCharacters(in: .whitespaces)
                        if c.hasPrefix(fence.marker), c.allSatisfy({ String($0) == String(fence.marker.first!) }) { i += 1; break }
                        code.append(String(lines[i].dropFirst(min(indent, Self.leadingSpaces(lines[i])))))
                        i += 1
                    }
                    let lang = fence.info.split(separator: " ").first.map { " class=\"language-\(Self.escapeAttr(String($0)))\"" } ?? ""
                    let body = code.isEmpty ? "" : Self.escape(code.joined(separator: "\n")) + "\n"
                    out += "<pre><code\(lang)>\(body)</code></pre>\n"
                    continue
                }
                if let (level, text) = Self.atxHeading(t) {
                    flush(&out, &self)
                    out += heading(level, text)
                    i += 1
                    continue
                }
                if !para.isEmpty, let level = Self.setextLevel(t) {
                    let text = para.map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "\n")
                    para = []
                    out += heading(level, text)
                    i += 1
                    continue
                }
                if Self.isRule(t) { flush(&out, &self); out += "<hr>\n"; i += 1; continue }
                if t.hasPrefix(">") {
                    flush(&out, &self)
                    var quoted: [String] = []
                    while i < lines.count {
                        let q = lines[i]
                        let qt = q.trimmingCharacters(in: .whitespaces)
                        if qt.isEmpty { break }
                        if qt.hasPrefix(">") {
                            var rest = qt.dropFirst()
                            if rest.first == " " { rest = rest.dropFirst() }
                            quoted.append(String(rest))
                        } else if let last = quoted.last, !last.trimmingCharacters(in: .whitespaces).isEmpty, !Self.startsBlock(q) {
                            quoted.append(q) // lazy continuation
                        } else { break }
                        i += 1
                    }
                    out += blockquote(quoted)
                    continue
                }
                if t.contains("|"), i + 1 < lines.count, let aligns = Self.tableDelimiter(lines[i + 1]),
                   Self.cells(t).count == aligns.count {
                    flush(&out, &self)
                    var rows: [[String]] = []
                    let header = Self.cells(t)
                    i += 2
                    while i < lines.count, lines[i].contains("|"), !lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
                        rows.append(Self.cells(lines[i].trimmingCharacters(in: .whitespaces)))
                        i += 1
                    }
                    out += table(header, aligns, rows)
                    continue
                }
                if let m = Self.listMarker(line), para.isEmpty || (!m.ordered || m.start == 1) && !m.content.isEmpty {
                    flush(&out, &self)
                    out += list(lines, &i)
                    continue
                }
                if para.isEmpty, Self.isHTMLBlockStart(t) {
                    var html: [String] = []
                    let comment = t.hasPrefix("<!--")
                    while i < lines.count {
                        let h = lines[i]
                        if !comment && h.trimmingCharacters(in: .whitespaces).isEmpty { break }
                        html.append(h)
                        i += 1
                        if comment && h.contains("-->") { break }
                    }
                    out += Self.sanitize(html.joined(separator: "\n")) + "\n"
                    continue
                }
            }
            para.append(line)
            i += 1
        }
        flush(&out, &self)
        return out
    }

    private mutating func heading(_ level: Int, _ text: String) -> String {
        let html = inline(text)
        var slug = Self.slug(Self.stripTags(html))
        if let n = slugs[slug] { slugs[slug] = n + 1; slug += "-\(n)" } else { slugs[slug] = 1 }
        return "<h\(level) id=\"\(Self.escapeAttr(slug))\"><a class=\"anchor\" href=\"#\(Self.escapeAttr(slug))\"></a>\(html)</h\(level)>\n"
    }

    private static let alerts = ["NOTE": "Note", "TIP": "Tip", "IMPORTANT": "Important", "WARNING": "Warning", "CAUTION": "Caution"]

    private mutating func blockquote(_ lines: [String]) -> String {
        if let first = lines.first?.trimmingCharacters(in: .whitespaces), first.hasPrefix("[!"), first.hasSuffix("]") {
            let kind = first.dropFirst(2).dropLast().uppercased()
            if let title = Self.alerts[kind] {
                return "<div class=\"alert alert-\(kind.lowercased())\"><p class=\"alert-title\">\(title)</p>\n\(blocks(Array(lines.dropFirst()), tight: false))</div>\n"
            }
        }
        return "<blockquote>\n\(blocks(lines, tight: false))</blockquote>\n"
    }

    private mutating func table(_ header: [String], _ aligns: [String?], _ rows: [[String]]) -> String {
        func cell(_ tag: String, _ text: String, _ col: Int) -> String {
            let a = aligns[col].map { " style=\"text-align:\($0)\"" } ?? ""
            return "<\(tag)\(a)>\(inline(text))</\(tag)>"
        }
        var out = "<table>\n<thead><tr>"
        for (c, h) in header.enumerated() { out += cell("th", h, c) }
        out += "</tr></thead>\n"
        if !rows.isEmpty {
            out += "<tbody>\n"
            for row in rows {
                out += "<tr>"
                for c in 0..<aligns.count { out += cell("td", c < row.count ? row[c] : "", c) }
                out += "</tr>\n"
            }
            out += "</tbody>\n"
        }
        return out + "</table>\n"
    }

    private mutating func list(_ lines: [String], _ i: inout Int) -> String {
        guard let first = Self.listMarker(lines[i]) else { return "" }
        var items: [[String]] = []
        var current = [first.content]
        var offset = first.offset
        var blank = false, loose = false
        i += 1
        while i < lines.count {
            let line = lines[i]
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                blank = true
                current.append("")
                i += 1
                continue
            }
            let indent = Self.leadingSpaces(line)
            if indent >= offset {
                if blank, current.contains(where: { !$0.isEmpty }) { loose = loose || Self.blankInside(current) }
                current.append(String(line.dropFirst(offset)))
                blank = false
                i += 1
                continue
            }
            if let m = Self.listMarker(line), m.ordered == first.ordered, m.bullet == first.bullet, !Self.isRule(line.trimmingCharacters(in: .whitespaces)) {
                if blank { loose = true }
                items.append(current)
                current = [m.content]
                offset = m.offset
                blank = false
                i += 1
                continue
            }
            if !blank, !Self.startsBlock(line) {
                current.append(line.trimmingCharacters(in: .whitespaces))
                i += 1
                continue
            }
            break
        }
        items.append(current)
        // Trailing blank lines belong to no item (and don't make the list loose).
        items = items.map { var it = $0; while it.last?.isEmpty == true { it.removeLast() }; return it }
        if items.contains(where: Self.blankInside) { loose = true }

        let tag = first.ordered ? "ol" : "ul"
        let start = first.ordered && first.start != 1 ? " start=\"\(first.start)\"" : ""
        let isTasks = items.contains { Self.task($0.first ?? "") != nil }
        var out = "<\(tag)\(start)\(isTasks ? " class=\"tasks\"" : "")>\n"
        for var item in items {
            var check = ""
            if let (done, rest) = Self.task(item.first ?? "") {
                check = "<input type=\"checkbox\" disabled\(done ? " checked" : "")> "
                item[0] = rest
            }
            var body = blocks(item, tight: !loose)
            if body.hasSuffix("\n") { body.removeLast() }
            out += "<li\(check.isEmpty ? "" : " class=\"task\"")>\(check)\(body)</li>\n"
        }
        return out + "</\(tag)>\n"
    }

    private static func blankInside(_ item: [String]) -> Bool {
        guard let firstText = item.firstIndex(where: { !$0.isEmpty }),
              let lastText = item.lastIndex(where: { !$0.isEmpty }) else { return false }
        // A blank line between two blocks of the item — unless what follows is a nested list.
        for k in firstText..<lastText where item[k].isEmpty {
            let next = item[(k + 1)...].first { !$0.isEmpty } ?? ""
            if listMarker(next) == nil { return true }
        }
        return false
    }

    private static func task(_ s: String) -> (Bool, String)? {
        for (box, done) in [("[ ] ", false), ("[x] ", true), ("[X] ", true)] where s.hasPrefix(box) {
            return (done, String(s.dropFirst(4)))
        }
        if ["[ ]", "[x]", "[X]"].contains(s) { return (s != "[ ]", "") }
        return nil
    }

    // MARK: Block helpers

    private static func expandTabs(_ line: String) -> String {
        guard line.contains("\t") else { return line }
        var out = ""
        for ch in line {
            if ch == "\t" { out += String(repeating: " ", count: 4 - out.count % 4) } else { out.append(ch) }
        }
        return out
    }

    static func leadingSpaces(_ s: String) -> Int { s.prefix { $0 == " " }.count }

    private static func fence(_ t: String) -> (marker: String, info: String)? {
        for c in ["`", "~"] {
            let run = t.prefix { String($0) == c }
            if run.count >= 3 {
                let info = t.dropFirst(run.count).trimmingCharacters(in: .whitespaces)
                if c == "`" && info.contains("`") { return nil }
                return (String(run), info)
            }
        }
        return nil
    }

    private static func atxHeading(_ t: String) -> (Int, String)? {
        let hashes = t.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes) else { return nil }
        let rest = t.dropFirst(hashes)
        guard rest.isEmpty || rest.first == " " else { return nil }
        var text = rest.trimmingCharacters(in: .whitespaces)
        // Closing #s (preceded by a space, or the whole text).
        let closing = text.reversed().prefix { $0 == "#" }.count
        if closing > 0 {
            let before = text.dropLast(closing)
            if before.isEmpty || before.last == " " { text = before.trimmingCharacters(in: .whitespaces) }
        }
        return (hashes, text)
    }

    private static func setextLevel(_ t: String) -> Int? {
        if !t.isEmpty, t.allSatisfy({ $0 == "=" }) { return 1 }
        if !t.isEmpty, t.allSatisfy({ $0 == "-" }) { return 2 }
        return nil
    }

    private static func isRule(_ t: String) -> Bool {
        for c: Character in ["-", "*", "_"] {
            let chars = t.filter { $0 != " " }
            if chars.count >= 3, chars.allSatisfy({ $0 == c }) { return true }
        }
        return false
    }

    struct ListMarker { var ordered: Bool; var bullet: Character; var start: Int; var offset: Int; var content: String }

    static func listMarker(_ line: String) -> ListMarker? {
        let indent = leadingSpaces(line)
        guard indent < 4 else { return nil }
        let rest = Array(line.dropFirst(indent))
        guard let c = rest.first else { return nil }
        var markerLen = 0, ordered = false, start = 1, bullet = c
        if "-*+".contains(c) {
            markerLen = 1
        } else if c.isASCII, c.isNumber {
            let digits = rest.prefix { $0.isASCII && $0.isNumber }
            guard digits.count <= 9, digits.count < rest.count, ".)".contains(rest[digits.count]) else { return nil }
            ordered = true
            start = Int(String(digits)) ?? 1
            bullet = rest[digits.count]
            markerLen = digits.count + 1
        } else { return nil }
        if markerLen == rest.count { return ListMarker(ordered: ordered, bullet: bullet, start: start, offset: indent + markerLen + 1, content: "") }
        guard rest[markerLen] == " " else { return nil }
        let spaces = rest[markerLen...].prefix { $0 == " " }.count
        let pad = spaces > 4 ? 1 : spaces
        let content = String(rest[(markerLen + pad)...])
        return ListMarker(ordered: ordered, bullet: bullet, start: start, offset: indent + markerLen + pad, content: content)
    }

    /// Lines that end a lazy continuation (a new block starts).
    private static func startsBlock(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard leadingSpaces(line) < 4 else { return false }
        return t.isEmpty || t.hasPrefix(">") || t.hasPrefix("#") || fence(t) != nil || isRule(t) || listMarker(line) != nil
    }

    private static func tableDelimiter(_ line: String) -> [String?]? {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard t.contains("-"), t.allSatisfy({ "|:- ".contains($0) }) else { return nil }
        var result: [String?] = []
        for cell in cells(t) {
            let c = cell.trimmingCharacters(in: .whitespaces)
            guard c.count >= 1, c.contains("-"), c.dropFirst().dropLast().allSatisfy({ $0 == "-" }) || c.allSatisfy({ $0 == "-" }) else { return nil }
            let left = c.hasPrefix(":"), right = c.hasSuffix(":")
            result.append(left && right ? "center" : right ? "right" : left ? "left" : nil)
        }
        return result.isEmpty ? nil : result
    }

    private static func cells(_ row: String) -> [String] {
        var s = Substring(row.trimmingCharacters(in: .whitespaces))
        if s.hasPrefix("|") { s = s.dropFirst() }
        if s.hasSuffix("|") && !s.hasSuffix("\\|") { s = s.dropLast() }
        var cells: [String] = [], cur = "", inCode = false, escaped = false
        for ch in s {
            if escaped { cur.append(ch == "|" ? "|" : "\\\(ch)"); escaped = false; continue }
            if ch == "\\" { escaped = true; continue }
            if ch == "`" { inCode.toggle() }
            if ch == "|" && !inCode { cells.append(cur.trimmingCharacters(in: .whitespaces)); cur = ""; continue }
            cur.append(ch)
        }
        if escaped { cur.append("\\") }
        cells.append(cur.trimmingCharacters(in: .whitespaces))
        return cells
    }

    private static let blockTags: Set<String> = [
        "address", "article", "aside", "blockquote", "body", "center", "details", "dialog", "dd", "div", "dl", "dt",
        "figcaption", "figure", "footer", "form", "h1", "h2", "h3", "h4", "h5", "h6", "header", "hr", "html", "li",
        "main", "nav", "ol", "p", "picture", "pre", "section", "summary", "table", "tbody", "td", "tfoot", "th",
        "thead", "tr", "ul", "img", "a", "br", "video", "source", "kbd", "sub", "sup",
        "script", "style", "iframe", "object", "embed", // dropped by sanitize
    ]

    private static func isHTMLBlockStart(_ t: String) -> Bool {
        if t.hasPrefix("<!--") { return true }
        guard t.hasPrefix("<") else { return false }
        let name = t.dropFirst().drop { $0 == "/" }.prefix { $0.isLetter || $0.isNumber || $0 == "-" }.lowercased()
        guard blockTags.contains(name) else { return false }
        let after = t.dropFirst().drop { $0 == "/" }.dropFirst(name.count).first
        return after == nil || after == " " || after == ">" || after == "/"
    }

    /// Drops elements that could run code or restyle the page.
    static func sanitize(_ html: String) -> String {
        var s = html
        for tag in ["script", "style", "iframe", "object", "embed"] {
            s = s.replacingOccurrences(of: "<\(tag)\\b[\\s\\S]*?(</\(tag)\\s*>|$)", with: "", options: [.regularExpression, .caseInsensitive])
            s = s.replacingOccurrences(of: "</?\(tag)\\b[^>]*>", with: "", options: [.regularExpression, .caseInsensitive])
        }
        return s.replacingOccurrences(of: "\\son[a-z]+\\s*=\\s*(\"[^\"]*\"|'[^']*'|[^\\s>]+)", with: "", options: [.regularExpression, .caseInsensitive])
    }

    // MARK: Reference definitions

    private mutating func collectReferences(_ lines: [String]) -> [String] {
        var kept: [String] = []
        var inFence: String?
        var prevBlank = true
        for line in lines {
            let t = line.trimmingCharacters(in: .whitespaces)
            if let f = inFence {
                if t.hasPrefix(f) { inFence = nil }
                kept.append(line)
                continue
            }
            if Self.leadingSpaces(line) < 4, let f = Self.fence(t) { inFence = f.marker; kept.append(line); prevBlank = false; continue }
            if prevBlank || kept.last.map({ Self.referenceDefinition($0) != nil }) == true,
               Self.leadingSpaces(line) < 4, let (label, url, title) = Self.referenceDefinition(t) {
                if references[label] == nil { references[label] = (url, title) }
                kept.append("")  // keep line count; renders as a blank line
                prevBlank = true
                continue
            }
            // A definition can't interrupt a paragraph, but may follow a heading or rule.
            prevBlank = t.isEmpty || (Self.leadingSpaces(line) < 4 && (Self.atxHeading(t) != nil || Self.isRule(t)))
            kept.append(line)
        }
        return kept
    }

    private static func referenceDefinition(_ t: String) -> (String, String, String?)? {
        guard t.hasPrefix("["), !t.hasPrefix("[^"), let close = t.range(of: "]:") else { return nil }
        let label = normalizeLabel(String(t[t.index(after: t.startIndex)..<close.lowerBound]))
        guard !label.isEmpty else { return nil }
        var rest = t[close.upperBound...].trimmingCharacters(in: .whitespaces)
        guard !rest.isEmpty else { return nil }
        var url: String
        if rest.hasPrefix("<"), let end = rest.firstIndex(of: ">") {
            url = String(rest[rest.index(after: rest.startIndex)..<end])
            rest = String(rest[rest.index(after: end)...]).trimmingCharacters(in: .whitespaces)
        } else {
            let parts = rest.split(separator: " ", maxSplits: 1)
            url = String(parts[0])
            rest = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""
        }
        var title: String?
        if let f = rest.first, "\"'(".contains(f), rest.count >= 2 {
            title = String(rest.dropFirst().dropLast())
        } else if !rest.isEmpty { return nil }
        return (label, url, title)
    }

    private static func normalizeLabel(_ s: String) -> String {
        s.lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    // MARK: Inline

    /// Protected HTML chunks (code spans, links, tags…) stand in the text as \u{E000}n\u{E001}
    /// while emphasis and bare URLs are matched on the rest.
    private struct Chunks {
        var items: [String] = []
        mutating func add(_ html: String) -> String { items.append(html); return "\u{E000}\(items.count - 1)\u{E001}" }
        func restore(_ s: String) -> String {
            var s = s
            while s.contains("\u{E000}") {
                let before = s
                for (n, h) in items.enumerated().reversed() { s = s.replacingOccurrences(of: "\u{E000}\(n)\u{E001}", with: h) }
                if s == before { break }
            }
            return s
        }
    }

    private static let punctuation = Set("!\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~")

    mutating func inline(_ text: String) -> String {
        var chunks = Chunks()
        let chars = Array(text)
        var out = ""
        var i = 0
        while i < chars.count {
            let c = chars[i]
            switch c {
            case "\\":
                if i + 1 < chars.count, Self.punctuation.contains(chars[i + 1]) {
                    out += chunks.add(Self.escape(String(chars[i + 1])))
                    i += 2
                    continue
                }
                if i + 1 < chars.count, chars[i + 1] == "\n" { out += "<br>\n"; i += 2; continue }
            case "`":
                let run = chars[i...].prefix { $0 == "`" }.count
                var j = i + run
                var found: Int?
                while j < chars.count {
                    if chars[j] == "`" {
                        let r = chars[j...].prefix { $0 == "`" }.count
                        if r == run { found = j; break }
                        j += r
                    } else { j += 1 }
                }
                if let end = found {
                    var code = String(chars[(i + run)..<end]).replacingOccurrences(of: "\n", with: " ")
                    if code.count >= 2, code.hasPrefix(" "), code.hasSuffix(" "), code.contains(where: { $0 != " " }) {
                        code = String(code.dropFirst().dropLast())
                    }
                    out += chunks.add("<code>\(Self.escape(code))</code>")
                    i = end + run
                    continue
                }
                out += String(repeating: "`", count: run)
                i += run
                continue
            case "!" where i + 1 < chars.count && chars[i + 1] == "[":
                if let (html, next) = link(chars, i + 1, image: true) { out += chunks.add(html); i = next; continue }
            case "[":
                if let (html, next) = link(chars, i, image: false) { out += chunks.add(html); i = next; continue }
            case "<":
                let rest = String(chars[i...])
                if let m = rest.range(of: "^<(https?|ftp|mailto):[^\\s<>]*>", options: .regularExpression) {
                    let url = String(rest[rest.index(after: m.lowerBound)..<rest.index(before: m.upperBound)])
                    out += chunks.add("<a href=\"\(Self.escapeAttr(url))\">\(Self.escape(url))</a>")
                    i += rest.distance(from: rest.startIndex, to: m.upperBound)
                    continue
                }
                if let m = rest.range(of: "^<[A-Za-z0-9.!#$%&'*+/=?^_`{|}~-]+@[A-Za-z0-9-]+(\\.[A-Za-z0-9-]+)+>", options: .regularExpression) {
                    let mail = String(rest[rest.index(after: m.lowerBound)..<rest.index(before: m.upperBound)])
                    out += chunks.add("<a href=\"mailto:\(Self.escapeAttr(mail))\">\(Self.escape(mail))</a>")
                    i += rest.distance(from: rest.startIndex, to: m.upperBound)
                    continue
                }
                if let m = rest.range(of: "^(<!--[\\s\\S]*?-->|</?[A-Za-z][A-Za-z0-9-]*(\\s+[A-Za-z_:][A-Za-z0-9_.:-]*(\\s*=\\s*(\"[^\"]*\"|'[^']*'|[^\\s\"'=<>`]+))?)*\\s*/?>)",
                                      options: .regularExpression) {
                    out += chunks.add(Self.sanitize(String(rest[m])))
                    i += rest.distance(from: rest.startIndex, to: m.upperBound)
                    continue
                }
            case "&":
                let rest = String(chars[i...].prefix(12))
                if let m = rest.range(of: "^&(#[0-9]{1,7}|#[xX][0-9a-fA-F]{1,6}|[A-Za-z][A-Za-z0-9]{1,31});", options: .regularExpression) {
                    out += chunks.add(String(rest[m]))
                    i += rest.distance(from: rest.startIndex, to: m.upperBound)
                    continue
                }
            case "\n":
                if out.hasSuffix("  ") {
                    while out.hasSuffix(" ") { out.removeLast() }
                    out += "<br>\n"
                } else {
                    while out.hasSuffix(" ") { out.removeLast() }
                    out += "\n"
                }
                i += 1
                continue
            default: break
            }
            out += Self.escape(String(c))
            i += 1
        }

        // Bare URLs (GitHub autolinks), then emphasis — both on the text between chunks.
        out = Self.replace(out, "(?<![\\w/\"'=&])(https?://[^\\s<\u{E000}]*[^\\s<.,:;\"')\\]!?*_~\u{E000}])") { m in
            chunks.add("<a href=\"\(m[1])\">\(m[1])</a>")
        }
        out = Self.replace(out, "(?<![\\w/@.])(www\\.[A-Za-z0-9-]+\\.[^\\s<\u{E000}]*[^\\s<.,:;\"')\\]!?*_~\u{E000}])") { m in
            chunks.add("<a href=\"https://\(m[1])\">\(m[1])</a>")
        }
        let emphasis: [(String, String)] = [
            ("\\*\\*\\*(?=\\S)([\\s\\S]+?)(?<=\\S)\\*\\*\\*", "<strong><em>$1</em></strong>"),
            ("\\*\\*(?=\\S)([\\s\\S]+?)(?<=\\S)\\*\\*", "<strong>$1</strong>"),
            ("(?<![\\w\\\\])__(?=\\S)([\\s\\S]+?)(?<=\\S)__(?!\\w)", "<strong>$1</strong>"),
            ("(?<!\\*)\\*(?=[^\\s*])([\\s\\S]+?)(?<=[^\\s*])\\*(?!\\*)", "<em>$1</em>"),
            ("(?<![\\w\\\\])_(?=\\S)([\\s\\S]+?)(?<=\\S)_(?!\\w)", "<em>$1</em>"),
            ("~~(?=\\S)([\\s\\S]+?)(?<=\\S)~~", "<del>$1</del>"),
        ]
        for (pattern, template) in emphasis {
            out = out.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
        }
        return chunks.restore(out)
    }

    /// `[text](url "title")`, `[text][ref]`, `[text][]`, `[text]` — or the image forms after `!`.
    private mutating func link(_ chars: [Character], _ open: Int, image: Bool) -> (String, Int)? {
        guard open + 1 < chars.count, chars[open + 1] != "^" else { return nil }
        var depth = 0, j = open, close: Int?
        while j < chars.count {
            switch chars[j] {
            case "\\": j += 1
            case "`":
                let run = chars[j...].prefix { $0 == "`" }.count
                var k = j + run
                while k < chars.count {
                    if chars[k] == "`" { let r = chars[k...].prefix { $0 == "`" }.count; if r == run { break }; k += r } else { k += 1 }
                }
                if k < chars.count { j = k + run - 1 } else { j += run - 1 }
            case "[": depth += 1
            case "]":
                depth -= 1
                if depth == 0 { close = j }
            default: break
            }
            if close != nil { break }
            j += 1
        }
        guard let close else { return nil }
        let label = String(chars[(open + 1)..<close])
        var url: String?, title: String?, next = close + 1

        if next < chars.count, chars[next] == "(", let (u, t, end) = Self.destination(chars, next) {
            url = u; title = t; next = end
        } else if next < chars.count, chars[next] == "[", let end = chars[next...].firstIndex(of: "]") {
            let ref = Self.normalizeLabel(String(chars[(next + 1)..<end]))
            guard let r = references[ref.isEmpty ? Self.normalizeLabel(label) : ref] else { return nil }
            url = r.url; title = r.title; next = end + 1
        } else if let r = references[Self.normalizeLabel(label)] {
            url = r.url; title = r.title
        }
        guard let url else { return nil }
        let titleAttr = title.map { " title=\"\(Self.escapeAttr($0))\"" } ?? ""
        if image {
            let alt = Self.stripTags(inline(label))
            return ("<img src=\"\(Self.escapeAttr(url))\" alt=\"\(Self.escapeAttr(alt))\"\(titleAttr)>", next)
        }
        return ("<a href=\"\(Self.escapeAttr(url))\"\(titleAttr)>\(inline(label))</a>", next)
    }

    private static func destination(_ chars: [Character], _ open: Int) -> (String, String?, Int)? {
        var j = open + 1
        while j < chars.count, chars[j] == " " || chars[j] == "\n" { j += 1 }
        var url = ""
        if j < chars.count, chars[j] == "<" {
            j += 1
            while j < chars.count, chars[j] != ">" { url.append(chars[j]); j += 1 }
            guard j < chars.count else { return nil }
            j += 1
        } else {
            var depth = 0
            while j < chars.count, !chars[j].isWhitespace {
                if chars[j] == "\\", j + 1 < chars.count { url.append(chars[j + 1]); j += 2; continue }
                if chars[j] == "(" { depth += 1 }
                if chars[j] == ")" { if depth == 0 { break }; depth -= 1 }
                url.append(chars[j])
                j += 1
            }
        }
        while j < chars.count, chars[j] == " " || chars[j] == "\n" { j += 1 }
        var title: String?
        if j < chars.count, let closer: Character = ["\"": "\"", "'": "'", "(": ")"][chars[j]] {
            var t = ""
            j += 1
            while j < chars.count, chars[j] != closer { t.append(chars[j]); j += 1 }
            guard j < chars.count else { return nil }
            title = t
            j += 1
            while j < chars.count, chars[j] == " " || chars[j] == "\n" { j += 1 }
        }
        guard j < chars.count, chars[j] == ")" else { return nil }
        return (url, title, j + 1)
    }

    // MARK: Text helpers

    private static func replace(_ s: String, _ pattern: String, _ transform: ([String]) -> String) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return s }
        let ns = s as NSString
        var out = "", last = 0
        for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            let groups = (0..<m.numberOfRanges).map { m.range(at: $0).location == NSNotFound ? "" : ns.substring(with: m.range(at: $0)) }
            out += transform(groups)
            last = m.range.location + m.range.length
        }
        return out + ns.substring(from: last)
    }

    static func escape(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for ch in s {
            switch ch {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            default: out.append(ch)
            }
        }
        return out
    }

    static func escapeAttr(_ s: String) -> String { escape(s).replacingOccurrences(of: "\"", with: "&quot;") }

    static func stripTags(_ html: String) -> String {
        html.replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&amp;", with: "&")
    }

    /// GitHub's heading anchors: lower case, punctuation dropped, spaces → "-".
    static func slug(_ text: String) -> String {
        String(text.lowercased().compactMap { ch -> Character? in
            if ch == " " { return "-" }
            if ch.isLetter || ch.isNumber || ch == "-" || ch == "_" { return ch }
            return nil
        })
    }
}
