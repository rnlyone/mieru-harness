import AppKit

// ---------------------------------------------------------------------------
// The glass look: porcelain and ink, like the app icon, over a soft sea tint.
// Built on NSVisualEffectView, so macOS does the blur. Every colour adapts to
// light and dark, and Reduce Transparency turns the glass into solid panels.
// ---------------------------------------------------------------------------

enum Theme {
    static func color(_ light: NSColor, _ dark: NSColor) -> NSColor {
        NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light }
    }
    static func rgb(_ hex: Int, _ a: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: a)
    }
    static let ink = color(rgb(0x14181F), rgb(0xF1F4F8))
    static let inkSoft = color(rgb(0x14181F, 0.72), rgb(0xF1F4F8, 0.72))
    static let onInk = color(.white, rgb(0x14181F))
    static let fill = color(rgb(0xFFFFFF, 0.42), rgb(0xFFFFFF, 0.08))
    static let fillStrong = color(rgb(0xFFFFFF, 0.72), rgb(0xFFFFFF, 0.15))
    static let hairline = color(rgb(0x14181F, 0.10), rgb(0xFFFFFF, 0.12))
    static let scrim = color(rgb(0xF6F8FB, 0.62), rgb(0x0E1218, 0.58))
    static let solid = color(rgb(0xF4F6F9), rgb(0x171B22))
    static let rimLit = color(rgb(0xFFFFFF, 0.95), rgb(0xFFFFFF, 0.42))
    static let rimDim = color(rgb(0xFFFFFF, 0.25), rgb(0xFFFFFF, 0.06))
    static let sea = [color(rgb(0x6FA8DC, 0.55), rgb(0x2B6CB0, 0.50)),
                      color(rgb(0x8FD3D1, 0.45), rgb(0x1F7A8C, 0.42)),
                      color(rgb(0xB9C4E8, 0.50), rgb(0x4A5A9A, 0.38))]
    // The left sidebar is solid, like Finder's: no glass.
    static let sidebar = color(rgb(0xF4F5F7), rgb(0x2B2F30))
    static let sidebarRim = color(rgb(0x14181F, 0.10), rgb(0xFFFFFF, 0.07))
    static let rowSelected = color(rgb(0x14181F, 0.10), rgb(0xFFFFFF, 0.11))
    /// The chosen part of a PillSwitch, on its track.
    static let pill = color(.white, rgb(0xFFFFFF, 0.20))
    static let rowHover = color(rgb(0x14181F, 0.06), rgb(0xFFFFFF, 0.07))
    /// The user's messages and their attachments, as in Claude: a soft grey, not the ink.
    static let bubble = color(rgb(0x14181F, 0.07), rgb(0xFFFFFF, 0.10))
    /// Tab strips: the recessed track and the raised selected tab, as in Terminal.
    static let tabTrack = color(rgb(0x14181F, 0.06), rgb(0x000000, 0.22))
    static let tabSelected = color(rgb(0xFFFFFF, 0.92), rgb(0xFFFFFF, 0.14))
    static var reduceTransparency: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency }

    /// Settings ▸ Appearance ▸ Style. Minimal keeps the layout and draws it flat: no blur,
    /// gradients, shadows or looping animations. MIERU_STYLE overrides it (checks, benchmarks).
    static var minimal = (ProcessInfo.processInfo.environment["MIERU_STYLE"] ?? UserDefaults.standard.string(forKey: "uiStyle")) == "minimal"
    static var flat: Bool { minimal || reduceTransparency }
    static let panel = color(rgb(0xFFFFFF), rgb(0x1D222B))
    static let styleChanged = Notification.Name("app.dsh.native.style")
}

/// A view whose layer colours follow light/dark and the transparency setting.
class AdaptiveView: NSView {
    private var token: NSObjectProtocol?
    private var styleToken: NSObjectProtocol?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        token = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.refresh() }
        styleToken = NotificationCenter.default.addObserver(forName: Theme.styleChanged, object: nil, queue: .main) { [weak self] _ in self?.refresh() }
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    deinit {
        token.map(NSWorkspace.shared.notificationCenter.removeObserver)
        styleToken.map(NotificationCenter.default.removeObserver)
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refresh() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); refresh() }

    final func refresh() {
        // NSColor.cgColor resolves against the current appearance.
        let saved = NSAppearance.current
        NSAppearance.current = effectiveAppearance
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyColors()
        CATransaction.commit()
        NSAppearance.current = saved
    }
    func applyColors() {}
}

