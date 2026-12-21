// How an xlsx looks, for the spreadsheet viewer: fonts, fills, borders, alignment and number
// formats from xl/styles.xml (with theme colours and tints), and each sheet's column widths,
// row heights and merged cells. Turned into CSS the viewer's page applies cell by cell.

import Foundation

struct XlsxStyles {
    /// CSS for each cell format (cellXfs index).
    var css: [String] = []
    /// The number format code of each cell format; nil is General.
    var formats: [String?] = []
    /// Whether any format sets more than the defaults (the viewer then draws the sheet as paper).
    var styled = false
    /// The workbook's default font, as CSS.
    var baseFont = ""

    init() {}

    init(styles: Data?, theme: Data?) {
        let palette = ThemePalette(data: theme).colors
        guard let d = styles else { return }
        let p = StylesParser(data: d)
        func color(_ c: [String: String]?) -> String? {
            guard let c = c else { return nil }
            var hex: String?
            if let rgb = c["rgb"], rgb.count >= 6 { hex = String(rgb.suffix(6)) }
            else if let t = c["theme"].flatMap(Int.init), palette.indices.contains(t) { hex = palette[t] }
            else if let i = c["indexed"].flatMap(Int.init) { hex = XlsxStyles.indexed(i) }
            guard var h = hex else { return nil }
            if let tint = c["tint"].flatMap(Double.init), tint != 0 { h = XlsxStyles.tinted(h, tint) }
            return "#" + h
        }
        func font(_ f: StylesParser.Font, base: Bool) -> [String] {
            var out: [String] = []
            if let n = f.name { out.append("font-family:\(XlsxStyles.family(n))") }
            if let s = f.size { out.append(String(format: "font-size:%.1fpt", s)) }
            if f.bold { out.append("font-weight:700") }
            if f.italic { out.append("font-style:italic") }
            var deco: [String] = []
            if f.underline { deco.append("underline") }
            if f.strike { deco.append("line-through") }
            if !deco.isEmpty { out.append("text-decoration:" + deco.joined(separator: " ")) }
            if let c = color(f.color), !(base && c == "#000000") { out.append("color:\(c)") }
            return out
        }
        if let f0 = p.fonts.first { baseFont = font(f0, base: true).joined(separator: ";") }
        func border(_ side: StylesParser.Side?) -> String? {
            guard let s = side, let style = s.style, style != "none" else { return nil }
            let w: String
            switch style {
            case "medium", "mediumDashed", "mediumDashDot", "mediumDashDotDot", "slantDashDot": w = "2px"
            case "thick", "double": w = "3px"
            default: w = "1px"
            }
            let kind = style == "double" ? "double" : style.lowercased().contains("dot") ? "dotted" : style.lowercased().contains("dash") ? "dashed" : "solid"
            return "\(w) \(kind) \(color(s.color) ?? "#000")"
        }
        for x in p.xfs {
            var css: [String] = []
            if let f = p.fonts[safe: x.font] { css += font(f, base: false) }
            if let fill = p.fills[safe: x.fill], fill.pattern != nil, fill.pattern != "none", let c = color(fill.fg) ?? color(fill.bg) {
                css.append("background:\(c)")
            }
            if let b = p.borders[safe: x.border] {
                for (name, side) in [("left", b.left), ("right", b.right), ("top", b.top), ("bottom", b.bottom)] {
                    if let v = border(side) { css.append("border-\(name):\(v)") }
                }
            }
            if let h = x.horizontal {
                let map = ["left": "left", "center": "center", "right": "right", "justify": "justify", "centerContinuous": "center", "distributed": "justify"]
                if let v = map[h] { css.append("text-align:\(v)") }
            }
            if let v = x.vertical { css.append("vertical-align:\(v == "center" ? "middle" : v == "top" ? "top" : "bottom")") }
            if x.wrap { css.append("white-space:pre-wrap;text-overflow:clip") }
            if let ind = x.indent, ind > 0 { css.append("padding-left:\(6 + ind * 9)px") }
            self.css.append(css.joined(separator: ";"))
            let code: String? = x.numFmt == 0 ? nil : (p.numFmts[x.numFmt] ?? XlsxStyles.builtIn[x.numFmt])
            formats.append(code)
        }
        styled = css.dropFirst().contains { !$0.isEmpty } || p.fonts.count > 1 || p.fills.count > 2
    }

