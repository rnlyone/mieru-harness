// code.swift — code blocks: always dark, colored by language.
//
// The highlighter is a small tokenizer, not a parser. Comments and strings are
// found first, in one left-to-right pass, so a keyword inside them stays their color.
// Keywords, numbers, types and calls are then colored only outside those ranges.

import AppKit

enum CodeTheme {
    // GitHub dark. Fixed colors: code blocks stay dark in light mode too.
    static let background = Theme.rgb(0x0D1117)
    static let header = Theme.rgb(0x161B22)
    static let border = Theme.rgb(0xFFFFFF, 0.10)
    static let plain = Theme.rgb(0xE6EDF3)
    static let muted = Theme.rgb(0x8B949E)
    static let keyword = Theme.rgb(0xFF7B72)
    static let string = Theme.rgb(0xA5D6FF)
    static let number = Theme.rgb(0x79C0FF)
    static let comment = Theme.rgb(0x8B949E)
    static let type = Theme.rgb(0xFFA657)
    static let function = Theme.rgb(0xD2A8FF)
    static let attribute = Theme.rgb(0x7EE787)
    static let added = Theme.rgb(0x3FB950)
    static let removed = Theme.rgb(0xF85149)
    static let hunk = Theme.rgb(0x79C0FF)
    static let error = Theme.rgb(0xFF7B72)
}

enum Highlighter {
    private enum Family { case cLike, hash, sql, markup, json, css, diff, plainText }

    private static let aliases: [String: String] = [
        "js": "javascript", "jsx": "javascript", "mjs": "javascript", "cjs": "javascript", "ts": "typescript", "tsx": "typescript",
        "py": "python", "rb": "ruby", "sh": "bash", "zsh": "bash", "shell": "bash", "console": "bash", "yml": "yaml",
        "rs": "rust", "kt": "kotlin", "kts": "kotlin", "cs": "csharp", "c++": "cpp", "cc": "cpp", "hpp": "cpp", "h": "c",
        "htm": "html", "svg": "xml", "plist": "xml", "md": "markdown", "golang": "go", "ps1": "powershell", "pwsh": "powershell",
        "scss": "css", "less": "css", "jsonc": "json", "patch": "diff", "mm": "objc", "m": "objc", "txt": "text",
    ]

    /// The language name for a fence tag or a file extension.
    static func language(_ tag: String) -> String {
        let t = tag.lowercased().trimmingCharacters(in: .whitespaces).components(separatedBy: CharacterSet(charactersIn: " {,")).first ?? ""
        return aliases[t] ?? t
    }

    static func language(forPath path: String) -> String {
        let name = (path as NSString).lastPathComponent.lowercased()
        if name == "dockerfile" { return "dockerfile" }
        if name == "makefile" { return "makefile" }
        return language((path as NSString).pathExtension)
    }

    private static func family(_ lang: String, _ code: String) -> Family {
        switch lang {
        case "python", "ruby", "bash", "yaml", "toml", "dockerfile", "makefile", "r", "perl", "powershell", "elixir", "nim", "ini", "conf", "fish", "nix":
            return .hash
        case "sql", "lua", "haskell", "elm": return .sql
        case "html", "xml", "vue", "svelte": return .markup
        case "json": return .json
        case "css": return .css
        case "diff": return .diff
        case "text", "markdown", "plaintext", "output", "log": return .plainText
        case "": return guess(code)
        default: return .cLike
        }
    }

    private static func guess(_ code: String) -> Family {
        let t = code.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("{") || t.hasPrefix("[") , (try? JSONSerialization.jsonObject(with: Data(t.utf8))) != nil { return .json }
        if t.hasPrefix("<") { return .markup }
        if t.hasPrefix("#!") || t.hasPrefix("$ ") || t.range(of: "^(def |import |from \\S+ import |class \\w+:)", options: .regularExpression) != nil { return .hash }
        if t.hasPrefix("diff --git") || t.hasPrefix("--- ") || t.hasPrefix("@@ ") { return .diff }
        return .cLike
    }