/// The window's backdrop: the blurred desktop, with three soft pools of colour so
/// that the panels in front have something to frost.
final class SeaBackdrop: AdaptiveView {
    /// Files dropped anywhere in the window that no other view takes.
    var onDropFiles: (([URL]) -> Void)? { didSet { registerForDraggedTypes(onDropFiles == nil ? [] : [.fileURL]) } }
    private lazy var dropRing: NSView = {
        let v = NSView()
        v.wantsLayer = true
        v.layer?.borderWidth = 2
        v.layer?.cornerRadius = 14
        v.layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.8).cgColor
        v.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.06).cgColor
        v.isHidden = true
        return v
    }()
    private func droppedFiles(_ s: NSDraggingInfo) -> [URL] {
        (s.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }
    private func showRing(_ on: Bool) {
        if dropRing.superview == nil { addSubview(dropRing) }
        dropRing.frame = bounds.insetBy(dx: 6, dy: 6)
        dropRing.isHidden = !on
    }
    override func draggingEntered(_ s: NSDraggingInfo) -> NSDragOperation {
        guard onDropFiles != nil, !droppedFiles(s).isEmpty else { return [] }
        showRing(true)
        return .copy
    }
    override func draggingUpdated(_ s: NSDraggingInfo) -> NSDragOperation { onDropFiles != nil && !droppedFiles(s).isEmpty ? .copy : [] }
    override func draggingExited(_ s: NSDraggingInfo?) { showRing(false) }
    override func draggingEnded(_ s: NSDraggingInfo) { showRing(false) }
    override func performDragOperation(_ s: NSDraggingInfo) -> Bool {
        showRing(false)
        let urls = droppedFiles(s)
        guard !urls.isEmpty, let f = onDropFiles else { return false }
        f(urls)
        return true
    }
    private var glass: [NSView] = []   // blur and tint
    private let pools = (0..<3).map { _ in CAGradientLayer() }

    private func addGlass() {
        let blur = NSVisualEffectView(), tint = NSView()
        blur.material = .underWindowBackground
        blur.blendingMode = .behindWindow
        blur.state = .followsWindowActiveState
        tint.wantsLayer = true
        // Under everything else in the window: the tint first, then the blur below it.
        for v in [tint, blur] { v.frame = bounds; v.autoresizingMask = [.width, .height]; addSubview(v, positioned: .below, relativeTo: nil) }
        for p in pools {
            p.type = .radial
            p.startPoint = CGPoint(x: 0.5, y: 0.5)
            p.endPoint = CGPoint(x: 1, y: 1)
            tint.layer?.addSublayer(p)
        }
        glass = [blur, tint]
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let w = bounds.width, h = bounds.height
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pools[0].frame = CGRect(x: -w * 0.25, y: h * 0.25, width: w * 0.9, height: h * 1.1)
        pools[1].frame = CGRect(x: w * 0.45, y: -h * 0.45, width: w * 0.85, height: h * 1.1)
        pools[2].frame = CGRect(x: w * 0.55, y: h * 0.45, width: w * 0.7, height: h * 0.9)
        CATransaction.commit()
    }
    override func applyColors() {
        layer?.backgroundColor = Theme.flat ? Theme.solid.cgColor : nil
        if Theme.flat {
            glass.forEach { $0.removeFromSuperview() }
            glass = []
            return
        }
        if glass.isEmpty { addGlass() }
        for (p, c) in zip(pools, Theme.sea) { p.colors = [c.cgColor, c.withAlphaComponent(0).cgColor] }
    }
}

/// One pane of glass: frost, translucent fill, a rim lit from the top left, and a soft shadow.
final class GlassPanel: AdaptiveView {
    let content = NSView()
    private var frost: NSVisualEffectView?
    private let fillView = NSView()
    private let rim = CAGradientLayer()
    private let rimMask = CAShapeLayer()
    private var radius: CGFloat
    private let cardRadius: CGFloat
    /// No card: the panel's content sits straight on the window, set apart by a divider
    /// line drawn by its owner (Settings ▸ General ▸ Side panel).
    var plain = false { didSet { radius = plain ? 0 : cardRadius; for v in [frost, fillView, content] { v?.layer?.cornerRadius = radius }; needsLayout = true; refresh() } }

