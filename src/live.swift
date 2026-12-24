// What a running turn looks like in the chat: the Mieru mark drawing itself as the
// loader, a sheen across the step's title, and the time since the message was sent.
// Every animation keeps its phase from the clock, so a row rebuilt by a live update
// carries on where it was instead of starting over. Reduce Motion stills them.

import AppKit

// The Minimal style stops the loader and the sheen too; the running time still counts.
private var reduceMotion: Bool { Theme.minimal || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

/// The Mieru mark (arc, eye, dot) as shape layers, animated while something runs.
final class MieruLoader: NSView {
    private let arc = CAShapeLayer()
    private let eye = CAShapeLayer()
    private let dot = CAShapeLayer()
    private let period: CFTimeInterval = 1.6

    /// The mark's own drawing space, from assets/mieru-logo-white.svg (y grows downwards).
    private static let box = CGRect(x: 120, y: 150, width: 280, height: 220)

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        for l in [arc, eye, dot] { layer?.addSublayer(l) }
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 17).isActive = true
        heightAnchor.constraint(equalToConstant: 14).isActive = true
        setAccessibilityElement(true)
        setAccessibilityRole(.progressIndicator)
        setAccessibilityLabel("Working")
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let s = min(bounds.width / MieruLoader.box.width, bounds.height / MieruLoader.box.height)
        var t = CGAffineTransform(translationX: (bounds.width - MieruLoader.box.width * s) / 2, y: (bounds.height - MieruLoader.box.height * s) / 2)
            .scaledBy(x: s, y: s).translatedBy(x: -MieruLoader.box.minX, y: -MieruLoader.box.minY)
        // The arc: a quarter circle around (286, 199), from its left end down to its bottom.
        let a = CGMutablePath()
        a.addArc(center: CGPoint(x: 286, y: 199), radius: 127.5, startAngle: .pi, endAngle: .pi / 2, clockwise: true)
        arc.path = a.copy(using: &t)
        arc.lineWidth = 50 * s
        arc.lineCap = .round
        arc.fillColor = nil
        // The eye: a chord, then the long way round a circle of radius 60 back to its start.
        let e = CGMutablePath()
        e.move(to: CGPoint(x: 228.8, y: 173.3))
        e.addLine(to: CGPoint(x: 341.8, y: 205.7))
        let c = CGPoint(x: 282.0, y: 201.1)
        e.addArc(center: c, radius: 60, startAngle: atan2(205.7 - c.y, 341.8 - c.x), endAngle: atan2(173.3 - c.y, 228.8 - c.x) + 2 * .pi, clockwise: false)
        e.closeSubpath()
        eye.path = e.copy(using: &t)
        eye.lineWidth = 16 * s
        eye.lineJoin = .round
        let d = CGPath(ellipseIn: CGRect(x: 352 - 25.2, y: 288.5 - 25.2, width: 50.4, height: 50.4), transform: &t)
        dot.path = d
        for l in [arc, eye, dot] { l.frame = bounds }
        // Scale the dot about its own centre.
        let dc = CGPoint(x: 352, y: 288.5).applying(t)
        dot.bounds = bounds
        dot.anchorPoint = CGPoint(x: dc.x / max(bounds.width, 1), y: dc.y / max(bounds.height, 1))
        dot.position = dc
        applyColors()
        CATransaction.commit()
        animate()
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); applyColors() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); animate() }

    private func applyColors() {
        let saved = NSAppearance.current
        NSAppearance.current = effectiveAppearance
        let ink = Theme.ink.cgColor
        arc.strokeColor = ink
        eye.fillColor = ink
        eye.strokeColor = ink
        dot.fillColor = ink
        NSAppearance.current = saved
    }

    /// Set once and left alone: added again at every layout, the loop stuttered.
    private func animate() {
        guard window != nil, !reduceMotion else { return [arc, eye, dot].forEach { $0.removeAllAnimations() } }
        guard arc.animation(forKey: "loop") == nil else { return }
        // Each ends as it begins, so the loop has no seam, and eases between its values.
        func loop(_ l: CALayer, _ parts: [(path: String, values: [Double], times: [NSNumber])]) {
            let g = CAAnimationGroup()
            g.animations = parts.map { p in
                let a = CAKeyframeAnimation(keyPath: p.path)
                a.values = p.values
                a.keyTimes = p.times
                a.timingFunctions = p.values.dropFirst().map { _ in CAMediaTimingFunction(name: .easeInEaseOut) }
                a.duration = period
                return a
            }
            l.add(clocked(g, period), forKey: "loop")
        }
        // The arc draws itself in, then lets go from its start, and is out of sight as it starts over.
        loop(arc, [("strokeEnd", [0, 1, 1], [0, 0.45, 1]), ("strokeStart", [0, 0, 1], [0, 0.55, 1]), ("opacity", [0, 1, 1, 0], [0, 0.08, 0.92, 1])])
        // The eye breathes, the dot answers half a beat later.
        loop(eye, [("opacity", [1, 0.55, 1], [0, 0.5, 1])])
        loop(dot, [("transform.scale", [1, 1, 1.45, 1, 1], [0, 0.4, 0.6, 0.8, 1])])
    }
}

