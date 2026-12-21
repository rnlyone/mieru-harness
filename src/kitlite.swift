// What mieru-kit does, in plain Swift, for copies of Mieru built without it (no Rust
// toolchain on the build machine). Simpler: CSV and TSV fully; xlsx and xlsm read from
// their XML and written back as plain values; Markdown for the common syntax.

import Foundation

enum KitLite {
    static let maxRows = 2000

    // -- reading --------------------------------------------------------------------------

    static func sheetRead(_ path: String) -> Result<Data, Kit.Failure> {
        let ext = (path as NSString).pathExtension.lowercased()
        var out: J
        switch ext {
        case "csv", "tsv":
            guard let text = readText(path) else { return .failure(Kit.Failure(message: "Couldn't read the file.")) }
            var rows = delimited(text, sep: ext == "tsv" ? "\t" : ",")
            let truncated = rows.count > maxRows
            if truncated { rows = Array(rows.prefix(maxRows)) }
            let name = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
            out = ["sheets": [["name": name, "rows": rows.map { $0.map(numberOrText) }, "truncated": truncated] as J]]
        case "xlsx", "xlsm":
            switch xlsx(path) {
            case .success(let book): out = book
            case .failure(let f): return .failure(f)
            }
        default:
            return .failure(Kit.Failure(message: "Opening .\(ext) files needs mieru-kit, which this copy of Mieru was built without. Open it in Numbers or Excel instead."))
        }
        return (try? JSONSerialization.data(withJSONObject: out)).map { .success($0) } ?? .failure(Kit.Failure(message: "Couldn't read the file."))
    }

    private static func readText(_ path: String) -> String? {
        guard let d = FileManager.default.contents(atPath: path) else { return nil }
        return String(data: d, encoding: .utf8) ?? String(data: d, encoding: .isoLatin1)
    }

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