    init(radius: CGFloat) {
        self.radius = radius
        self.cardRadius = radius
        super.init(frame: .zero)
        fillView.wantsLayer = true
        content.wantsLayer = true
        for v in [fillView, content] {
            v.autoresizingMask = [.width, .height]
            v.layer?.cornerRadius = radius
            v.layer?.masksToBounds = true
            addSubview(v)
        }
        rim.startPoint = CGPoint(x: 0, y: 1)
        rim.endPoint = CGPoint(x: 1, y: 0)
        rimMask.fillColor = nil
        rimMask.strokeColor = .black
        rimMask.lineWidth = 1
        rim.mask = rimMask
        layer?.masksToBounds = false
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func layout() {
        super.layout()
        for v in [frost, fillView, content] { v?.frame = bounds }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rim.zPosition = 10
        rim.frame = bounds
        rimMask.path = CGPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), cornerWidth: radius, cornerHeight: radius, transform: nil)
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
        CATransaction.commit()
    }
    private func addFrost() {
        let f = NSVisualEffectView(frame: bounds)
        f.material = .popover
        f.blendingMode = .withinWindow
        f.state = .active
        f.wantsLayer = true
        f.autoresizingMask = [.width, .height]
        f.layer?.cornerRadius = radius
        f.layer?.masksToBounds = true
        addSubview(f, positioned: .below, relativeTo: fillView)
        frost = f
    }
    override func applyColors() {
        let flat = Theme.flat || plain
        if flat { frost?.removeFromSuperview(); frost = nil; rim.removeFromSuperlayer() }
        else {
            if frost == nil { addFrost() }
            if rim.superlayer == nil { layer?.addSublayer(rim) }
        }
        fillView.isHidden = plain
        layer?.shadowOpacity = flat ? 0 : 0.16
        guard !plain else { return }
        fillView.layer?.backgroundColor = (Theme.minimal ? Theme.panel : Theme.flat ? Theme.solid : Theme.fill).cgColor
        fillView.layer?.borderWidth = flat ? 1 : 0
        fillView.layer?.borderColor = Theme.hairline.cgColor
        guard !flat else { return }
        rim.colors = [Theme.rimLit.cgColor, Theme.rimDim.cgColor, Theme.rimLit.withAlphaComponent(0.35).cgColor]
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowRadius = 18
        layer?.shadowOffset = CGSize(width: 0, height: -6)
    }
}

