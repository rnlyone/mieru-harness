// Small AppKit helpers shared by every view.

import AppKit

final class FlippedView: NSView { override var isFlipped: Bool { true } }

/// A label given the whole width it asks for: a width in half points was laid out rounded
/// down on a screen of whole pixels, and "just now" read "just no…".
private final class Label: NSTextField {
    override var intrinsicContentSize: NSSize { var s = super.intrinsicContentSize; s.width = s.width.rounded(.up); return s }
}
func makeLabel(_ text: String, size: CGFloat = 13, weight: NSFont.Weight = .regular, color: NSColor = Theme.ink) -> NSTextField {
    let l: NSTextField = Label(labelWithString: text)
    l.font = .systemFont(ofSize: size, weight: weight)
    l.textColor = color
    l.lineBreakMode = .byTruncatingTail
    l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    return l
}

/// The text view a label is selected in, and a long text: what is copied has no link marks in it.
class MarkedText: NSTextView {
    override func writeSelection(to board: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        guard let all = textStorage, all.mutableString.contains(LinkField.mark) else { return super.writeSelection(to: board, types: types) }
        let s = NSMutableAttributedString()
        for r in selectedRanges { s.append(all.attributedSubstring(from: r.rangeValue)) }
        s.mutableString.replaceOccurrences(of: LinkField.mark, with: "", range: NSRange(location: 0, length: s.length))
        board.clearContents()
        return board.writeObjects([s])
    }
}

/// Lets a label with links be selected in a text view of its own (see MarkedText).
private final class LinkCell: NSTextFieldCell {
    override func fieldEditor(for view: NSView) -> NSTextView? { (view as? LinkField)?.editor ?? super.fieldEditor(for: view) }
}

/// A label whose link clicks go to `LinkField.onOpen` (chat links into the Browser,
/// file links into Files). A click with ⌘ keeps the system behaviour.
final class LinkField: NSTextField {
    static var onOpen: ((URL) -> Bool)?
    /// Opens a page in Mieru's browser whatever the setting: the link's menu.
    static var onBrowse: ((URL) -> Void)?
    override class var cellClass: AnyClass? { get { LinkCell.self } set {} }
    private lazy var ownEditor: NSTextView = { let t = MarkedText(); t.isFieldEditor = true; return t }()
    fileprivate var editor: NSTextView? { hasLinks ? ownEditor : nil }

