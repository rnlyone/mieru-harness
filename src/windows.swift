// Secondary windows: the paged window base, Automation Tasks (schedules) and the model
// picker. Settings and Plugins are in settings.swift.

import AppKit

/// A window with a list of pages on the left and the chosen page on the right.
class PagedWindow: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let window: NSWindow
    let list = NSTableView()
    let page = NSView()
    var titles: [String] = []

    init(title: String, size: NSSize) {
        let root = NSView()
        window = utilityWindow(title, size: size, content: root)
        super.init()
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("p"))
        list.addTableColumn(col)
        list.headerView = nil
        list.backgroundColor = .clear
        list.rowHeight = 28
        list.dataSource = self
        list.delegate = self
        // Not .sourceList: that style paints its own backdrop, a second colour inside the card.
        if #available(macOS 11.0, *) { list.style = .inset }
        list.selectionHighlightStyle = .regular
        list.intercellSpacing = NSSize(width: 0, height: 2)
        let scroll = NSScrollView()
        scroll.documentView = list
        scroll.drawsBackground = false
        scroll.contentView.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsetsZero
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let side = GlassPanel(radius: 14)
        side.translatesAutoresizingMaskIntoConstraints = false
        pin(scroll, in: side.content, NSEdgeInsets(top: 8, left: 4, bottom: 8, right: 4))
        page.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(side)
        root.addSubview(page)
        NSLayoutConstraint.activate([
            side.topAnchor.constraint(equalTo: root.topAnchor, constant: 4),
            side.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            side.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10),
            side.widthAnchor.constraint(equalToConstant: 200),
            page.topAnchor.constraint(equalTo: root.topAnchor, constant: 4),
            page.leadingAnchor.constraint(equalTo: side.trailingAnchor, constant: 12),
            page.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            page.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10),
        ])
    }

    func numberOfRows(in tableView: NSTableView) -> Int { titles.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = NSTableCellView()
        let l = makeLabel(titles[row], size: 13)
        cell.textField = l
        l.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(l)
        NSLayoutConstraint.activate([
            l.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 8),
            l.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -6),
            l.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }
    func tableViewSelectionDidChange(_ notification: Notification) { if list.selectedRow >= 0 { showPage(list.selectedRow) } }
    func showPage(_ i: Int) {}

    /// Replaces the page with a scrolling column of views.
    func setPage(_ views: [NSView]) {
        page.subviews.forEach { $0.removeFromSuperview() }
        let stack = vstack([], spacing: 12)
        for v in views { addFull(v, to: stack) }
        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)
        let scroll = NSScrollView()
        scroll.documentView = doc
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        pin(scroll, in: page)
        NSLayoutConstraint.activate([
            doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.topAnchor.constraint(equalTo: doc.topAnchor, constant: 6),
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor, constant: -16),
        ])
    }

    func heading(_ s: String, _ sub: String = "") -> NSView {
        var v: [NSView] = [makeLabel(s, size: 18, weight: .semibold)]
        if !sub.isEmpty { v.append(selectable(plain(sub, size: 12, color: Theme.inkSoft))) }
        let st = vstack(v, spacing: 4)
        for x in v { x.widthAnchor.constraint(lessThanOrEqualTo: st.widthAnchor).isActive = true }
        return st
    }

    func card(_ views: [NSView]) -> NSView {
        let c = FillView(Theme.fill, radius: 12, border: Theme.hairline)
        let st = vstack([], spacing: 8)
        for v in views { addFull(v, to: st) }
        pin(st, in: c, NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14))
        return c
    }
}

// ---------------------------------------------------------------------------
// Automation tasks (schedules)
// ---------------------------------------------------------------------------

final class AutomationWindow: PagedWindow {
    private weak var api: DSHAPI?
    private var entries: [J] = []
    var onOpenSession: ((String) -> Void)?
    var sessionTitle: ((String) -> String)?
    /// Starts a new session with a scheduling request typed in, for the person to finish.
    var onNewTask: ((String) -> Void)?

