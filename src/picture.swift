// Pictures: one view with zoom and arrows, over the window (Lightbox) and in a tab (ImageDoc).

import AppKit

enum Pictures {
    static let types = RowView.imageExtensions.union(["svg", "ico"])
    static func isPicture(_ path: String) -> Bool { types.contains((path as NSString).pathExtension.lowercased()) }

    /// Pictures of the session in front, in its order: what the agent made or looked at, then what the user sent.
    static var inSession: (() -> [[String]])?
    static func of(_ items: [Item], resolve: (String) -> String) -> [[String]] {
        var made: [String] = [], sent: [String] = [], seen = Set<String>()
        func walk(_ i: Item) {
            let raw = i.attachments.compactMap { AttachmentThumb.path($0) ?? $0.str("path") } + (i.kind == .tool ? RowView.pathKeys.compactMap { i.args[$0] as? String } : [])
            for p in raw where isPicture(p) {
                let f = plainPath(resolve((p as NSString).expandingTildeInPath))
                guard seen.insert(f).inserted, FileManager.default.fileExists(atPath: f) else { continue }
                if i.kind == .user { sent.append(f) } else { made.append(f) }
            }
            i.children.forEach(walk)
        }
        items.forEach(walk)
        return [made, sent]
    }
    static func plainPath(_ p: String) -> String { URL(fileURLWithPath: p).standardizedFileURL.path }

    /// Where the arrows go from this picture: the others of the session, or for one from elsewhere those in its folder.
    static func around(_ path: String) -> [String] {
        if let l = inSession?().first(where: { $0.contains(path) }) { return l }
        let dir = (path as NSString).deletingLastPathComponent
        let l = ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).filter { !$0.hasPrefix(".") && isPicture($0) }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }.map { (dir as NSString).appendingPathComponent($0) }
        return l.contains(path) ? l : [path]
    }
}

/// Pinch, buttons or + and − zoom; a double click or 0 fits; ← and → go to the picture before and after.
final class PictureView: NSView {
    private final class Middle: NSClipView {
        override func constrainBoundsRect(_ proposed: NSRect) -> NSRect {
            var r = super.constrainBoundsRect(proposed)
            guard let d = documentView?.frame else { return r }
            if r.width > d.width { r.origin.x = (d.width - r.width) / 2 }
            if r.height > d.height { r.origin.y = (d.height - r.height) / 2 }
            return r
        }
    }
    /// An image view keeps the mouse to itself; this one leaves it to the view around it.
    private final class Paper: NSImageView {
        override func mouseDown(with e: NSEvent) { nextResponder?.mouseDown(with: e) }
        override func mouseDragged(with e: NSEvent) { nextResponder?.mouseDragged(with: e) }
        override func mouseUp(with e: NSEvent) { nextResponder?.mouseUp(with: e) }
    }

    private let scroll = NSScrollView(), paper = Paper()
    private let name = makeLabel("", size: 12, weight: .medium), place = makeLabel("", size: 12, color: Theme.inkSoft)
    private var back: ActionButton!, forward: ActionButton!, percent: ActionButton!
    private(set) var list: [String], at = 0
    private var fitted = true, dragged = false
    /// A click beside the picture.
    var onOutside: (() -> Void)?
    var zoom: CGFloat { scroll.magnification }
    var image: NSImage? { paper.image }