    /// After a web link, small: the side panel when it opens in Mieru, an arrow when it leaves for the default browser.
    static let mark = "\u{202F}\u{FFFC}"
    private static func icon(_ name: String, _ label: String) -> NSImage {
        let s = symbol(name, label, size: 10, weight: .regular)
        let i = NSImage(size: s.size, flipped: false) { r in s.draw(in: r); Theme.inkSoft.set(); r.fill(using: .sourceAtop); return true }
        i.accessibilityDescription = label
        return i
    }
    private static let here = icon("sidebar.right", "opens in Mieru"), away = icon("arrow.up.right", "opens in your default browser")
    static func web(_ text: String, _ u: URL, _ attrs: [NSAttributedString.Key: Any]) -> NSAttributedString {
        let inside = LinkOpening.inMieru(u), page = ["http", "https"].contains(u.scheme?.lowercased() ?? "")
        let tip = u.absoluteString + "\n" + (inside ? "Opens in Mieru. ⌘-click for your default browser." : page ? "Opens in your default browser." : "Opens in its own app.")
        let all = attrs.merging(style) { $1 }.merging([.link: u, .toolTip: tip]) { $1 }
        let a = NSTextAttachment()
        a.image = inside ? here : away
        a.bounds = NSRect(origin: NSPoint(x: 0, y: -0.5), size: a.image?.size ?? .zero)
        let m = NSMutableAttributedString(string: "\u{202F}")
        m.append(NSAttributedString(attachment: a))
        m.addAttributes(all.filter { $0.key != .underlineStyle }, range: NSRange(location: 0, length: m.length))
        m.insert(NSAttributedString(string: text, attributes: all), at: 0)
        return m
    }
    /// A right-click on a web link: where to open it.
    static func menu(at i: Int, in t: NSTextView) -> NSMenu? {
        guard let s = t.textStorage, i >= 0, i < s.length, let u = s.attribute(.link, at: i, effectiveRange: nil) as? URL, !u.isFileURL else { return nil }
        let page = ["http", "https"].contains(u.scheme?.lowercased() ?? "")
        return makeMenu([
            page ? ClosureMenuItem("Open in Mieru", symbol: "sidebar.right") { onBrowse?(u) } : nil,
            ClosureMenuItem(page ? BrowserPanel.outside : "Open in Its Own App", symbol: "arrow.up.right") { NSWorkspace.shared.open(u) },
            ClosureMenuItem("Copy Link", symbol: "link") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(u.absoluteString, forType: .string) },
        ].compactMap { $0 })
    }
    @objc(textView:menu:forEvent:atIndex:)
    func textView(_ t: NSTextView, menu: NSMenu, for event: NSEvent, at i: Int) -> NSMenu? { LinkField.menu(at: i, in: t) ?? menu }
    private var tips: [NSString] = []

    /// Links read as links whatever is behind them: the text's own colour, underlined,
    /// rather than blue (which vanished on the blue backdrop). The hand cursor marks them.
    static var style: [NSAttributedString.Key: Any] {
        [.foregroundColor: Theme.ink, .underlineStyle: NSUnderlineStyle.single.rawValue,
         .underlineColor: Theme.ink.withAlphaComponent(0.55), .cursor: NSCursor.pointingHand]
    }

    /// Only text with links pays for finding where they are.
    private var hasLinks = false
    override var attributedStringValue: NSAttributedString {
        didSet {
            let all = NSRange(location: 0, length: attributedStringValue.length)
            hasLinks = false
            attributedStringValue.enumerateAttribute(.link, in: all) { v, _, stop in if v != nil { hasLinks = true; stop.pointee = true } }
        }
    }

    /// A pointing hand over each link, before and while the text is selected.
    override func resetCursorRects() {
        super.resetCursorRects()
        removeAllToolTips()
        tips = []
        guard hasLinks, bounds.width > 4 else { return }
        let text = attributedStringValue
        var ranges: [NSRange] = []
        text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { v, r, _ in if v != nil { ranges.append(r) } }
        guard !ranges.isEmpty else { return }
        let storage = NSTextStorage(attributedString: text)
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: bounds.width - 4, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 2
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        for r in ranges {
            let tip = text.attribute(.toolTip, at: r.location, effectiveRange: nil) as? NSString
            tip.map { tips.append($0) }       // a tip's owner is not kept by AppKit
            let glyphs = layout.glyphRange(forCharacterRange: r, actualCharacterRange: nil)
            layout.enumerateEnclosingRects(forGlyphRange: glyphs, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: container) { rect, _ in
                var x = rect.offsetBy(dx: 2, dy: 0)
                if !self.isFlipped { x.origin.y = self.bounds.height - x.maxY }
                self.addCursorRect(x, cursor: .pointingHand)
                if let t = tip { self.addToolTip(x, owner: t, userData: nil) }
            }
        }
    }
    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        (currentEditor() as? NSTextView)?.linkTextAttributes = LinkField.style
        return ok
    }
    override func layout() { super.layout(); if hasLinks { window?.invalidateCursorRects(for: self) } }
    @objc(textView:clickedOnLink:atIndex:)
    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool { LinkField.open(link) }
    static func open(_ link: Any) -> Bool {
        let url = (link as? URL) ?? (link as? String).flatMap { URL(string: $0) }
        guard let u = url, !NSEvent.modifierFlags.contains(.command), let open = LinkField.onOpen else { return false }
        return open(u)
    }
}

/// A long text, in a text view: TextKit keeps the layout, so scrolling draws only the lines
/// that come into view. A text field this long set all of its text again for every strip it
/// uncovered, 60 to 110 ms each on a reply of a few thousand characters.
final class LongText: MarkedText {
    static let threshold = 1000

    convenience init(_ text: NSAttributedString) {
        self.init(frame: NSRect(x: 0, y: 0, width: 100, height: 10))
        isEditable = false
        drawsBackground = false
        textContainerInset = .zero
        translatesAutoresizingMaskIntoConstraints = false
        textContainer?.lineFragmentPadding = 2     // as a text field has it
        // A text field draws its links in the system's link colour: a long text matches.
        linkTextAttributes = LinkField.style.merging([.foregroundColor: NSColor.linkColor]) { $1 }
        textStorage?.setAttributedString(text)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }
    override var intrinsicContentSize: NSSize {
        guard let layout = layoutManager, let box = textContainer else { return super.intrinsicContentSize }
        layout.ensureLayout(for: box)
        return NSSize(width: NSView.noIntrinsicMetric, height: ceil(layout.usedRect(for: box).height))
    }
    override func setFrameSize(_ s: NSSize) {
        let width = frame.width
        super.setFrameSize(s)
        if s.width != width { invalidateIntrinsicContentSize() }
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        LinkField.menu(at: characterIndexForInsertion(at: convert(event.locationInWindow, from: nil)), in: self) ?? super.menu(for: event)
    }
    override func clicked(onLink link: Any, at charIndex: Int) {
        if !LinkField.open(link) { super.clicked(onLink: link, at: charIndex) }
    }
}

