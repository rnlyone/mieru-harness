// The conversation: messages, thinking, tool calls with their output, and notices.
// Rows are reused by item id, so a reply that is still being written only redraws itself.

import AppKit

final class TranscriptView: NSView {
    let scroll = NSScrollView()
    private let doc = FlippedView()
    private let stack = vstack([], spacing: 16)
    private let cards = vstack([], spacing: 12)
    private var rows: [String: RowView] = [:]
    private var order: [String] = []
    private var seqs: [(String, Int)] = []
    private var earlierHandler: (() -> Void)?
    let empty = NSStackView()
    /// Message actions.
    var onFeedback: ((Item, String) -> Void)?
    var onFork: ((Item) -> Void)?
    /// Rewind actions: Retry a reply, Edit or Rewind to a message of the user's.
    var onRetry: ((Item) -> Void)?
    /// Sends the edited text in place of the message; false when it cannot now (a turn runs).
    var onEdit: ((Item, String) -> Bool)?
    var onRewind: ((Item) -> Void)?
    /// Pins the message as a chapter (or unpins it): chapters list in the Info panel.
    var onPinChapter: ((Item) -> Void)?
    var chapterSeqs: Set<Int> = []
    var onOpenPath: ((String) -> Void)?
    /// Turns a path the agent gave (maybe relative to the workspace) into a full one.
    var resolvePath: ((String) -> String)?
    var onReport: ((Item) -> Void)?
    var feedback: [String: String] = [:]
    /// Error items already reported, by id: their button reads "Reported".
    var reported: Set<String> = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        stack.alignment = .centerX
        doc.addSubview(stack)
        doc.addSubview(cards)
        scroll.documentView = doc
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 8, left: 0, bottom: 20, right: 0)
        // Layer-backed all the way down: the rows are drawn once and moved by Core Animation, so
        // scrolling, and the bounce past either end, does not redraw every message on each frame.
        scroll.wantsLayer = true
        scroll.contentView.wantsLayer = true
        scroll.contentView.layerContentsRedrawPolicy = .onSetNeedsDisplay
        doc.wantsLayer = true
        doc.layerContentsRedrawPolicy = .onSetNeedsDisplay
        // While a finger or the bounce is moving the view, new text never yanks it to the end.
        NotificationCenter.default.addObserver(forName: NSScrollView.willStartLiveScrollNotification, object: scroll, queue: .main) { [weak self] _ in
            self?.liveScrolling = true
        }
        NotificationCenter.default.addObserver(forName: NSScrollView.didEndLiveScrollNotification, object: scroll, queue: .main) { [weak self] _ in
            self?.liveScrolling = false
        }
        // Earlier messages join above before the reader reaches them.
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: .main) { [weak self] _ in
            self?.fillAbove()
            self?.queueTrim()
        }
        doc.translatesAutoresizingMaskIntoConstraints = false
        pin(scroll, in: self)
        NSLayoutConstraint.activate([
            doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.topAnchor.constraint(equalTo: doc.topAnchor, constant: 8),
            stack.centerXAnchor.constraint(equalTo: doc.centerXAnchor),
            cards.topAnchor.constraint(equalTo: stack.bottomAnchor, constant: 14),
            cards.centerXAnchor.constraint(equalTo: doc.centerXAnchor),
            cards.widthAnchor.constraint(equalTo: stack.widthAnchor),
            cards.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
        ])
        columnWidth.priority = NSLayoutConstraint.Priority(999)
        columnWidth.isActive = true
        empty.orientation = .vertical
        empty.alignment = .centerX
        empty.spacing = 10
        empty.translatesAutoresizingMaskIntoConstraints = false
        addSubview(empty)
        NSLayoutConstraint.activate([
            empty.centerXAnchor.constraint(equalTo: centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -30),
            empty.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -60),
        ])
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    // The column's width is worked out from the pane's, and only the column holds it: nothing
    // ties it to the pane, so wide content is cut off and never widens the window. As a
    // low-priority wish it lost to the sum of many rows' own, and the column fell to 200 points.
    private lazy var columnWidth = stack.widthAnchor.constraint(equalToConstant: 780)
    override func setFrameSize(_ s: NSSize) {
        super.setFrameSize(s)
        columnWidth.constant = min(780, max(240, s.width - 56))
        queueTrim()
    }

    // A row more than two screens away gives up its contents and keeps only its height, and
    // gets them back within one screen: a long conversation lays out and weighs like a short one.
    private var trimQueued = false
    private func queueTrim() {
        guard !trimQueued else { return }
        trimQueued = true
        DispatchQueue.main.async { [weak self] in self?.trimQueued = false; self?.trim() }
    }

    private func trim() {
        guard window != nil, !rows.isEmpty else { return }
        layoutSubtreeIfNeeded()
        let seen = scroll.contentView.bounds, h = seen.height
        guard h > 0, stack.frame.width > 100 else { return }
        let near = seen.insetBy(dx: 0, dy: -h), far = seen.insetBy(dx: 0, dy: -2 * h)
        // VoiceOver reads the whole conversation, so nothing is taken from it.
        let keepAll = NSWorkspace.shared.isVoiceOverEnabled
        var wake: [RowView] = [], nap: [RowView] = []
        var anchor: (row: RowView, y: CGFloat)?
        for case let r as RowView in stack.arrangedSubviews {
            let f = r.convert(r.bounds, to: doc)
            if anchor == nil, f.maxY > seen.minY { anchor = (r, f.minY) }
            if r.asleep { if keepAll || f.intersects(near) { wake.append(r) } }
            else if !keepAll, !f.intersects(far), r.canNap { nap.append(r) }
        }
        guard !wake.isEmpty || !nap.isEmpty else { return }
        let follow = isAtEnd, height = doc.frame.height
        wake.forEach { $0.wake() }
        nap.forEach { $0.nap() }
        layoutSubtreeIfNeeded()
        // A row made again at another width has another height: the reader stays put.
        guard abs(doc.frame.height - height) > 0.5 else { return }
        if follow { return scrollToEnd() }
        guard let a = anchor else { return }
        let dy = a.row.convert(a.row.bounds, to: doc).minY - a.y
        if abs(dy) > 0.5 { scroll.contentView.scroll(to: NSPoint(x: 0, y: seen.minY + dy)); scroll.reflectScrolledClipView(scroll.contentView) }
    }

    var isAtEnd: Bool {
        guard let d = scroll.documentView else { return true }
        return scroll.contentView.bounds.maxY >= d.frame.height + scroll.contentInsets.bottom - 40
    }

    private(set) var liveScrolling = false

    private var filling = false
    /// Asks for earlier messages while less than two screens of them are left above.
    private func fillAbove() {
        guard !filling, let more = earlierHandler, !order.isEmpty,
              scroll.contentView.bounds.minY < scroll.contentView.bounds.height * 2 else { return }
        filling = true
        DispatchQueue.main.async { [weak self] in
            self?.earlierHandler = nil      // the next show() says whether there is more
            more()
            self?.filling = false
        }
    }

    func scrollToEnd() {
        guard !liveScrolling else { return }
        layoutSubtreeIfNeeded()
        guard let d = scroll.documentView else { return }
        let y = max(-scroll.contentInsets.top, d.frame.height + scroll.contentInsets.bottom - scroll.contentView.bounds.height)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    /// Scrolls to the first item at or after `seq`.
    func scrollTo(seq: Int) {
        guard let id = seqs.first(where: { $0.1 >= seq })?.0, let r = rows[id] else { return }
        layoutSubtreeIfNeeded()
        let y = r.convert(r.bounds, to: scroll.documentView).minY - 12
        scroll.contentView.scroll(to: NSPoint(x: 0, y: max(-scroll.contentInsets.top, y)))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    private var spinner: NSView?
    /// A spinner while a session's history loads; `MainWindow` shows it only when loading
    /// takes longer than half a second, so a quick open never flashes it.
    func setLoading(_ on: Bool) {
        if !on {
            guard let v = spinner else { return }
            spinner = nil
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.12; v.animator().alphaValue = 0 }, completionHandler: { v.removeFromSuperview() })
            return
        }
        guard spinner == nil else { return }
        let p = NSProgressIndicator()
        p.style = .spinning
        p.controlSize = .regular
        p.isIndeterminate = true
        p.startAnimation(nil)
        let label = makeLabel("Loading conversation…", size: 12.5, color: Theme.inkSoft)
        let box = vstack([p, label], spacing: 10)
        box.alignment = .centerX
        box.translatesAutoresizingMaskIntoConstraints = false
        box.setAccessibilityElement(true)
        box.setAccessibilityRole(.progressIndicator)
        box.setAccessibilityLabel("Loading conversation")
        addSubview(box)
        box.centerXAnchor.constraint(equalTo: centerXAnchor).isActive = true
        box.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -20).isActive = true
        box.alphaValue = 0
        NSAnimationContext.runAnimationGroup { $0.duration = 0.18; box.animator().alphaValue = 1 }
        spinner = box
    }

    /// "just now", "5 minutes ago", "2 hours ago", "3 days ago", or the date for older ones.
    static func ago(_ ms: Double) -> String {
        let d = Date(timeIntervalSince1970: ms > 1e11 ? ms / 1000 : ms)
        let s = Date().timeIntervalSince(d)
        func n(_ v: Int, _ unit: String) -> String { "\(v) \(unit)\(v == 1 ? "" : "s") ago" }
        switch s {
        case ..<60: return "just now"
        case ..<3600: return n(Int(s / 60), "minute")
        case ..<86400: return n(Int(s / 3600), "hour")
        case ..<(86400 * 7): return n(Int(s / 86400), "day")
        default: return DateFormatter.localizedString(from: d, dateStyle: .medium, timeStyle: .none)
        }
    }

    // -- selection actions --------------------------------------------------------------------

    /// Text selected in a message: ask about it in a side chat, or quote it in the reply box.
    var onAskSide: ((String) -> Void)?
    var onQuote: ((String) -> Void)?
    private var selectionBar: NSView?
    private var selectionWatch: Any?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let w = selectionWatch { NSEvent.removeMonitor(w); selectionWatch = nil }
        guard window != nil else { return }
        selectionWatch = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .rightMouseDown, .keyDown, .scrollWheel]) { [weak self] e in
            guard let self = self, e.window === self.window else { return e }
            if e.type == .rightMouseDown || (e.type == .leftMouseDown && e.modifierFlags.contains(.control)) {
                return self.showSelectionMenu(e) ? nil : e
            }
            switch e.type {
            case .leftMouseUp:
                DispatchQueue.main.async { self.showSelectionBar() }
            case .leftMouseDown:
                if let bar = self.selectionBar, bar.bounds.contains(bar.convert(e.locationInWindow, from: nil)) { break }
                self.hideSelectionBar()
            default:
                self.hideSelectionBar()
            }
            return e
        }
    }

    /// The selection, when it is inside a message of this transcript.
    private func selected() -> (text: String, rect: NSRect)? {
        guard let tv = window?.firstResponder as? NSTextView, tv.isFieldEditor || !tv.isEditable,
              ((tv.delegate as? NSView) ?? tv).isDescendant(of: doc) else { return nil }
        let r = tv.selectedRange()
        guard r.length > 0, let lm = tv.layoutManager, let tc = tv.textContainer else { return nil }
        let text = (tv.string as NSString).substring(with: r).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let glyphs = lm.glyphRange(forCharacterRange: r, actualCharacterRange: nil)
        var box = lm.boundingRect(forGlyphRange: glyphs, in: tc)
        box.origin.x += tv.textContainerOrigin.x
        box.origin.y += tv.textContainerOrigin.y
        return (text, convert(box, from: tv))
    }

    /// A right-click on selected text: the selection bar's actions, and Copy.
    private func showSelectionMenu(_ e: NSEvent) -> Bool {
        guard let sel = selected(), let tv = window?.firstResponder as? NSTextView,
              tv.bounds.contains(tv.convert(e.locationInWindow, from: nil)) else { return false }
        hideSelectionBar()
        let copy = ClosureMenuItem("Copy", symbol: "doc.on.doc") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(sel.text, forType: .string) }
        NSMenu.popUpContextMenu(makeMenu([
            onQuote == nil ? copy : ClosureMenuItem("Quote in Reply", symbol: "text.quote") { [weak self] in self?.onQuote?(sel.text) },
            onAskSide == nil ? nil : ClosureMenuItem("Ask in Side Chat", symbol: "bubble.left.and.bubble.right") { [weak self] in self?.onAskSide?(sel.text) },
        ] + (onQuote == nil ? [] : [nil, copy])), with: e, for: tv)
        return true
    }

    private func showSelectionBar() {
        hideSelectionBar()
        guard let sel = selected() else { return }
        showSelectionBar(for: sel)
    }

    private func showSelectionBar(for sel: (text: String, rect: NSRect)) {
        let ask = ActionButton("Ask in side chat", symbol: "bubble.left.and.bubble.right", size: 12, tint: Theme.ink) { [weak self] in
            self?.hideSelectionBar(); self?.onAskSide?(sel.text)
        }
        let quote = ActionButton("Quote", symbol: "text.quote", size: 12, tint: Theme.ink) { [weak self] in
            self?.hideSelectionBar(); self?.onQuote?(sel.text)
        }
        let line = NSBox()
        line.boxType = .custom
        line.borderWidth = 0
        line.fillColor = Theme.hairline
        line.widthAnchor.constraint(equalToConstant: 1).isActive = true
        line.heightAnchor.constraint(equalToConstant: 16).isActive = true
        let bar = FillView(Theme.solid, radius: 9, border: Theme.hairline)
        bar.shadow = NSShadow()
        bar.layer?.shadowColor = NSColor.black.withAlphaComponent(0.18).cgColor
        bar.layer?.shadowRadius = 8
        bar.layer?.shadowOpacity = 1
        bar.layer?.shadowOffset = CGSize(width: 0, height: -2)
        let row = hstack([ask, line, quote], spacing: 4)
        row.alignment = .centerY
        pin(row, in: bar, NSEdgeInsets(top: 3, left: 4, bottom: 3, right: 4))
        bar.setAccessibilityRole(.toolbar)
        bar.setAccessibilityLabel("Selected text")
        addSubview(bar)
        bar.layoutSubtreeIfNeeded()
        let size = bar.fittingSize
        // Above the selection when there is room, else under it; always inside the view.
        var y = sel.rect.maxY + 6
        if y + size.height > bounds.maxY - 4 { y = sel.rect.minY - size.height - 6 }
        let x = min(max(8, sel.rect.midX - size.width / 2), bounds.width - size.width - 8)
        bar.frame = NSRect(x: x, y: max(4, y), width: size.width, height: size.height)
        bar.alphaValue = 0
        NSAnimationContext.runAnimationGroup { $0.duration = 0.12; bar.animator().alphaValue = 1 }
        selectionBar = bar
    }

    /// Selects a few words of the last selectable message and shows the bar (visual checks).
    func demoSelection() {
        func fields(_ v: NSView) -> [NSTextField] { (v as? NSTextField).map { $0.isSelectable ? [$0] : [] } ?? v.subviews.flatMap(fields) }
        let all = fields(doc)
        guard let f = all.last(where: { $0.stringValue.count > 30 && $0.visibleRect.height > 10 }) else { FileHandle.standardError.write(("demo: no field of \(all.count)\n").data(using: .utf8)!); return }
        // An app in the background has no key window and so no field editor: show the bar
        // for the field's first line, as a selection there would.
        let r = convert(f.bounds, from: f)
        showSelectionBar(for: (String(f.stringValue.prefix(24)), NSRect(x: r.minX, y: r.maxY - 18, width: 160, height: 18)))
    }

    private func hideSelectionBar() {
        selectionBar?.removeFromSuperview()
        selectionBar = nil
    }

    func clear() {
        hideSelectionBar()
        setLoading(false)
        for (_, r) in rows { r.removeFromSuperview() }
        rows = [:]
        order = []
        earlierHandler = nil
        setCards([])
    }

    func show(_ items: [Item], hasMore: Bool, loadEarlier: (() -> Void)?) {
        // Two items with one id would share a row, and a stack view throws on a view added twice.
        var seen = Set<String>()
        let items = TranscriptView.grouped(items).filter { seen.insert($0.id).inserted }
        let follow = isAtEnd
        let firstBefore = order.first(where: { rows[$0] != nil })
        let oldTop = firstBefore.flatMap { rows[$0]?.frame.minY }
        earlierHandler = hasMore ? loadEarlier : nil
        var next: [String: RowView] = [:]
        // The last text of each reply gets the reply's actions.
        var lastText: [String: String] = [:]
        for it in items where it.kind == .text && !it.live { lastText[it.messageId] = it.id }
        var views: [NSView] = []
        for it in items {
            var it = it
            if it.kind == .text, !it.live, lastText[it.messageId] == it.id { it.messageId = "!" + it.messageId }
            let row = rows[it.id] ?? RowView(owner: self)
            row.update(it)
            next[it.id] = row
            views.append(row)
        }
        for (id, r) in rows where next[id] == nil { r.removeFromSuperview() }
        rows = next
        order = items.map { $0.id }
        seqs = items.map { ($0.id, $0.seq) }
        // Re-seat the arranged views in order without rebuilding them.
        for v in stack.arrangedSubviews where !views.contains(v) { stack.removeArrangedSubview(v); v.removeFromSuperview() }
        for (i, v) in views.enumerated() {
            if i < stack.arrangedSubviews.count, stack.arrangedSubviews[i] === v { continue }
            if v.superview === stack { stack.removeArrangedSubview(v) }
            stack.insertArrangedSubview(v, at: i)
            v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        empty.isHidden = !items.isEmpty
        if follow { scrollToEnd() }
        else if let id = firstBefore, let old = oldTop, let r = rows[id] {
            // Older messages were added above: keep the reader where they were.
            layoutSubtreeIfNeeded()
            let dy = r.frame.minY - old
            if dy > 1 { scroll.contentView.scroll(to: NSPoint(x: 0, y: scroll.contentView.bounds.minY + dy)); scroll.reflectScrolledClipView(scroll.contentView) }
        }
        trim()   // rows just made above have their height now, and need no more than that
        fillAbove()
    }

    /// Folds each run of thinking, tool calls and retries into one `.group` item, so a
    /// turn reads "Ran 3 commands, read 2 files" with the steps one click away.
    /// A group's id is the turn's user message plus its place in the turn, so it keeps
    /// its expanded state when the live reply turns into the saved one.
    static func grouped(_ items: [Item]) -> [Item] {
        var out: [Item] = [], run: [Item] = []
        var turn = "start", index = 0, turnTime: Double = 0
        func flush() {
            guard !run.isEmpty else { return }
            var g = Item(id: "g:\(turn)#\(index)", kind: .group, seq: run[0].seq)
            g.children = run
            // From the turn's start (or its first step) when that is later than the message: a
            // message held in the queue, or one that is not listed, must not count from earlier.
            g.time = max(turnTime, run.first(where: { $0.time > 0 })?.time ?? 0)
            g.live = run.contains { $0.live }
            out.append(g)
            run = []
            index += 1
        }
        var lastTime: Double = 0
        for var it in items {
            // A reply without its own time takes the latest one before it (for its time label).
            if it.time > 0 { lastTime = max(lastTime, it.time) } else if it.kind != .user { it.time = lastTime }
            let step = it.kind == .thought || it.kind == .tool || (it.kind == .notice && it.name == "retry")
            if step { run.append(it); continue }
            flush()
            if it.kind == .user { turn = it.id; index = 0; turnTime = it.time }
            out.append(it)
        }
        flush()
        return out
    }

    /// Interactive cards under the transcript: approvals, questions, plan review.
    func setCards(_ views: [NSView]) {
        let follow = isAtEnd
        cards.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for v in views { addFull(v, to: cards) }
        if follow || !views.isEmpty { scrollToEnd() }
    }

}