/// A flat rounded fill, for bubbles and cards. No blur of its own: nested frost is slow.
final class FillView: AdaptiveView {
    var fill: NSColor { didSet { refresh() } }
    private let border: NSColor?
    init(_ fill: NSColor, radius: CGFloat, border: NSColor? = nil) {
        self.fill = fill
        self.border = border
        super.init(frame: .zero)
        layer?.cornerRadius = radius
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override func applyColors() {
        layer?.backgroundColor = fill.cgColor
        layer?.borderColor = border?.cgColor
        layer?.borderWidth = border == nil ? 0 : 1
    }
}

/// Round ink button with a symbol (send, stop).
final class InkButton: NSButton {
    override init(frame: NSRect) {
        super.init(frame: frame)
        isBordered = false
        imagePosition = .imageOnly
        wantsLayer = true
        layer?.cornerRadius = 16
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override var isEnabled: Bool { didSet { needsDisplay = true } }
    override var wantsUpdateLayer: Bool { false }
    override func draw(_ dirtyRect: NSRect) {
        Theme.ink.withAlphaComponent(isEnabled ? (isHighlighted ? 0.75 : 1) : 0.28).setFill()
        NSBezierPath(ovalIn: circle).fill()
        guard let image = image else { return }
        let size = image.size
        let r = NSRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2, width: size.width, height: size.height)
        let tinted = NSImage(size: size, flipped: false) { rect in
            image.draw(in: rect)
            Theme.onInk.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        tinted.draw(in: r, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
    private var circle: NSRect {
        let d = min(bounds.width, bounds.height)
        return NSRect(x: bounds.midX - d / 2, y: bounds.midY - d / 2, width: d, height: d)
    }
    override func drawFocusRingMask() { NSBezierPath(ovalIn: circle).fill() }
    override var focusRingMaskBounds: NSRect { bounds }
}

private let symbolCacheLock = NSLock()
private var symbolCache: [String: NSImage] = [:]

func symbol(_ name: String, _ label: String, size: CGFloat = 13, weight: NSFont.Weight = .medium) -> NSImage {
    if #available(macOS 11.0, *), !SymbolFallback.forced {
        let key = "\(name)|\(size)|\(weight.rawValue)|\(label)"
        symbolCacheLock.lock()
        if let cached = symbolCache[key] {
            symbolCacheLock.unlock()
            return cached
        }
        symbolCacheLock.unlock()
        let image = NSImage(systemSymbolName: name, accessibilityDescription: label) ?? NSImage()
        let configured = image.withSymbolConfiguration(.init(pointSize: size, weight: weight)) ?? image
        symbolCacheLock.lock()
        symbolCache[key] = configured
        symbolCacheLock.unlock()
        return configured
    }
    return SymbolFallback.image(name, label: label, size: size)
}

/// macOS 10.15 has no SF Symbols: the build exports each symbol the app uses as a template
/// image into Resources/symbols (tools/export-symbols.swift), drawn here at the size asked for.
enum SymbolFallback {
    /// MIERU_SYMBOL_FALLBACK=1 uses the exported images on a newer macOS too (to check them).
    static let forced = ProcessInfo.processInfo.environment["MIERU_SYMBOL_FALLBACK"] != nil
    private static var cache: [String: NSImage] = [:]
    static func image(_ name: String, label: String, size: CGFloat) -> NSImage {
        let base: NSImage
        if let c = cache[name] { base = c }
        else if let p = Bundle.main.path(forResource: name, ofType: "png", inDirectory: "symbols"), let img = NSImage(contentsOfFile: p) {
            img.isTemplate = true
            cache[name] = img
            base = img
        } else { return NSImage(size: NSSize(width: size, height: size)) }
        // Exported at 32 points, three pixels to a point; scaled to the point size asked.
        let px = base.representations.first.map { NSSize(width: $0.pixelsWide, height: $0.pixelsHigh) } ?? base.size
        let scale = size / 32 / 3
        let out = base.copy() as! NSImage
        out.size = NSSize(width: (px.width * scale).rounded(), height: (px.height * scale).rounded())
        out.isTemplate = true
        out.accessibilityDescription = label
        return out
    }
}

// ---------------------------------------------------------------------------
// Markdown, only what chat replies use: fences, headings, lists, bold, code.
// ---------------------------------------------------------------------------

enum Markdown {
    enum Block: Equatable { case text(NSAttributedString), code(String, String), table([[NSAttributedString]]) }

    static func blocks(_ source: String) -> [Block] {
        var out: [Block] = [], lines: [String] = [], inCode = false, lang = ""
        func flush() {
            let joined = lines.joined(separator: "\n")
            lines = []
            if inCode { out.append(.code(joined, lang)); return }
            let t = joined.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { out.append(.text(prose(t))) }
        }
        let all = source.components(separatedBy: "\n")
        var i = 0
        while i < all.count {
            let line = all[i]
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("```") {
                flush()
                if !inCode { lang = String(t.dropFirst(3)) }
                inCode.toggle()
            } else if !inCode, t.hasPrefix("|"), i + 1 < all.count, isRule(all[i + 1]) {
                // A pipe table: header, rule, then rows while lines keep starting with a pipe.
                flush()
                var rows = [cells(t)]
                i += 2
                while i < all.count, all[i].trimmingCharacters(in: .whitespaces).hasPrefix("|") {
                    rows.append(cells(all[i].trimmingCharacters(in: .whitespaces)))
                    i += 1
                }
                let width = rows.map { $0.count }.max() ?? 0
                out.append(.table(rows.enumerated().map { n, r in
                    (r + Array(repeating: "", count: width - r.count)).map { inline($0, size: 13, weight: n == 0 ? .semibold : .regular) }
                }))
                continue
            } else { lines.append(line) }
            i += 1
        }
        flush()
        return out
    }

    /// `|---|:--:|` and friends.
    private static func isRule(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        return t.contains("-") && t.range(of: "^\\|?\\s*:?-+:?\\s*(\\|\\s*:?-+:?\\s*)*\\|?$", options: .regularExpression) != nil
    }

    private static func cells(_ line: String) -> [String] {
        var t = line
        if t.hasPrefix("|") { t.removeFirst() }
        if t.hasSuffix("|") { t.removeLast() }
        // An escaped pipe stays inside its cell.
        let parts = t.replacingOccurrences(of: "\\|", with: "\u{1}").components(separatedBy: "|")
        return parts.map { $0.replacingOccurrences(of: "\u{1}", with: "|").trimmingCharacters(in: .whitespaces) }
    }

    private static func prose(_ text: String) -> NSAttributedString {
        let out = NSMutableAttributedString()
        for (i, raw) in text.components(separatedBy: "\n").enumerated() {
            var line = raw, size: CGFloat = 14, weight = NSFont.Weight.regular
            let style = NSMutableParagraphStyle()
            style.lineSpacing = 3
            if let r = line.range(of: "^#{1,6} ", options: .regularExpression) {
                size = line.hasPrefix("# ") ? 19 : line.hasPrefix("## ") ? 17 : 15
                weight = .semibold
                line.removeSubrange(r)
            } else if let r = line.range(of: "^\\s*[0-9]+[.)] ", options: .regularExpression) {
                let marker = line[r].trimmingCharacters(in: .whitespaces)
                let depth = CGFloat(line[r].count - marker.count - 1) * 5
                line.replaceSubrange(r, with: marker + "\t")
                style.firstLineHeadIndent = depth
                style.headIndent = depth + 20
                style.tabStops = [NSTextTab(textAlignment: .left, location: depth + 20)]
            } else if let r = line.range(of: "^\\s*[-*] ", options: .regularExpression) {
                let depth = CGFloat(line[r].count - 2) * 5
                line.replaceSubrange(r, with: "•\t")
                style.firstLineHeadIndent = depth
                style.headIndent = depth + 16
                style.tabStops = [NSTextTab(textAlignment: .left, location: depth + 16)]
            }
            if i > 0 { out.append(NSAttributedString(string: "\n")) }
            let a = inline(line, size: size, weight: weight)
            a.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: a.length))
            out.append(a)
        }
        return out
    }