    /// Reads an xlsx: its shared strings, each sheet's cells, and how they look.
    private static func xlsx(_ path: String) -> Result<J, Kit.Failure> {
        func part(_ name: String) -> Data? {
            let r = runSync("/usr/bin/unzip", ["-p", path, name])
            return r.status == 0 ? Data(r.stdout.utf8) : nil
        }
        guard let wbData = part("xl/workbook.xml") else { return .failure(Kit.Failure(message: "This isn't a readable workbook.")) }
        let strings = part("xl/sharedStrings.xml").map { XMLCollect(data: $0, item: "si", text: "t").items } ?? []
        let rels = part("xl/_rels/workbook.xml.rels").map { XMLAttrs(data: $0, element: "Relationship").all } ?? []
        let sheets = XMLAttrs(data: wbData, element: "sheet").all
        let themeTarget = rels.first { ($0["Type"] ?? "").hasSuffix("/theme") }?["Target"].map { $0.hasPrefix("/") ? String($0.dropFirst()) : "xl/" + $0 }
        let styles = XlsxStyles(styles: part("xl/styles.xml"), theme: part(themeTarget ?? "xl/theme/theme1.xml"))
        var out: [J] = []
        for s in sheets {
            let rid = s["r:id"] ?? ""
            var target = rels.first { $0["Id"] == rid }?["Target"] ?? ""
            if target.hasPrefix("/") { target = String(target.dropFirst()) } else { target = "xl/" + target }
            guard let d = part(target) else { continue }
            let cells = XMLCells(data: d, strings: strings)
            var rows = cells.rows
            let truncated = rows.count > maxRows
            if truncated { rows = Array(rows.prefix(maxRows)) }
            var sheet: J = ["name": s["name"] ?? "Sheet", "rows": rows, "truncated": truncated]
            // How it looks: a style per cell, the text Excel shows for numbers, sizes, merges.
            var styleRows: [[Any]] = [], textRows: [[Any]] = []
            for (ri, r) in rows.enumerated() {
                let sr = cells.styles[safe: ri] ?? []
                styleRows.append(sr.map { $0 >= 0 ? $0 as Any : NSNull() })
                textRows.append(r.enumerated().map { ci, v -> Any in
                    guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), let x = sr[safe: ci], x >= 0,
                          let shown = XlsxStyles.display(n.doubleValue, styles.formats[safe: x] ?? nil) else { return NSNull() }
                    return shown
                })
            }
            sheet["s"] = styleRows
            sheet["text"] = textRows
            sheet["cols"] = cells.widths.map { ["min": $0.min, "max": $0.max, "width": $0.width, "hidden": $0.hidden] as J }
            sheet["heights"] = Dictionary(uniqueKeysWithValues: cells.heights.map { (String($0.key), $0.value) })
            sheet["merges"] = cells.merges.map { [$0.r1, $0.c1, $0.r2, $0.c2] }
            sheet["defaultWidth"] = cells.defaultWidth
            sheet["defaultHeight"] = cells.defaultHeight
            sheet["gridLines"] = cells.gridLines
            out.append(sheet)
        }
        // A workbook with its own look is drawn as it would print; saving it back from the
        // grid would drop that look, so such a workbook is view-only here.
        var book: J = ["sheets": out]
        if styles.styled { book["css"] = styles.css; book["baseFont"] = styles.baseFont; book["styled"] = true; book["readOnly"] = true }
        return .success(book)
    }

    // -- writing --------------------------------------------------------------------------

    static func sheetWrite(_ path: String, _ data: Data) -> Result<Data, Kit.Failure> {
        guard let book = (try? JSONSerialization.jsonObject(with: data)) as? J else { return .failure(Kit.Failure(message: "The grid could not be read.")) }
        let sheets = book.objs("sheets")
        let ext = (path as NSString).pathExtension.lowercased()
        func text(_ v: Any) -> String {
            if v is NSNull { return "" }
            if let n = v as? NSNumber { return n.stringValue }
            return "\(v)"
        }
        let tmp = path + ".mieru-tmp"
        switch ext {
        case "csv", "tsv":
            let sep = ext == "tsv" ? "\t" : ","
            let rows = (sheets.first?["rows"] as? [[Any]]) ?? []
            let body = rows.map { r in r.map { v -> String in
                let s = text(v)
                return s.contains(sep) || s.contains("\"") || s.contains("\n") ? "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : s
            }.joined(separator: sep) }.joined(separator: "\n") + "\n"
            do { try body.write(toFile: tmp, atomically: false, encoding: .utf8) } catch { return .failure(Kit.Failure(message: error.localizedDescription)) }
        case "xlsx", "xlsm":
            if let f = writeXlsx(sheets, to: tmp, text: text) { return .failure(f) }
        default:
            return .failure(Kit.Failure(message: "Saving .\(ext) files needs mieru-kit."))
        }
        _ = try? FileManager.default.replaceItemAt(URL(fileURLWithPath: path), withItemAt: URL(fileURLWithPath: tmp))
        if FileManager.default.fileExists(atPath: tmp) { try? FileManager.default.removeItem(atPath: path); try? FileManager.default.moveItem(atPath: tmp, toPath: path) }
        return (try? JSONSerialization.data(withJSONObject: ["path": path])).map { .success($0) } ?? .success(Data())
    }

    private static func writeXlsx(_ sheets: [J], to out: String, text: (Any) -> String) -> Kit.Failure? {
        let fm = FileManager.default
        let dir = NSTemporaryDirectory() + "mieru-xlsx-" + UUID().uuidString
        defer { try? fm.removeItem(atPath: dir) }
        func put(_ rel: String, _ s: String) {
            let p = dir + "/" + rel
            try? fm.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try? s.write(toFile: p, atomically: false, encoding: .utf8)
        }
        func col(_ i: Int) -> String { var s = "", n = i + 1; while n > 0 { let m = (n - 1) % 26; s = String(UnicodeScalar(65 + m)!) + s; n = (n - 1) / 26 }; return s }
        let list = sheets.isEmpty ? [["name": "Sheet1", "rows": []] as J] : sheets
        put("[Content_Types].xml", """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>\(list.indices.map { "<Override PartName=\"/xl/worksheets/sheet\($0 + 1).xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml\"/>" }.joined())</Types>
        """)
        put("_rels/.rels", #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>"#)
        put("xl/workbook.xml", """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?><workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets>\(list.enumerated().map { "<sheet name=\"\(htmlEscape(String(($0.element.str("name") ?? "Sheet\($0.offset + 1)").prefix(31))))\" sheetId=\"\($0.offset + 1)\" r:id=\"rId\($0.offset + 1)\"/>" }.joined())</sheets></workbook>
        """)
        put("xl/_rels/workbook.xml.rels", """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\(list.indices.map { "<Relationship Id=\"rId\($0 + 1)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet\" Target=\"worksheets/sheet\($0 + 1).xml\"/>" }.joined())</Relationships>
        """)
        for (i, s) in list.enumerated() {
            let rows = (s["rows"] as? [[Any]]) ?? []
            var xml = #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>"#
            for (ri, r) in rows.enumerated() {
                xml += "<row r=\"\(ri + 1)\">"
                for (ci, v) in r.enumerated() where !(v is NSNull) {
                    let ref = col(ci) + "\(ri + 1)"
                    if let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { xml += "<c r=\"\(ref)\"><v>\(n.stringValue)</v></c>" }
                    else if let t = v as? String, t.hasPrefix("=") { xml += "<c r=\"\(ref)\"><f>\(htmlEscape(String(t.dropFirst())))</f></c>" }
                    else { let t = text(v); if !t.isEmpty { xml += "<c r=\"\(ref)\" t=\"inlineStr\"><is><t xml:space=\"preserve\">\(htmlEscape(t))</t></is></c>" } }
                }
                xml += "</row>"
            }
            put("xl/worksheets/sheet\(i + 1).xml", xml + "</sheetData></worksheet>")
        }
        try? fm.removeItem(atPath: out)
        let r = runSync("/usr/bin/ditto", ["-c", "-k", "--norsrc", "--noextattr", dir, out])
        if r.status != 0 {
            // ditto adds a parent folder only with --keepParent; plain zip as a second try.
            let z = runSync("/bin/sh", ["-c", "cd '\(dir)' && /usr/bin/zip -qrX '\(out)' '[Content_Types].xml' _rels xl"])
            if z.status != 0 { return Kit.Failure(message: "Couldn't write the workbook.") }
        }
        return nil
    }

    // -- Markdown -------------------------------------------------------------------------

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
        var out = ""
        // Code spans first: nothing inside them is formatting.
        let parts = s.components(separatedBy: "`")
        for (n, p) in parts.enumerated() {
            if n % 2 == 1 && n < parts.count - 1 { out += "<code>" + htmlEscape(p) + "</code>"; continue }
            var h = htmlEscape(n % 2 == 1 ? "`" + p : p)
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
            for (pattern, template) in rules {
                h = h.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
            }
            out += h
        }
        return out
    }
}

