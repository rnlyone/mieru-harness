// Secondary windows: the paged window base, Automation Tasks (schedules) and the model
// picker. Settings and Plugins are in settings.swift.

import AppKit

/// A window with a list of pages on the left and the chosen page on the right.
class PagedWindow: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let window: NSWindow
    let list = NSTableView()
    let page = NSView()
    var titles: [String] = []

    /// `header`: what stands above the list.
    init(title: String, size: NSSize, header: NSView? = nil) {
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
        let inside = vstack([], spacing: 8)
        for v in [header, scroll].compactMap({ $0 }) { addFull(v, to: inside) }
        pin(inside, in: side.content, NSEdgeInsets(top: 8, left: 4, bottom: 8, right: 4))
        page.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(side)
        root.addSubview(page)
        NSLayoutConstraint.activate([
            side.topAnchor.constraint(equalTo: root.topAnchor, constant: 4),
            side.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            side.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10),
            side.widthAnchor.constraint(equalToConstant: header == nil ? 200 : 224),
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

    /// Replaces the page with a scrolling column of views. `stay`: the same page again, where it was scrolled to.
    func setPage(_ views: [NSView], stay: Bool = false) {
        let at = stay ? (page.subviews.first as? NSScrollView)?.contentView.bounds.origin : nil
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
        if let p = at { page.layoutSubtreeIfNeeded(); scroll.contentView.scroll(to: scroll.contentView.constrainBoundsRect(NSRect(origin: p, size: scroll.contentView.bounds.size)).origin) }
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

/// Two sides, as the sidebar has: the tasks of Mieru Desk's sessions, one page each, and the
/// Teammates, where each bot has a page with all it does by itself.
final class AutomationWindow: PagedWindow {
    private enum Row {
        case task(J), bot(Bot)
        var id: String { switch self { case .task(let e): return e.str("id") ?? ""; case .bot(let b): return b.id } }
    }
    private weak var api: DSHAPI?
    private var entries: [J] = [], rows: [Row] = []
    /// The page shown.
    private var shown: String?
    private var team = false
    private let side = PillSwitch([("Mieru Desk", nil), ("Teammates", nil)], label: "Whose tasks")
    var onOpenSession: ((String) -> Void)?
    var onOpenBot: ((String) -> Void)?
    var onHook: ((String) -> Void)?
    var sessionTitle: ((String) -> String)?
    /// Starts a new session with a scheduling request typed in, for the person to finish.
    var onNewTask: ((String) -> Void)?

    init(api: DSHAPI, hub: EventHub) {
        self.api = api
        super.init(title: "Automation Tasks", size: NSSize(width: 840, height: 580), header: side)
        side.onPick = { [weak self] i in self?.show(team: i == 1) }
        list.rowHeight = 42
        list.setAccessibilityLabel("Automation tasks")
        hub.on("schedule/changed") { [weak self] _ in self?.reload() }
    }

    /// `bot`: the one to open at.
    func show(team on: Bool, bot: String? = nil) {
        if team != on || bot != nil { shown = bot }
        team = on
        reload()
    }

    func reload() {
        side.selectedSegment = team ? 1 : 0
        api?.call("schedule/catalog") { [weak self] r in
            guard let self = self else { return }
            if case .failure(let e) = r { return self.setPage([self.heading("Automation Tasks", "The task list could not be read: \(e.description)"), pushButton("Try Again") { [weak self] in self?.reload() }]) }
            self.entries = (try? r.get()) as? [J] ?? []
            // The Secretary while it is on, and turned off as long as it still has tasks.
            let bots = [Team.bot(id: Team.secretaryId)].compactMap { $0 }.filter { Team.secretary != nil || !self.tasks($0.id).isEmpty } + Team.bots
            self.rows = self.team ? bots.map { .bot($0) } : self.entries.filter { AutomationWindow.bot($0) == nil }.map { .task($0) }
            self.titles = self.rows.map { $0.id }
            self.list.reloadData()
            guard let i = self.rows.firstIndex(where: { $0.id == self.shown }) ?? self.rows.firstIndex(where: { !self.team || !self.tasks($0.id).isEmpty }) ?? self.rows.indices.first
            else { self.shown = nil; return self.emptyPage() }
            if self.list.selectedRow == i { self.showPage(i) } else { self.list.selectRowIndexes([i], byExtendingSelection: false) }
        }
    }

    private static func bot(_ e: J) -> Bot? { ScheduleStore.owner(e).flatMap(Team.bot(id:)) }
    /// A bot's tasks: what runs next comes first, then what is paused or done.
    private func tasks(_ bot: String) -> [J] {
        func rank(_ e: J) -> Date { e.str("status") == "active" ? ScheduleStore.parse(e.str("scheduledAt")) ?? .distantFuture : .distantFuture }
        return entries.filter { ScheduleStore.owner($0) == bot }.sorted { rank($0) < rank($1) }
    }

    override func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        let cell: NSView
        switch rows[row] {
        case .bot(let b):
            let all = tasks(b.id), on = all.filter { $0.str("status") == "active" }.count
            let under = all.isEmpty ? "No tasks" : on == 0 ? "None on" : "\(on) task\(on == 1 ? "" : "s") on"
            cell = SidebarView.faceCell(FaceView(b.look, side: 28), b.name, under)
            cell.setAccessibilityLabel("\(b.name), \(under)")
        case .task(let e):
            let name = e.str("title") ?? e.str("prompt") ?? "Task", on = e.str("status") == "active"
            let icon = NSImageView(image: symbol(TaskForm.icon(e), name, size: 15))
            icon.contentTintColor = Theme.inkSoft
            icon.widthAnchor.constraint(equalToConstant: 20).isActive = true
            cell = SidebarView.faceCell(icon, name, on ? TaskForm.when(e) : TaskForm.state(e))
            cell.setAccessibilityLabel("\(name), \(TaskForm.when(e)), \(TaskForm.state(e))")
        }
        return cell
    }
    @objc(tableView:rowViewForRow:) func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { SidebarRowView() }

    /// No tasks yet: what a task is, how to make one, and ready-made starts.
    private func emptyPage() {
        if team { return setPage([heading("No teammates yet", "A bot is a teammate with a name and a job. Make one with New Bot in the sidebar, then give it things to do by itself here.")]) }
        let icon = NSImageView(image: symbol("clock.arrow.circlepath", "Automation", size: 34, weight: .light))
        icon.contentTintColor = Theme.inkSoft
        let intro = heading("No automation tasks yet",
                            "A task is a message Mieru sends itself later, once or on a schedule, in the session where you asked for it. You make one by asking in a chat, in your own words. It then shows here, where you can pause, edit or delete it. Tasks of your bots are under Teammates.")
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

    override func showPage(_ i: Int) {
        guard rows.indices.contains(i) else { return }
        let stay = shown == rows[i].id
        shown = rows[i].id
        switch rows[i] {
        case .bot(let b): setPage(botPage(b), stay: stay)
        case .task(let e): setPage(taskPage(e), stay: stay)
        }
    }

    private func taskPage(_ e: J) -> [NSView] {
        let sid = e.str("sessionId") ?? ""
        var info = [TaskForm.when(e), TaskForm.state(e)]
        if let last = e.obj("lastDelivery") { info.append("Last run: \(TaskForm.day(last.str("deliveredAt")))" + (last.str("error").map { ", did not go: \($0)" } ?? "")) }
        info.append("Session: \(sessionTitle?(sid) ?? sid)")
        let open = pushButton("Open Session") { [weak self] in self?.onOpenSession?(sid) }
        return [heading(e.str("title") ?? "Task", info.joined(separator: "\n")), card([selectable(plain(e.str("prompt") ?? "", size: 13))]),
                hstack([open] + buttons(e), spacing: 8), runs([e])]
    }
    private func buttons(_ e: J) -> [NSView] { api.map { TaskForm.actions(e, api: $0, in: window).map { a in pushButton(a.title, a.run) } } ?? [] }

    /// A bot: who it is, each of its tasks with what can be done about it, its webhook, and how the last runs went.
    private func botPage(_ b: Bot) -> [NSView] {
        let mine = tasks(b.id), own = b.id == Team.secretaryId
        let name = makeLabel(b.name, size: 18, weight: .semibold)
        let job = makeLabel(own ? "Shares each task out among your bots" : b.job.split(separator: "\n").first.map(String.init) ?? "No job written", size: 12, color: Theme.inkSoft)
        job.toolTip = b.job.isEmpty ? nil : b.job
        let open = pushButton("Open Chat") { [weak self] in self?.onOpenBot?(b.id) }
        let new = pushButton("New Task…", primary: true) { [weak self] in if let s = self, let api = s.api { TaskForm.create(for: b, api: api, in: s.window) } }
        let head = hstack([FaceView(b.look, side: 44), vstack([name, job], spacing: 2), NSView(), open, new], spacing: 10)
        for v in [open, new] { v.setContentCompressionResistancePriority(.required, for: .horizontal) }
        var views: [NSView] = [head]
        if own, Team.secretary == nil { views.append(makeLabel("\(b.name) is turned off, so its tasks do not run.", size: 12, color: .systemOrange)) }
        if mine.isEmpty {
            views.append(card([makeLabel("Nothing to do by itself yet", size: 13, weight: .semibold),
                               selectable(plain("Give \(b.name) a task for a time you choose, once or again and again, for example: every weekday at 09:00, sum up what changed since yesterday. It is done in \(b.name)'s own chat, while Mieru is open.", size: 12, color: Theme.inkSoft))]))
        }
        views += mine.map(taskCard)
        let on = b.hook?.on == true, icon = NSImageView(image: symbol("link", "Webhook", size: 13))
        icon.contentTintColor = Theme.inkSoft
        let hook = hstack([icon, vstack([makeLabel("Webhook", size: 13, weight: .semibold),
                                         makeLabel(on ? "On: another program can give \(b.name) work" : "Off: lets another program give \(b.name) work", size: 12, color: Theme.inkSoft)], spacing: 2),
                           NSView(), pushButton(on ? "Edit…" : "Set Up…") { [weak self] in self?.onHook?(b.id) }], spacing: 10)
        views.append(card([hook]))
        if !mine.isEmpty { views.append(runs(mine)) }
        return views
    }

    private func taskCard(_ e: J) -> NSView {
        let name = e.str("title") ?? "Task", icon = NSImageView(image: symbol(TaskForm.icon(e), name, size: 13))
        icon.contentTintColor = Theme.inkSoft
        let state = makeLabel(TaskForm.state(e), size: 12, color: Theme.inkSoft)
        state.setContentCompressionResistancePriority(.required, for: .horizontal)
        let words = e.str("prompt") ?? "", text = makeLabel(words, size: 12.5)
        text.lineBreakMode = .byWordWrapping
        text.maximumNumberOfLines = 4
        text.cell?.truncatesLastVisibleLine = true
        text.toolTip = words
        var views: [NSView] = [hstack([icon, makeLabel(name, size: 13, weight: .semibold), NSView(), state], spacing: 8), makeLabel(TaskForm.when(e), size: 12, color: Theme.inkSoft)]
        if words != name { views.append(text) }
        if let why = e.obj("lastDelivery")?.str("error") { views.append(makeLabel("Did not go: \(why)", size: 12, color: .systemOrange)) }
        return card(views + [hstack(buttons(e), spacing: 8)])
    }

    /// The last runs of these tasks, newest first; which one it was is said when there are several.
    private func runs(_ of: [J]) -> NSView {
        let all = api.map { ScheduleStore.history($0.backend.data) } ?? [:]
        let list = of.flatMap { e in (all[e.str("id") ?? ""] ?? []).map { (at: $0.str("deliveredAt") ?? "", name: e.str("title") ?? "Task", error: $0.str("error")) } }
            .sorted { (ScheduleStore.parse($0.at) ?? .distantPast) > (ScheduleStore.parse($1.at) ?? .distantPast) }.prefix(20)
        let lines = list.map { r -> NSView in
            let day = makeLabel(TaskForm.day(r.at), size: 12, color: Theme.inkSoft)
            day.widthAnchor.constraint(equalToConstant: 170).isActive = true
            let how = makeLabel([of.count > 1 ? r.name : nil, r.error.map { "Did not go: \($0)" } ?? (of.count > 1 ? nil : "Sent")].compactMap { $0 }.joined(separator: ". "), size: 12, color: r.error == nil ? Theme.ink : .systemOrange)
            how.toolTip = r.error
            return hstack([day, how], spacing: 8)
        }
        return card([makeLabel("Last runs", size: 13, weight: .semibold)] + (lines.isEmpty ? [makeLabel("None yet.", size: 12, color: Theme.inkSoft)] : lines))
    }
}

/// Making and changing an automation task, and what a task looks like in words.
enum TaskForm {
    private static let days = Calendar(identifier: .gregorian).shortWeekdaySymbols
    private static func short(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        f.doesRelativeDateFormatting = true
        return f.string(from: d)
    }
    static func day(_ iso: String?) -> String { ScheduleStore.parse(iso).map { short($0) } ?? "—" }

    static func when(_ e: J) -> String {
        switch e.str("kind") {
        case "every":
            let m = Int(e.num("everySeconds") ?? 0) / 60
            return m % 60 == 0 ? (m == 60 ? "Every hour" : "Every \(m / 60) hours") : m == 1 ? "Every minute" : "Every \(m) minutes"
        case "daily": return "Every day at \(e.str("time") ?? "")"
        case "weekly":
            let w = Set(e["weekdays"] as? [Int] ?? [])
            return (w == [1, 2, 3, 4, 5] ? "Weekdays" : w.sorted().filter(days.indices.contains).map { days[$0] }.joined(separator: ", ")) + " at \(e.str("time") ?? "")"
        default: return "Once, \(day(e.str("at")))"
        }
    }
    /// A one-time task that has run: it can be given a new time, not resumed.
    private static func over(_ e: J) -> Bool { e.str("kind") == "at" && e.str("status") == "inactive" && e.obj("lastDelivery") != nil }
    static func state(_ e: J) -> String { over(e) ? "Done" : e.str("status") == "inactive" ? "Paused" : "Next: \(day(e.str("scheduledAt")))" }

    static func icon(_ e: J) -> String {
        e.obj("lastDelivery")?.str("error") != nil ? "exclamationmark.triangle" : over(e) ? "checkmark.circle" : e.str("status") == "active" ? "clock" : "pause.circle"
    }
    static func create(for b: Bot, api: DSHAPI, in window: NSWindow) {
        ask(nil, for: b.name, in: window) { f in api.run("schedule/create", ["request": f.merging(["bot": b.id]) { $1 }], in: window) }
    }

    /// What can be done with a task, here and in a bot's Tasks menu.
    static func actions(_ e: J, api: DSHAPI, in window: NSWindow) -> [(title: String, symbol: String, run: () -> Void)] {
        let id = e.str("id") ?? "", paused = e.str("status") == "inactive"
        return [
            ("Run Now", "play", { api.run("schedule/run", ["request": ["id": id]], in: window) }),
            ("Edit…", "pencil", { ask(e, for: "", in: window) { f in
                // A new time for one that has run starts it again; one that was paused stays paused.
                api.run("schedule/update", ["request": f.merging(["id": id]) { $1 }.merging(over(e) ? ["status": "active"] : [:]) { $1 }], in: window)
            } }),
            over(e) ? nil : (paused ? "Resume" : "Pause", paused ? "play.circle" : "pause", {
                api.run("schedule/update", ["request": ["id": id, "status": paused ? "active" : "inactive"]], in: window)
            }),
            ("Delete…", "trash", {
                confirm("Delete this task?", "It will not run again.", button: "Delete", in: window) { api.run("schedule/delete", ["request": ["id": id]], in: window) }
            }),
        ].compactMap { $0 }
    }

    /// `done` gets the fields schedule/create and schedule/update take.
    static func ask(_ old: J?, for who: String, in window: NSWindow, problem: String? = nil, typed: J? = nil, _ done: @escaping (J) -> Void) {
        let a = NSAlert(), now = typed ?? old ?? [:]
        a.messageText = old == nil ? "New Task for \(who)" : "Edit Task"
        a.informativeText = problem ?? "Sent like a message from you, at the time you choose, while Mieru is open. Each run uses tokens."
        let title = NSTextField(string: now.str("title") ?? "")
        title.placeholderString = "Name (optional)"
        title.setAccessibilityLabel("Name")
        let (scroll, text) = textArea(plain(now.str("prompt") ?? "", size: 13), editable: true)
        text.setAccessibilityLabel("Task")
        text.font = .systemFont(ofSize: 13)
        let box = FillView(Theme.fill, radius: 7, border: Theme.hairline)
        pin(scroll, in: box)
        box.heightAnchor.constraint(equalToConstant: 104).isActive = true

        let kinds = ["at", "every", "daily", "weekly"], kind = NSPopUpButton()
        kind.addItems(withTitles: ["Once", "Every", "Every day", "Weekly"])
        kind.setAccessibilityLabel("When")
        kind.selectItem(at: kinds.firstIndex(of: now.str("kind") ?? "daily") ?? 0)
        let date = NSDatePicker(), time = NSDatePicker()
        for p in [date, time] { p.datePickerStyle = .textFieldAndStepper; p.font = .systemFont(ofSize: 13) }
        date.datePickerElements = [.yearMonthDay, .hourMinute]
        time.datePickerElements = .hourMinute
        date.setAccessibilityLabel("Date and time")
        time.setAccessibilityLabel("Time")
        let cal = Calendar.current, hour = cal.nextDate(after: Date(), matching: DateComponents(minute: 0), matchingPolicy: .nextTime) ?? Date()
        date.dateValue = ScheduleStore.parse(now.str("at")) ?? hour
        let hm = (now.str("time") ?? "09:00").split(separator: ":").compactMap { Int($0) }
        time.dateValue = cal.date(bySettingHour: hm.first ?? 9, minute: hm.count > 1 ? hm[1] : 0, second: 0, of: Date()) ?? hour
        let minutes = Int(now.num("everySeconds") ?? 3600) / 60, hours = minutes % 60 == 0
        let count = NSTextField(string: "\(hours ? minutes / 60 : minutes)"), unit = NSPopUpButton()
        count.setAccessibilityLabel("How many")
        count.widthAnchor.constraint(equalToConstant: 48).isActive = true
        unit.addItems(withTitles: ["minutes", "hours"])
        unit.setAccessibilityLabel("Minutes or hours")
        unit.selectItem(at: hours ? 1 : 0)
        let week = NSSegmentedControl(labels: days, trackingMode: .selectAny, target: nil, action: nil)
        week.controlSize = .small
        week.font = .systemFont(ofSize: 11)
        week.setAccessibilityLabel("Days")
        let on = now["weekdays"] as? [Int] ?? [1, 2, 3, 4, 5]
        for i in days.indices { week.setSelected(on.contains(i), forSegment: i); week.setWidth(38, forSegment: i) }
        let line = hstack([kind, date, count, unit, time], spacing: 8)
        line.alignment = .centerY
        let show = ClosureTarget {
            let k = kinds[kind.indexOfSelectedItem]
            date.isHidden = k != "at"
            count.isHidden = k != "every"
            unit.isHidden = k != "every"
            time.isHidden = k != "daily" && k != "weekly"
            week.isHidden = k != "weekly"
        }
        kind.target = show
        kind.action = #selector(ClosureTarget.fire)

        func row(_ label: String, _ v: NSView) -> NSView {
            let l = makeLabel(label, size: 12, color: Theme.inkSoft)
            l.widthAnchor.constraint(equalToConstant: 44).isActive = true
            v.widthAnchor.constraint(equalToConstant: 300).isActive = true
            let s = NSStackView(views: [l, v])
            s.alignment = .top
            s.spacing = 8
            return s
        }
        let form = NSStackView(views: [row("Name", title), row("Task", box), row("When", line), row("", week)])
        form.orientation = .vertical
        form.alignment = .leading
        form.spacing = 10
        form.detachesHiddenViews = false
        form.frame = NSRect(origin: .zero, size: form.fittingSize)      // with the days, so nothing moves when they show
        show.fire()
        a.accessoryView = form
        a.addButton(withTitle: old == nil ? "Create" : "Save")
        a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = text
        a.beginSheetModal(for: window) { r in
            _ = show        // the popup keeps it weakly
            guard r == .alertFirstButtonReturn else { return }
            let k = kinds[kind.indexOfSelectedItem], n = Int(count.stringValue.trimmingCharacters(in: .whitespaces)) ?? 0
            let c = cal.dateComponents([.hour, .minute], from: time.dateValue), prompt = text.string.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = title.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let mins = min(max(n, 0), 100_000) * (unit.indexOfSelectedItem == 1 ? 60 : 1), picked = days.indices.filter { week.isSelected(forSegment: $0) }
            let made: J = ["title": name.isEmpty ? String(prompt.replacingOccurrences(of: "\n", with: " ").prefix(60)) : name, "prompt": prompt, "kind": k, "at": ScheduleStore.format(date.dateValue),
                           "minutes": mins, "everySeconds": mins * 60, "time": String(format: "%02d:%02d", c.hour ?? 9, c.minute ?? 0), "weekdays": picked]
            if let why = problemWith(made) { return DispatchQueue.main.async { ask(old, for: who, in: window, problem: why, typed: made, done) } }
            done(made)
        }
    }
    static func problemWith(_ f: J) -> String? {
        if f.str("prompt")?.isEmpty != false { return "Write what is to be done." }
        switch f.str("kind") {
        case "at": return (ScheduleStore.parse(f.str("at")) ?? .distantPast) <= Date() ? "Pick a time that is still to come." : nil
        case "every": return (f.num("minutes") ?? 0) < 1 ? "Write how often as a whole number, at least 1." : nil
        case "weekly": return (f["weekdays"] as? [Int])?.isEmpty != false ? "Pick at least one day." : nil
        default: return nil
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