    private static let keywords: Set<String> = Set("""
    abstract and as assert async await break case catch class const continue def default defer del delete do elif else enum except export \
    extends extension false final finally fn for foreach from func function go guard if impl implements import in init interface is lambda \
    let loop match mod module mut namespace new nil none None not null nonlocal of operator or override package pass private protected \
    protocol pub public raise readonly ref return self Self static struct super switch this throw throws trait true True False try type \
    typealias typeof undefined union unsafe use using val var void when where while with yield fileprivate internal inout open some any \
    template typename virtual inline extern volatile register sizeof unsigned signed int long short char float double bool string \
    begin end then fi done esac elif local echo export source unset readonly declare function select until \
    SELECT FROM WHERE INSERT INTO VALUES UPDATE SET DELETE CREATE TABLE DROP ALTER JOIN LEFT RIGHT INNER OUTER ON GROUP BY ORDER \
    HAVING LIMIT AS AND OR NOT NULL PRIMARY KEY FOREIGN REFERENCES INDEX DISTINCT UNION ALL CASE WHEN THEN ELSE END IS LIKE IN \
    select from where insert into values update set delete create table drop alter join left right inner outer on group by order \
    having limit distinct union all like local nil require
    """.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\\" }).map(String.init))

    private static func re(_ p: String, _ o: NSRegularExpression.Options = []) -> NSRegularExpression { try! NSRegularExpression(pattern: p, options: o) }

    private static let dq = "\"(?:\\\\.|[^\"\\\\\\n])*\""
    private static let sq = "'(?:\\\\.|[^'\\\\\\n])*'"
    private static let bt = "`(?:\\\\.|[^`\\\\])*`"
    private static let protectedPatterns: [Family: NSRegularExpression] = [
        .cLike: re("(?<c>//[^\\n]*|/\\*[\\s\\S]*?\\*/)|(?<s>\"\"\"[\\s\\S]*?\"\"\"|\(dq)|\(sq)|\(bt))"),
        .hash: re("(?<c>(?<![\\w$])#(?![!{])[^\\n]*)|(?<s>\"\"\"[\\s\\S]*?\"\"\"|'''[\\s\\S]*?'''|\(dq)|\(sq)|\(bt))"),
        .sql: re("(?<c>--[^\\n]*|/\\*[\\s\\S]*?\\*/)|(?<s>\(dq)|\(sq))"),
        .markup: re("(?<c><!--[\\s\\S]*?-->)|(?<s>\(dq)|\(sq))"),
        .json: re("(?<c>//[^\\n]*)|(?<s>\(dq))"),
        .css: re("(?<c>/\\*[\\s\\S]*?\\*/)|(?<s>\(dq)|\(sq))"),
    ]
    private static let number = re("(?<![\\w.])(?:0x[0-9a-fA-F_]+|\\d[\\d_]*(?:\\.\\d+)?(?:[eE][+-]?\\d+)?)\\b")
    private static let word = re("[A-Za-z_][A-Za-z0-9_]*")
    private static let call = re("\\b([A-Za-z_][A-Za-z0-9_]*)(?=\\s*\\()")
    private static let typeName = re("\\b[A-Z][A-Za-z0-9_]*[a-z][A-Za-z0-9_]*\\b")
    private static let decorator = re("@[A-Za-z_][\\w.]*")
    private static let shellVar = re("\\$\\{?[A-Za-z_][A-Za-z0-9_]*\\}?|\\$[0-9@#?*!$-]")
    private static let shellFlag = re("(?<=\\s)--?[A-Za-z][\\w-]*")
    private static let shellCommand = re("(?:^|(?<=[|;&]\\s?)|(?<=\\$ ))\\s*([A-Za-z_./][\\w./-]*)", [.anchorsMatchLines])
    private static let jsonKey = re("\"(?:\\\\.|[^\"\\\\\\n])*\"(?=\\s*:)")
    private static let yamlKey = re("^\\s*-?\\s*([A-Za-z_][\\w.-]*)(?=\\s*:)", [.anchorsMatchLines])
    private static let markupTag = re("</?[A-Za-z][\\w:.-]*|/?>")
    private static let attrName = re("\\b[\\w:-]+(?==)")
    private static let cssProperty = re("[\\w-]+(?=\\s*:[^:])")
    private static let cssSelector = re("^[^{}\\n]+(?=\\{)", [.anchorsMatchLines])

    static func highlight(_ code: String, language tag: String, size: CGFloat = 12) -> NSAttributedString {
        let font = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 2
        let out = NSMutableAttributedString(string: code, attributes: [.font: font, .foregroundColor: CodeTheme.plain, .paragraphStyle: style])
        let lang = language(tag)
        let fam = family(lang, code)
        let ns = code as NSString
        let all = NSRange(location: 0, length: ns.length)
        guard ns.length < 200_000 else { return out }   // very long text: no colors, stays fast

        if fam == .diff { colorDiff(out); return out }
        if fam == .plainText { return out }

        var taken = IndexSet()
        func free(_ r: NSRange) -> Bool { !taken.intersects(integersIn: r.location..<(r.location + r.length)) }
        func paint(_ r: NSRange, _ c: NSColor, italic: Bool = false, claim: Bool = true) {
            guard r.location != NSNotFound, r.length > 0, free(r) else { return }
            out.addAttribute(.foregroundColor, value: c, range: r)
            if italic { out.addAttribute(.font, value: NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask), range: r) }
            if claim { taken.insert(integersIn: r.location..<(r.location + r.length)) }
        }

        // Family-specific spans that must win over strings (keys, tags).
        if fam == .json { for m in jsonKey.matches(in: code, range: all) { paint(m.range, CodeTheme.attribute) } }
        if lang == "yaml" || lang == "toml" { for m in yamlKey.matches(in: code, range: all) { paint(m.range(at: 1), CodeTheme.attribute) } }

        if let p = protectedPatterns[fam] {
            for m in p.matches(in: code, range: all) {
                if m.range(withName: "c").location != NSNotFound { paint(m.range, CodeTheme.comment, italic: true) }
                else { paint(m.range, CodeTheme.string) }
            }
        }

        switch fam {
        case .markup:
            for m in markupTag.matches(in: code, range: all) { paint(m.range, CodeTheme.keyword) }
            for m in attrName.matches(in: code, range: all) { paint(m.range, CodeTheme.attribute) }
        case .css:
            for m in cssSelector.matches(in: code, range: all) { paint(m.range, CodeTheme.function) }
            for m in cssProperty.matches(in: code, range: all) { paint(m.range, CodeTheme.attribute) }
        default:
            break
        }
        if lang == "bash" || lang == "powershell" || lang == "fish" {
            for m in shellVar.matches(in: code, range: all) { paint(m.range, CodeTheme.type) }
            for m in shellFlag.matches(in: code, range: all) { paint(m.range, CodeTheme.number) }
            for m in shellCommand.matches(in: code, range: all) {
                let r = m.range(at: 1)
                if r.location != NSNotFound, !keywords.contains(ns.substring(with: r)) { paint(r, CodeTheme.function) }
            }
        }
        if fam != .markup {
            for m in decorator.matches(in: code, range: all) { paint(m.range, CodeTheme.attribute) }
            for m in word.matches(in: code, range: all) where keywords.contains(ns.substring(with: m.range)) {
                paint(m.range, CodeTheme.keyword)
            }
            if fam == .cLike || fam == .hash {
                for m in call.matches(in: code, range: all) { paint(m.range(at: 1), CodeTheme.function) }
                for m in typeName.matches(in: code, range: all) { paint(m.range, CodeTheme.type) }
            }
        }
        for m in number.matches(in: code, range: all) { paint(m.range, CodeTheme.number) }
        return out
    }