/// One transcript item.
final class RowView: NSView {
    private weak var owner: TranscriptView?
    private var item = Item(id: "", kind: .notice)
    private var signature = ""
    private var expanded = false
    private var showAll = false
    /// A group's step rows, reused so each keeps its own expanded state.
    private var childRows: [String: RowView] = [:]

    init(owner: TranscriptView?) {
        self.owner = owner
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    /// What a live row changes in place: a thought's text field, a reply's block views.
    private weak var thoughtField: NSTextField?
    private var textStack: NSStackView?
    private var textBlocks: [Markdown.Block] = []

    /// Holds the row's height while its contents are gone.
    private var held: NSLayoutConstraint?
    var asleep: Bool { held != nil }
    /// Not while it is being written, open, edited or has the selection.
    var canNap: Bool {
        !asleep && !item.live && !expanded && editing == nil
            && !((window?.firstResponder as? NSView)?.isDescendant(of: self) ?? false)
    }
    func nap() {
        let h = heightAnchor.constraint(equalToConstant: frame.height)
        subviews.forEach { $0.removeFromSuperview() }
        textStack = nil
        textBlocks = []
        childRows = [:]
        h.isActive = true
        held = h
    }
    func wake() { if asleep { rebuild() } }

    func update(_ it: Item) {
        let grows = it.live && (it.kind == .thought || it.kind == .text)
        var sig = "\(it.kind)|\(it.attachments.count)|\(grows ? 0 : it.text.count)|\(it.status)|\(it.output.count)|\(it.argsText.count)|\(it.messageId)|\(it.live)|\(owner?.feedback[it.messageId.replacingOccurrences(of: "!", with: "")] ?? "")|\(owner?.reported.contains(it.id) == true)|\(owner?.chapterSeqs.contains(it.seq) == true)"
        if it.kind == .group {
            // Collapsed, only the summary matters; open, every step does.
            sig += "|" + RowView.groupTitle(it.children).title + "|\(RowView.groupState(it.children))"
            if expanded { sig += "|" + it.children.map { "\($0.id):\($0.status)" }.joined(separator: ",") }
        }
        if sig == signature {
            let old = item.text.utf8.count
            item = it
            if it.kind == .group, expanded { for s in it.children { childRows[s.id]?.update(s) } }
            else if grows, old != it.text.utf8.count {
                if it.kind == .text { fillText() } else { thoughtField?.attributedStringValue = plain(it.text, size: 13, color: Theme.inkSoft) }
            }
            return
        }
        item = it
        signature = sig
        rebuild()
    }

    private func rebuild() {
        held?.isActive = false
        held = nil
        subviews.forEach { $0.removeFromSuperview() }
        switch item.kind {
        case .user: buildUser()
        case .text: buildText()
        case .thought: buildFold(title: item.live ? "Thinking…" : "Thought", icon: "brain", status: "", body: plain(item.text, size: 13, color: Theme.inkSoft))
        case .tool: buildTool()
        case .approval: buildApproval()
        case .notice where item.name == "retry":
            buildFold(title: item.text, icon: "arrow.clockwise", status: "", body: item.code.isEmpty ? nil : plain("Code: " + item.code, size: 12, color: Theme.inkSoft))
        case .notice, .compaction: buildNotice(error: false)
        case .error: buildNotice(error: true)
        case .group: buildGroup()
        case .deliverables: buildDeliverables()
        case .divider: break
        }
    }

    // -- groups of steps ----------------------------------------------------------

    /// "Ran 3 commands, read 2 files"; "Thinking…" or the running tool while live.
    static func groupTitle(_ steps: [Item]) -> (title: String, live: Bool) {
        if let last = steps.last, last.live || last.status == "running" || last.status == "writing" || last.status == "waiting" {
            if last.kind == .thought { return ("Thinking…", true) }
            if last.kind == .tool {
                let t = ToolText.title(last)
                return ((t.detail.isEmpty ? t.verb : "\(t.verb) \(t.detail)") + (last.status == "waiting" ? " (waiting for approval)" : "…"), true)
            }
        }
        var counts: [String: Int] = [:]
        var order: [String] = []
        func add(_ k: String) { if counts[k] == nil { order.append(k) }; counts[k, default: 0] += 1 }
        for s in steps where s.kind == .tool {
            switch s.name {
            case "bash", "pwsh": add("command")
            case "read", "read_image": add("read")
            case "write", "edit": add("edit")
            case "glob", "grep": add("search")
            case "web_search": add("web")
            case "web_fetch": add("fetch")
            case "subagent", "subagent_fork": add("agent")
            case "todo_write": add("todo")
            default: add("tool")
            }
        }
        func n(_ k: String, _ one: String, _ many: String) -> String { counts[k]! == 1 ? one : many.replacingOccurrences(of: "#", with: "\(counts[k]!)") }
        var parts: [String] = order.map { k in
            switch k {
            case "command": return n(k, "ran a command", "ran # commands")
            case "read": return n(k, "read a file", "read # files")
            case "edit": return n(k, "edited a file", "edited # files")
            case "search": return n(k, "searched the code", "searched the code # times")
            case "web": return n(k, "searched the web", "searched the web # times")
            case "fetch": return n(k, "fetched a page", "fetched # pages")
            case "agent": return n(k, "ran an agent", "ran # agents")
            case "todo": return "updated the to-dos"
            default: return n(k, "used a tool", "used # tools")
            }
        }
        let retries = steps.filter { $0.kind == .notice && $0.name == "retry" }.count
        if retries > 0 { parts.append(retries == 1 ? "retried once" : "retried \(retries) times") }
        if parts.isEmpty { return ("Thought", false) }
        let failed = steps.filter { $0.kind == .tool && $0.status == "error" }.count
        if failed > 0 { parts.append(failed == 1 ? "1 failed" : "\(failed) failed") }
        var title = parts.joined(separator: ", ")
        title = title.prefix(1).uppercased() + title.dropFirst()
        return (title, false)
    }

    /// error, stopped, live or done, for the summary's icon.
    private static let fileThumbs: NSCache<NSString, NSImage> = { let c = NSCache<NSString, NSImage>(); c.countLimit = 60; return c }()
    /// Arguments of a tool that name the file it is about.
    static let pathKeys = ["path", "file_path", "filePath", "output", "outputPath", "out", "destination", "target"]
    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "bmp", "tiff"]