// -- small XML readers for xlsx ---------------------------------------------------------

/// Text of each `item` element, joining its `text` children (shared strings: <si><t>…</t></si>).
final class XMLCollect: NSObject, XMLParserDelegate {
    private(set) var items: [String] = []
    private let item: String, text: String
    private var cur: String?, inText = false
    init(data: Data, item: String, text: String) {
        self.item = item; self.text = text
        super.init()
        let p = XMLParser(data: data); p.delegate = self; p.parse()
    }
    func parser(_ parser: XMLParser, didStartElement e: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
        if e == item { cur = "" } else if e == text { inText = true }
    }
    func parser(_ parser: XMLParser, didEndElement e: String, namespaceURI: String?, qualifiedName: String?) {
        if e == item { items.append(cur ?? ""); cur = nil } else if e == text { inText = false }
    }
    func parser(_ parser: XMLParser, foundCharacters s: String) { if inText { cur? += s } }
}

/// The attributes of every `element`.
final class XMLAttrs: NSObject, XMLParserDelegate {
    private(set) var all: [[String: String]] = []
    private let element: String
    init(data: Data, element: String) {
        self.element = element
        super.init()
        let p = XMLParser(data: data); p.delegate = self; p.parse()
    }
    func parser(_ parser: XMLParser, didStartElement e: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
        if e == element { all.append(attributes) }
    }
}