    init(api: DSHAPI, hub: EventHub) {
        self.api = api
        super.init(title: "Automation Tasks", size: NSSize(width: 820, height: 560))
        hub.on("schedule/changed") { [weak self] _ in self?.reload() }
        reload()
    }

    func reload() {
        api?.call("schedule/catalog") { [weak self] r in
            guard let self = self else { return }
            let keep = self.list.selectedRow >= 0 && self.entries.indices.contains(self.list.selectedRow) ? self.entries[self.list.selectedRow].str("id") : nil
            self.entries = (try? r.get()) as? [J] ?? []
            self.titles = self.entries.map { ($0.str("status") == "inactive" ? "◦ " : "• ") + ($0.str("title") ?? $0.str("prompt") ?? "Task") }
            self.list.reloadData()
            if self.entries.isEmpty {
                if case .failure(let e) = r { self.setPage([self.heading("Automation Tasks", "The task list could not be read: \(e.description)"), pushButton("Try Again") { [weak self] in self?.reload() }]); return }
                self.emptyPage()
                return
            }
            let i = self.entries.firstIndex { $0.str("id") == keep } ?? 0
            self.list.selectRowIndexes([i], byExtendingSelection: false)
            self.showPage(i)
        }
    }

    /// No tasks yet: what a task is, how to make one, and ready-made starts.
    private func emptyPage() {
        let icon = NSImageView(image: symbol("clock.arrow.circlepath", "Automation", size: 34, weight: .light))
        icon.contentTintColor = Theme.inkSoft
        let intro = heading("No automation tasks yet",
                            "A task is a message Mieru sends itself later, once or on a schedule, in the session where you asked for it. You make one by asking in a chat, in your own words. It then shows here, where you can pause, edit or delete it.")
        let examples: [(String, String, String)] = [
            ("sun.max", "Every weekday morning", "Every weekday at 09:00, summarise what changed in this project since yesterday."),
            ("clock", "Once, later today", "In 2 hours, remind me to check the build and tell me whether it passed."),
            ("calendar", "Every week", "Every Monday at 08:30, list open TODOs in this workspace and suggest the three most important."),
            ("arrow.triangle.2.circlepath", "Every hour", "Every hour, check the server log for new errors and tell me only if there are any."),
        ]
        var cards: [NSView] = []
        for (sym, title, prompt) in examples {
            let i = NSImageView(image: symbol(sym, title, size: 15))
            i.contentTintColor = Theme.ink
            let t = makeLabel(title, size: 13, weight: .semibold)
            let p = makeLabel(prompt, size: 12, color: Theme.inkSoft)
            p.lineBreakMode = .byWordWrapping
            p.maximumNumberOfLines = 3
            p.preferredMaxLayoutWidth = 360
            let use = pushButton("Use") { [weak self] in self?.onNewTask?(prompt) }
            let col = vstack([t, p], spacing: 3)
            let row = hstack([i, col, NSView(), use], spacing: 12)
            row.alignment = .centerY
            cards.append(card([row]))
        }
        let new = pushButton("New Task…", primary: true) { [weak self] in self?.onNewTask?("Schedule a task: ") }
        let note = makeLabel("Tasks run while Mieru is open.", size: 11.5, color: Theme.inkSoft)
        setPage([icon, intro, hstack([new, note], spacing: 12)] + [makeLabel("Examples", size: 13, weight: .semibold)] + cards)
    }

    private func when(_ e: J) -> String {
        switch e.str("kind") {
        case "at", "after": return "Once, \(e.str("scheduledAt") ?? "")"
        case "every": return "Every \(Int(e.num("everySeconds") ?? 0) / 60) minutes"
        case "daily": return "Daily at \(e.str("time") ?? "") (\(e.str("timeZone") ?? ""))"
        case "weekly":
            let days = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
            let w = (e["weekdays"] as? [Int] ?? []).map { days.indices.contains($0 % 7) ? days[$0 % 7] : "\($0)" }.joined(separator: ", ")
            return "Weekly on \(w) at \(e.str("time") ?? "") (\(e.str("timeZone") ?? ""))"
        case "cron": return "Cron \(e.str("expression") ?? "") (\(e.str("timeZone") ?? ""))"
        default: return e.str("kind") ?? ""
        }
    }