    /// The text Excel shows for a number in a format.
    static func display(_ v: Double, _ code: String?) -> String? {
        guard var code = code, code != "General", code != "@" else { return nil }
        let sections = code.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
        var value = v
        if v < 0, sections.count > 1 { code = sections[1]; value = -v } else if v == 0, sections.count > 2 { code = sections[2] } else { code = sections[0] }
        // Colours and conditions in brackets, except elapsed time, which is not handled here.
        code = code.replacingOccurrences(of: #"\[(?![hms]\])[^\]]*\]"#, with: "", options: .regularExpression)
        let bare = code.replacingOccurrences(of: #""[^"]*""#, with: "", options: .regularExpression).lowercased()
        if bare.range(of: "[ydhs]", options: .regularExpression) != nil || (bare.contains("m") && bare.range(of: "[0#]", options: .regularExpression) == nil) {
            return date(value, code)
        }
        // Literal text around the number: "Rp "#,##0, 0" kg", \$
        var prefix = "", suffix = "", body = "", inQuote = false, seenDigit = false, escape = false
        for ch in code {
            if escape { if seenDigit { suffix.append(ch) } else { prefix.append(ch) }; escape = false; continue }
            if ch == "\\" { escape = true; continue }
            if ch == "\"" { inQuote.toggle(); continue }
            if inQuote || !"0#?.,%E+-".contains(ch) {
                if ch == "_" || ch == "*" { continue }
                if seenDigit { suffix.append(ch) } else { prefix.append(ch) }
                continue
            }
            if "0#?".contains(ch) { seenDigit = true }
            body.append(ch)
        }
        guard seenDigit else { return prefix + suffix }
        if body.contains("%") { value *= 100 }
        if body.uppercased().contains("E") {
            let dec = body.split(separator: ".").dropFirst().first.map { $0.prefix { "0#".contains($0) }.count } ?? 0
            return prefix + String(format: "%.\(dec)E", value) + suffix
        }
        let parts = body.replacingOccurrences(of: "%", with: "").split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        let decimals = parts.count > 1 ? parts[1].filter { "0#?".contains($0) }.count : 0
        let minDecimals = parts.count > 1 ? parts[1].filter { $0 == "0" }.count : 0
        let grouping = parts[0].contains(",")
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.usesGroupingSeparator = grouping
        f.groupingSeparator = ","
        f.decimalSeparator = "."
        f.maximumFractionDigits = decimals
        f.minimumFractionDigits = minDecimals
        f.minimumIntegerDigits = parts[0].filter { $0 == "0" }.count
        var s = f.string(from: NSNumber(value: value)) ?? "\(value)"
        if body.contains("%") { s += "%" }
        return prefix + s + suffix
    }

    /// An Excel serial date (1900 system) in a date format.
    private static func date(_ serial: Double, _ code: String) -> String {
        let seconds = (serial - 25569) * 86400
        let d = Date(timeIntervalSince1970: seconds.rounded())
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second, .weekday], from: d)
        let months = ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"]
        let days = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
        let ampm = code.lowercased().contains("am/pm")
        var out = "", i = code.startIndex, lastWasHour = false
        func run(_ ch: Character) -> Int { var n = 0, j = i; while j < code.endIndex, code[j].lowercased() == String(ch) { n += 1; j = code.index(after: j) }; return n }
        while i < code.endIndex {
            let ch = code[i]
            let lower = Character(ch.lowercased())
            if ch == "\"" {
                var j = code.index(after: i)
                while j < code.endIndex, code[j] != "\"" { out.append(code[j]); j = code.index(after: j) }
                i = j < code.endIndex ? code.index(after: j) : j
                continue
            }
            if ch == "\\" { i = code.index(after: i); if i < code.endIndex { out.append(code[i]); i = code.index(after: i) }; continue }
            if code[i...].lowercased().hasPrefix("am/pm") { out += (c.hour ?? 0) < 12 ? "AM" : "PM"; i = code.index(i, offsetBy: 5); continue }
            let n = run(lower)
            switch lower {
            case "y": out += n <= 2 ? String(format: "%02d", (c.year ?? 0) % 100) : "\(c.year ?? 0)"
            case "d":
                if n >= 4 { out += days[(c.weekday ?? 1) - 1] } else if n == 3 { out += String(days[(c.weekday ?? 1) - 1].prefix(3)) }
                else { out += n == 2 ? String(format: "%02d", c.day ?? 0) : "\(c.day ?? 0)" }
            case "m":
                if lastWasHour || code[code.index(i, offsetBy: n)...].trimmingCharacters(in: .whitespaces).lowercased().hasPrefix(":s") {
                    out += n >= 2 ? String(format: "%02d", c.minute ?? 0) : "\(c.minute ?? 0)"
                } else if n >= 4 { out += months[(c.month ?? 1) - 1] } else if n == 3 { out += String(months[(c.month ?? 1) - 1].prefix(3)) }
                else { out += n == 2 ? String(format: "%02d", c.month ?? 0) : "\(c.month ?? 0)" }
            case "h":
                var h = c.hour ?? 0
                if ampm { h = h % 12 == 0 ? 12 : h % 12 }
                out += n >= 2 ? String(format: "%02d", h) : "\(h)"
            case "s": out += n >= 2 ? String(format: "%02d", c.second ?? 0) : "\(c.second ?? 0)"
            default: out.append(ch)
            }
            if !"ymdhs".contains(lower) || n == 0 { i = code.index(after: i) } else { i = code.index(i, offsetBy: n) }
            if "ymdhs".contains(lower) { lastWasHour = lower == "h" }
        }
        return out
    }

