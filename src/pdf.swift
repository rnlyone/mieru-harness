// A PDF in a document tab, shown and edited by PDFKit: pages (reorder, rotate, insert, delete,
// extract), marks (highlight, notes, text, shapes, drawing, pictures), forms, search, outline,
// presenting, exporting, and comments for the agent. Nothing reaches the file until Save.
// The text already in a PDF can't be changed here: PDFKit has no way to; that is a comment for the agent.

import AppKit
import PDFKit

/// A picture put on a page. PDFKit writes what `draw` paints into the file as the stamp's look.
final class PictureStamp: PDFAnnotation {
    private let image: NSImage
    init(_ image: NSImage, _ bounds: NSRect) { self.image = image; super.init(bounds: bounds, forType: .stamp, withProperties: nil) }
    required init?(coder: NSCoder) { fatalError("not used") }
    override func draw(with box: PDFDisplayBox, in context: CGContext) {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        context.saveGState()
        // The page is turned already when it is drawn; the picture goes in the page's own space.
        page?.transform(context, for: box)
        context.draw(cg, in: bounds)
        context.restoreGState()
    }
}

final class PDFDocView: DocView, NSOutlineViewDataSource, NSOutlineViewDelegate, NSSearchFieldDelegate {
    let pdf = MarkingPDFView()
    private(set) var doc: PDFDocument?
    private let thumbs = PDFThumbnailView()
    private let outline = NSOutlineView()
    private let outlineScroll = NSScrollView()
    private let side = NSView()
    private let sideKind = NSSegmentedControl(labels: ["Pages", "Outline"], trackingMode: .selectOne, target: nil, action: nil)
    private let pageField = NSTextField(string: "1")
    private let pageCount = makeLabel("", size: 12, color: Theme.inkSoft)
    private let status = makeLabel("", size: 11.5, color: Theme.inkSoft)
    private let findBar = NSStackView()
    private let findField = NSSearchField()
    private let findCount = makeLabel("", size: 11.5, color: Theme.inkSoft)
    private var hits: [PDFSelection] = [], hit = 0
    private let noteBar = NSStackView()
    private let hint = makeLabel("Select text, or drag a box around a picture (⌥ over text)", size: 11.5, color: Theme.inkSoft)
    private let notesButton = NSPopUpButton(frame: .zero, pullsDown: true)
    private var saveButton: ActionButton!, annotateButton: ActionButton!, undoButton: ActionButton!, redoButton: ActionButton!, addButton: ActionButton!
    private var popover: NSPopover?
    private let changes = UndoManager()
    override var undoManager: UndoManager? { changes }
    /// Documents whose pages were put into this one: a page needs its document to be drawn.
    private var sources: [PDFDocument] = []
    /// The order of the pages before the thumbnails were dragged.
    private var order: [PDFPage]?
    private var color = PDFDocView.colors[0].1
    static let colors: [(String, NSColor)] = [("Yellow", Theme.rgb(0xFFD54A)), ("Green", Theme.rgb(0x7ED07E)), ("Blue", Theme.rgb(0x4F8DFD)), ("Pink", Theme.rgb(0xF48FB1)), ("Red", Theme.rgb(0xD93025)), ("Black", Theme.rgb(0x1A1A1A))]

    // -- opening -----------------------------------------------------------------------------