    private func record(_ e: J) -> J {
        var r = e
        for k in ["sessionId", "status", "lastDelivery"] { r[k] = nil }
        return r
    }

    override func showPage(_ i: Int) {
        guard entries.indices.contains(i) else { if entries.isEmpty { emptyPage() }; return }
        let e = entries[i]
        let sid = e.str("sessionId") ?? ""
        let id = e.str("id") ?? ""
        var info = [when(e), "Status: \(e.str("status") ?? "")", "Next: \(e.str("scheduledAt") ?? "—")"]
        if let last = e.obj("lastDelivery") { info.append("Last run: \(last.str("deliveredAt") ?? "")") }
        info.append("Session: \(sessionTitle?(sid) ?? sid)")
        let prompt = selectable(plain(e.str("prompt") ?? "", size: 13))
        let buttons = hstack([
            pushButton("Open Session") { [weak self] in self?.onOpenSession?(sid) },
            pushButton("Edit…") { [weak self] in self?.edit(e) },
            pushButton("Delete") { [weak self] in
                confirm("Delete this task?", "It will not run again.", button: "Delete", in: self?.window) {
                    self?.api?.run("schedule/delete", ["request": ["sessionId": sid, "id": id]], in: self?.window) { _ in self?.reload() }
                }
            },
        ], spacing: 8)
        var views: [NSView] = [heading(e.str("title") ?? "Task", info.joined(separator: "\n")), card([prompt]), buttons]
        setPage(views)
        api?.call("schedule/history", ["request": ["sessionId": sid, "id": id, "limit": 20] as J]) { [weak self] r in
            guard let self = self, self.list.selectedRow == i, case .success(let v) = r, let h = v as? J else { return }
            let recs = h.objs("records")
            let text = recs.isEmpty ? "No runs yet." : recs.map { "\($0.str("deliveredAt") ?? "")  \(($0.str("prompt") ?? "").prefix(80))" }.joined(separator: "\n")
            views.append(self.card([makeLabel("History", size: 13, weight: .semibold), selectable(plain(text, size: 11.5, color: Theme.inkSoft, mono: true))]))
            self.setPage(views)
        }
    }

    private func edit(_ e: J) {
        let title = NSTextField(string: e.str("title") ?? "")
        let (scroll, tv) = textArea(plain(e.str("prompt") ?? "", size: 13), editable: true)
        scroll.frame = NSRect(x: 0, y: 0, width: 380, height: 120)
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 380, height: 160))
        title.frame = NSRect(x: 0, y: 132, width: 380, height: 24)
        scroll.translatesAutoresizingMaskIntoConstraints = true
        box.addSubview(title)
        box.addSubview(scroll)
        let a = NSAlert()
        a.messageText = "Edit task"
        a.accessoryView = box
        a.addButton(withTitle: "Save")
        a.addButton(withTitle: "Cancel")
        a.beginSheetModal(for: window) { [weak self] resp in
            guard resp == .alertFirstButtonReturn, let self = self else { return }
            let req: J = ["sessionId": e.str("sessionId") ?? "", "id": e.str("id") ?? "", "expected": self.record(e), "title": title.stringValue, "prompt": tv.string]
            self.api?.run("schedule/update", ["request": req], in: self.window) { v in
                if let m = v as? J, m["updated"] as? Bool == false { showError("Not updated: \(humanize(m.str("code") ?? ""))", in: self.window) }
                self.reload()
            }
        }
    }
}

/// The credential name the official settings page derives for a route: `OPENAI_API_KEY`.
func deriveKeyRef(_ provider: String) -> String {
    provider.uppercased().replacingOccurrences(of: "[^A-Z0-9]+", with: "_", options: .regularExpression) + "_API_KEY"
}