    static let builtIn: [Int: String] = [
        1: "0", 2: "0.00", 3: "#,##0", 4: "#,##0.00", 9: "0%", 10: "0.00%", 11: "0.00E+00", 12: "# ?/?", 13: "# ??/??",
        14: "dd/mm/yyyy", 15: "d-mmm-yy", 16: "d-mmm", 17: "mmm-yy", 18: "h:mm AM/PM", 19: "h:mm:ss AM/PM", 20: "h:mm", 21: "h:mm:ss",
        22: "dd/mm/yyyy h:mm", 37: "#,##0 ;(#,##0)", 38: "#,##0 ;(#,##0)", 39: "#,##0.00;(#,##0.00)", 40: "#,##0.00;(#,##0.00)",
        45: "mm:ss", 46: "[h]:mm:ss", 47: "mmss.0", 48: "##0.0E+0", 49: "@",
    ]

    /// A font name as a CSS family list with Mac stand-ins for the usual Office fonts.
    static func family(_ name: String) -> String {
        let n = name.replacingOccurrences(of: "'", with: "")
        let fallback: String
        switch n.lowercased() {
        case "calibri", "aptos", "aptos narrow", "carlito": fallback = "'Helvetica Neue', Helvetica, sans-serif"
        case "cambria", "times new roman", "times", "georgia", "garamond", "book antiqua": fallback = "'Times New Roman', Times, serif"
        case "consolas", "courier new", "courier": fallback = "Menlo, Monaco, monospace"
        default: fallback = "-apple-system, 'Helvetica Neue', sans-serif"
        }
        return "'\(n)', \(fallback)"
    }