    override func reload() {
        let file = url, at = pdf.currentDestination, index = at?.page.flatMap { doc?.index(for: $0) }
        seen = Documents.modified(file)
        if doc == nil { show([NSView()]) }
        // PDFKit reads pages from the file as they are shown: a long one opens as fast as a short one.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let d = PDFDocument(url: file)
            DispatchQueue.main.async {
                guard let self = self else { return }
                guard let d = d else { self.doc = nil; return self.fail("\(file.lastPathComponent) is empty, damaged, or isn't a PDF.") }
                if d.isLocked { return self.askPassword(d) }
                self.open(d)
                if let i = index, let p = d.page(at: min(i, d.pageCount - 1)), let at = at { self.pdf.go(to: PDFDestination(page: p, at: at.point)) }
            }
        }
    }

    private func askPassword(_ d: PDFDocument) {
        let field = NSSecureTextField(string: ""), wrong = makeLabel("", size: 11.5, color: .systemOrange)
        field.placeholderString = "Password"
        field.widthAnchor.constraint(equalToConstant: 200).isActive = true
        let go = pushButton("Unlock") { [weak self] in if d.unlock(withPassword: field.stringValue) { self?.open(d) } else { wrong.stringValue = "That isn't the password." } }
        let s = vstack([makeLabel("This PDF is protected with a password.", size: 13), hstack([field, go]), wrong], spacing: 8, alignment: .centerX), room = NSView()
        s.translatesAutoresizingMaskIntoConstraints = false
        room.addSubview(s)
        NSLayoutConstraint.activate([s.centerXAnchor.constraint(equalTo: room.centerXAnchor), s.centerYAnchor.constraint(equalTo: room.centerYAnchor)])
        show([room])
    }

    private func open(_ d: PDFDocument) {
        let first = doc == nil
        doc = d
        changes.removeAllActions()
        sources = []; notes = []; hits = []
        order = side.isHidden ? nil : pages
        pdf.selected = nil
        pdf.document = d
        if first || saveButton == nil { build() }
        pdf.autoScales = true
        thumbs.pdfView = pdf
        outline.reloadData()
        for i in 0..<outline.numberOfRows where outline.numberOfRows < 200 { outline.expandItem(outline.item(atRow: i)) }
        refresh()
    }

    // -- the toolbar -------------------------------------------------------------------------

    private func button(_ name: String, _ tip: String, _ f: @escaping () -> Void) -> ActionButton {
        let b = ActionButton("", symbol: name, size: 13, tint: Theme.ink, f)
        b.toolTip = tip
        b.setAccessibilityLabel(tip)
        return b
    }
    private func menu(_ name: String, _ tip: String, _ items: @escaping () -> [NSMenuItem?]) -> ActionButton {
        let b = button(name, tip) {}
        b.setHandler { [weak b] in if let b = b { makeMenu(items()).popUp(positioning: nil, at: NSPoint(x: 0, y: b.bounds.height + 4), in: b) } }
        return b
    }

    private func build() {
        pageField.alignment = .right
        pageField.controlSize = .small
        pageField.font = .systemFont(ofSize: 12)
        pageField.widthAnchor.constraint(equalToConstant: 38).isActive = true
        pageField.target = self
        pageField.action = #selector(goToPage)
        pageField.setAccessibilityLabel("Page")
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        saveButton = ActionButton("Save", size: 12.5, tint: .controlAccentColor) { [weak self] in self?.save { _ in } }
        saveButton.toolTip = "Save (⌘S)"
        annotateButton = button("text.bubble", "Comment for Mieru: select text or drag a box, then say what should change") { [weak self] in self?.annotate(!(self?.pdf.annotating ?? true)) }
        undoButton = button("arrow.uturn.backward", "Undo (⌘Z)") { [weak self] in self?.changes.undo() }
        redoButton = button("arrow.uturn.forward", "Redo (⇧⌘Z)") { [weak self] in self?.changes.redo() }
        addButton = menu("plus.square", "Add text, notes, shapes, drawings and pictures") { [weak self] in self?.addItems() ?? [] }
        let sideButton = button("sidebar.left", "Pages and outline") { [weak self] in self?.toggleSide() }
        let mark = menu("highlighter", "Highlight, underline or strike the selected text") { [weak self] in self?.markItems() ?? [] }
        let page = menu("doc.on.doc", "Rotate, move, insert, delete and extract pages") { [weak self] in self?.pageItems() ?? [] }
        let search = button("magnifyingglass", "Find (⌘F)") { [weak self] in self?.find(true) }
        let present = button("play.rectangle", "Show full screen (⌘↩)") { [weak self] in self?.present() }
        let zoomOut = button("minus.magnifyingglass", "Zoom out (⌘−)") { [weak self] in self?.pdf.zoomOut(nil) }
        let zoomIn = button("plus.magnifyingglass", "Zoom in (⌘+)") { [weak self] in self?.pdf.zoomIn(nil) }
        let more = menu("ellipsis.circle", "View, export and print") { [weak self] in self?.moreItems() ?? [] }
        let bar = NSStackView(views: [sideButton, pageField, pageCount, zoomOut, zoomIn, mark, addButton, page, annotateButton, undoButton, redoButton, search, present, status, more, saveButton])
        bar.spacing = 3
        bar.setCustomSpacing(8, after: pageCount)
        bar.setClippingResistancePriority(NSLayoutConstraint.Priority(200), for: .horizontal)
        // In a narrow panel the least needed go first; the ⋯ menu has them all.
        for (i, v) in [zoomOut, zoomIn, redoButton!, undoButton!, present, search, status].enumerated() { bar.setVisibilityPriority(NSStackView.VisibilityPriority(rawValue: 400 + Float(i)), for: v) }
        status.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)

        findField.placeholderString = "Find in this PDF"
        findField.controlSize = .small
        findField.delegate = self
        findField.sendsSearchStringImmediately = false
        findField.target = self
        findField.action = #selector(lookFor)
        for v in [findField, findCount, button("chevron.left", "Previous") { [weak self] in self?.step(-1) }, button("chevron.right", "Next") { [weak self] in self?.step(1) }, ActionButton("Done", size: 12) { [weak self] in self?.find(false) }] { findBar.addArrangedSubview(v) }
        findBar.spacing = 6
        findBar.isHidden = true

        notesButton.isBordered = false
        notesButton.font = .systemFont(ofSize: 12)
        hint.lineBreakMode = .byTruncatingTail
        hint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let toMessage = ActionButton("Add to Message", size: 12, tint: .controlAccentColor) { [weak self] in self?.notesToMessage() }
        toMessage.toolTip = "Put the comments in the message box"
        let draft = ActionButton("Draft as Attachment", size: 12, tint: Theme.ink) { [weak self] in self?.draftNotes() }
        draft.toolTip = "Write the comments into a review file and attach it to your next message"
        for v in [hint, notesButton, NSView(), draft, toMessage] { noteBar.addArrangedSubview(v) }
        noteBar.isHidden = true

        pdf.backgroundColor = .clear
        pdf.owner = self
        NotificationCenter.default.addObserver(self, selector: #selector(pageChanged), name: .PDFViewPageChanged, object: pdf)
        NotificationCenter.default.addObserver(self, selector: #selector(scaleChanged), name: .PDFViewScaleChanged, object: pdf)
        NotificationCenter.default.addObserver(self, selector: #selector(found(_:)), name: .PDFDocumentDidFindMatch, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(foundAll(_:)), name: .PDFDocumentDidEndFind, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(thumbsMoved), name: .PDFThumbnailViewDocumentEdited, object: thumbs)

        // Pages (dragged to another place, several with ⌘ or ⇧) or the document's own outline.
        thumbs.thumbnailSize = NSSize(width: 84, height: 110)
        thumbs.maximumNumberOfColumns = 1
        thumbs.allowsDragging = true
        thumbs.allowsMultipleSelection = true
        thumbs.backgroundColor = .clear
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("t"))
        outline.addTableColumn(col)
        outline.outlineTableColumn = col
        outline.headerView = nil
        outline.backgroundColor = .clear
        outline.dataSource = self
        outline.delegate = self
        outlineScroll.documentView = outline
        outlineScroll.drawsBackground = false
        outlineScroll.hasVerticalScroller = true
        outlineScroll.isHidden = true
        sideKind.selectedSegment = 0
        sideKind.controlSize = .small
        sideKind.target = self
        sideKind.action = #selector(sideChanged)
        for v in [sideKind, thumbs, outlineScroll] { v.translatesAutoresizingMaskIntoConstraints = false; side.addSubview(v) }
        var l = [side.widthAnchor.constraint(equalToConstant: 132), sideKind.topAnchor.constraint(equalTo: side.topAnchor, constant: 6), sideKind.centerXAnchor.constraint(equalTo: side.centerXAnchor)]
        for v in [thumbs, outlineScroll] { l += [v.topAnchor.constraint(equalTo: sideKind.bottomAnchor, constant: 6), v.leadingAnchor.constraint(equalTo: side.leadingAnchor), v.trailingAnchor.constraint(equalTo: side.trailingAnchor), v.bottomAnchor.constraint(equalTo: side.bottomAnchor)] }
        NSLayoutConstraint.activate(l)
        side.isHidden = true
        let body = NSStackView(views: [side, pdf]), card = RoundedClip()
        body.spacing = 0
        body.alignment = .top
        pin(body, in: card)
        for v in [side, pdf] as [NSView] { v.heightAnchor.constraint(equalTo: body.heightAnchor).isActive = true }
        show([bar, findBar, noteBar, card])
    }

    private func refresh() {
        guard let d = doc, saveButton != nil else { return }
        pageCount.stringValue = "of \(d.pageCount)"
        if let p = pdf.currentPage, pageField.currentEditor() == nil { pageField.stringValue = "\(d.index(for: p) + 1)" }
        saveButton.isEnabled = dirty
        undoButton.isEnabled = changes.canUndo
        redoButton.isEnabled = changes.canRedo
        annotateButton.contentTintColor = pdf.annotating ? .controlAccentColor : Theme.ink
        addButton.contentTintColor = pdf.tool != nil ? .controlAccentColor : Theme.ink
        noteBar.isHidden = !pdf.annotating && notes.isEmpty
        hint.isHidden = !notes.isEmpty
        for v in noteBar.arrangedSubviews where v !== hint { v.isHidden = notes.isEmpty }
        notesButton.menu = notesMenu()
    }
    private func say(_ t: String) { status.stringValue = t; status.toolTip = t }

    private func markItems() -> [NSMenuItem?] {
        let kinds: [(String, PDFAnnotationSubtype)] = [("Highlight", .highlight), ("Underline", .underline), ("Strikethrough", .strikeOut)]
        return kinds.map { t, k in ClosureMenuItem(t) { [weak self] in self?.markText(k) } } + [nil] + colorItems()
    }
    private func colorItems() -> [NSMenuItem?] {
        PDFDocView.colors.map { n, c in
            let i = ClosureMenuItem(n) { [weak self] in
                guard let self = self else { return }
                self.color = c
                if let a = self.pdf.selected { self.paint(a, c) }
            }
            i.image = NSImage(size: NSSize(width: 12, height: 12), flipped: false) { r in c.setFill(); NSBezierPath(ovalIn: r).fill(); return true }
            i.state = c == color ? .on : .off
            return i
        }
    }
    private func addItems() -> [NSMenuItem?] {
        let l: [(String, String, MarkingPDFView.Tool)] = [("Text", "textformat", .text), ("Note", "note.text", .note), ("Draw or Sign", "scribble", .draw), ("Rectangle", "rectangle", .rect), ("Oval", "circle", .oval), ("Line", "line.diagonal", .line), ("Arrow", "arrow.up.right", .arrow)]
        return l.map { t, s, k in let i = ClosureMenuItem(t, symbol: s) { [weak self] in self?.use(k) }; i.state = pdf.tool == k ? .on : .off; return i }
            + [ClosureMenuItem("Picture or Signature…", symbol: "photo") { [weak self] in self?.pickPicture() }, nil] + colorItems()
    }
    private func pageItems() -> [NSMenuItem?] {
        let n = picked.count, s = n == 1 ? "Page" : "\(n) Pages"
        let l: [NSMenuItem?] = [
            ClosureMenuItem("Rotate \(s) Right", symbol: "rotate.right") { [weak self] in self?.picked.forEach { self?.rotate($0, 90) } },
            ClosureMenuItem("Rotate \(s) Left", symbol: "rotate.left") { [weak self] in self?.picked.forEach { self?.rotate($0, -90) } },
            nil,
            ClosureMenuItem("Move \(s) Up") { [weak self] in self?.shift(-1) },
            ClosureMenuItem("Move \(s) Down") { [weak self] in self?.shift(1) },
            ClosureMenuItem("Duplicate \(s)", symbol: "plus.square.on.square") { [weak self] in guard let self = self else { return }; self.insert(self.picked.compactMap { $0.copy() as? PDFPage }) },
            ClosureMenuItem("Delete \(s)", symbol: "trash") { [weak self] in self?.deletePages() },
            nil,
            ClosureMenuItem("Insert Blank Page") { [weak self] in self?.insertBlank() },
            ClosureMenuItem("Insert Pages from a PDF or Picture…") { [weak self] in self?.insertFiles() },
            ClosureMenuItem("Extract \(s) to a New PDF…") { [weak self] in self?.extract() },
        ]
        if doc?.allowsDocumentChanges == false { l.dropLast().forEach { $0?.isEnabled = false } }
        return l
    }
    private func moreItems() -> [NSMenuItem?] {
        func mode(_ t: String, _ m: PDFDisplayMode) -> NSMenuItem { let i = ClosureMenuItem(t) { [weak self] in self?.pdf.displayMode = m }; i.state = pdf.displayMode == m ? .on : .off; return i }
        return [ClosureMenuItem("Show Full Screen", symbol: "play.rectangle") { [weak self] in self?.present() },
                ClosureMenuItem("Find…", symbol: "magnifyingglass") { [weak self] in self?.find(true) }, nil,
                ClosureMenuItem("Fit the Panel") { [weak self] in self?.pdf.autoScales = true },
                ClosureMenuItem("Actual Size") { [weak self] in self?.pdf.scaleFactor = 1 },
                ClosureMenuItem("Zoom In") { [weak self] in self?.pdf.zoomIn(nil) }, ClosureMenuItem("Zoom Out") { [weak self] in self?.pdf.zoomOut(nil) }, nil,
                mode("Continuous", .singlePageContinuous), mode("One Page", .singlePage), mode("Two Pages", .twoUpContinuous), nil,
                ClosureMenuItem("Undo") { [weak self] in self?.changes.undo() }, ClosureMenuItem("Redo") { [weak self] in self?.changes.redo() }, nil,
                ClosureMenuItem("Save a Copy…", symbol: "square.and.arrow.down") { [weak self] in self?.export("pdf") },
                ClosureMenuItem("Export This Page as PNG…") { [weak self] in self?.export("png") },
                ClosureMenuItem("Export the Text…") { [weak self] in self?.export("txt") },
                ClosureMenuItem("Print…", symbol: "printer") { [weak self] in if let s = self, let d = s.doc { Documents.printPDF(d, in: s.window) } }]
    }

    // -- moving around -----------------------------------------------------------------------

    @objc private func goToPage() { if let d = doc, let p = d.page(at: min(max(pageField.integerValue, 1), d.pageCount) - 1) { pdf.go(to: p) } }
    @objc private func pageChanged() { refresh() }
    @objc private func scaleChanged() { pdf.placeFrame() }
    private func toggleSide() { side.isHidden.toggle(); if !side.isHidden { thumbs.pdfView = pdf; order = pages } }
    @objc private func sideChanged() { let o = sideKind.selectedSegment == 1; outlineScroll.isHidden = !o; thumbs.isHidden = o; if o, doc?.outlineRoot == nil { say("This PDF has no outline.") } }

    func outlineView(_ v: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { ((item as? PDFOutline) ?? doc?.outlineRoot)?.numberOfChildren ?? 0 }
    func outlineView(_ v: NSOutlineView, child i: Int, ofItem item: Any?) -> Any { ((item as? PDFOutline) ?? doc?.outlineRoot)?.child(at: i) ?? PDFOutline() }
    func outlineView(_ v: NSOutlineView, isItemExpandable item: Any) -> Bool { ((item as? PDFOutline)?.numberOfChildren ?? 0) > 0 }
    func outlineView(_ v: NSOutlineView, viewFor c: NSTableColumn?, item: Any) -> NSView? {
        let l = makeLabel((item as? PDFOutline)?.label ?? "", size: 12)
        l.lineBreakMode = .byTruncatingTail
        l.toolTip = l.stringValue
        return l
    }
    func outlineViewSelectionDidChange(_ n: Notification) {
        guard let o = outline.item(atRow: outline.selectedRow) as? PDFOutline else { return }
        if let d = o.destination { pdf.go(to: d) } else if let a = o.action as? PDFActionGoTo { pdf.go(to: a.destination) }
    }

    private func find(_ on: Bool) {
        findBar.isHidden = !on
        if on { window?.makeFirstResponder(findField) } else { doc?.cancelFindString(); hits = []; pdf.highlightedSelections = nil; window?.makeFirstResponder(pdf) }
    }
    @objc private func lookFor() {
        let q = findField.stringValue
        if q.count > 0, q == asked, !hits.isEmpty { return step(1) }
        asked = q
        doc?.cancelFindString()
        hits = []; hit = 0
        pdf.highlightedSelections = nil
        findCount.stringValue = q.isEmpty ? "" : "Looking…"
        if !q.isEmpty { doc?.beginFindString(q, withOptions: [.caseInsensitive, .diacriticInsensitive]) }
    }
    private var asked = ""
    @objc private func found(_ n: Notification) {
        guard let d = n.object as? PDFDocument, d === doc, let s = n.userInfo?["PDFDocumentFoundSelection"] as? PDFSelection else { return }
        s.color = NSColor.systemYellow.withAlphaComponent(0.5)
        hits.append(s)
        if hits.count == 1 { step(0) } else if hits.count == 3000 { d.cancelFindString() }
    }
    @objc private func foundAll(_ n: Notification) {
        guard let d = n.object as? PDFDocument, d === doc else { return }
        pdf.highlightedSelections = hits.isEmpty ? nil : hits
        findCount.stringValue = hits.isEmpty ? (asked.isEmpty ? "" : "Not found") : "\(hit + 1) of \(hits.count)"
    }
    private func step(_ d: Int) {
        guard !hits.isEmpty else { return }
        hit = (hit + d + hits.count) % hits.count
        pdf.setCurrentSelection(hits[hit], animate: true)
        pdf.scrollSelectionToVisible(nil)
        findCount.stringValue = "\(hit + 1) of \(hits.count)"
    }
    func control(_ c: NSControl, textView: NSTextView, doCommandBy s: Selector) -> Bool {
        guard c === findField, s == #selector(NSResponder.cancelOperation(_:)) else { return false }
        find(false)
        return true
    }

    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        guard doc != nil, e.modifierFlags.contains(.command), let r = window?.firstResponder as? NSView, r.isDescendant(of: self) else { return super.performKeyEquivalent(with: e) }
        let typing = r is NSText
        switch e.charactersIgnoringModifiers?.lowercased() {
        case "s": save { _ in }
        case "f": find(true)
        case "g": step(e.modifierFlags.contains(.shift) ? -1 : 1)
        case "p": if let d = doc { Documents.printPDF(d, in: window) }
        case "z" where !typing: e.modifierFlags.contains(.shift) ? changes.redo() : changes.undo()
        case "=", "+": pdf.zoomIn(nil)
        case "-": pdf.zoomOut(nil)
        case "0": pdf.autoScales = true
        case "\r": present()
        default: return super.performKeyEquivalent(with: e)
        }
        return true
    }

    // -- changes: each knows how to undo itself ------------------------------------------------

    private func touched() {
        dirty = true
        say("Edited")
        // The undo manager closes its group when the event ends.
        DispatchQueue.main.async { [weak self] in self?.refresh(); self?.pdf.placeFrame() }
    }
    func add(_ a: PDFAnnotation, to p: PDFPage) {
        p.addAnnotation(a)
        changes.registerUndo(withTarget: self) { $0.remove(a, from: p) }
        touched()
    }
    func remove(_ a: PDFAnnotation, from p: PDFPage) {
        if pdf.selected === a { pdf.selected = nil }
        p.removeAnnotation(a)
        changes.registerUndo(withTarget: self) { $0.add(a, to: p) }
        touched()
    }
    func move(_ a: PDFAnnotation, to r: NSRect, from old: NSRect? = nil) {
        let was = old ?? a.bounds
        a.bounds = r
        changes.registerUndo(withTarget: self) { $0.move(a, to: was) }
        touched()
        redraw(a)
    }
    private func paint(_ a: PDFAnnotation, _ c: NSColor) {
        let text = a.type == "FreeText", was = text ? a.fontColor ?? .black : a.color
        if text { a.fontColor = c } else { a.color = c }
        changes.registerUndo(withTarget: self) { $0.paint(a, was) }
        touched()
        redraw(a)
    }
    private func word(_ a: PDFAnnotation, _ t: String) {
        let was = a.contents ?? "", box = a.bounds
        a.contents = t
        if a.type == "FreeText" { let s = PDFDocView.size(t, a.font); a.bounds = NSRect(x: box.minX, y: box.maxY - s.height, width: max(s.width, 20), height: s.height) }
        changes.registerUndo(withTarget: self) { $0.word(a, was) }
        touched()
        redraw(a)
    }
    /// PDFKit keeps the old picture of a mark until its page is told.
    private func redraw(_ a: PDFAnnotation) { if let p = a.page { p.removeAnnotation(a); p.addAnnotation(a) }; pdf.placeFrame() }

    private var pages: [PDFPage] { doc.map { d in (0..<d.pageCount).compactMap { d.page(at: $0) } } ?? [] }
    /// The pages chosen among the thumbnails, else the one on screen.
    private var picked: [PDFPage] {
        let l = side.isHidden ? [] : (thumbs.selectedPages ?? []), all = pages
        return l.count > 1 ? all.filter { p in l.contains { $0 === p } } : pdf.currentPage.map { [$0] } ?? []
    }
    func setPages(_ to: [PDFPage]) {
        guard let d = doc, !to.isEmpty else { return }
        let was = pages
        PDFDocView.arrange(d, to)
        order = to
        changes.registerUndo(withTarget: self) { $0.setPages(was) }
        pdf.layoutDocumentView()
        touched()
    }
    /// Only the pages out of place are taken out and put back.
    static func arrange(_ d: PDFDocument, _ to: [PDFPage]) {
        let keep = Set(to.map(ObjectIdentifier.init))
        for i in stride(from: d.pageCount - 1, through: 0, by: -1) { if let p = d.page(at: i), !keep.contains(ObjectIdentifier(p)) { d.removePage(at: i) } }
        for (i, p) in to.enumerated() where d.page(at: i) !== p {
            let at = d.index(for: p)
            if at != NSNotFound, at < d.pageCount, d.page(at: at) === p { d.removePage(at: at) }
            d.insert(p, at: i)
        }
    }
    @objc private func thumbsMoved() {
        // PDFKit has moved the pages itself: only the way back is kept.
        guard let was = order else { return }
        let now = pages
        order = now
        guard was.count != now.count || zip(was, now).contains(where: { $0 !== $1 }) else { return }
        changes.registerUndo(withTarget: self) { $0.setPages(was) }
        touched()
    }
    func rotate(_ p: PDFPage, _ by: Int) {
        p.rotation = (p.rotation + by + 360) % 360
        changes.registerUndo(withTarget: self) { $0.rotate(p, -by) }
        pdf.layoutDocumentView()
        touched()
    }
    private func shift(_ d: Int) {
        var all = pages
        let l = picked
        guard let first = l.first, let i = all.firstIndex(where: { $0 === first }) else { return }
        all.removeAll { p in l.contains { $0 === p } }
        all.insert(contentsOf: l, at: min(max(i + d, 0), all.count))
        setPages(all)
        pdf.go(to: first)
    }
    /// Puts pages after the current one.
    private func insert(_ l: [PDFPage]) {
        guard !l.isEmpty else { return }
        var all = pages
        let i = picked.last.flatMap { p in all.firstIndex { $0 === p } } ?? all.count - 1
        all.insert(contentsOf: l, at: i + 1)
        setPages(all)
        pdf.go(to: l[0])
    }
    func deletePages() {
        let l = picked, rest = pages.filter { p in !l.contains { $0 === p } }
        guard !rest.isEmpty else { return say("A PDF needs at least one page.") }
        setPages(rest)
    }
    private func insertBlank() {
        let p = PDFPage()
        if let b = pdf.currentPage?.bounds(for: .mediaBox) { p.setBounds(NSRect(origin: .zero, size: b.size), for: .mediaBox) }
        insert([p])
    }
    private func insertFiles() {
        let p = NSOpenPanel()
        p.allowedFileTypes = ["pdf", "png", "jpg", "jpeg", "heic", "tiff", "gif"]
        p.allowsMultipleSelection = true
        p.message = "Choose PDFs or pictures to put after this page"
        sheet(p) { [weak self] in
            guard let self = self else { return }
            var l: [PDFPage] = [], bad: [String] = []
            for u in p.urls {
                if u.pathExtension.lowercased() == "pdf", let d = PDFDocument(url: u), !d.isLocked { self.sources.append(d); l += (0..<d.pageCount).compactMap { d.page(at: $0)?.copy() as? PDFPage } }
                else if let i = NSImage(contentsOf: u), let g = PDFPage(image: i) { l.append(g) } else { bad.append(u.lastPathComponent) }
            }
            self.insert(l)
            if !bad.isEmpty { showError("Could not be read: " + bad.joined(separator: ", "), in: self.window) }
        }
    }
    private func extract() {
        let out = PDFDocument()
        for p in picked { if let c = p.copy() as? PDFPage { out.insert(c, at: out.pageCount) } }
        let p = panel(url.deletingPathExtension().lastPathComponent + " pages.pdf")
        sheet(p) { [weak self] in
            guard let u = p.url else { return }
            if out.write(to: u) { self?.say("Saved \(u.lastPathComponent)."); DocView.onOpen?(u) } else { showError("The pages could not be saved.", in: self?.window) }
        }
    }

    // -- marks -------------------------------------------------------------------------------

    var canMark: Bool {
        if doc?.allowsCommenting == false { say("Its author doesn't allow changes to this PDF."); return false }
        return true
    }
    func markText(_ kind: PDFAnnotationSubtype) {
        guard canMark else { return }
        guard let s = pdf.currentSelection, !(s.string ?? "").isEmpty else { return say("Select the text first.") }
        for line in s.selectionsByLine() {
            guard let p = line.pages.first else { continue }
            let a = PDFAnnotation(bounds: line.bounds(for: p), forType: kind, withProperties: nil)
            a.color = kind == .highlight ? color.withAlphaComponent(0.5) : color
            add(a, to: p)
        }
        pdf.clearSelection()
    }
    private func use(_ t: MarkingPDFView.Tool?) {
        guard t == nil || canMark else { return }
        annotate(false)
        pdf.tool = pdf.tool == t ? nil : t
        pdf.selected = nil
        if let t = pdf.tool { say(t == .draw ? "Draw on the page. Esc when you are done." : t == .text || t == .note ? "Click where it goes." : "Drag on the page.") } else { say("") }
        window?.makeFirstResponder(pdf)
        refresh()
    }
    func endTool() { if pdf.tool != nil { use(pdf.tool) } }

    static func size(_ t: String, _ f: NSFont?) -> NSSize {
        let r = (t as NSString).boundingRect(with: NSSize(width: 420, height: 4000), options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: f ?? NSFont.systemFont(ofSize: 14)])
        return NSSize(width: ceil(r.width) + 10, height: ceil(r.height) + 6)
    }

    /// A tool was used on the page, from one point to another.
    func place(_ tool: MarkingPDFView.Tool, on p: PDFPage, from a: NSPoint, to b: NSPoint, path: [NSPoint]) {
        let r = NSRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
        func shape(_ box: NSRect, _ k: PDFAnnotationSubtype) -> PDFAnnotation {
            let m = PDFAnnotation(bounds: box, forType: k, withProperties: nil), b = PDFBorder()
            b.lineWidth = 2
            m.border = b
            m.color = color
            return m
        }
        switch tool {
        case .text:
            ask("Text", at: NSRect(origin: a, size: NSSize(width: 2, height: 2)), on: p, button: "Add") { [weak self] t in
                guard let self = self, !t.isEmpty else { return }
                let f = NSFont(name: "Helvetica", size: 14) ?? .systemFont(ofSize: 14), s = PDFDocView.size(t, f)
                let m = PDFAnnotation(bounds: NSRect(x: a.x, y: a.y - s.height, width: s.width, height: s.height), forType: .freeText, withProperties: nil)
                m.contents = t
                m.font = f
                m.fontColor = self.color == PDFDocView.colors[0].1 ? .black : self.color
                m.color = .clear
                self.add(m, to: p)
                self.pdf.selected = m
            }
        case .note:
            ask("Note", at: NSRect(origin: a, size: NSSize(width: 2, height: 2)), on: p, button: "Add") { [weak self] t in
                guard let self = self, !t.isEmpty else { return }
                let m = PDFAnnotation(bounds: NSRect(x: a.x - 10, y: a.y - 10, width: 20, height: 20), forType: .text, withProperties: nil)
                m.contents = t
                m.iconType = .comment
                m.color = self.color
                self.add(m, to: p)
            }
        case .rect, .oval:
            guard r.width > 4, r.height > 4 else { return }
            add(shape(r, tool == .rect ? .square : .circle), to: p)
        case .line, .arrow:
            guard hypot(r.width, r.height) > 4 else { return }
            let box = r.insetBy(dx: -8, dy: -8), m = shape(box, .line)
            m.startPoint = NSPoint(x: a.x - box.minX, y: a.y - box.minY)
            m.endPoint = NSPoint(x: b.x - box.minX, y: b.y - box.minY)
            if tool == .arrow { m.endLineStyle = .closedArrow; m.interiorColor = color }
            add(m, to: p)
        case .draw:
            guard path.count > 1 else { return }
            let line = NSBezierPath()
            line.move(to: path[0])
            path.dropFirst().forEach { line.line(to: $0) }
            let box = line.bounds.insetBy(dx: -4, dy: -4), m = shape(box, .ink)
            line.transform(using: AffineTransform(translationByX: -box.minX, byY: -box.minY))
            m.add(line)
            add(m, to: p)
            return      // the pen stays in hand
        case .picture(let i):
            var box = r
            if r.width < 8 || r.height < 8 { let k = min(1, 220 / max(i.size.width, 1)); box = NSRect(x: a.x - i.size.width * k / 2, y: a.y - i.size.height * k / 2, width: i.size.width * k, height: i.size.height * k) }
            else { let k = min(r.width / i.size.width, r.height / i.size.height); box.size = NSSize(width: i.size.width * k, height: i.size.height * k) }
            let m = PictureStamp(i, box)
            add(m, to: p)
            pdf.selected = m
        }
        endTool()
    }
    private func pickPicture() {
        let p = NSOpenPanel()
        p.allowedFileTypes = ["png", "jpg", "jpeg", "heic", "tiff", "gif", "pdf"]
        p.message = "Choose a picture or a scan of your signature"
        sheet(p) { [weak self] in if let u = p.url, let i = NSImage(contentsOf: u), i.size.width > 0 { self?.use(.picture(i)) } }
    }
    /// Double-click: the words of a note or a text box.
    func editWords(_ a: PDFAnnotation) {
        guard canMark, let p = a.page else { return }
        ask(a.type == "FreeText" ? "Text" : "Note", at: a.bounds, on: p, button: "OK", start: a.contents ?? "") { [weak self] t in if t != a.contents { self?.word(a, t) } }
    }
    func markMenu(_ a: PDFAnnotation) -> NSMenu {
        makeMenu([ClosureMenuItem(a.type == "FreeText" ? "Edit Text…" : "Edit Note…") { [weak self] in self?.editWords(a) }, ClosureMenuItem("Delete", symbol: "trash") { [weak self] in if let p = a.page { self?.remove(a, from: p) } }, nil] + colorItems())
    }

    /// A box to type in, beside a place on a page.
    private func ask(_ title: String, at area: NSRect, on page: PDFPage, button: String, start: String = "", cancelled: (() -> Void)? = nil, _ done: @escaping (String) -> Void) {
        popover?.close()
        let field = NSTextField(string: start)
        field.placeholderString = button == "Comment" ? "What should change here?" : ""
        field.font = .systemFont(ofSize: 13)
        field.cell?.wraps = true
        field.cell?.isScrollable = false
        field.widthAnchor.constraint(equalToConstant: 280).isActive = true
        field.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        let head = makeLabel(String(title.prefix(140)) + (title.count > 140 ? "…" : ""), size: 11.5, color: Theme.inkSoft)
        head.maximumNumberOfLines = 3
        head.preferredMaxLayoutWidth = 280
        let pop = NSPopover()
        pop.behavior = .transient
        var kept = false
        let ok = pushButton(button, primary: true) { [weak pop] in
            kept = true
            done(field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
            pop?.close()
        }
        if let c = cancelled {
            var token: NSObjectProtocol?
            token = NotificationCenter.default.addObserver(forName: NSPopover.didCloseNotification, object: pop, queue: .main) { _ in
                if !kept { c() }
                token.map(NotificationCenter.default.removeObserver)
            }
        }
        let box = vstack([head, field, hstack([NSView(), pushButton("Cancel") { [weak pop] in pop?.close() }, ok], spacing: 8)], spacing: 8)
        box.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        let vc = NSViewController()
        vc.view = box
        pop.contentViewController = vc
        pop.show(relativeTo: pdf.convert(area, from: page).insetBy(dx: -2, dy: -2), of: pdf, preferredEdge: .maxY)
        popover = pop
        DispatchQueue.main.async { field.window?.makeFirstResponder(field) }
    }

    // -- comments for the agent ----------------------------------------------------------------

    private struct Note { let page: Int; let quote: String; let comment: String; let location: String; let marks: [PDFAnnotation] }
    private var notes: [Note] = []

    private func annotate(_ on: Bool) {
        if on { pdf.tool = nil; pdf.selected = nil }
        pdf.annotating = on
        refresh()
    }
    private func notesMenu() -> NSMenu {
        let m = makeMenu([NSMenuItem(title: "\(notes.count) comment\(notes.count == 1 ? "" : "s")", action: nil, keyEquivalent: "")])
        for (i, n) in notes.enumerated() {
            let item = NSMenuItem(title: "p. \(n.page): " + (n.comment.isEmpty ? "“" + n.quote.prefix(40) + "”" : String(n.comment.prefix(60))), action: nil, keyEquivalent: "")
            item.submenu = makeMenu([
                ClosureMenuItem("Go to Comment") { [weak self] in if let l = self?.notes, l.indices.contains(i), let a = l[i].marks.first, let p = a.page { self?.pdf.go(to: a.bounds, on: p) } },
                ClosureMenuItem("Remove Comment") { [weak self] in self?.dropNote(i) },
            ])
            m.addItem(item)
        }
        if notes.count > 1 { m.addItem(.separator()); m.addItem(ClosureMenuItem("Remove All Comments") { [weak self] in self?.dropNotes() }) }
        return m
    }
    private func dropNote(_ i: Int) {
        guard notes.indices.contains(i) else { return }
        for m in notes[i].marks { m.page?.removeAnnotation(m) }
        notes.remove(at: i)
        refresh()
    }
    private func dropNotes() { while !notes.isEmpty { dropNote(0) } }

    /// Text selected while annotating: ask for the comment beside it.
    func selectionDone() {
        guard pdf.annotating, let d = doc, let sel = pdf.currentSelection, let page = sel.pages.first,
              let quote = sel.string?.trimmingCharacters(in: .whitespacesAndNewlines), !quote.isEmpty else { return }
        ask("“\(quote)”", at: sel.bounds(for: page), on: page, button: "Comment") { [weak self] c in
            var marks: [PDFAnnotation] = []
            for line in sel.selectionsByLine() {
                guard let p = line.pages.first else { continue }
                let m = PDFAnnotation(bounds: line.bounds(for: p), forType: .highlight, withProperties: nil)
                m.color = NSColor.systemOrange.withAlphaComponent(0.4)
                p.addAnnotation(m)
                marks.append(m)
            }
            self?.notes.append(Note(page: d.index(for: page) + 1, quote: quote, comment: c, location: "", marks: marks))
            self?.pdf.clearSelection()
            self?.refresh()
        }
    }
    /// A box drawn while annotating: marked at once, gone if no comment is made.
    func regionDone(_ page: PDFPage, _ rect: NSRect) {
        guard pdf.annotating, let d = doc else { return }
        let all = page.bounds(for: .cropBox), n = d.index(for: page) + 1
        let quote = page.selection(for: rect)?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let place = String(format: "Page %d, region x=%.2f y=%.2f w=%.2f h=%.2f (fractions of the page, from its top left)", n,
                           (rect.minX - all.minX) / all.width, (all.maxY - rect.maxY) / all.height, rect.width / all.width, rect.height / all.height)
        let mark = PDFAnnotation(bounds: rect, forType: .square, withProperties: nil)
        mark.color = .systemOrange
        page.addAnnotation(mark)
        ask(quote.isEmpty ? "Region of page \(n)" : "“\(quote)”", at: rect, on: page, button: "Comment", cancelled: { page.removeAnnotation(mark) }) { [weak self] c in
            self?.notes.append(Note(page: n, quote: quote, comment: c, location: place, marks: [mark]))
            self?.refresh()
        }
    }
    private func notesToMessage() {
        for n in notes {
            DocView.onComment?(DocComment(file: url, place: "Page \(n.page)", quote: n.quote, text: n.comment.isEmpty ? "Revisit this part." : n.comment,
                                          context: (n.location.isEmpty ? "" : n.location + ". ") + "To change a PDF, change what it was made from and make it again, or edit the file with a script; the user's tab reloads it."))
        }
        dropNotes()
        annotate(false)
    }
    private func draftNotes() {
        Documents.draft(url, notes.map { ["page": $0.page, "quote": $0.quote, "comment": $0.comment, "location": $0.location] }) { p in p.map { DocView.onDraft?($0) } ?? NSSound.beep() }
    }

    /// Comments on a phrase of the open document (visual checks).
    func demo() {
        annotate(true)
        guard let p = doc?.page(at: 0) else { return }
        let b = p.bounds(for: .cropBox)
        regionDone(p, NSRect(x: b.minX + b.width * 0.2, y: b.midY, width: b.width * 0.5, height: b.height * 0.2))
    }

    // -- saving and exporting --------------------------------------------------------------------

    private struct Unwritten: LocalizedError { var errorDescription: String? { "PDFKit could not write the file." } }

    /// Writes the document without the comments meant for the agent.
    func write(to out: URL) throws {
        guard let d = doc else { return }
        let marks = notes.flatMap { $0.marks }.compactMap { m in m.page.map { (m, $0) } }
        marks.forEach { $1.removeAnnotation($0) }
        defer { marks.forEach { $1.addAnnotation($0) } }
        if !d.write(to: out) { throw Unwritten() }
    }
    override func save(_ done: @escaping (Bool) -> Void) {
        guard dirty, let d = doc else { return done(true) }
        guard !changedUnder() else { showError(changedWhy, in: window); return done(false) }
        window?.makeFirstResponder(pdf)     // a form field still being typed in
        let go = { [weak self] in
            guard let self = self else { return done(false) }
            do {
                try Documents.replace(self.url) { try self.write(to: $0) }
                self.dirty = false
                self.seen = Documents.modified(self.url)
                self.say("Saved")
                self.refresh()
                done(true)
            } catch { showError("“\(self.url.lastPathComponent)” was not saved: \(error.localizedDescription)", in: self.window); done(false) }
        }
        // Writing a signed or protected file again undoes what makes it signed or protected.
        let signed = (0..<d.pageCount).contains { d.page(at: $0)?.annotations.contains { $0.widgetFieldType == .signature && $0.widgetStringValue != nil } ?? false }
        guard d.isEncrypted || signed else { return go() }
        let a = NSAlert()
        a.messageText = signed ? "This PDF is signed." : "This PDF is protected."
        a.informativeText = signed ? "Saving changes makes its digital signature invalid. A copy leaves the signed file as it is." : "Saving changes may remove its password. A copy leaves this file as it is."
        for t in ["Save a Copy…", "Cancel", "Save Anyway"] { a.addButton(withTitle: t) }
        let end: (NSApplication.ModalResponse) -> Void = { [weak self] r in
            if r == .alertThirdButtonReturn { return go() }
            if r == .alertFirstButtonReturn { DispatchQueue.main.async { self?.export("pdf") } }
            done(false)
        }
        if let w = window { a.beginSheetModal(for: w, completionHandler: end) } else { end(a.runModal()) }
    }

    private func panel(_ name: String) -> NSSavePanel {
        let p = NSSavePanel()
        p.nameFieldStringValue = name
        p.directoryURL = url.deletingLastPathComponent()
        return p
    }
    private func sheet(_ p: NSSavePanel, _ go: @escaping () -> Void) {
        if let w = window { p.beginSheetModal(for: w) { if $0 == .OK { go() } } } else if p.runModal() == .OK { go() }
    }
    private func export(_ kind: String) {
        guard let d = doc else { return }
        let name = url.deletingPathExtension().lastPathComponent, page = pdf.currentPage ?? d.page(at: 0)
        let p = panel(kind == "pdf" ? name + " copy.pdf" : kind == "png" ? name + " page \(page.map { d.index(for: $0) + 1 } ?? 1).png" : name + ".txt")
        sheet(p) { [weak self] in
            guard let self = self, let out = p.url else { return }
            do {
                switch kind {
                case "pdf": try Documents.replace(out) { try self.write(to: $0) }
                case "png":
                    guard let i = page.map({ PDFDocView.image($0, width: 2000) }), let png = i.png(i.size) else { throw Unwritten() }
                    try png.write(to: out, options: .atomic)
                default: try (d.string ?? "").write(to: out, atomically: true, encoding: .utf8)
                }
                self.say("Exported \(out.lastPathComponent).")
            } catch { showError("Not exported: \(error.localizedDescription)", in: self.window) }
        }
    }
    static func image(_ p: PDFPage, width: CGFloat) -> NSImage {
        let b = p.bounds(for: .cropBox), t = p.rotation % 180 == 0 ? b.size : NSSize(width: b.height, height: b.width)
        return p.thumbnail(of: NSSize(width: width, height: width * t.height / max(t.width, 1)), for: .cropBox)
    }
    override func picture(_ done: @escaping (NSImage?) -> Void) { done(pdf.currentPage.map { PDFDocView.image($0, width: 1000) }) }

    private func present() {
        guard let d = doc, let screen = window?.screen ?? NSScreen.main else { return }
        let v = PresentingPDF(d, at: pdf.currentPage)
        v.enterFullScreenMode(screen, withOptions: [.fullScreenModeAllScreens: false])
        v.window?.makeFirstResponder(v)
    }
    override func closing() { popover?.close(); doc?.cancelFindString() }
    deinit { NotificationCenter.default.removeObserver(self) }
}