/// `selectable` for text of any length.
func selectableText(_ text: NSAttributedString) -> NSView {
    text.length > LongText.threshold ? LongText(text) : selectable(text)
}

func selectable(_ text: NSAttributedString) -> NSTextField {
    let l = LinkField(wrappingLabelWithString: "")
    l.allowsEditingTextAttributes = true      // keeps the styling while text is selected
    l.isSelectable = true
    l.attributedStringValue = text
    l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    return l
}

func plain(_ s: String, size: CGFloat = 13, color: NSColor = Theme.ink, mono: Bool = false, weight: NSFont.Weight = .regular) -> NSAttributedString {
    NSAttributedString(string: s, attributes: [.font: mono ? NSFont.monospacedSystemFont(ofSize: size, weight: weight) : NSFont.systemFont(ofSize: size, weight: weight),
                                               .foregroundColor: color])
}

func pin(_ v: NSView, in parent: NSView, _ i: NSEdgeInsets = NSEdgeInsets()) {
    v.translatesAutoresizingMaskIntoConstraints = false
    parent.addSubview(v)
    NSLayoutConstraint.activate([
        v.topAnchor.constraint(equalTo: parent.topAnchor, constant: i.top),
        v.leadingAnchor.constraint(equalTo: parent.leadingAnchor, constant: i.left),
        parent.trailingAnchor.constraint(equalTo: v.trailingAnchor, constant: i.right),
        parent.bottomAnchor.constraint(equalTo: v.bottomAnchor, constant: i.bottom),
    ])
}

func vstack(_ views: [NSView], spacing: CGFloat = 8, alignment: NSLayoutConstraint.Attribute = .leading) -> NSStackView {
    let s = NSStackView(views: views)
    s.orientation = .vertical
    s.alignment = alignment
    s.spacing = spacing
    s.translatesAutoresizingMaskIntoConstraints = false
    s.setHuggingPriority(NSLayoutConstraint.Priority(490), for: .vertical)
    return s
}

func hstack(_ views: [NSView], spacing: CGFloat = 8) -> NSStackView {
    let s = NSStackView(views: views)
    s.orientation = .horizontal
    s.alignment = .centerY
    s.spacing = spacing
    s.translatesAutoresizingMaskIntoConstraints = false
    // Spacer views have no height of their own; keep the row as tall as its content.
    s.setHuggingPriority(NSLayoutConstraint.Priority(490), for: .vertical)
    return s
}

/// Adds `v` to a vertical stack at full width.
func addFull(_ v: NSView, to stack: NSStackView) {
    stack.addArrangedSubview(v)
    v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
}

/// A borderless button with a symbol and optional title; runs `action` when clicked.
final class ActionButton: NSButton {
    private var handler: (() -> Void)?
    private lazy var states = HoverStates(self)
    /// Shown by HoverTip under the button, not by AppKit (whose tips drifted in scrolled rows).
    override var toolTip: String? {
        get { states.tip }
        set { states.tip = newValue; super.toolTip = nil; setAccessibilityHelp(newValue) }
    }
    override var intrinsicContentSize: NSSize {
        let s = super.intrinsicContentSize
        return imagePosition == .imageOnly ? NSSize(width: max(s.width + 8, 22), height: max(s.height + 6, 22)) : NSSize(width: s.width + 10, height: s.height + 4)
    }
    override func updateTrackingAreas() { super.updateTrackingAreas(); states.update() }
    override func mouseEntered(with e: NSEvent) { states.entered() }
    override func mouseExited(with e: NSEvent) { states.exited() }
    override func mouseDown(with e: NSEvent) {
        HoverTip.shared.hide()
        states.down = true
        super.mouseDown(with: e)
        states.down = false
    }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); if window == nil { HoverTip.shared.hide(for: self); states.inside = false } }
    convenience init(_ title: String, symbol name: String? = nil, size: CGFloat = 12, tint: NSColor = Theme.inkSoft, _ action: @escaping () -> Void) {
        self.init(frame: .zero)
        self.title = title.isEmpty ? "" : (name == nil ? title : " " + title)
        handler = action
        target = self
        self.action = #selector(fire)
        isBordered = false
        font = .systemFont(ofSize: size, weight: .medium)
        contentTintColor = tint
        if let n = name {
            image = symbol(n, title.isEmpty ? n : title, size: size)
            imagePosition = title.isEmpty ? .imageOnly : .imageLeading
            imageHugsTitle = true
        }
        setAccessibilityLabel(title.isEmpty ? name : title)
        translatesAutoresizingMaskIntoConstraints = false
    }
    @objc private func fire() { handler?() }
    func setHandler(_ f: @escaping () -> Void) { handler = f; target = self; action = #selector(fire) }
}