    /// Excel's tint: towards white (positive) or black (negative), on the colour's lightness.
    static func tinted(_ hex: String, _ tint: Double) -> String {
        guard let v = Int(hex, radix: 16) else { return hex }
        var r = Double((v >> 16) & 255) / 255, g = Double((v >> 8) & 255) / 255, b = Double(v & 255) / 255
        let mx = max(r, g, b), mn = min(r, g, b)
        var h = 0.0, s = 0.0
        var l = (mx + mn) / 2
        if mx != mn {
            let d = mx - mn
            s = l > 0.5 ? d / (2 - mx - mn) : d / (mx + mn)
            if mx == r { h = (g - b) / d + (g < b ? 6 : 0) } else if mx == g { h = (b - r) / d + 2 } else { h = (r - g) / d + 4 }
            h /= 6
        }
        l = tint < 0 ? l * (1 + tint) : l * (1 - tint) + tint
        func hue(_ p: Double, _ q: Double, _ t0: Double) -> Double {
            var t = t0; if t < 0 { t += 1 }; if t > 1 { t -= 1 }
            if t < 1.0 / 6 { return p + (q - p) * 6 * t }
            if t < 0.5 { return q }
            if t < 2.0 / 3 { return p + (q - p) * (2.0 / 3 - t) * 6 }
            return p
        }
        if s == 0 { r = l; g = l; b = l } else {
            let q = l < 0.5 ? l * (1 + s) : l + s - l * s, p = 2 * l - q
            r = hue(p, q, h + 1.0 / 3); g = hue(p, q, h); b = hue(p, q, h - 1.0 / 3)
        }
        return String(format: "%02X%02X%02X", Int((r * 255).rounded()), Int((g * 255).rounded()), Int((b * 255).rounded()))
    }

    /// The legacy indexed palette.
    static func indexed(_ i: Int) -> String? {
        let p = ["000000", "FFFFFF", "FF0000", "00FF00", "0000FF", "FFFF00", "FF00FF", "00FFFF",
                 "000000", "FFFFFF", "FF0000", "00FF00", "0000FF", "FFFF00", "FF00FF", "00FFFF",
                 "800000", "008000", "000080", "808000", "800080", "008080", "C0C0C0", "808080",
                 "9999FF", "993366", "FFFFCC", "CCFFFF", "660066", "FF8080", "0066CC", "CCCCFF",
                 "000080", "FF00FF", "FFFF00", "00FFFF", "800080", "800000", "008080", "0000FF",
                 "00CCFF", "CCFFFF", "CCFFCC", "FFFF99", "99CCFF", "FF99CC", "CC99FF", "FFCC99",
                 "3366FF", "33CCCC", "99CC00", "FFCC00", "FF9900", "FF6600", "666699", "969696",
                 "003366", "339966", "003300", "333300", "993300", "993366", "333399", "333333"]
        if i == 64 { return "000000" }
        if i == 65 { return "FFFFFF" }
        return p.indices.contains(i) ? p[i] : nil
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

/// The theme's colours, in the order cell styles index them (light 1 and dark 1 swapped).
final class ThemePalette: NSObject, XMLParserDelegate {
    private var byName: [String: String] = [:]
    private var current: String?
    var colors: [String] {
        ["lt1", "dk1", "lt2", "dk2", "accent1", "accent2", "accent3", "accent4", "accent5", "accent6", "hlink", "folHlink"].map { byName[$0] ?? "000000" }
    }
    init(data: Data?) {
        super.init()
        byName = ["lt1": "FFFFFF", "dk1": "000000", "lt2": "E7E6E6", "dk2": "44546A", "accent1": "4472C4", "accent2": "ED7D31",
                  "accent3": "A5A5A5", "accent4": "FFC000", "accent5": "5B9BD5", "accent6": "70AD47", "hlink": "0563C1", "folHlink": "954F72"]
        guard let d = data else { return }
        let p = XMLParser(data: d); p.delegate = self; p.shouldProcessNamespaces = true; p.parse()
    }
    func parser(_ parser: XMLParser, didStartElement e: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String] = [:]) {
        if ["dk1", "lt1", "dk2", "lt2", "accent1", "accent2", "accent3", "accent4", "accent5", "accent6", "hlink", "folHlink"].contains(e) { current = e }
        else if let c = current, e == "srgbClr", let v = a["val"] { byName[c] = v }
        else if let c = current, e == "sysClr", let v = a["lastClr"] { byName[c] = v }
    }
    func parser(_ parser: XMLParser, didEndElement e: String, namespaceURI: String?, qualifiedName: String?) {
        if e == current { current = nil }
    }
}

/// xl/styles.xml: number formats, fonts, fills, borders and cell formats.
final class StylesParser: NSObject, XMLParserDelegate {
    struct Font { var name: String?; var size: Double?; var bold = false, italic = false, underline = false, strike = false; var color: [String: String]? }
    struct Fill { var pattern: String?; var fg: [String: String]?; var bg: [String: String]? }
    struct Side { var style: String?; var color: [String: String]? }
    struct Border { var left, right, top, bottom: Side? }
    struct Xf { var numFmt = 0, font = 0, fill = 0, border = 0; var horizontal, vertical: String?; var wrap = false; var indent: Int? }

