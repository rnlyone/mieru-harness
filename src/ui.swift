// Small AppKit helpers shared by every view.

import AppKit

final class FlippedView: NSView { override var isFlipped: Bool { true } }

func makeLabel(_ text: String, size: CGFloat = 13, weight: NSFont.Weight = .regular, color: NSColor = Theme.ink) -> NSTextField {
    let l = NSTextField(labelWithString: text)
    l.font = .systemFont(ofSize: size, weight: weight)
    l.textColor = color
    l.lineBreakMode = .byTruncatingTail
    l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    return l
}

/// A label whose link clicks go to `LinkField.onOpen` (chat links into the Browser,
/// file links into Files). A click with ⌘ keeps the system behaviour.
final class LinkField: NSTextField {
    static var onOpen: ((URL) -> Bool)?
    @objc(textView:clickedOnLink:atIndex:)
    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        let url = (link as? URL) ?? (link as? String).flatMap { URL(string: $0) }
        guard let u = url, !NSEvent.modifierFlags.contains(.command), let open = LinkField.onOpen else { return false }
        return open(u)
    }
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

func confirm(_ title: String, _ message: String, button: String, destructive: Bool = true, in window: NSWindow?, _ done: @escaping () -> Void) {
    let a = NSAlert()
    a.messageText = title
    a.informativeText = message
    a.addButton(withTitle: button)
    a.addButton(withTitle: "Cancel")
    if destructive, #available(macOS 11.0, *) { a.buttons.first?.hasDestructiveAction = true }
    let finish: (NSApplication.ModalResponse) -> Void = { r in if r == .alertFirstButtonReturn { done() } }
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

/// A thin vertical strip between panels: drag to resize, double-click to reset.
final class ResizeHandle: NSView {
    static let sideMin: CGFloat = 200, sideMax: CGFloat = 440
    static let rightMin: CGFloat = 300, rightMax: CGFloat = 760
    var onDrag: ((CGFloat) -> Void)?
    var onEnd: (() -> Void)?
    var onReset: (() -> Void)?
    private var last: CGFloat = 0
    private var hot = false { didSet { needsDisplay = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.splitter)
        setAccessibilityLabel("Resize panel")
        toolTip = "Drag to resize, double-click to reset"
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }
    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hot = true }
    override func mouseExited(with event: NSEvent) { hot = false }
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { onReset?(); return }
        last = event.locationInWindow.x
        hot = true
    }
    override func mouseDragged(with event: NSEvent) {
        let x = event.locationInWindow.x
        onDrag?(x - last)
        last = x
    }
    override func mouseUp(with event: NSEvent) { onEnd?() }
    override func draw(_ dirtyRect: NSRect) {
        guard hot else { return }
        Theme.inkSoft.withAlphaComponent(0.35).setFill()
        NSBezierPath(roundedRect: NSRect(x: bounds.midX - 1.5, y: bounds.midY - 18, width: 3, height: 36), xRadius: 1.5, yRadius: 1.5).fill()
    }
}