/// A rounded push button that runs a closure.
func pushButton(_ title: String, primary: Bool = false, _ action: @escaping () -> Void) -> NSButton {
    let b = ClosureButton(title: title, action: action)
    b.bezelStyle = .rounded
    if primary { b.keyEquivalent = "\r" }
    return b
}

final class ClosureButton: NSButton {
    private var handler: (() -> Void)?
    convenience init(title: String, action: @escaping () -> Void) {
        self.init(frame: .zero)
        self.title = title
        handler = action
        target = self
        self.action = #selector(fire)
    }
    @objc private func fire() { handler?() }
    func setHandler(_ f: @escaping () -> Void) { handler = f; target = self; action = #selector(fire) }
}

/// A switch between a few views: one capsule, with the chosen part a smaller one inside it.
final class PillSwitch: NSView {
    private var parts: [(pill: FillView, button: NSButton)] = []
    var onPick: ((Int) -> Void)?
    var selectedSegment = 0 { didSet { show() } }

    /// An item with an icon shows that in place of its words, which become its tip.
    init(_ items: [(title: String, icon: String?)], label: String) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let height: CGFloat = 26, gap: CGFloat = 2
        for (i, item) in items.enumerated() {
            let b = ActionButton(item.icon == nil ? item.title : "", symbol: item.icon, size: 12) { [weak self] in
                guard let self = self, self.selectedSegment != i else { return }
                self.selectedSegment = i
                self.onPick?(i)
            }
            b.toolTip = item.icon == nil ? nil : item.title
            b.setAccessibilityLabel(item.title)
            b.setAccessibilityRole(.radioButton)
            b.widthAnchor.constraint(greaterThanOrEqualToConstant: b.intrinsicContentSize.width + 12).isActive = true
            b.setContentCompressionResistancePriority(.required, for: .horizontal)
            let pill = FillView(.clear, radius: height / 2 - gap)
            pill.heightAnchor.constraint(equalToConstant: height - 2 * gap).isActive = true
            pin(b, in: pill)
            parts.append((pill, b))
        }
        let row = hstack(parts.map { $0.pill }, spacing: 0), track = FillView(Theme.rowHover, radius: height / 2)
        row.distribution = .fillEqually
        pin(row, in: track, NSEdgeInsets(top: gap, left: gap, bottom: gap, right: gap))
        pin(track, in: self)
        setAccessibilityElement(true)
        setAccessibilityRole(.radioGroup)
        setAccessibilityLabel(label)
        setAccessibilityChildren(parts.map { $0.button })
        show()
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    private func show() {
        for (i, p) in parts.enumerated() {
            p.pill.fill = i == selectedSegment ? Theme.pill : .clear
            p.button.contentTintColor = i == selectedSegment ? Theme.ink : Theme.inkSoft
            p.button.setAccessibilityValue(i == selectedSegment ? 1 : 0)
        }
    }
}

/// A menu item that runs a closure.
final class ClosureMenuItem: NSMenuItem {
    private var handler: (() -> Void)?
    convenience init(_ title: String, symbol name: String? = nil, key: String = "", _ action: @escaping () -> Void) {
        self.init(title: title, action: #selector(fire), keyEquivalent: key)
        target = self
        handler = action
        if let n = name { image = symbol(n, title, size: 13) }
    }
    @objc private func fire() { handler?() }
}

func makeMenu(_ items: [NSMenuItem?]) -> NSMenu {
    let m = NSMenu()
    m.autoenablesItems = false
    for i in items { m.addItem(i ?? .separator()) }
    return m
}

/// Asks for one line of text in a sheet.
func prompt(_ title: String, _ message: String = "", value: String = "", secure: Bool = false, in window: NSWindow?, _ done: @escaping (String) -> Void) {
    let a = NSAlert()
    a.messageText = title
    a.informativeText = message
    a.addButton(withTitle: "OK")
    a.addButton(withTitle: "Cancel")
    let field: NSTextField = secure ? NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24)) : NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
    field.stringValue = value
    a.accessoryView = field
    a.window.initialFirstResponder = field
    let finish: (NSApplication.ModalResponse) -> Void = { r in if r == .alertFirstButtonReturn { done(field.stringValue) } }
    if let w = window, w.attachedSheet == nil { a.beginSheetModal(for: w, completionHandler: finish) } else { finish(a.runModal()) }
}