    /// The last three pictures the steps made: images in tool results, and image files
    /// the tools wrote or saved, when they exist.
    static func stepImages(_ steps: [Item], resolve: ((String) -> String)?) -> [(image: NSImage, path: String?)] {
        var out: [(image: NSImage, path: String?)] = []
        var seen = Set<String>()
        for s in steps where s.kind == .tool {
            for a in s.attachments { if let img = AttachmentThumb.load(a) { out.append((img, AttachmentThumb.path(a))) } }
            for key in pathKeys {
                guard let raw = s.args[key] as? String, imageExtensions.contains((raw as NSString).pathExtension.lowercased()) else { continue }
                let abs = resolve?((raw as NSString).expandingTildeInPath) ?? raw
                guard !seen.contains(abs), let attrs = try? FileManager.default.attributesOfItem(atPath: abs),
                      let date = attrs[.modificationDate] as? Date else { continue }
                seen.insert(abs)
                let key = "\(abs)|\(date.timeIntervalSince1970)" as NSString
                if let hit = fileThumbs.object(forKey: key) { out.append((hit, abs)); continue }
                guard (attrs[.size] as? Int ?? 0) < 40_000_000, let img = NSImage(contentsOfFile: abs) else { continue }
                fileThumbs.setObject(img, forKey: key)
                out.append((img, abs))
            }
        }
        return Array(out.suffix(3))
    }

