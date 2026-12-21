// Hover help and hover/pressed states for small icon buttons.
//
// AppKit's own tool tips are tied to rects registered when a view is laid out; in the
// transcript, where rows are rebuilt and scrolled, they drifted and could show at the
// window's corner ("Good response" over the traffic lights). This draws its own: a small
// floating label under the button, shown after a short rest and hidden on exit or click.

import AppKit

final class HoverTip {
    static let shared = HoverTip()
    private var panel: NSPanel?
    private let label = NSTextField(labelWithString: "")
    private var pending: DispatchWorkItem?
    private weak var owner: NSView?

    func schedule(_ text: String, for view: NSView) {
        pending?.cancel()
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { hide(); return }
        watchApp()
        owner = view
        let work = DispatchWorkItem { [weak self, weak view] in
            guard let self = self, let v = view, v.window != nil, self.owner === v else { return }
            self.show(text, under: v)
        }
        pending = work
        // Once one tip is up, moving to a neighbour shows its tip at once.
        DispatchQueue.main.asyncAfter(deadline: .now() + (panel?.isVisible == true ? 0.05 : 0.55), execute: work)
    }

    func hide(for view: NSView? = nil) {
        if let v = view, owner !== v { return }
        pending?.cancel()
        pending = nil
        owner = nil
        panel?.orderOut(nil)
    }

    private var appWatch: Any?
    private var expiry: DispatchWorkItem?
    /// A tip never outlives the app being in front, nor stays up on its own for long: one left
    /// behind (its button rebuilt under the mouse) showed as an empty capsule.
    private func watchApp() {
        guard appWatch == nil else { return }
        appWatch = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.hide() }
    }

    private func show(_ text: String, under v: NSView) {
        guard let window = v.window, window.isVisible, !v.isHiddenOrHasHiddenAncestor, !v.visibleRect.isEmpty else { return }
        let p = panel ?? makePanel()
        label.stringValue = text
        // Up to 320 points wide, wrapping onto more lines when longer.
        let fit = label.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: 320, height: 400)) ?? label.intrinsicContentSize
        let size = NSSize(width: ceil(min(320, fit.width)) + 16, height: max(22, ceil(fit.height) + 6))
        let r = window.convertToScreen(v.convert(v.bounds, to: nil))
        var origin = NSPoint(x: r.midX - size.width / 2, y: r.minY - size.height - 4)
        if let s = window.screen?.visibleFrame {
            origin.x = min(max(origin.x, s.minX + 4), s.maxX - size.width - 4)
            if origin.y < s.minY { origin.y = r.maxY + 4 }
        }
        p.setFrame(NSRect(origin: origin, size: size), display: true)
        label.frame = NSRect(x: 8, y: 3, width: size.width - 16, height: size.height - 6)
        p.orderFront(nil)
        expiry?.cancel()
        let end = DispatchWorkItem { [weak self] in self?.hide() }
        expiry = end
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: end)
    }

    private func makePanel() -> NSPanel {
        let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .popUpMenu
        p.ignoresMouseEvents = true
        p.collectionBehavior = [.transient, .ignoresCycle]
        let bg = NSView()
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 6
        bg.layer?.backgroundColor = NSColor(white: 0.12, alpha: 0.94).cgColor
        bg.layer?.borderWidth = 0.5
        bg.layer?.borderColor = NSColor(white: 1, alpha: 0.14).cgColor
        p.contentView = bg
        label.font = .systemFont(ofSize: 11.5, weight: .medium)
        label.textColor = NSColor(white: 0.96, alpha: 1)
        label.alignment = .center
        label.maximumNumberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        label.cell?.wraps = true
        bg.addSubview(label)
        panel = p
        return p
    }
}

/// Hover and pressed backgrounds plus a HoverTip, for any borderless button.
final class HoverStates {
    private weak var view: NSView?
    private var area: NSTrackingArea?
    var tip: String?
    var inside = false { didSet { paint() } }
    var down = false { didSet { paint() } }
    var radius: CGFloat = 6
    var inset: CGFloat = -4

    init(_ v: NSView) {
        view = v
        v.wantsLayer = true
    }

    func update() {
        guard let v = view else { return }
        if let a = area { v.removeTrackingArea(a) }
        let a = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: v, userInfo: nil)
        v.addTrackingArea(a)
        area = a
    }

    func entered() {
        inside = true
        if let t = tip, !t.isEmpty, let v = view { HoverTip.shared.schedule(t, for: v) }
    }
    func exited() {
        inside = false
        if let v = view { HoverTip.shared.hide(for: v) }
    }

    private func paint() {
        guard let v = view else { return }
        let enabled = (v as? NSControl)?.isEnabled ?? true
        let color: NSColor? = !enabled ? nil : down ? Theme.fillStrong : inside ? Theme.rowHover : nil
        v.effectiveAppearance.drawing {
            v.layer?.backgroundColor = color?.cgColor
        }
        v.layer?.cornerRadius = radius
    }
}
