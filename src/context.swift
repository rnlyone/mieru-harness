// The context meter under the message box, and the popover it opens: how full the
// model's context window is and what fills it (messages, system prompt, tools, skills,
// memory), the buffer kept for compaction, and Compact Now.

import AppKit

/// A small ring with the used share beside it.
final class ContextMeter: NSButton {
    var fraction: Double = 0 { didSet { needsDisplay = true; invalidateIntrinsicContentSize() } }
    var known = false { didSet { needsDisplay = true; invalidateIntrinsicContentSize() } }
    private lazy var states = HoverStates(self)

    override init(frame: NSRect) {
        super.init(frame: frame)
        isBordered = false
        title = ""
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityLabel("Context window")
        states.tip = "Context window: what the model sees"
        states.radius = 8
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    var toolTipText: String { get { states.tip ?? "" } set { states.tip = newValue } }
    private var text: String { known ? "\(Int((fraction * 100).rounded()))%" : "Context" }
    private var textAttrs: [NSAttributedString.Key: Any] {
        [.font: NSFont.systemFont(ofSize: 11.5, weight: .medium), .foregroundColor: Theme.inkSoft]
    }
    override var intrinsicContentSize: NSSize {
        NSSize(width: 12 + 6 + ceil((text as NSString).size(withAttributes: textAttrs).width) + 12, height: 22)
    }
    override func updateTrackingAreas() { super.updateTrackingAreas(); states.update() }
    override func mouseEntered(with e: NSEvent) { states.entered() }
    override func mouseExited(with e: NSEvent) { states.exited() }
    override func mouseDown(with e: NSEvent) { HoverTip.shared.hide(); states.down = true; super.mouseDown(with: e); states.down = false }

    override func draw(_ dirtyRect: NSRect) {
        let ring = NSRect(x: 6, y: (bounds.height - 12) / 2, width: 12, height: 12)
        let track = NSBezierPath(ovalIn: ring.insetBy(dx: 1, dy: 1))
        track.lineWidth = 2
        Theme.inkSoft.withAlphaComponent(0.25).setStroke()
        track.stroke()
        if known && fraction > 0 {
            let arc = NSBezierPath()
            let c = NSPoint(x: ring.midX, y: ring.midY)
            arc.appendArc(withCenter: c, radius: 5, startAngle: 90, endAngle: 90 - CGFloat(min(1, fraction)) * 360, clockwise: true)
            arc.lineWidth = 2
            arc.lineCapStyle = .round
            (fraction > 0.85 ? NSColor.systemOrange : Theme.ink.withAlphaComponent(0.8)).setStroke()
            arc.stroke()
        }
        (text as NSString).draw(at: NSPoint(x: ring.maxX + 6, y: (bounds.height - 14) / 2), withAttributes: textAttrs)
    }
}

/// The popover's content, rebuilt from the session's latest numbers.
final class ContextPopoverView: NSView {
    var onCompact: (() -> Void)?
    private let stack = vstack([], spacing: 8)

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 340, height: 200))
        pin(stack, in: self, NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16))
        stack.widthAnchor.constraint(equalToConstant: 308).isActive = true
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    /// Colours for the parts, in the order they fill the bar.
    static let parts: [(key: String, label: String, color: NSColor)] = [
        ("messages", "Messages", .systemBlue),
        ("mcpTools", "MCP tools", .systemOrange),
        ("tools", "System tools", .systemTeal),
        ("systemPrompt", "System prompt", .systemYellow),
        ("skills", "Skills", .systemPurple),
        ("memory", "Memory files", .systemPink),
    ]

    /// `b`: the breakdown (contextBreakdown); `pressure`: window and used tokens when no
    /// breakdown has arrived yet; `usage`: the session's token totals.
    func show(breakdown b: J?, pressure: J?, usage: J?, running: Bool) {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let title = makeLabel("Context", size: 13, weight: .semibold)
        stack.addArrangedSubview(title)

        let limit = b?.num("limit") ?? pressure?.num("contextWindow") ?? 0
        let used = b?.num("used") ?? pressure?.num("pressureTokens") ?? 0
        guard limit > 0 else {
            addFull(wrapping("Send a message to see what fills the model's context window."), to: stack)
            return
        }
        let pct = used / limit
        let head = hstack([makeLabel("\(percent(pct)) used", size: 12.5, weight: .medium), NSView(),
                           makeLabel("\(formatTokens(used)) / \(formatTokens(limit))", size: 12, color: Theme.inkSoft)], spacing: 6)
        addFull(head, to: stack)

        var segments: [(Double, NSColor)] = []
        var rows: [NSView] = []
        var counted = 0.0
        for p in ContextPopoverView.parts {
            guard let n = b?.num(p.key), n > 0 else { continue }
            counted += n
            segments.append((n / limit, p.color))
            rows.append(row(p.color, p.label, n, limit))
        }
        if b == nil || counted == 0 { segments = [(pct, Theme.ink.withAlphaComponent(0.7))] }
        let buffer = b?.num("compactBuffer") ?? 0
        if buffer > 0 { segments.append((buffer / limit, Theme.inkSoft.withAlphaComponent(0.45))) }
        let bar = SegmentBar(segments)
        addFull(bar, to: stack)
        bar.heightAnchor.constraint(equalToConstant: 6).isActive = true

        if rows.isEmpty {
            addFull(wrapping(running ? "The breakdown comes when the current step finishes." : "Working out the breakdown…"), to: stack)
        } else {
            rows.forEach { addFull($0, to: stack) }
        }
        stack.addArrangedSubview(spacer(2))
        if buffer > 0 { addFull(row(Theme.inkSoft.withAlphaComponent(0.45), "Auto-compact buffer", buffer, limit), to: stack) }
        addFull(row(Theme.hairline, "Free space", max(0, limit - used - buffer), limit), to: stack)
        addFull(wrapping("When the window fills up, Mieru summarizes older messages to make room. Compact Now does it at once."), to: stack)

        var counts: [NSView] = []
        if let n = b?.int("skillCount"), n > 0 { counts.append(countRow("Skills", "\(n)")) }
        if let s = b?.strs("mcpServers"), !s.isEmpty { counts.append(countRow("MCP servers", s.joined(separator: ", "))) }
        if let n = b?.int("subagents"), n > 0 { counts.append(countRow("Subagents", "\(n)")) }
        if let u = usage {
            let input = (u.num("uncachedInputTokens") ?? 0) + (u.num("cacheReadTokens") ?? 0) + (u.num("cacheWriteTokens") ?? 0)
            counts.append(countRow("Session tokens", formatTokens(input + (u.num("outputTokens") ?? 0))))
            if input > 0 { counts.append(countRow("Cache hit", "\(Int(100 * (u.num("cacheReadTokens") ?? 0) / input))%")) }
        }
        if !counts.isEmpty {
            let rule = NSBox(); rule.boxType = .separator
            addFull(rule, to: stack)
            counts.forEach { addFull($0, to: stack) }
        }
        let compact = pushButton("Compact Now") { [weak self] in self?.onCompact?() }
        compact.controlSize = .small
        compact.isEnabled = !running
        compact.toolTip = running ? "Available when the current step finishes" : "Summarize older messages now"
        stack.addArrangedSubview(compact)
    }

    private func percent(_ f: Double) -> String { f < 0.001 && f > 0 ? "<0.1%" : String(format: f < 0.1 ? "%.1f%%" : "%.0f%%", f * 100) }

    private func row(_ color: NSColor, _ label: String, _ n: Double, _ limit: Double) -> NSView {
        let dot = FillView(color, radius: 2)
        dot.widthAnchor.constraint(equalToConstant: 9).isActive = true
        dot.heightAnchor.constraint(equalToConstant: 9).isActive = true
        let tokens = makeLabel(formatTokens(n), size: 12, color: Theme.inkSoft)
        tokens.alignment = .right
        tokens.widthAnchor.constraint(equalToConstant: 64).isActive = true
        let share = makeLabel(percent(n / limit), size: 12, color: Theme.inkSoft)
        share.alignment = .right
        share.widthAnchor.constraint(equalToConstant: 48).isActive = true
        return hstack([dot, makeLabel(label, size: 12.5), NSView(), tokens, share], spacing: 8)
    }

    private func countRow(_ label: String, _ value: String) -> NSView {
        let v = makeLabel(value, size: 12, color: Theme.inkSoft)
        v.alignment = .right
        return hstack([makeLabel(label, size: 12.5), NSView(), v], spacing: 8)
    }

    private func wrapping(_ s: String) -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: s)
        l.font = .systemFont(ofSize: 11.5)
        l.textColor = Theme.inkSoft
        l.preferredMaxLayoutWidth = 308
        return l
    }

    private func spacer(_ h: CGFloat) -> NSView {
        let v = NSView()
        v.translatesAutoresizingMaskIntoConstraints = false
        v.heightAnchor.constraint(equalToConstant: h).isActive = true
        return v
    }
}

/// A rounded track filled left to right by coloured shares.
final class SegmentBar: NSView {
    private let segments: [(Double, NSColor)]
    init(_ segments: [(Double, NSColor)]) {
        self.segments = segments
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override func draw(_ dirtyRect: NSRect) {
        let track = NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2)
        Theme.hairline.setFill()
        track.fill()
        NSGraphicsContext.saveGraphicsState()
        track.addClip()
        var x: CGFloat = 0
        for (share, color) in segments {
            let w = max(share > 0 ? 2 : 0, CGFloat(share) * bounds.width)
            color.setFill()
            NSRect(x: x, y: 0, width: w, height: bounds.height).fill()
            x += w + (w > 0 ? 1 : 0)
        }
        NSGraphicsContext.restoreGraphicsState()
    }
}