    /// A picture that is no file has only itself.
    init(path: String?, image: NSImage? = nil, title: String = "") {
        list = path.map { Pictures.around(Pictures.plainPath($0)) } ?? []
        super.init(frame: .zero)
        if let p = path { at = list.firstIndex(of: Pictures.plainPath(p)) ?? 0 }
        let clip = Middle()
        clip.drawsBackground = false
        scroll.contentView = clip
        scroll.documentView = paper
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.allowsMagnification = true
        scroll.minMagnification = 0.01
        scroll.maxMagnification = 32
        paper.imageScaling = .scaleAxesIndependently
        paper.animates = true
        let button = { (t: String, s: String?, tip: String, go: @escaping (PictureView) -> Void) -> ActionButton in
            let b = ActionButton(t, symbol: s, size: 13, tint: Theme.ink) { [weak self] in if let v = self { go(v) } }
            b.toolTip = tip
            b.setAccessibilityLabel(tip)
            return b
        }
        back = button("", "chevron.left", "Previous picture (←)") { $0.go(-1) }
        forward = button("", "chevron.right", "Next picture (→)") { $0.go(1) }
        percent = button("100%", nil, "Fit, or actual size") { $0.toggle(nil) }
        name.lineBreakMode = .byTruncatingMiddle
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let bar = hstack([back, place, forward, name, button("", "minus", "Zoom out (−)") { $0.zoom(by: 0.8) }, percent, button("", "plus", "Zoom in (+)") { $0.zoom(by: 1.25) }], spacing: 6)
        for v in [scroll, bar] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor), scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            bar.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 6), bar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4), bar.heightAnchor.constraint(equalToConstant: 26),
            bar.centerXAnchor.constraint(equalTo: centerXAnchor), bar.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -12),
        ])
        NotificationCenter.default.addObserver(self, selector: #selector(zoomed), name: NSView.boundsDidChangeNotification, object: clip)
        NotificationCenter.default.addObserver(self, selector: #selector(pinched), name: NSScrollView.willStartLiveMagnifyNotification, object: scroll)
        name.stringValue = title
        label()
        if let i = image { put(i) } else { load() }
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    /// Reads the picture again; one at a time is kept.
    func load() {
        guard list.indices.contains(at) else { return }
        let p = list[at]
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let d = try? Data(contentsOf: URL(fileURLWithPath: p))
            DispatchQueue.main.async {
                guard let self = self, self.list.indices.contains(self.at), self.list[self.at] == p else { return }
                if let i = d.flatMap({ NSImage(data: $0) }), i.size.width > 0 { self.put(i) } else {
                    self.paper.image = nil
                    self.name.stringValue = "\((p as NSString).lastPathComponent) cannot be shown."
                }
            }
        }
    }
    private func label() {
        if list.indices.contains(at) { name.stringValue = (list[at] as NSString).lastPathComponent }
        place.stringValue = "\(at + 1) / \(list.count)"
        for v in [back, place, forward] as [NSView] { v.isHidden = list.count < 2 }
        back.isEnabled = at > 0
        forward.isEnabled = at < list.count - 1
        paper.setAccessibilityLabel(name.stringValue)
    }
    private func put(_ i: NSImage) {
        paper.image = i
        scroll.magnification = 1
        paper.setFrameSize(i.size)
        fitted = true
        needsLayout = true
    }
    func go(_ by: Int) {
        guard list.indices.contains(at + by) else { return }
        at += by
        label()
        load()
    }

    override func layout() {
        super.layout()
        if fitted { fit() }
    }
    /// Small pictures stay their own size; large ones fit.
    private var fitting: CGFloat {
        let s = paper.frame.size, room = scroll.contentSize
        return s.width > 0 && s.height > 0 && room.width > 0 && room.height > 0 ? min(1, room.width / s.width, room.height / s.height) : 1
    }
    private func fit() { fitted = true; set(fitting, at: nil) }
    private func set(_ z: CGFloat, at p: NSPoint?) {
        let b = scroll.contentView.bounds
        scroll.setMagnification(z, centeredAt: p ?? NSPoint(x: b.midX, y: b.midY))
        zoomed()
    }
    func zoom(by k: CGFloat) { fitted = false; set(zoom * k, at: nil) }
    /// Between the whole picture and its own size (or twice that, when it is small enough to show whole).
    func toggle(_ p: NSPoint?) {
        if !fitted { return fit() }
        fitted = false
        set(fitting < 1 ? 1 : 2, at: p)
    }
    @objc private func pinched() { fitted = false }
    @objc private func zoomed() { percent.title = "\(Int((zoom * 100).rounded()))%" }

    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func keyDown(with e: NSEvent) {
        switch (e.keyCode, e.charactersIgnoringModifiers ?? "") {
        case (123, _): go(-1)
        case (124, _): go(1)
        case (_, "+"), (_, "="): zoom(by: 1.25)
        case (_, "-"): zoom(by: 0.8)
        case (_, "0"): fit()
        case (_, "1"): fitted = false; set(1, at: nil)
        default: super.keyDown(with: e)
        }
    }
    private var pressed = NSPoint.zero
    override func mouseDown(with e: NSEvent) { dragged = false; pressed = e.locationInWindow; window?.makeFirstResponder(self) }
    override func mouseDragged(with e: NSEvent) {
        // A click often moves a point or two: that is not a drag.
        guard dragged || hypot(e.locationInWindow.x - pressed.x, e.locationInWindow.y - pressed.y) > 4 else { return }
        dragged = true
        let c = scroll.contentView
        var b = c.bounds
        b.origin.x -= e.deltaX / zoom
        b.origin.y += e.deltaY / zoom
        c.scroll(to: c.constrainBoundsRect(b).origin)
        scroll.reflectScrolledClipView(c)
    }
    override func mouseUp(with e: NSEvent) {
        guard !dragged else { return }
        let p = paper.convert(e.locationInWindow, from: nil)
        if paper.bounds.contains(p) { if e.clickCount == 2 { toggle(p) } }
        else if scroll.frame.contains(convert(e.locationInWindow, from: nil)) { onOutside?() }
    }
}

