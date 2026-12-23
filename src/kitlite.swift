// Small text formats in plain Swift: CSV, and Markdown for copies of Mieru without mieru-kit.

import Foundation

enum KitLite {
    /// RFC 4180: quotes, doubled quotes, line breaks inside quotes.
    static func delimited(_ text: String, sep: Character) -> [[String]] {
        var rows: [[String]] = [], row: [String] = [], field = "", quoted = false
        var it = Array(text).makeIterator()
        var pending: Character? = nil
        func next() -> Character? { if let p = pending { pending = nil; return p }; return it.next() }
        while let c = next() {
            if quoted {
                if c == "\"" {
                    if let n = next() { if n == "\"" { field.append("\"") } else { quoted = false; pending = n } } else { quoted = false }
                } else { field.append(c) }
            } else if c == "\"" && field.isEmpty { quoted = true }
            else if c == sep { row.append(field); field = "" }
            else if c == "\n" || c == "\r\n" || c == "\r" { row.append(field); rows.append(row); row = []; field = "" }
            else { field.append(c) }
        }
        if !field.isEmpty || !row.isEmpty { row.append(field); rows.append(row) }
        return rows
    }

    static func numberOrText(_ s: String) -> Any {
        let t = s.trimmingCharacters(in: .whitespaces)
        if t.isEmpty || t.hasPrefix("+") || (t.count > 1 && t.hasPrefix("0") && !t.hasPrefix("0.")) { return s }
        if let i = Int(t) { return i }
        if let d = Double(t), d.isFinite { return d }
        return s
    }

    /// Headings, paragraphs, lists (with tasks), quotes, code fences, tables, rules, and
    /// inline code, bold, italic, strikethrough and links.
    static func markdown(_ text: String) -> String {
        var html = ""
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var i = 0
        var para: [String] = []
        func flush() { if !para.isEmpty { html += "<p>" + inline(para.joined(separator: " ")) + "</p>\n"; para = [] } }
        func isTableSep(_ s: String) -> Bool { s.range(of: #"^\s*\|?\s*:?-{2,}:?\s*(\|\s*:?-{2,}:?\s*)*\|?\s*$"#, options: .regularExpression) != nil }
        func cells(_ s: String) -> [String] {
            var t = s.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("|") { t.removeFirst() }
            if t.hasSuffix("|") { t.removeLast() }
            return t.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
        }
        while i < lines.count {
            let line = lines[i]
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("```") || t.hasPrefix("~~~") {
                flush()
                let fence = String(t.prefix(3)), lang = String(t.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var code: [String] = []
                i += 1
                while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(fence) { code.append(lines[i]); i += 1 }
                html += "<pre><code\(lang.isEmpty ? "" : " class=\"language-\(htmlEscape(lang))\"")>" + htmlEscape(code.joined(separator: "\n")) + "</code></pre>\n"
                i += 1; continue
            }
            if t.isEmpty { flush(); i += 1; continue }
            if let m = t.range(of: #"^#{1,6}\s"#, options: .regularExpression) {
                flush()
                let level = t[m].filter { $0 == "#" }.count
                html += "<h\(level)>" + inline(String(t[m.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: "# "))) + "</h\(level)>\n"
                i += 1; continue
            }
            if t.range(of: #"^([-*_])\s*(\1\s*){2,}$"#, options: .regularExpression) != nil { flush(); html += "<hr>\n"; i += 1; continue }
            if t.contains("|"), i + 1 < lines.count, isTableSep(lines[i + 1]) {
                flush()
                html += "<table><thead><tr>" + cells(t).map { "<th>" + inline($0) + "</th>" }.joined() + "</tr></thead><tbody>"
                i += 2
                while i < lines.count, lines[i].contains("|"), !lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
                    html += "<tr>" + cells(lines[i]).map { "<td>" + inline($0) + "</td>" }.joined() + "</tr>"
                    i += 1
                }
                html += "</tbody></table>\n"; continue
            }
            if t.hasPrefix(">") {
                flush()
                var q: [String] = []
                while i < lines.count, lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(">") {
                    q.append(String(lines[i].trimmingCharacters(in: .whitespaces).dropFirst()).trimmingCharacters(in: .whitespaces)); i += 1
                }
                html += "<blockquote>" + markdown(q.joined(separator: "\n")) + "</blockquote>\n"; continue
            }
            let bullet = #"^\s*([-*+]|\d+[.)])\s+"#
            if line.range(of: bullet, options: .regularExpression) != nil {
                flush()
                let ordered = t.first?.isNumber ?? false
                html += ordered ? "<ol>" : "<ul>"
                while i < lines.count, let r = lines[i].range(of: bullet, options: .regularExpression) {
                    var item = String(lines[i][r.upperBound...])
                    var check = ""
                    if item.hasPrefix("[ ] ") { check = "<input type=checkbox disabled> "; item.removeFirst(4) }
                    else if item.lowercased().hasPrefix("[x] ") { check = "<input type=checkbox checked disabled> "; item.removeFirst(4) }
                    i += 1
                    // Lines that continue the item (indented, not a new bullet).
                    while i < lines.count, lines[i].hasPrefix("  "), lines[i].range(of: bullet, options: .regularExpression) == nil {
                        item += " " + lines[i].trimmingCharacters(in: .whitespaces); i += 1
                    }
                    html += "<li>" + check + inline(item) + "</li>"
                }
                html += ordered ? "</ol>\n" : "</ul>\n"; continue
            }
            para.append(t)
            i += 1
        }
        flush()
        return html
    }

    static func inline(_ s: String) -> String {
        // Code spans are set aside first: nothing inside them is formatting, though they may sit inside it.
        var codes: [String] = [], text = ""
        let parts = s.replacingOccurrences(of: "\u{1}", with: "").components(separatedBy: "`")
        for (n, p) in parts.enumerated() {
            if n % 2 == 1 && n < parts.count - 1 { text += "\u{1}\(codes.count)\u{1}"; codes.append("<code>" + htmlEscape(p) + "</code>") }
            else { text += n % 2 == 1 ? "`" + p : p }
        }
        var h = htmlEscape(text)
        let rules: [(String, String)] = [
                (#"!\[([^\]]*)\]\(([^)\s]+)\)"#, "<img alt=\"$1\" src=\"$2\">"),
                (#"\[([^\]]+)\]\(([^)\s]+)\)"#, "<a href=\"$2\">$1</a>"),
                (#"\*\*([^*]+)\*\*"#, "<strong>$1</strong>"),
                (#"__([^_]+)__"#, "<strong>$1</strong>"),
                (#"(?<![\w*])\*([^*\s][^*]*)\*(?!\w)"#, "<em>$1</em>"),
                (#"(?<![\w_])_([^_\s][^_]*)_(?!\w)"#, "<em>$1</em>"),
                (#"~~([^~]+)~~"#, "<del>$1</del>"),
                (#"(?<!["=>])(https?://[^\s<]+[^\s<.,;:!?)])"#, "<a href=\"$1\">$1</a>"),
        ]
        for (pattern, template) in rules { h = h.replacingOccurrences(of: pattern, with: template, options: .regularExpression) }
        for (n, c) in codes.enumerated() { h = h.replacingOccurrences(of: "\u{1}\(n)\u{1}", with: c) }
        return h
    }
}