/// The pages, with tools to put marks on them. A mark that is clicked is selected: it can be moved, recoloured, deleted.
final class MarkingPDFView: PDFView {
    enum Tool: Equatable { case text, note, rect, oval, line, arrow, draw, picture(NSImage) }
    weak var owner: PDFDocView?
    var annotating = false
    var tool: Tool? { didSet { window?.invalidateCursorRects(for: self) } }
    var selected: PDFAnnotation? { didSet { placeFrame() } }
    private let frameBox = NSBox()
    private var opened = false

    /// PDFKit laid the pages out before the view had a size, which leaves it at the end of the file.
    override func layout() {
        super.layout()
        guard !opened, bounds.height > 50, let p = document?.page(at: 0) else { return }
        opened = true
        DispatchQueue.main.async { self.go(to: PDFDestination(page: p, at: NSPoint(x: 0, y: p.bounds(for: .cropBox).maxY))) }
    }

    /// The frame around the selected mark, which scrolls with the pages.
    func placeFrame() {
        guard let a = selected, let p = a.page, let d = documentView else { frameBox.removeFromSuperview(); return }
        if frameBox.superview !== d {
            frameBox.boxType = .custom
            frameBox.fillColor = .clear
            frameBox.borderColor = .controlAccentColor
            frameBox.borderWidth = 1.5
            d.addSubview(frameBox)
        }
        frameBox.frame = d.convert(convert(a.bounds, from: p), from: self).insetBy(dx: -3, dy: -3)
    }