    var numFmts: [Int: String] = [:]
    var fonts: [Font] = [], fills: [Fill] = [], borders: [Border] = [], xfs: [Xf] = []
    private var section = "", font: Font?, fill: Fill?, border: Border?, side: (String, Side)?, xf: Xf?

    init(data: Data) {
        super.init()
        let p = XMLParser(data: data); p.delegate = self; p.parse()
    }
    func parser(_ parser: XMLParser, didStartElement e: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String] = [:]) {
        switch e {
        case "numFmt": if let id = a["numFmtId"].flatMap(Int.init), let c = a["formatCode"] { numFmts[id] = c }
        case "fonts", "fills", "borders", "cellXfs", "cellStyleXfs", "dxfs": section = e
        case "font" where section == "fonts": font = Font()
        case "name" where font != nil: font?.name = a["val"]
        case "sz" where font != nil: font?.size = a["val"].flatMap(Double.init)
        case "b" where font != nil: font?.bold = a["val"] != "0" && a["val"] != "false"
        case "i" where font != nil: font?.italic = a["val"] != "0" && a["val"] != "false"
        case "u" where font != nil: font?.underline = a["val"] != "none"
        case "strike" where font != nil: font?.strike = a["val"] != "0" && a["val"] != "false"
        case "color" where font != nil: font?.color = a
        case "fill" where section == "fills": fill = Fill()
        case "patternFill" where fill != nil: fill?.pattern = a["patternType"] ?? "none"
        case "fgColor" where fill != nil: fill?.fg = a
        case "bgColor" where fill != nil: fill?.bg = a
        case "border" where section == "borders": border = Border()
        case "left", "right", "top", "bottom", "start", "end":
            if border != nil { side = (e, Side(style: a["style"], color: nil)) }
        case "color" where side != nil: side?.1.color = a
        case "xf" where section == "cellXfs":
            xf = Xf(numFmt: a["numFmtId"].flatMap(Int.init) ?? 0, font: a["fontId"].flatMap(Int.init) ?? 0,
                    fill: a["fillId"].flatMap(Int.init) ?? 0, border: a["borderId"].flatMap(Int.init) ?? 0)
        case "alignment" where xf != nil:
            xf?.horizontal = a["horizontal"]; xf?.vertical = a["vertical"]
            xf?.wrap = a["wrapText"] == "1" || a["wrapText"] == "true"
            xf?.indent = a["indent"].flatMap(Int.init)
        default: break
        }
    }
    func parser(_ parser: XMLParser, didEndElement e: String, namespaceURI: String?, qualifiedName: String?) {
        switch e {
        case "font" where section == "fonts": if let f = font { fonts.append(f) }; font = nil
        case "fill" where section == "fills": if let f = fill { fills.append(f) }; fill = nil
        case "left", "right", "top", "bottom", "start", "end":
            if let (name, s) = side, border != nil {
                switch name { case "left", "start": border?.left = s; case "right", "end": border?.right = s; case "top": border?.top = s; default: border?.bottom = s }
            }
            side = nil
        case "border" where section == "borders": if let b = border { borders.append(b) }; border = nil
        case "xf" where section == "cellXfs": if let x = xf { xfs.append(x) }; xf = nil
        case "fonts", "fills", "borders", "cellXfs", "cellStyleXfs", "dxfs": section = ""
        default: break
        }
    }
}