    private static func colorDiff(_ out: NSMutableAttributedString) {
        let ns = out.string as NSString
        var at = 0
        while at < ns.length {
            let line = ns.lineRange(for: NSRange(location: at, length: 0))
            let text = ns.substring(with: line)
            let c: NSColor? = text.hasPrefix("+++") || text.hasPrefix("---") ? CodeTheme.muted
                : text.hasPrefix("+") ? CodeTheme.added : text.hasPrefix("-") ? CodeTheme.removed
                : text.hasPrefix("@@") ? CodeTheme.hunk : text.hasPrefix("diff ") || text.hasPrefix("index ") ? CodeTheme.muted : nil
            if let c = c { out.addAttribute(.foregroundColor, value: c, range: line) }
            at = line.location + line.length
        }
    }
}

/// A dark code card. With `language` it shows a header with the language and a Copy
/// button, the way replies show fenced code; without it, a plain dark box (tool output).
final class CodeBlockView: NSView {
    private let code: String

    init(_ code: String, language: String?, header: Bool = true, tint: NSColor? = nil, size: CGFloat = 12) {
        self.code = code
        super.init(frame: .zero)
        appearance = NSAppearance(named: .darkAqua)   // forced dark: selection and buttons match
        wantsLayer = true
        layer?.backgroundColor = CodeTheme.background.cgColor
        layer?.cornerRadius = 10
        layer?.borderWidth = 1
        layer?.borderColor = CodeTheme.border.cgColor
        layer?.masksToBounds = true

        let body: NSAttributedString
        if let tint = tint {
            body = NSAttributedString(string: code, attributes: [.font: NSFont.monospacedSystemFont(ofSize: size, weight: .regular), .foregroundColor: tint])
        } else {
            body = Highlighter.highlight(code, language: language ?? "", size: size)
        }
        let text = selectable(body)
        text.textColor = CodeTheme.plain

        if header {
            let bar = NSView()
            bar.wantsLayer = true
            bar.layer?.backgroundColor = CodeTheme.header.cgColor
            let name = Highlighter.language(language ?? "")
            let label = makeLabel(name.isEmpty ? "code" : name, size: 11, color: CodeTheme.muted)
            label.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
            let copy = ActionButton("Copy", symbol: "doc.on.doc", size: 11, tint: CodeTheme.muted) {}
            copy.contentTintColor = CodeTheme.muted
            copy.attributedTitle = NSAttributedString(string: " Copy", attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: CodeTheme.muted])
            copy.target = self
            copy.action = #selector(copyCode(_:))
            copy.toolTip = "Copy code"
            let row = hstack([label, NSView(), copy], spacing: 6)
            pin(row, in: bar, NSEdgeInsets(top: 5, left: 12, bottom: 5, right: 10))
            bar.translatesAutoresizingMaskIntoConstraints = false
            text.translatesAutoresizingMaskIntoConstraints = false
            addSubview(bar)
            addSubview(text)
            NSLayoutConstraint.activate([
                bar.topAnchor.constraint(equalTo: topAnchor),
                bar.leadingAnchor.constraint(equalTo: leadingAnchor),
                bar.trailingAnchor.constraint(equalTo: trailingAnchor),
                text.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 10),
                text.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
                trailingAnchor.constraint(equalTo: text.trailingAnchor, constant: 12),
                bottomAnchor.constraint(equalTo: text.bottomAnchor, constant: 10),
            ])
        } else {
            pin(text, in: self, NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12))
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(language.map { "\(Highlighter.language($0)) code" } ?? "Code")
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    @objc private func copyCode(_ sender: NSButton) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
        let old = sender.attributedTitle
        sender.attributedTitle = NSAttributedString(string: " Copied", attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: CodeTheme.attribute])
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { sender.attributedTitle = old }
    }
}