/// An endless loop in step with the clock, whenever it is added.
private func clocked(_ a: CAAnimation, _ period: CFTimeInterval) -> CAAnimation {
    a.duration = period
    a.repeatCount = .infinity
    a.beginTime = (CACurrentMediaTime() / period).rounded(.down) * period
    a.isRemovedOnCompletion = false
    return a
}

/// A row header for a group of steps: loader, title (with a sheen while live), the
/// time running, and a chevron. The whole header is one button.
final class StepHeader: NSView {
    private let title: NSTextField
    private let elapsed = makeLabel("", size: 12, color: Theme.inkSoft)
    private let chevron: NSImageView
    private let sheen = CAGradientLayer()
    private let live: Bool
    private let since: Date?
    private var timer: Timer?
    private let action: () -> Void
    /// The pictures take their own clicks: each opens its preview.
    private weak var thumbStrip: NSView?
    private static let sheenPeriod: CFTimeInterval = 2.0

    init(title text: String, expanded: Bool, live: Bool, since: Date?, thumbs: [NSImage] = [], onThumb: ((Int) -> Void)? = nil, action: @escaping () -> Void) {
        self.live = live
        self.since = since
        self.action = action
        title = makeLabel(text, size: 12.5, weight: .medium, color: live ? Theme.ink : Theme.inkSoft)
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        chevron = NSImageView(image: symbol(expanded ? "chevron.down" : "chevron.right", expanded ? "Collapse" : "Expand", size: 9, weight: .semibold))
        chevron.contentTintColor = Theme.inkSoft
        super.init(frame: .zero)
        elapsed.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        elapsed.setContentCompressionResistancePriority(.required, for: .horizontal)
        var parts: [NSView] = [title]
        if live {
            parts.insert(MieruLoader(), at: 0)
            parts.append(elapsed)
        }
        parts.append(chevron)
        // Pictures the steps made, small, after the chevron (as Claude shows them).
        if !thumbs.isEmpty {
            let strip = hstack([], spacing: 4)
            thumbStrip = strip
            for (i, img) in thumbs.enumerated() {
                let b = ClosureButton(title: "") { onThumb?(i) }
                b.isBordered = false
                b.image = img
                b.imageScaling = .scaleProportionallyUpOrDown
                b.imagePosition = .imageOnly
                b.wantsLayer = true
                b.layer?.cornerRadius = 4
                b.layer?.masksToBounds = true
                b.layer?.borderWidth = 1
                b.layer?.borderColor = Theme.hairline.cgColor
                b.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.25).cgColor
                b.toolTip = "Open picture"
                b.translatesAutoresizingMaskIntoConstraints = false
                b.widthAnchor.constraint(equalToConstant: 36).isActive = true
                b.heightAnchor.constraint(equalToConstant: 22).isActive = true
                strip.addArrangedSubview(b)
            }
            parts.append(strip)
        }
        let row = hstack(parts, spacing: 7)
        row.alignment = .centerY
        if live { row.setCustomSpacing(5, after: elapsed) }
        pin(row, in: self)
        if live {
            title.wantsLayer = true
            sheen.startPoint = CGPoint(x: 0, y: 0.5)
            sheen.endPoint = CGPoint(x: 1, y: 0.5)
            sheen.colors = [NSColor(white: 1, alpha: 0.45).cgColor, NSColor.white.cgColor, NSColor(white: 1, alpha: 0.45).cgColor]
            sheen.locations = [0, 0.1, 0.2]
            tick()
        }
        toolTip = text
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(text + (expanded ? ", expanded" : ", collapsed"))
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func layout() {
        super.layout()
        guard live, let l = title.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        sheen.frame = l.bounds
        if reduceMotion { l.mask = nil } else { l.mask = sheen }
        CATransaction.commit()
        animateSheen()
    }

    private func animateSheen() {
        guard window != nil, !reduceMotion else { return sheen.removeAllAnimations() }
        guard sheen.animation(forKey: "sheen") == nil else { return }
        let a = CABasicAnimation(keyPath: "locations")
        a.fromValue = [-0.4, -0.2, 0.0]
        a.toValue = [1.0, 1.2, 1.4]
        sheen.add(clocked(a, StepHeader.sheenPeriod), forKey: "sheen")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        timer?.invalidate()
        timer = nil
        guard live else { return }
        animateSheen()
        guard window != nil else { return }
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func tick() {
        guard let since = since else { elapsed.isHidden = true; return }
        elapsed.stringValue = StepHeader.duration(Date().timeIntervalSince(since))
    }

    /// "8s", "4m 05s", "1h 02m".
    static func duration(_ t: TimeInterval) -> String {
        let s = max(0, Int(t))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m \(String(format: "%02d", s % 60))s" }
        return "\(s / 3600)h \(String(format: "%02d", s / 60 % 60))m"
    }

    // One button: the labels inside never take the click; the pictures do.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard frame.contains(point) else { return nil }
        if let strip = thumbStrip, let sv = superview {
            let local = strip.convert(point, from: sv)
            if strip.bounds.contains(local), let hit = strip.hitTest(strip.convert(local, to: strip.superview)), hit !== strip { return hit }
        }
        return self
    }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { action() }
    }
    override func accessibilityPerformPress() -> Bool { action(); return true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}