func confirm(_ title: String, _ message: String, button: String, destructive: Bool = true, in window: NSWindow?, closed: (() -> Void)? = nil, _ done: @escaping () -> Void) {
    let a = NSAlert()
    a.messageText = title
    a.informativeText = message
    a.addButton(withTitle: button)
    a.addButton(withTitle: "Cancel")
    if destructive, #available(macOS 11.0, *) { a.buttons.first?.hasDestructiveAction = true }
    let finish: (NSApplication.ModalResponse) -> Void = { r in closed?(); if r == .alertFirstButtonReturn { done() } }
    if let w = window, w.attachedSheet == nil { a.beginSheetModal(for: w, completionHandler: finish) } else { finish(a.runModal()) }
}

/// A plain window holding one view, for the secondary screens.
func utilityWindow(_ title: String, size: NSSize, content: NSView) -> NSWindow {
    let w = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
    w.title = title
    w.titlebarAppearsTransparent = true
    w.isReleasedWhenClosed = false
    w.minSize = NSSize(width: 520, height: 360)
    let back = SeaBackdrop()
    w.contentView = back
    pin(content, in: back, NSEdgeInsets(top: 34, left: 0, bottom: 0, right: 0))
    w.center()
    return w
}

/// A scrollable text area that wraps.
func textArea(_ text: NSAttributedString, editable: Bool = false) -> (NSScrollView, NSTextView) {
    let scroll = NSTextView.scrollableTextView()
    let tv = scroll.documentView as! NSTextView
    tv.isEditable = editable
    tv.isRichText = false
    tv.drawsBackground = false
    tv.textContainerInset = NSSize(width: 8, height: 8)
    tv.textStorage?.setAttributedString(text)
    scroll.drawsBackground = false
    scroll.translatesAutoresizingMaskIntoConstraints = false
    return (scroll, tv)
}

/// A window's content view that gives its one child the window's size and takes none from it.
final class WindowRoot: NSView {
    init(_ child: NSView) {
        super.init(frame: NSRect(x: 0, y: 0, width: 1280, height: 820))
        child.translatesAutoresizingMaskIntoConstraints = true
        child.autoresizingMask = []
        child.frame = bounds
        addSubview(child)
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override func setFrameSize(_ s: NSSize) {
        super.setFrameSize(s)
        subviews.first?.frame = bounds
    }
}

/// A thin vertical strip between panels: drag to resize, double-click to reset.
final class ResizeHandle: NSView {
    static let sideMin: CGFloat = 200, sideMax: CGFloat = 440
    static let rightMin: CGFloat = 300, rightMax: CGFloat = 760
    var onDrag: ((CGFloat) -> Void)?
    var onEnd: (() -> Void)?
    var onReset: (() -> Void)?
    private var last: CGFloat = 0
    private var hot = false { didSet { needsDisplay = true; hold() } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.splitter)
        setAccessibilityLabel("Resize panel")
        toolTip = "Drag to resize, double-click to reset"
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    /// The strip reaches into the title bar, where macOS drags the window by itself and, at a screen
    /// edge, fills the screen with it: the window holds still while the pointer is on the strip.
    override var mouseDownCanMoveWindow: Bool { false }
    private var dragging = false { didSet { hold() } }
    private func hold() { window?.isMovable = !(hot || dragging) }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }
    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hot = true }
    override func mouseExited(with event: NSEvent) { hot = false }
    override func viewDidHide() { super.viewDidHide(); hot = false; dragging = false }
    /// The whole drag, from its first press to its release.
    func track(_ press: NSEvent) {
        mouseDown(with: press)
        while let e = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if e.type == .leftMouseUp { mouseUp(with: e); return }
            mouseDragged(with: e)
        }
    }
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { onReset?(); return }
        last = event.locationInWindow.x
        dragging = true
    }
    override func mouseDragged(with event: NSEvent) {
        let x = event.locationInWindow.x
        onDrag?(x - last)
        last = x
    }
    override func mouseUp(with event: NSEvent) { dragging = false; onEnd?() }
    override func draw(_ dirtyRect: NSRect) {
        guard hot || dragging else { return }
        Theme.inkSoft.withAlphaComponent(0.35).setFill()
        NSBezierPath(roundedRect: NSRect(x: bounds.midX - 1.5, y: bounds.midY - 18, width: 3, height: 36), xRadius: 1.5, yRadius: 1.5).fill()
    }
}

/// A sheet with one OK button.
func showAlert(_ title: String, _ message: String, in window: NSWindow?) {
    let a = NSAlert()
    a.messageText = title
    a.informativeText = message
    if let w = window { a.beginSheetModal(for: w) } else { a.runModal() }
}