/// A picture in a tab of the side panel.
final class ImageDoc: DocView {
    private var view: PictureView?
    override func reload() {
        seen = Documents.modified(url)
        if let v = view { return v.load() }
        let v = PictureView(path: url.path)
        view = v
        show([v])
    }
    override func picture(_ done: @escaping (NSImage?) -> Void) { done(view?.image) }
}

/// A picture over the whole window, as in Claude: the window dims behind it, and a click
/// anywhere but the picture, or Esc, puts it away.
enum ImageViewer {
    static func show(_ image: NSImage? = nil, path: String?, title: String = "", in window: NSWindow? = nil) {
        guard let w = window ?? NSApp.keyWindow ?? NSApp.mainWindow, let host = w.contentView else { return }
        host.subviews.compactMap { $0 as? Lightbox }.forEach { $0.close(animated: false) }
        let box = Lightbox(PictureView(path: path, image: image, title: title))
        box.frame = host.bounds
        box.autoresizingMask = [.width, .height]
        host.addSubview(box)
        box.open()
    }
}

final class Lightbox: NSView {
    let view: PictureView

    init(_ v: PictureView) {
        view = v
        super.init(frame: .zero)
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.86).cgColor
        pin(v, in: self, NSEdgeInsets(top: 44, left: 40, bottom: 12, right: 40))
        v.onOutside = { [weak self] in self?.close() }
        setAccessibilityElement(false)
        v.setAccessibilityHelp("Press Escape to close.")
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    func open() {
        window?.makeFirstResponder(view)
        alphaValue = 0
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = reduce ? 0 : 0.16
            animator().alphaValue = 1
        }
    }

    func close(animated: Bool = true) {
        guard animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { removeFromSuperview(); return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.14
            animator().alphaValue = 0
        }, completionHandler: { [weak self] in self?.removeFromSuperview() })
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 || event.keyCode == 49 { close() } else { super.keyDown(with: event) }
    }
    override func cancelOperation(_ sender: Any?) { close() }
    // Everything under the dimmed layer is out of reach while it shows.
    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if !view.frame.contains(convert(event.locationInWindow, from: nil)) { close() }
    }
    override func rightMouseDown(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}
    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }
}