    static func groupState(_ steps: [Item]) -> String {
        if groupTitle(steps).live { return "live" }
        if steps.contains(where: { $0.kind == .tool && $0.status == "error" }) { return "error" }
        if steps.contains(where: { $0.kind == .tool && $0.status == "stopped" }) { return "stopped" }
        return "done"
    }

    private func buildGroup() {
        let steps = item.children
        let (title, _) = RowView.groupTitle(steps)
        let state = RowView.groupState(steps)
        // Running: the Mieru mark, a sheen on the title, and the time since the message.
        let live = state == "live"
        let since: Date? = live ? (item.time > 0 ? Date(timeIntervalSince1970: item.time / 1000) : RowView.firstSeen(item.id)) : nil
        let shots = RowView.stepImages(steps, resolve: owner?.resolvePath)
        let line = StepHeader(title: title, expanded: expanded, live: live, since: since,
                              thumbs: shots.map { $0.image }, onThumb: { [weak self] i in
            guard shots.indices.contains(i) else { return }
            ImageViewer.show(shots[i].image, path: shots[i].path, title: "Step image", in: self?.window)
        }) { [weak self] in self?.toggle() }
        let stack = vstack([line], spacing: 8)
        line.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor).isActive = true
        if expanded {
            // The steps, indented under a thin rule; each one opens on its own.
            let list = vstack([], spacing: 8)
            var next: [String: RowView] = [:]
            for s in steps {
                let r = childRows[s.id] ?? RowView(owner: owner)
                r.update(s)
                next[s.id] = r
                addFull(r, to: list)
            }
            childRows = next
            let rule = FillView(Theme.hairline, radius: 1)
            rule.translatesAutoresizingMaskIntoConstraints = false
            rule.widthAnchor.constraint(equalToConstant: 2).isActive = true
            let body = NSView()
            body.translatesAutoresizingMaskIntoConstraints = false
            body.addSubview(rule)
            list.translatesAutoresizingMaskIntoConstraints = false
            body.addSubview(list)
            NSLayoutConstraint.activate([
                rule.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 4),
                rule.topAnchor.constraint(equalTo: body.topAnchor),
                rule.bottomAnchor.constraint(equalTo: body.bottomAnchor),
                list.leadingAnchor.constraint(equalTo: rule.trailingAnchor, constant: 12),
                list.trailingAnchor.constraint(equalTo: body.trailingAnchor),
                list.topAnchor.constraint(equalTo: body.topAnchor),
                list.bottomAnchor.constraint(equalTo: body.bottomAnchor),
            ])
            addFull(body, to: stack)
        }
        pin(stack, in: self)
    }

    /// The message being rewritten in its bubble, as typed so far.
    private var editing: String?
    func edit(_ text: String?) {
        editing = text
        rebuild()
        if text != nil, let tv = editorText { window?.makeFirstResponder(tv); tv.setSelectedRange(NSRange(location: (tv.string as NSString).length, length: 0)) }
    }
    private weak var editorText: ComposerText?

    /// The bubble as an editor: Return or Send sends it again from here, Esc or Cancel leaves it as it was.
    private func buildEditor() -> NSView {
        let it = item
        let tv = ComposerText()
        tv.setUp()
        tv.placeholder = ""
        tv.string = editing ?? ""
        tv.setAccessibilityLabel("Edit message")
        editorText = tv
        let scroll = NSScrollView()
        scroll.documentView = tv
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let height = scroll.heightAnchor.constraint(equalToConstant: 24)
        height.isActive = true
        let send = { [weak self, weak tv] in
            let t = tv?.string.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard let self = self, !t.isEmpty || !it.attachments.isEmpty, self.owner?.onEdit?(it, t) == true else { return }
            self.edit(nil)
        }
        let sendButton = pushButton("Send", send)
        sendButton.bezelColor = .controlAccentColor
        tv.onSend = send
        tv.onCancel = { [weak self] in self?.edit(nil) }
        let fit = { [weak self, weak tv, weak height] in
            guard let tv = tv else { return }
            self?.editing = tv.string
            height?.constant = tv.fittingHeight(max: 320)
        }
        tv.onChange = fit
        DispatchQueue.main.async(execute: fit)   // once it has its width
        let note = makeLabel("Replaces everything after it.", size: 11.5, color: Theme.inkSoft)
        note.lineBreakMode = .byTruncatingTail
        note.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let buttons = hstack([note, NSView(), pushButton("Cancel") { [weak self] in self?.edit(nil) }, sendButton], spacing: 8)
        let box = vstack([], spacing: 8)
        addFull(scroll, to: box)
        addFull(buttons, to: box)
        let card = FillView(Theme.bubble, radius: 16, border: Theme.hairline)
        pin(box, in: card, NSEdgeInsets(top: 9, left: 10, bottom: 10, right: 10))
        return card
    }

    /// The message as Claude shows it: pictures and files above, the text in a soft bubble,
    /// and its time underneath.
    private func buildUser() {
        let it = item
        let column = NSStackView()
        column.orientation = .vertical
        column.alignment = .trailing
        column.spacing = 6
        let images = it.attachments.filter { $0.str("block") == "image" }
        let files = it.attachments.filter { $0.str("block") != "image" }
        if !images.isEmpty {
            let row = hstack(images.prefix(4).map { a -> NSView in
                let t = AttachmentThumb(a)
                t.onOpenPath = { [weak self] p in self?.owner?.onOpenPath?(p) }
                return t
            }, spacing: 6)
            row.alignment = .bottom
            column.addArrangedSubview(row)
            if images.count > 4 { column.addArrangedSubview(makeLabel("+\(images.count - 4) more", size: 11.5, color: Theme.inkSoft)) }
        }
        if !files.isEmpty {
            let chips = files.map { f -> NSView in
                let chip = FillView(Theme.bubble, radius: 10)
                chip.translatesAutoresizingMaskIntoConstraints = false
                let icon = NSImageView(image: fileIcon(f.str("name") ?? "file", isDir: false))
                icon.widthAnchor.constraint(equalToConstant: 18).isActive = true
                icon.heightAnchor.constraint(equalToConstant: 18).isActive = true
                let name = makeLabel(f.str("name") ?? "File", size: 12.5)
                name.lineBreakMode = .byTruncatingMiddle
                name.widthAnchor.constraint(lessThanOrEqualToConstant: 220).isActive = true
                pin(hstack([icon, name], spacing: 7), in: chip, NSEdgeInsets(top: 7, left: 9, bottom: 7, right: 11))
                return chip
            }
            let row = hstack(chips, spacing: 6)
            for c in chips { c.setContentHuggingPriority(.required, for: .horizontal) }
            row.setHuggingPriority(.required, for: .horizontal)
            column.addArrangedSubview(row)
        }
        var bubble: NSView?, wide: NSLayoutConstraint?
        if editing != nil {
            let editor = buildEditor()
            column.addArrangedSubview(editor)
            wide = editor.widthAnchor.constraint(equalTo: widthAnchor)
            wide?.priority = NSLayoutConstraint.Priority(490)
        } else if !it.text.isEmpty {
            let b = FillView(Theme.bubble, radius: 16)
            pin(selectable(plain(it.text, size: 14, color: Theme.ink)), in: b, NSEdgeInsets(top: 9, left: 14, bottom: 9, right: 14))
            column.addArrangedSubview(b)
            bubble = b
        }
        // Underneath: when it was sent, Copy and Fork.
        let copy = ActionButton("", symbol: "doc.on.doc", size: 11) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(it.text, forType: .string) }
        copy.toolTip = "Copy"
        let fork = ActionButton("", symbol: "arrow.triangle.branch", size: 11) { [weak self] in self?.owner?.onFork?(it) }
        fork.toolTip = "Fork from here"
        let pinned = owner?.chapterSeqs.contains(it.seq) ?? false
        let pinButton = ActionButton("", symbol: pinned ? "bookmark.fill" : "bookmark", size: 11) { [weak self] in self?.owner?.onPinChapter?(it) }
        pinButton.toolTip = pinned ? "Unpin chapter" : "Pin as a chapter"
        let edit = ActionButton("", symbol: "pencil", size: 11) { [weak self] in self?.edit(it.text) }
        edit.toolTip = "Edit and send again"
        let rewind = ActionButton("", symbol: "arrow.uturn.backward", size: 11) { [weak self] in self?.owner?.onRewind?(it) }
        rewind.toolTip = "Rewind: remove this message and what came after"
        var meta: [NSView] = []
        if it.time > 0 { meta.append(makeLabel(TranscriptView.ago(it.time), size: 11.5, color: Theme.inkSoft)) }
        meta += [copy, edit, rewind, fork, pinButton]
        // Not yet in the session (still on its way) or being edited: nothing to act on.
        if editing == nil, !it.live { column.addArrangedSubview(hstack(meta, spacing: 2)) }
        column.translatesAutoresizingMaskIntoConstraints = false
        addSubview(column)
        wide?.isActive = true   // only now do both views share a parent
        NSLayoutConstraint.activate([
            column.topAnchor.constraint(equalTo: topAnchor),
            column.bottomAnchor.constraint(equalTo: bottomAnchor),
            column.trailingAnchor.constraint(equalTo: trailingAnchor),
            column.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: editing == nil ? 80 : 0),
        ])
        guard !it.live else { return }
        bubble?.menu = makeMenu([
            ClosureMenuItem("Copy", symbol: "doc.on.doc") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(it.text, forType: .string) },
            ClosureMenuItem("Edit", symbol: "pencil") { [weak self] in self?.edit(it.text) },
            ClosureMenuItem("Rewind to Here", symbol: "arrow.uturn.backward") { [weak self] in self?.owner?.onRewind?(it) },
            ClosureMenuItem("Fork from Here", symbol: "arrow.triangle.branch") { [weak self] in self?.owner?.onFork?(it) },
            ClosureMenuItem(pinned ? "Unpin Chapter" : "Pin as a Chapter", symbol: "bookmark") { [weak self] in self?.owner?.onPinChapter?(it) },
        ])
    }

    /// Files the agent made, as cards: open in the side panel on click, Download beside.
    private func buildDeliverables() {
        let cards = item.attachments.map { f -> NSView in
            DeliverableCard(path: owner?.resolvePath?(f.str("path") ?? "") ?? (f.str("path") ?? ""), description: f.str("description") ?? "",
                            open: { [weak self] p in self?.owner?.onOpenPath?(p) })
        }
        let grid = vstack([], spacing: 8)
        // ponytail: decided when the row is made; a panel dragged wider later keeps one column until the chat is opened again.
        let across = (owner?.bounds.width ?? 0) < 640 ? 1 : 2
        var i = 0
        while i < cards.count {
            let pair = Array(cards[i..<min(i + across, cards.count)])
            let row = NSStackView(views: across == 2 && pair.count == 1 ? pair + [NSView()] : pair)
            row.orientation = .horizontal
            row.distribution = .fillEqually
            row.spacing = 8
            addFull(row, to: grid)
            i += across
        }
        pin(grid, in: self)
    }

    private func buildText() {
        let stack = vstack([], spacing: 10)
        textStack = stack
        textBlocks = []
        fillText()
        if item.messageId.hasPrefix("!") {
            let id = String(item.messageId.dropFirst())
            let it = item
            let rating = owner?.feedback[id]
            let copy = ActionButton("", symbol: "doc.on.doc", size: 11) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(it.text, forType: .string) }
            copy.toolTip = "Copy"
            let up = ActionButton("", symbol: rating == "positive" ? "hand.thumbsup.fill" : "hand.thumbsup", size: 11) { [weak self] in self?.owner?.onFeedback?(it, "positive") }
            up.toolTip = "Good response"
            let down = ActionButton("", symbol: rating == "negative" ? "hand.thumbsdown.fill" : "hand.thumbsdown", size: 11) { [weak self] in self?.owner?.onFeedback?(it, "negative") }
            down.toolTip = "Bad response"
            let fork = ActionButton("", symbol: "arrow.triangle.branch", size: 11) { [weak self] in self?.owner?.onFork?(it) }
            fork.toolTip = "Fork from here"
            let pinned = owner?.chapterSeqs.contains(it.seq) ?? false
            let pinButton = ActionButton("", symbol: pinned ? "bookmark.fill" : "bookmark", size: 11) { [weak self] in self?.owner?.onPinChapter?(it) }
            pinButton.toolTip = pinned ? "Unpin chapter" : "Pin as a chapter"
            let retry = ActionButton("", symbol: "arrow.clockwise", size: 11) { [weak self] in self?.owner?.onRetry?(it) }
            retry.toolTip = "Retry: ask for this reply again"
            var actions: [NSView] = [copy, retry, up, down, fork, pinButton]
            if it.time > 0 {
                let when = makeLabel(TranscriptView.ago(it.time), size: 11.5, color: Theme.inkSoft)
                when.toolTip = DateFormatter.localizedString(from: Date(timeIntervalSince1970: it.time / 1000), dateStyle: .medium, timeStyle: .short)
                when.setContentHuggingPriority(.required, for: .horizontal)
                actions.append(when)
            }
            actions.append(NSView())
            let row = hstack(actions, spacing: 2)
            if actions.count > 7 { row.setCustomSpacing(8, after: pinButton) }
            row.alignment = .centerY
            stack.addArrangedSubview(row)
        }
        pin(stack, in: self)
    }

    /// The reply's blocks, keeping the views of those that did not change: while a reply is
    /// written, only its last block is made again.
    private func fillText() {
        guard let stack = textStack else { return }
        let blocks = Markdown.blocks(item.text)
        let same = zip(blocks, textBlocks).prefix { $0 == $1 }.count
        for v in stack.arrangedSubviews.dropFirst(same) { v.removeFromSuperview() }
        for block in blocks.dropFirst(same) {
            switch block {
            case .text(let s): addFull(linked(s), to: stack)
            case .code(let s, let lang): addFull(CodeBlockView(s, language: lang), to: stack)
            case .table(let rows): addFull(TableBlockView(rows) { [weak self] cell in self?.linked(cell) ?? selectable(cell) }, to: stack)
            }
        }
        textBlocks = blocks
    }

    /// Prose with file paths in `[label](<path>)` links made clickable.
    fileprivate func linked(_ s: NSAttributedString) -> NSTextField {
        let m = NSMutableAttributedString(attributedString: s)
        let re = try! NSRegularExpression(pattern: "\\[([^\\]]+)\\]\\(<?([^)>]+)>?\\)")
        for match in re.matches(in: m.string, range: NSRange(location: 0, length: m.length)).reversed() {
            let label = (m.string as NSString).substring(with: match.range(at: 1))
            let target = (m.string as NSString).substring(with: match.range(at: 2))
            var attrs = m.attributes(at: match.range.location, effectiveRange: nil)
            if target.contains("://") {
                attrs[.link] = URL(string: target) as Any
            } else {
                // A path relative to the workspace (out/video.mp4), ~/…, or absolute.
                var path = target.replacingOccurrences(of: "#L[0-9-L]+$", with: "", options: .regularExpression)
                path = path.removingPercentEncoding ?? path
                if path.hasPrefix("~") { path = (path as NSString).expandingTildeInPath }
                path = owner?.resolvePath?(path) ?? path
                attrs[.link] = URL(fileURLWithPath: path) as Any
            }
            for (k, v) in LinkField.style { attrs[k] = v }
            m.replaceCharacters(in: match.range, with: NSAttributedString(string: label, attributes: attrs))
        }
        let bare = try! NSRegularExpression(pattern: "https?://[^\\s<>()\\[\\]\"'`]+[^\\s<>()\\[\\]\"'`.,;:!?]")
        for match in bare.matches(in: m.string, range: NSRange(location: 0, length: m.length)) {
            guard m.attribute(.link, at: match.range.location, effectiveRange: nil) == nil,
                  let u = URL(string: (m.string as NSString).substring(with: match.range)) else { continue }
            m.addAttributes(LinkField.style.merging([.link: u]) { a, _ in a }, range: match.range)
        }
        let f = selectable(m)
        return f
    }

    private func buildFold(title: String, icon: String, status: String, body: NSAttributedString?, extra: [NSView] = []) {
        let button = NSButton(title: " " + title.components(separatedBy: "\n")[0], target: self, action: #selector(toggle))
        button.image = symbol(icon, status, size: 12)
        button.imagePosition = .imageLeading
        button.isBordered = false
        button.contentTintColor = status == "error" ? .systemRed : Theme.inkSoft
        button.font = .systemFont(ofSize: 12.5, weight: .medium)
        button.lineBreakMode = .byTruncatingTail
        button.alignment = .left
        button.isEnabled = body != nil || !extra.isEmpty
        button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        button.toolTip = title
        button.setAccessibilityLabel([title, status].filter { !$0.isEmpty }.joined(separator: ", "))
        let stack = vstack([button], spacing: 6)
        button.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor).isActive = true
        if expanded {
            if let b = body, b.length > 0 { let f = selectable(b); thoughtField = f; addFull(f, to: stack) }
            for v in extra { addFull(v, to: stack) }
        }
        pin(stack, in: self)
    }

    private func buildTool() {
        let t = ToolText.title(item)
        let icon: String
        switch item.status {
        case "done": icon = "checkmark.circle"
        case "error": icon = "xmark.octagon"
        case "waiting": icon = "hand.raised"
        case "stopped": icon = "stop.circle"
        default: icon = "circle.dotted"
        }
        var extra: [NSView] = []
        if item.name == "edit", let old = item.args.str("old_string"), let new = item.args.str("new_string") {
            let diff = old.components(separatedBy: "\n").map { "- " + $0 } + new.components(separatedBy: "\n").map { "+ " + $0 }
            extra.append(CodeBlockView(diff.joined(separator: "\n"), language: "diff", header: false))
        }
        if item.name == "todo_write", let todos = item.args["todos"] as? [J] {
            extra.append(selectable(todoText(todos)))
        }
        if let body = ToolText.body(item), !body.isEmpty {
            let lang: String
            switch item.name {
            case "bash": lang = "bash"
            case "pwsh": lang = "powershell"
            case "write": lang = Highlighter.language(forPath: item.args.str("file_path") ?? "")
            case "workflow": lang = "javascript"
            case "subagent", "subagent_fork", "exit_plan_mode": lang = "markdown"
            default: lang = "json"
            }
            extra.append(CodeBlockView(body, language: lang, header: false))
        }
        if let p = item.args.str("file_path"), ["read", "write", "edit", "read_image"].contains(item.name) {
            let open = ActionButton(p, symbol: "arrow.up.forward.square", size: 11) { [weak self] in self?.owner?.onOpenPath?(p) }
            open.lineBreakMode = .byTruncatingMiddle
            extra.append(open)
        }
        if !item.output.isEmpty {
            let limit = 6000
            let shown = showAll || item.output.count <= limit ? item.output : String(item.output.prefix(limit)) + "\n…"
            extra.append(CodeBlockView(shown, language: nil, header: false, tint: item.status == "error" ? CodeTheme.error : CodeTheme.muted))
            if item.output.count > limit && !showAll {
                extra.append(ActionButton("Show all \(item.output.count) characters", size: 11) { [weak self] in self?.showAll = true; self?.rebuild() })
            }
        }
        let title = t.detail.isEmpty ? t.verb : "\(t.verb)  ·  \(t.detail)"
        buildFold(title: item.status == "writing" ? title + " …" : title, icon: icon, status: item.status, body: nil, extra: extra)
    }

    private func buildApproval() {
        let outcome: String
        switch item.status {
        case "asked": outcome = "Waiting for your approval"
        case "allowed-once": outcome = "Allowed once"
        case "rejected": outcome = "Rejected"
        case "cancelled": outcome = "Approval cancelled"
        case "unavailable": outcome = "Approval unavailable"
        default: outcome = item.status
        }
        let text = NSMutableAttributedString(attributedString: plain("\(humanize(item.name)): \(outcome)", size: 12, color: Theme.inkSoft, weight: .medium))
        if !item.text.isEmpty { text.append(plain("\n" + item.text, size: 12, color: Theme.inkSoft)) }
        let icon = NSImageView(image: symbol("hand.raised", "approval", size: 12))
        icon.contentTintColor = Theme.inkSoft
        let row = hstack([icon, selectable(text)], spacing: 6)
        row.alignment = .top
        pin(row, in: self)
    }

    private func buildNotice(error: Bool) {
        let card = FillView(error ? NSColor.systemRed.withAlphaComponent(0.12) : Theme.fillStrong, radius: 12, border: error ? NSColor.systemRed.withAlphaComponent(0.4) : Theme.hairline)
        let text = NSMutableAttributedString(attributedString: plain(item.text, size: 13, color: error ? .systemRed : Theme.ink))
        if error, let hint = RowView.hint(for: item) { text.append(plain("\n" + hint, size: 12, color: Theme.inkSoft)) }
        guard error else {
            pin(selectable(text), in: card, NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14))
            pin(card, in: self)
            return
        }
        let it = item
        let done = owner?.reported.contains(it.id) == true
        let report = ActionButton(done ? "Reported" : "Report Bug", symbol: done ? "checkmark" : "ladybug", size: 11.5, tint: Theme.ink) { [weak self] in
            self?.owner?.onReport?(it)
        }
        report.isEnabled = !done
        report.toolTip = done ? "This problem was sent to the Mieru developers" : "Send this error and the engine log to the Mieru developers"
        let message = selectable(text)
        let row = hstack([message, report], spacing: 10)
        row.alignment = .top
        message.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        report.setContentHuggingPriority(.required, for: .horizontal)
        pin(row, in: card, NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 10))
        pin(card, in: self)
    }

    /// A plain-words explanation for failures people hit often.
    static func hint(for it: Item) -> String? {
        let code = it.code.uppercased()
        if code.hasPrefix("TRANSPORT") || it.text.contains("transport failed") {
            return "The connection to DeepSeek dropped, even after retrying. Check your internet connection or proxy, then send your message again. If it fails again right away in this session only, start a new session and use Report Bug so the cause can be traced."
        }
        if code.hasPrefix("TIMEOUT") || it.text.contains("idle timeout") {
            return "DeepSeek stopped answering partway through. Send your message again; if it keeps happening, report it."
        }
        if code.hasPrefix("RATE_LIMIT") { return "DeepSeek is limiting requests right now. Wait a moment and try again." }
        return nil
    }

    @objc private func toggle() { expanded.toggle(); rebuild() }

    /// When a live group was first shown, for turns whose message has no time.
    private static var seen: [String: Date] = [:]
    static func firstSeen(_ id: String) -> Date {
        if let d = seen[id] { return d }
        let d = Date()
        seen[id] = d
        return d
    }
}