    override func resetCursorRects() { if tool != nil { addCursorRect(bounds, cursor: .crosshair) } else { super.resetCursorRects() } }

    /// Follows the mouse until it is let go.
    private func track(_ body: (NSPoint) -> Void) {
        while let e = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) { body(convert(e.locationInWindow, from: nil)); if e.type == .leftMouseUp { break } }
    }
    /// A mark the user can take hold of: not a link, a form field, or a comment for the agent.
    private func mark(at p: NSPoint) -> PDFAnnotation? {
        guard let g = page(for: p, nearest: false), let a = g.annotation(at: convert(p, to: g)), !["Link", "Widget", "Popup"].contains(a.type ?? "") else { return nil }
        return a
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let from = convert(event.locationInWindow, from: nil)
        guard let page = page(for: from, nearest: false) else { selected = nil; return super.mouseDown(with: event) }
        if let t = tool { return draw(t, page, from) }
        if annotating {
            guard event.modifierFlags.contains(.option) || !areaOfInterest(for: from).contains(.textArea) else { return super.mouseDown(with: event) }
            let r = drag(page, from, .rect)
            if r.0.width > 6, r.0.height > 6 { owner?.regionDone(page, convert(r.0, to: page)) }
            return
        }
        guard let a = mark(at: from) else {
            selected = nil
            // ponytail: a click on a form field counts as a change; PDFKit doesn't tell when its value does.
            if page.annotation(at: convert(from, to: page))?.type == "Widget" { owner?.dirty = true }
            return super.mouseDown(with: event)
        }
        selected = a
        if event.clickCount == 2 { owner?.editWords(a); return }
        // Text marks stay on their text.
        guard !["Highlight", "Underline", "StrikeOut"].contains(a.type ?? "") else { return }
        let was = a.bounds, start = convert(from, to: page)
        var to = was
        track { p in
            let q = self.convert(p, to: page)
            to = was.offsetBy(dx: q.x - start.x, dy: q.y - start.y)
            self.frameBox.frame = (self.documentView?.convert(self.convert(to, from: page), from: self) ?? .zero).insetBy(dx: -3, dy: -3)
        }
        if hypot(to.minX - was.minX, to.minY - was.minY) > 1, owner?.canMark == true { owner?.move(a, to: to) } else { placeFrame() }
    }

    /// Shows what is being dragged out and returns its frame, where it ended, and the way there.
    private func drag(_ page: PDFPage, _ from: NSPoint, _ t: Tool) -> (NSRect, NSPoint, [NSPoint]) {
        let v = DragShape(frame: bounds), limit = convert(page.bounds(for: .cropBox), from: page)
        v.tool = t
        v.points = [from]
        addSubview(v)
        track { p in v.points.append(NSPoint(x: min(max(p.x, limit.minX), limit.maxX), y: min(max(p.y, limit.minY), limit.maxY))); v.needsDisplay = true }
        v.removeFromSuperview()
        let to = v.points.last ?? from
        return (NSRect(x: min(from.x, to.x), y: min(from.y, to.y), width: abs(to.x - from.x), height: abs(to.y - from.y)), to, v.points)
    }
    private func draw(_ t: Tool, _ page: PDFPage, _ from: NSPoint) {
        let r = drag(page, from, t)
        owner?.place(t, on: page, from: convert(from, to: page), to: convert(r.1, to: page), path: r.2.map { convert($0, to: page) })
    }

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        if annotating { owner?.selectionDone() }
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        guard let a = mark(at: convert(event.locationInWindow, from: nil)) else { return super.menu(for: event) }
        selected = a
        return owner?.markMenu(a)
    }
    override func keyDown(with e: NSEvent) {
        if e.keyCode == 53, tool != nil { owner?.endTool(); return }
        if [51, 117].contains(e.keyCode), let a = selected, let p = a.page { if owner?.canMark == true { owner?.remove(a, from: p) }; return }
        super.keyDown(with: e)
    }
}

