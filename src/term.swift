// A small terminal emulator for DSH's terminals: the xterm subset shells, editors and
// progress bars use (cursor motion, erase, scroll regions, colours, alternate screen).

import AppKit

final class TerminalView: NSView {
    struct Cell { var ch: Character = " "; var fg: Int = -1; var bg: Int = -1; var bold = false; var inverse = false; var underline = false }
    private(set) var cols = 80, rows = 24
    private var screen: [[Cell]] = []
    private var alt: [[Cell]]? = nil
    private var savedMain: (x: Int, y: Int) = (0, 0)
    private var scrollback: [[Cell]] = []
    private var x = 0, y = 0, saved = (0, 0)
    private var top = 0, bottom = 23
    private var pen = Cell()
    private var wrapPending = false
    private var cursorVisible = true
    private var appCursor = false
    private var state = 0          // 0 text, 1 ESC, 2 CSI, 3 OSC, 4 charset
    private var params = ""
    private var oscEsc = false
    var onInput: ((String) -> Void)?
    var onResize: ((Int, Int) -> Void)?
    var writable = true
    private let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private let bold = NSFont.monospacedSystemFont(ofSize: 12, weight: .bold)
    private var cw: CGFloat = 7, lh: CGFloat = 15

    override init(frame: NSRect) {
        super.init(frame: frame)
        cw = ("M" as NSString).size(withAttributes: [.font: font]).width
        lh = ceil(font.ascender - font.descender + font.leading) + 1
        reset()
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    func reset() {
        screen = Array(repeating: Array(repeating: Cell(), count: cols), count: rows)
        scrollback = []; alt = nil; x = 0; y = 0; top = 0; bottom = rows - 1; pen = Cell(); state = 0
        needsDisplay = true
    }

    /// Fits the grid to the visible area and reports the new size.
    func fit(to size: NSSize) {
        guard size.width > 40, size.height > 40 else { return }
        let c = max(20, Int((size.width - 12) / cw)), r = max(5, Int((size.height - 8) / lh))
        guard c != cols || r != rows else { updateHeight(); return }
        func adapt(_ g: [[Cell]]) -> [[Cell]] {
            var g = g.map { row -> [Cell] in row.count >= c ? Array(row.prefix(c)) : row + Array(repeating: Cell(), count: c - row.count) }
            while g.count > r { scrollback.append(g.removeFirst()) }
            while g.count < r { g.append(Array(repeating: Cell(), count: c)) }
            return g
        }
        let shift = max(0, screen.count - r)
        screen = adapt(screen)
        if let a = alt { alt = adapt(a) }
        cols = c; rows = r
        y = max(0, min(r - 1, y - shift)); x = min(x, c - 1)
        saved = (min(saved.0, c - 1), min(saved.1, r - 1))
        savedMain = (min(savedMain.x, c - 1), min(savedMain.y, r - 1))
        top = 0; bottom = r - 1
        updateHeight()
        onResize?(c, r)
    }

    private func updateHeight() {
        let h = CGFloat(scrollback.count + rows) * lh + 8
        if let sv = enclosingScrollView {
            setFrameSize(NSSize(width: sv.contentSize.width, height: max(h, sv.contentSize.height)))
            scroll(NSPoint(x: 0, y: frame.height - sv.contentSize.height))
        }
        needsDisplay = true
    }

    // -- output -------------------------------------------------------------------

    func feed(_ text: String) {
        let before = scrollback.count
        for u in text.unicodeScalars { put(u) }
        if scrollback.count > 3000 { scrollback.removeFirst(scrollback.count - 3000) }
        if scrollback.count != before { updateHeight() } else { needsDisplay = true }
    }

    private func put(_ u: Unicode.Scalar) {
        switch state {
        case 1: escape(u)
        case 2:
            if (0x30...0x3F).contains(u.value) || (0x20...0x2F).contains(u.value) { params.unicodeScalars.append(u) }
            else { csi(Character(u)); state = 0 }
        case 3:
            if u.value == 7 || (oscEsc && u == "\\") { state = 0 }
            oscEsc = u.value == 0x1B
        case 4: state = 0
        default: text(u)
        }
    }

    private func text(_ u: Unicode.Scalar) {
        switch u.value {
        case 0x1B: state = 1
        case 0x0D: x = 0; wrapPending = false
        case 0x0A, 0x0B, 0x0C: lineFeed()
        case 0x08: x = max(0, x - 1); wrapPending = false
        case 0x09: x = min(cols - 1, (x / 8 + 1) * 8)
        case 0x07, 0x00, 0x0E, 0x0F: break
        default:
            guard u.value >= 0x20 else { return }
            if wrapPending { x = 0; lineFeed(); wrapPending = false }
            var c = pen
            c.ch = Character(u)
            screen[y][x] = c
            if x == cols - 1 { wrapPending = true } else { x += 1 }
        }
    }

    private func escape(_ u: Unicode.Scalar) {
        state = 0
        switch u {
        case "[": state = 2; params = ""
        case "]": state = 3; oscEsc = false
        case "(", ")", "*", "+": state = 4
        case "7": saved = (x, y)
        case "8": (x, y) = saved
        case "D": lineFeed()
        case "M": reverseIndex()
        case "E": x = 0; lineFeed()
        case "c": reset()
        case "=", ">": break
        default: break
        }
    }

    private func lineFeed() {
        if y == bottom { scrollUp(1) } else if y < rows - 1 { y += 1 }
    }
    private func reverseIndex() {
        if y == top { scrollDown(1) } else if y > 0 { y -= 1 }
    }
    private func blank() -> [Cell] { Array(repeating: Cell(fg: -1, bg: pen.bg), count: cols) }
    private func scrollUp(_ n: Int) {
        for _ in 0..<n {
            let line = screen.remove(at: top)
            if top == 0 && alt == nil { scrollback.append(line) }
            screen.insert(blank(), at: bottom)
        }
    }
    private func scrollDown(_ n: Int) {
        for _ in 0..<n { screen.remove(at: bottom); screen.insert(blank(), at: top) }
    }

    private func csi(_ final: Character) {
        let priv = params.hasPrefix("?")
        let nums = params.trimmingCharacters(in: CharacterSet(charactersIn: "?>= ")).split(separator: ";", omittingEmptySubsequences: false).map { max(0, min(9999, Int($0) ?? 0)) }
        func p(_ i: Int, _ d: Int = 1) -> Int { i < nums.count && nums[i] != 0 ? nums[i] : d }
        wrapPending = false
        switch final {
        case "A": y = max(top <= y ? top : 0, y - p(0))
        case "B", "e": y = min(y <= bottom ? bottom : rows - 1, y + p(0))
        case "C", "a": x = min(cols - 1, x + p(0))
        case "D": x = max(0, x - p(0))
        case "E": x = 0; y = min(rows - 1, y + p(0))
        case "F": x = 0; y = max(0, y - p(0))
        case "G", "`": x = min(cols - 1, p(0) - 1)
        case "d": y = min(rows - 1, p(0) - 1)
        case "H", "f": y = min(rows - 1, p(0) - 1); x = min(cols - 1, p(1) - 1)
        case "J":
            let mode = nums.first ?? 0
            if mode == 0 { erase(row: y, from: x, to: cols); for r in (y + 1)..<rows { erase(row: r, from: 0, to: cols) } }
            else if mode == 1 { for r in 0..<y { erase(row: r, from: 0, to: cols) }; erase(row: y, from: 0, to: x + 1) }
            else { for r in 0..<rows { erase(row: r, from: 0, to: cols) }; if mode == 3 { scrollback = []; updateHeight() } }
        case "K":
            let mode = nums.first ?? 0
            erase(row: y, from: mode == 0 ? x : 0, to: mode == 1 ? x + 1 : cols)
        case "X": erase(row: y, from: x, to: min(cols, x + p(0)))
        case "L": if y >= top && y <= bottom { for _ in 0..<min(p(0), rows) { screen.remove(at: bottom); screen.insert(blank(), at: y) } }
        case "M": if y >= top && y <= bottom { for _ in 0..<min(p(0), rows) { screen.remove(at: y); screen.insert(blank(), at: bottom) } }
        case "@": for _ in 0..<min(p(0), cols) { screen[y].insert(Cell(), at: x); screen[y].removeLast() }
        case "P": for _ in 0..<min(p(0), cols) { screen[y].remove(at: x); screen[y].append(Cell()) }
        case "S": scrollUp(min(p(0), rows))
        case "T": scrollDown(min(p(0), rows))
        case "r": top = max(0, p(0) - 1); bottom = min(rows - 1, p(1, rows) - 1); if top >= bottom { top = 0; bottom = rows - 1 }; x = 0; y = top
        case "s": saved = (x, y)
        case "u": (x, y) = saved
        case "m": sgr(nums.isEmpty ? [0] : nums)
        case "h", "l":
            guard priv else { break }
            let on = final == "h"
            for n in nums {
                switch n {
                case 25: cursorVisible = on
                case 1: appCursor = on
                case 1049, 1047, 47:
                    if on && alt == nil { savedMain = (x, y); alt = screen; screen = Array(repeating: Array(repeating: Cell(), count: cols), count: rows); x = 0; y = 0 }
                    else if !on, let main = alt { screen = main; alt = nil; (x, y) = savedMain }
                default: break
                }
            }
        case "n": if nums.first == 6 { onInput?("\u{1B}[\(y + 1);\(x + 1)R") }
        case "c": if !priv { onInput?("\u{1B}[?1;2c") }
        default: break
        }
    }

    private func erase(row: Int, from: Int, to: Int) {
        guard row >= 0 && row < rows else { return }
        for c in max(0, from)..<min(cols, max(from, to)) { screen[row][c] = Cell(fg: -1, bg: pen.bg) }
    }

    private func sgr(_ n: [Int]) {
        var i = 0
        while i < n.count {
            let v = n[i]
            switch v {
            case 0: pen = Cell()
            case 1: pen.bold = true
            case 22: pen.bold = false
            case 4: pen.underline = true
            case 24: pen.underline = false
            case 7: pen.inverse = true
            case 27: pen.inverse = false
            case 30...37: pen.fg = v - 30
            case 39: pen.fg = -1
            case 40...47: pen.bg = v - 40
            case 49: pen.bg = -1
            case 90...97: pen.fg = v - 90 + 8
            case 100...107: pen.bg = v - 100 + 8
            case 38, 48:
                var color = -1
                if i + 2 < n.count && n[i + 1] == 5 { color = n[i + 2]; i += 2 }
                else if i + 4 < n.count && n[i + 1] == 2 { color = 0x1000000 | (n[i + 2] << 16) | (n[i + 3] << 8) | n[i + 4]; i += 4 }
                if v == 38 { pen.fg = color } else { pen.bg = color }
            default: break
            }
            i += 1
        }
    }

    // -- drawing ----------------------------------------------------------------

    private static let base16: [Int] = [0x1E1E1E, 0xCD3131, 0x0DBC79, 0xE5E510, 0x2472C8, 0xBC3FBC, 0x11A8CD, 0xE5E5E5,
                                        0x666666, 0xF14C4C, 0x23D18B, 0xF5F543, 0x3B8EEA, 0xD670D6, 0x29B8DB, 0xFFFFFF]
    private func color(_ c: Int, fallback: NSColor) -> NSColor {
        if c < 0 { return fallback }
        var rgb: Int
        if c >= 0x1000000 { rgb = c & 0xFFFFFF }
        else if c < 16 { rgb = TerminalView.base16[c] }
        else if c < 232 { let i = c - 16; let s = [0, 95, 135, 175, 215, 255]; rgb = (s[i / 36] << 16) | (s[(i / 6) % 6] << 8) | s[i % 6] }
        else { let g = 8 + (c - 232) * 10; rgb = (g << 16) | (g << 8) | g }
        return Theme.rgb(rgb)
    }

    override func draw(_ dirtyRect: NSRect) {
        let bg = Theme.color(Theme.rgb(0xFBFCFD), Theme.rgb(0x101318))
        let fg = Theme.ink
        bg.setFill()
        dirtyRect.fill()
        let all = scrollback + screen
        let first = max(0, Int((dirtyRect.minY - 4) / lh)), last = min(all.count - 1, Int((dirtyRect.maxY - 4) / lh) + 1)
        guard first <= last else { return }
        for r in first...last {
            let row = all[r], py = 4 + CGFloat(r) * lh
            var c = 0
            while c < row.count {
                let cell = row[c]
                var end = c + 1
                while end < row.count, row[end].fg == cell.fg, row[end].bg == cell.bg, row[end].bold == cell.bold, row[end].inverse == cell.inverse, row[end].underline == cell.underline { end += 1 }
                var f = color(cell.fg, fallback: fg), b = color(cell.bg, fallback: .clear)
                if cell.inverse { (f, b) = (b == .clear ? bg : b, f) }
                let rect = NSRect(x: 6 + CGFloat(c) * cw, y: py, width: CGFloat(end - c) * cw, height: lh)
                if b != .clear { b.setFill(); rect.fill() }
                let s = String(row[c..<end].map { $0.ch })
                if s.contains(where: { $0 != " " }) {
                    var attrs: [NSAttributedString.Key: Any] = [.font: cell.bold ? bold : font, .foregroundColor: f]
                    if cell.underline { attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue }
                    // Draw per cell so every glyph keeps the grid.
                    for (k, ch) in s.enumerated() where ch != " " {
                        (String(ch) as NSString).draw(at: NSPoint(x: rect.minX + CGFloat(k) * cw, y: py), withAttributes: attrs)
                    }
                }
                c = end
            }
        }
        if cursorVisible && writable {
            let cy = 4 + CGFloat(scrollback.count + y) * lh
            let rect = NSRect(x: 6 + CGFloat(x) * cw, y: cy, width: cw, height: lh)
            (window?.firstResponder === self ? fg.withAlphaComponent(0.55) : fg.withAlphaComponent(0.25)).setFill()
            rect.fill()
        }
    }

    // -- input ------------------------------------------------------------------

    override func becomeFirstResponder() -> Bool { needsDisplay = true; return true }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return true }
    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(self) }

    override func keyDown(with event: NSEvent) {
        guard writable else { return }
        let k = event.keyCode
        let arrows: [UInt16: String] = [126: "A", 125: "B", 124: "C", 123: "D"]
        if let a = arrows[k] { onInput?((appCursor ? "\u{1B}O" : "\u{1B}[") + a); return }
        let special: [UInt16: String] = [36: "\r", 76: "\r", 48: "\t", 51: "\u{7F}", 53: "\u{1B}", 117: "\u{1B}[3~",
                                         115: "\u{1B}[H", 119: "\u{1B}[F", 116: "\u{1B}[5~", 121: "\u{1B}[6~"]
        if let s = special[k] { onInput?(event.modifierFlags.contains(.shift) && k == 48 ? "\u{1B}[Z" : s); return }
        if event.modifierFlags.contains(.command) { super.keyDown(with: event); return }
        if event.modifierFlags.contains(.control), let c = event.charactersIgnoringModifiers?.lowercased().unicodeScalars.first,
           c.value >= 0x61 && c.value <= 0x7A {
            onInput?(String(UnicodeScalar(c.value - 0x60)!)); return
        }
        if let s = event.characters, !s.isEmpty {
            onInput?(event.modifierFlags.contains(.option) && !s.unicodeScalars.contains { $0.value > 127 } ? "\u{1B}" + s : s)
        }
    }

    @objc func paste(_ sender: Any?) {
        if let s = NSPasteboard.general.string(forType: .string) { onInput?(s.replacingOccurrences(of: "\n", with: "\r")) }
    }
    @objc func copy(_ sender: Any?) {
        let text = (scrollback + screen).map { String($0.map { $0.ch }).replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression) }
            .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// Tells the terminal its visible size whenever the scroll view lays out.
final class TermScroll: NSScrollView {
    var onTile: (() -> Void)?
    override func tile() { super.tile(); onTile?() }
}