    private static let spans = try! NSRegularExpression(pattern: "`([^`]+)`|\\*\\*(.+?)\\*\\*|(?<![*\\w])\\*([^*\\s][^*]*?)\\*(?![*\\w])")

    static func inline(_ s: String, size: CGFloat, weight: NSFont.Weight) -> NSMutableAttributedString {
        let base: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: Theme.ink]
        let out = NSMutableAttributedString(), ns = s as NSString
        var at = 0
        for m in spans.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            out.append(NSAttributedString(string: ns.substring(with: NSRange(location: at, length: m.range.location - at)), attributes: base))
            var a = base
            let code = m.range(at: 1), bold = m.range(at: 2), italic = m.range(at: 3)
            if code.location != NSNotFound {
                a[.font] = NSFont.monospacedSystemFont(ofSize: size - 1, weight: weight)
                a[.backgroundColor] = Theme.fillStrong
                out.append(NSAttributedString(string: ns.substring(with: code), attributes: a))
            } else if italic.location != NSNotFound {
                let f = NSFont.systemFont(ofSize: size, weight: weight)
                a[.font] = NSFontManager.shared.convert(f, toHaveTrait: .italicFontMask)
                out.append(NSAttributedString(string: ns.substring(with: italic), attributes: a))
            } else {
                out.append(inline(ns.substring(with: bold), size: size, weight: .semibold))
            }
            at = m.range.location + m.range.length
        }
        out.append(NSAttributedString(string: ns.substring(from: at), attributes: base))
        return out
    }
}


/// A solid rounded panel (the left sidebar), drawn like Finder's sidebar.
final class SolidPanel: AdaptiveView {
    let content = NSView()
    private var radius: CGFloat
    /// A rounded card with a rim (Settings > Appearance > Sidebar > Card), or flush with one line.
    var card = false {
        didSet {
            radius = card ? 14 : 0
            layer?.cornerRadius = radius
            edgeRule.isHidden = card
            refresh()
        }
    }

    init(radius: CGFloat) {
        self.radius = radius
        super.init(frame: .zero)
        layer?.cornerRadius = radius
        layer?.borderWidth = 1
        layer?.masksToBounds = true
        if #available(macOS 10.15, *) { layer?.cornerCurve = .continuous }
        content.autoresizingMask = [.width, .height]
        addSubview(content)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    private let edgeRule = CALayer()
    override func layout() {
        super.layout()
        content.frame = bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        edgeRule.frame = NSRect(x: bounds.maxX - 1, y: 0, width: 1, height: bounds.height)
        CATransaction.commit()
    }
    override func applyColors() {
        layer?.backgroundColor = Theme.sidebar.cgColor
        // Flush with the window (radius 0): no card, so no rim to fit inside the window's
        // own rounded corners; one straight line sets it apart from the conversation.
        let flush = radius == 0
        layer?.borderWidth = flush ? 0 : 1
        layer?.borderColor = Theme.sidebarRim.cgColor
        if flush && edgeRule.superlayer == nil { layer?.addSublayer(edgeRule) }
        edgeRule.backgroundColor = Theme.hairline.cgColor
        edgeRule.zPosition = 10
    }
}

/// A one-point divider line in the hairline colour.
final class RuleView: AdaptiveView {
    override func applyColors() { layer?.backgroundColor = Theme.hairline.cgColor }
}