func todoText(_ todos: [J]) -> NSAttributedString {
    let s = NSMutableAttributedString()
    for t in todos {
        let status = t.str("status") ?? "pending"
        let mark = status == "completed" ? "✓" : status == "in_progress" ? "▸" : "○"
        let color = status == "completed" ? Theme.inkSoft : Theme.ink
        let text = t.str("content") ?? t.str("title") ?? t.str("text") ?? ""
        let a = NSMutableAttributedString(attributedString: plain("\(mark)  \(text)\n", size: 13, color: color, weight: status == "in_progress" ? .semibold : .regular))
        if status == "completed" { a.addAttribute(.strikethroughStyle, value: 1, range: NSRange(location: 3, length: a.length - 4)) }
        s.append(a)
    }
    return s
}

// ---------------------------------------------------------------------------
// Trajectory: every event of the session log, for inspection.
// ---------------------------------------------------------------------------

final class TrajectoryView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private let table = NSTableView()
    private var events: [J] = []
    private let detail: NSTextView
    private let detailScroll: NSScrollView
    private let filter = NSSearchField()
    private var shown: [J] = []

    override init(frame: NSRect) {
        (detailScroll, detail) = textArea(NSAttributedString())
        super.init(frame: frame)
        for (id, title, w) in [("seq", "#", 50.0), ("type", "Event", 200.0), ("summary", "Summary", 400.0)] {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            c.title = title
            c.width = CGFloat(w)
            table.addTableColumn(c)
        }
        table.dataSource = self
        table.delegate = self
        table.usesAlternatingRowBackgroundColors = false
        table.backgroundColor = .clear
        table.rowHeight = 20
        let tableScroll = NSScrollView()
        tableScroll.documentView = table
        tableScroll.hasVerticalScroller = true
        tableScroll.drawsBackground = false
        tableScroll.translatesAutoresizingMaskIntoConstraints = false
        filter.placeholderString = "Filter events"
        filter.target = self
        filter.action = #selector(refilter)
        filter.translatesAutoresizingMaskIntoConstraints = false
        let split = NSSplitView()
        split.isVertical = false
        split.dividerStyle = .thin
        split.addArrangedSubview(tableScroll)
        split.addArrangedSubview(detailScroll)
        split.translatesAutoresizingMaskIntoConstraints = false
        addSubview(filter)
        addSubview(split)
        NSLayoutConstraint.activate([
            filter.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            filter.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            filter.widthAnchor.constraint(equalToConstant: 260),
            split.topAnchor.constraint(equalTo: filter.bottomAnchor, constant: 8),
            split.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            split.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            split.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            tableScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 160),
        ])
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ events: [J]) {
        self.events = events
        refilter()
    }
    @objc private func refilter() {
        let q = filter.stringValue.lowercased()
        shown = q.isEmpty ? events : events.filter { ($0.str("type") ?? "").lowercased().contains(q) || jsonText($0["data"]).lowercased().contains(q) }
        table.reloadData()
    }
    func numberOfRows(in tableView: NSTableView) -> Int { shown.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let e = shown[row]
        let text: String
        switch tableColumn?.identifier.rawValue {
        case "seq": text = "\(e.int("seq") ?? 0)"
        case "type": text = e.str("type") ?? ""
        default: text = String(jsonText(e["data"]).prefix(300))
        }
        let l = makeLabel(text, size: 11.5, color: tableColumn?.identifier.rawValue == "summary" ? Theme.inkSoft : Theme.ink)
        if tableColumn?.identifier.rawValue != "summary" { l.font = .monospacedSystemFont(ofSize: 11, weight: .regular) }
        return l
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard shown.indices.contains(table.selectedRow) else { return }
        detail.textStorage?.setAttributedString(plain(jsonText(shown[table.selectedRow], pretty: true), size: 11.5, mono: true))
    }
}