/// A worksheet's cells as rows of values: numbers, text (shared or inline), booleans; and
/// each cell's format, the column widths, row heights and merged ranges.
final class XMLCells: NSObject, XMLParserDelegate {
    private(set) var rows: [[Any]] = []
    /// The cell format (cellXfs index) of each cell, -1 for none.
    private(set) var styles: [[Int]] = []
    private(set) var widths: [(min: Int, max: Int, width: Double, hidden: Bool)] = []
    private(set) var heights: [Int: Double] = [:]
    private(set) var merges: [(r1: Int, c1: Int, r2: Int, c2: Int)] = []
    private(set) var defaultWidth = 8.43, defaultHeight = 15.0
    private(set) var gridLines = true
    private let strings: [String]
    private var style = -1
    private var ref = "", type = "", value = "", formula = "", reading = false, inInline = false, inFormula = false
    init(data: Data, strings: [String]) {
        self.strings = strings
        super.init()
        let p = XMLParser(data: data); p.delegate = self; p.parse()
        for i in rows.indices { while let l = rows[i].last, l is NSNull { rows[i].removeLast() } }
        while let l = rows.last, l.isEmpty { rows.removeLast() }
    }
    private func position(_ r: String) -> (Int, Int) {
        var col = 0, digits = ""
        for ch in r { if ch.isLetter { col = col * 26 + Int(ch.asciiValue! - 64) } else { digits.append(ch) } }
        return (max(0, (Int(digits) ?? 1) - 1), max(0, col - 1))
    }
    func parser(_ parser: XMLParser, didStartElement e: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String] = [:]) {
        switch e {
        case "c": ref = a["r"] ?? ""; type = a["t"] ?? ""; value = ""; formula = ""; style = a["s"].flatMap(Int.init) ?? -1
        case "col":
            if let mn = a["min"].flatMap(Int.init), let mx = a["max"].flatMap(Int.init) {
                widths.append((mn - 1, min(mx, 16384) - 1, a["width"].flatMap(Double.init) ?? defaultWidth, a["hidden"] == "1"))
            }
        case "row":
            if let r = a["r"].flatMap(Int.init), let h = a["ht"].flatMap(Double.init), a["customHeight"] == "1" || a["ht"] != nil { heights[r - 1] = h }
        case "mergeCell":
            let parts = (a["ref"] ?? "").split(separator: ":").map(String.init)
            if parts.count == 2 { let (r1, c1) = position(parts[0]), (r2, c2) = position(parts[1]); merges.append((r1, c1, r2, c2)) }
        case "sheetFormatPr":
            if let w = a["defaultColWidth"].flatMap(Double.init) { defaultWidth = w } else if let b = a["baseColWidth"].flatMap(Double.init) { defaultWidth = b + 0.71 }
            if let h = a["defaultRowHeight"].flatMap(Double.init) { defaultHeight = h }
        case "sheetView": gridLines = a["showGridLines"] != "0" && a["showGridLines"] != "false"
        case "v": reading = true
        case "f": inFormula = true
        case "t": if type == "inlineStr" { inInline = true }
        default: break
        }
    }
    func parser(_ parser: XMLParser, foundCharacters s: String) {
        if reading || inInline { value += s } else if inFormula { formula += s }
    }
    func parser(_ parser: XMLParser, didEndElement e: String, namespaceURI: String?, qualifiedName: String?) {
        switch e {
        case "v": reading = false
        case "f": inFormula = false
        case "t": inInline = false
        case "c":
            guard !ref.isEmpty else { return }
            let (r, c) = position(ref)
            let v: Any
            switch type {
            case "s": v = Int(value).flatMap { $0 < strings.count ? strings[$0] : nil } ?? ""
            case "b": v = value == "1"
            case "str", "inlineStr", "e": v = value
            default: v = value.isEmpty ? (formula.isEmpty ? NSNull() as Any : ("=" + formula) as Any) : (Double(value).map { $0 == $0.rounded() && abs($0) < 1e15 ? Int($0) as Any : $0 as Any } ?? value)
            }
            while rows.count <= r { rows.append([]) }
            while rows[r].count <= c { rows[r].append(NSNull()) }
            rows[r][c] = v
            if style >= 0 {
                while styles.count <= r { styles.append([]) }
                while styles[r].count <= c { styles[r].append(-1) }
                styles[r][c] = style
            }
        default: break
        }
    }
}