/// What is being drawn, until it is on the page.
private final class DragShape: NSView {
    var tool = MarkingPDFView.Tool.rect
    var points: [NSPoint] = []
    override func draw(_ dirty: NSRect) {
        guard let a = points.first, let b = points.last else { return }
        let r = NSRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y)), p: NSBezierPath
        switch tool {
        case .draw: p = NSBezierPath(); p.move(to: a); points.forEach { p.line(to: $0) }
        case .line, .arrow: p = NSBezierPath(); p.move(to: a); p.line(to: b)
        case .oval: p = NSBezierPath(ovalIn: r)
        default: p = NSBezierPath(rect: r)
        }
        NSColor.controlAccentColor.setStroke()
        p.lineWidth = 2
        p.stroke()
    }
}

/// One page at a time over the whole screen.
private final class PresentingPDF: NSView {
    private let pdf = PDFView()
    init(_ d: PDFDocument, at p: PDFPage?) {
        super.init(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        pdf.document = d
        pdf.displayMode = .singlePage
        pdf.displaysPageBreaks = false
        pdf.backgroundColor = .black
        pdf.autoScales = true
        pdf.frame = bounds
        pdf.autoresizingMask = [.width, .height]
        addSubview(pdf)
        if let p = p { pdf.go(to: p) }
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override var acceptsFirstResponder: Bool { true }
    override func hitTest(_ p: NSPoint) -> NSView? { self }
    override func layout() { super.layout(); pdf.autoScales = true }
    override func mouseDown(with e: NSEvent) { e.locationInWindow.x < bounds.width / 3 ? pdf.goToPreviousPage(nil) : pdf.goToNextPage(nil) }
    override func keyDown(with e: NSEvent) {
        switch e.keyCode {
        case 53: exitFullScreenMode(options: nil)
        case 123, 126, 116, 51: pdf.goToPreviousPage(nil)
        case 124, 125, 121, 49, 36: e.keyCode == 49 && e.modifierFlags.contains(.shift) ? pdf.goToPreviousPage(nil) : pdf.goToNextPage(nil)
        case 115: pdf.goToFirstPage(nil)
        case 119: pdf.goToLastPage(nil)
        default: break
        }
    }
}