/// A picture attached to a message, read from the harness's attachment store.
final class AttachmentThumb: NSView {
    init(_ a: J) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        let image = NSImageView()
        image.imageScaling = .scaleProportionallyUpOrDown
        image.image = AttachmentThumb.load(a)
        let w = CGFloat(a.num("width") ?? Double(image.image?.size.width ?? 240))
        let h = CGFloat(a.num("height") ?? Double(image.image?.size.height ?? 160))
        // At most 260 wide and 200 tall, keeping the shape.
        let scale = min(1, 260 / max(w, 1), 200 / max(h, 1))
        let size = NSSize(width: max(60, (w * scale).rounded()), height: max(44, (h * scale).rounded()))
        pin(image, in: self)
        widthAnchor.constraint(equalToConstant: size.width).isActive = true
        heightAnchor.constraint(equalToConstant: size.height).isActive = true
        toolTip = a.str("name")
        attachment = a
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(a.str("name") ?? "Image")
        if image.image == nil {
            let icon = NSImageView(image: symbol("photo", "Image", size: 22))
            icon.contentTintColor = Theme.inkSoft
            icon.translatesAutoresizingMaskIntoConstraints = false
            addSubview(icon)
            icon.centerXAnchor.constraint(equalTo: centerXAnchor).isActive = true
            icon.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
        }
        viewDidChangeEffectiveAppearance()
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    private var attachment: J = [:]
    /// Click: the picture full size, or its file in the side panel's preview.
    var onOpenPath: ((String) -> Void)?
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        if let img = AttachmentThumb.load(attachment) { ImageViewer.show(img, path: AttachmentThumb.path(attachment), title: attachment.str("name") ?? "Image", in: window); return }
        if let p = AttachmentThumb.path(attachment), let open = onOpenPath { open(p) }
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override func viewDidChangeEffectiveAppearance() {
        let saved = NSAppearance.current
        NSAppearance.current = effectiveAppearance
        layer?.borderColor = Theme.hairline.cgColor
        layer?.backgroundColor = Theme.bubble.cgColor
        NSAppearance.current = saved
    }