/// A sheet of one provider's models, each with a box: ticked ones show in the model menu.
final class ModelPickerSheet: NSObject, NSSearchFieldDelegate {
    private let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 460, height: 480), styleMask: [.titled, .docModalWindow], backing: .buffered, defer: false)
    private let provider: String
    private let models: [J]
    private var hidden: Set<String>
    private let list = vstack([], spacing: 2)
    private let search = NSSearchField()
    private let count = makeLabel("", size: 11.5, color: Theme.inkSoft)

    init(provider: String, name: String, models: [J]) {
        self.provider = provider
        self.models = models
        hidden = ModelMenu.hidden
        super.init()
        let title = makeLabel("\(name) models", size: 15, weight: .semibold)
        let sub = makeLabel("Ticked models show in the model menu of the message box.", size: 12, color: Theme.inkSoft)
        search.placeholderString = "Filter"
        search.delegate = self
        let all = pushButton("Show All") { [weak self] in self?.setAll(true) }
        let none = pushButton("Hide All") { [weak self] in self?.setAll(false) }
        let done = pushButton("Done", primary: true) { [weak self] in self?.finish() }
        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(list)
        let scroll = NSScrollView()
        scroll.documentView = doc
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        NSLayoutConstraint.activate([
            doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            list.topAnchor.constraint(equalTo: doc.topAnchor, constant: 6),
            list.leadingAnchor.constraint(equalTo: doc.leadingAnchor, constant: 8),
            list.trailingAnchor.constraint(equalTo: doc.trailingAnchor, constant: -8),
            list.bottomAnchor.constraint(equalTo: doc.bottomAnchor, constant: -6),
        ])
        let frame = FillView(Theme.fill, radius: 10, border: Theme.hairline)
        frame.translatesAutoresizingMaskIntoConstraints = false
        pin(scroll, in: frame, NSEdgeInsets(top: 2, left: 2, bottom: 2, right: 2))
        let buttons = hstack([all, none, count, NSView(), done], spacing: 8)
        let stack = vstack([title, sub, search, frame, buttons], spacing: 10)
        for v in [search, frame, buttons] { v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        frame.heightAnchor.constraint(greaterThanOrEqualToConstant: 280).isActive = true
        let root = NSView()
        pin(stack, in: root, NSEdgeInsets(top: 18, left: 20, bottom: 16, right: 20))
        panel.contentView = root
        fill()
    }

    private func key(_ m: J) -> String { ModelMenu.key(provider, m.str("id") ?? "") }

    private func fill() {
        list.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let q = search.stringValue.lowercased()
        let shown = models.filter { q.isEmpty || ($0.str("name") ?? "").lowercased().contains(q) || ($0.str("id") ?? "").lowercased().contains(q) }
        for m in shown.prefix(400) {
            let id = m.str("id") ?? ""
            let name = m.str("name") ?? id
            let box = NSButton(checkboxWithTitle: name == id ? id : "\(name)  (\(id))", target: nil, action: nil)
            box.state = hidden.contains(key(m)) ? .off : .on
            box.lineBreakMode = .byTruncatingMiddle
            let k = key(m)
            let t = ClosureTarget { [weak self, weak box] in
                guard let self = self, let box = box else { return }
                if box.state == .on { self.hidden.remove(k) } else { self.hidden.insert(k) }
                self.updateCount()
            }
            box.target = t; box.action = #selector(ClosureTarget.fire)
            objc_setAssociatedObject(box, "t", t, .OBJC_ASSOCIATION_RETAIN)
            addFull(box, to: list)
        }
        if shown.isEmpty { list.addArrangedSubview(makeLabel(models.isEmpty ? "This provider lists no models yet." : "No model matches.", size: 12, color: Theme.inkSoft)) }
        updateCount()
    }

    private func updateCount() {
        let on = models.filter { !hidden.contains(key($0)) }.count
        count.stringValue = "\(on) of \(models.count) shown"
    }

    private func setAll(_ show: Bool) {
        for m in models { if show { hidden.remove(key(m)) } else { hidden.insert(key(m)) } }
        fill()
    }

    func controlTextDidChange(_ obj: Notification) { fill() }

    func begin(on window: NSWindow) { window.beginSheet(panel) }
    private func finish() {
        ModelMenu.hidden = hidden
        panel.sheetParent?.endSheet(panel)
        panel.orderOut(nil)
    }
}