    /// The file an attachment points at, when it has one (Ante attachments do).
    static func path(_ a: J) -> String? {
        let p = a.str("path") ?? a.obj("attachment")?.str("path")
        return p.flatMap { exists($0) ? $0 : nil }
    }

    private static var cache = NSCache<NSString, NSImage>()
    /// `sha256:ab12…` lives at attachments/v1/objects/ab/ab12….
    static func load(_ a: J) -> NSImage? {
        if let p = path(a) {
            if let hit = cache.object(forKey: p as NSString) { return hit }
            guard let img = NSImage(contentsOfFile: p) else { return nil }
            cache.setObject(img, forKey: p as NSString)
            return img
        }
        guard let id = a.str("attachmentId") else { return nil }
        if let hit = cache.object(forKey: id as NSString) { return hit }
        let hex = id.components(separatedBy: ":").last ?? id
        guard hex.count > 2 else { return nil }
        let base = dshHome() + "/attachments/v1/"
        for dir in ["objects", "file-objects"] {
            let path = base + dir + "/" + hex.prefix(2) + "/" + hex
            if let img = NSImage(contentsOfFile: path) { cache.setObject(img, forKey: id as NSString); return img }
        }
        return nil
    }
}

/// One presented file: icon, name, what it is, and Download with a menu of other ways
/// to open it.
final class DeliverableCard: NSView {
    private let path: String
    private let open: (String) -> Void
    private var hovering = false { didSet { refresh() } }
    private var area: NSTrackingArea?

    init(path: String, description: String, open: @escaping (String) -> Void) {
        self.path = path
        self.open = open
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        let exists = FileManager.default.fileExists(atPath: path)
        // Slides are a presentation to the user, not a JSON file.
        var name = (path as NSString).lastPathComponent, description = description
        if deck, case .success(let d) = Deck.read(URL(fileURLWithPath: path)) {
            let n = d.objs("slides").count
            name = d.str("title").flatMap { $0.isEmpty ? nil : $0 } ?? Deck.name(URL(fileURLWithPath: path))
            description = "Mieru Slides, \(n) slide\(n == 1 ? "" : "s")"
        }
        let icon = NSImageView(image: deck ? symbol("play.rectangle", "Slides", size: 22) : exists ? NSWorkspace.shared.icon(forFile: path) : fileIcon(name, isDir: false))
        if !deck { icon.image?.size = NSSize(width: 32, height: 32) }
        icon.widthAnchor.constraint(equalToConstant: 32).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 32).isActive = true
        let title = makeLabel(name, size: 13, weight: .medium)
        title.lineBreakMode = .byTruncatingMiddle
        let sub = makeLabel(exists ? (description.isEmpty ? (path as NSString).deletingLastPathComponent : description) : "File no longer exists", size: 11.5, color: Theme.inkSoft)
        sub.lineBreakMode = .byTruncatingTail
        for l in [title, sub] { l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        let text = vstack([title, sub], spacing: 2)
        let download = ActionButton("", symbol: "arrow.down.to.line", size: 12) { [weak self] in self?.download() }
        download.toolTip = "Download to your Downloads folder"
        download.isEnabled = exists
        let more = ActionButton("", symbol: "chevron.down", size: 9) {}
        more.toolTip = "More"
        more.setHandler { [weak self, weak more] in
            guard let self = self, let b = more else { return }
            self.actionsMenu(exists).popUp(positioning: nil, at: NSPoint(x: 0, y: b.bounds.height + 4), in: b)
        }
        let control = FillView(Theme.fill, radius: 7, border: Theme.hairline)
        pin(hstack([download, more], spacing: 2), in: control, NSEdgeInsets(top: 4, left: 7, bottom: 4, right: 6))
        let row = hstack([icon, text, NSView(), control], spacing: 10)
        pin(row, in: self, NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 10))
        toolTip = path
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(name + (description.isEmpty ? "" : ", " + description))
        refresh()
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    private var deck: Bool { path.lowercased().hasSuffix(".deck.json") }

    private func exportDeck(_ kind: String) {
        let file = URL(fileURLWithPath: path)
        guard case .success(let d) = Deck.read(file) else { return showError("The slides could not be read.", in: window) }
        let p = NSSavePanel()
        p.nameFieldStringValue = Deck.name(file) + "." + kind
        p.directoryURL = file.deletingLastPathComponent()
        let go: (NSApplication.ModalResponse) -> Void = { [weak self] r in
            guard r == .OK, let out = p.url else { return }
            DeckBridge.shared.write(kind: kind, d, file, slide: 0, to: out) { e in
                if let e = e { showError(e, in: self?.window) } else { NSWorkspace.shared.activateFileViewerSelecting([out]) }
            }
        }
        if let w = window { p.beginSheetModal(for: w, completionHandler: go) } else { go(p.runModal()) }
    }

    private func actionsMenu(_ exists: Bool) -> NSMenu {
        let p = path
        let items: [NSMenuItem?] = (deck ? [
            ClosureMenuItem("Open", symbol: "eye") { [weak self] in self?.open(p) },
            ClosureMenuItem("Present", symbol: "play.rectangle") { [weak self] in self?.open("present:" + p) },
            ClosureMenuItem("Export as PDF…") { [weak self] in self?.exportDeck("pdf") },
            ClosureMenuItem("Export as PowerPoint…") { [weak self] in self?.exportDeck("pptx") },
        ] : [
            ClosureMenuItem("Preview", symbol: "eye") { [weak self] in self?.open(p) },
            ClosureMenuItem("Open with Default App", symbol: "arrow.up.forward.app") { NSWorkspace.shared.open(URL(fileURLWithPath: p)) },
        ]) + [
            ClosureMenuItem("Show in Finder", symbol: "folder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)]) },
            nil,
            ClosureMenuItem("Download", symbol: "arrow.down.to.line") { [weak self] in self?.download() },
            ClosureMenuItem("Save As…", symbol: "square.and.arrow.down") { [weak self] in self?.saveAs() },
            ClosureMenuItem("Copy Path", symbol: "doc.on.doc") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(p, forType: .string) },
        ]
        let m = makeMenu(items)
        if !exists { for i in m.items where i.title != "Copy Path" { i.isEnabled = false } }
        return m
    }

    /// A copy in ~/Downloads (numbered when the name is taken), then shown in Finder.
    private func download() {
        let fm = FileManager.default
        guard let dir = fm.urls(for: .downloadsDirectory, in: .userDomainMask).first else { return }
        let src = URL(fileURLWithPath: path)
        let ext = src.pathExtension, stem = src.deletingPathExtension().lastPathComponent
        var dest = dir.appendingPathComponent(src.lastPathComponent)
        var n = 2
        while fm.fileExists(atPath: dest.path) {
            dest = dir.appendingPathComponent(ext.isEmpty ? "\(stem) \(n)" : "\(stem) \(n).\(ext)")
            n += 1
        }
        do {
            try fm.copyItem(at: src, to: dest)
            NSWorkspace.shared.activateFileViewerSelecting([dest])
        } catch { showError("Could not download \(src.lastPathComponent): \(error.localizedDescription)", in: window) }
    }

    static func save(_ path: String, as url: URL) throws {
        // Never removed first: `url` may be the file itself.
        try Documents.replace(url) { try FileManager.default.copyItem(at: URL(fileURLWithPath: path).resolvingSymlinksInPath(), to: $0) }
    }

    private func saveAs() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = (path as NSString).lastPathComponent
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        let done: (NSApplication.ModalResponse) -> Void = { [weak self] r in
            guard r == .OK, let url = panel.url, let self = self else { return }
            do {
                try DeliverableCard.save(self.path, as: url)
            } catch { showError("Could not save: \(error.localizedDescription)", in: self.window) }
        }
        if let w = window { panel.beginSheetModal(for: w, completionHandler: done) } else { done(panel.runModal()) }
    }

    private func refresh() {
        let saved = NSAppearance.current
        NSAppearance.current = effectiveAppearance
        layer?.backgroundColor = (hovering ? Theme.fillStrong : Theme.fill).cgColor
        layer?.borderColor = Theme.hairline.cgColor
        NSAppearance.current = saved
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refresh() }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let a = area { removeTrackingArea(a) }
        let a = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(a)
        area = a
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { open(path) }
    }
    override func accessibilityPerformPress() -> Bool { open(path); return true }
}

/// A Markdown pipe table: a rounded card, a tinted header row, hairlines between rows.
/// Columns share the width by how much they hold, and long cells wrap.
final class TableBlockView: NSView {
    init(_ rows: [[NSAttributedString]], cell make: (NSAttributedString) -> NSTextField) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 1
        layer?.masksToBounds = true
        let cols = rows.map { $0.count }.max() ?? 0
        // Each column's share: its longest cell, between a floor and a cap, so a short
        // column does not starve and a long one does not take everything.
        var weight = [CGFloat](repeating: 1, count: cols)
        for r in rows { for (i, c) in r.enumerated() { weight[i] = max(weight[i], min(CGFloat(c.length), 60)) } }
        weight = weight.map { max($0, 8) }
        let total = weight.reduce(0, +)
        // No column narrower than its longest word, so a header like "Likelihood" never
        // breaks in the middle while a wide column has room to give.
        var floorWidth = [CGFloat](repeating: 0, count: cols)
        for r in rows {
            for (i, c) in r.enumerated() {
                let ns = c.string as NSString
                var at = 0
                for word in c.string.components(separatedBy: .whitespacesAndNewlines) where !word.isEmpty {
                    let range = ns.range(of: word, options: [], range: NSRange(location: at, length: ns.length - at))
                    guard range.location != NSNotFound else { continue }
                    at = range.location + range.length
                    floorWidth[i] = max(floorWidth[i], ceil(c.attributedSubstring(from: range).size().width) + 2)
                }
            }
        }
        let stack = vstack([], spacing: 0)
        for (n, r) in rows.enumerated() {
            let row = NSView()
            row.translatesAutoresizingMaskIntoConstraints = false
            if n == 0 { row.wantsLayer = true; header = row }
            var prev: NSView?
            for i in 0..<cols {
                let text = i < r.count ? r[i] : NSAttributedString()
                let f = make(text)
                f.translatesAutoresizingMaskIntoConstraints = false
                row.addSubview(f)
                NSLayoutConstraint.activate([
                    f.topAnchor.constraint(equalTo: row.topAnchor, constant: 7),
                    f.bottomAnchor.constraint(lessThanOrEqualTo: row.bottomAnchor, constant: -7),
                    f.leadingAnchor.constraint(equalTo: prev?.trailingAnchor ?? row.leadingAnchor, constant: prev == nil ? 12 : 16),
                ])
                let w = f.widthAnchor.constraint(equalTo: row.widthAnchor, multiplier: weight[i] / total, constant: -(12 + 16 * CGFloat(cols - 1) + 12) * weight[i] / total)
                w.priority = NSLayoutConstraint.Priority(470)
                w.isActive = true
                let least = f.widthAnchor.constraint(greaterThanOrEqualToConstant: min(floorWidth[i], 220))
                least.priority = NSLayoutConstraint.Priority(480)   // below the window's own size
                least.isActive = true
                prev = f
            }
            if let p = prev { p.trailingAnchor.constraint(lessThanOrEqualTo: row.trailingAnchor, constant: -12).isActive = true }
            // As tall as its tallest cell.
            let fit = row.heightAnchor.constraint(equalToConstant: 0)
            fit.priority = .fittingSizeCompression
            fit.isActive = true
            addFull(row, to: stack)
            if n < rows.count - 1 {
                let rule = FillView(Theme.hairline, radius: 0)
                rule.translatesAutoresizingMaskIntoConstraints = false
                rule.heightAnchor.constraint(equalToConstant: 1).isActive = true
                addFull(rule, to: stack)
            }
        }
        pin(stack, in: self)
        colorize()
        setAccessibilityElement(true)
        setAccessibilityRole(.table)
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    private weak var header: NSView?
    private func colorize() {
        effectiveAppearance.drawing {
            self.layer?.borderColor = Theme.hairline.cgColor
            self.layer?.backgroundColor = Theme.fill.cgColor
            self.header?.layer?.backgroundColor = Theme.fillStrong.cgColor
        }
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); colorize() }
}
