// The left column: navigation, then workspaces with their sessions, then the account.

import AppKit

final class SidebarNode: NSObject {
    /// `group`: the bots of one workspace.
    enum Kind { case section, workspace, session, bot, room, group }
    let kind: Kind
    let id: String
    var title: String
    var children: [SidebarNode] = []
    var workspaceId: String?
    var archived = false
    /// What was found in this conversation when its title does not match the search.
    var found: String?
    init(_ kind: Kind, _ id: String, _ title: String) { self.kind = kind; self.id = id; self.title = title }
}

final class SidebarView: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate {
    let outline = NSOutlineView()
    private var logoLead: NSLayoutConstraint!
    /// In full screen there are no window buttons to clear, so the logo moves to the left
    /// edge, lined up with the rows below it.
    var fullScreen = false {
        didSet {
            NSAnimationContext.runAnimationGroup { c in
                c.duration = 0.2
                logoLead.animator().constant = fullScreen ? SidebarView.inset + 2 : logoX
            }
        }
    }
    /// Where the logo starts beside the window buttons, from the sidebar's left edge: set by
    /// the window so the logo keeps the buttons' own spacing in both sidebar styles.
    var logoX: CGFloat = 84 {
        didSet { if !fullScreen, logoLead != nil { logoLead.constant = logoX } }
    }

    override func layout() {
        super.layout()
        // The list's single column fills it exactly, also after the sidebar is shown again
        // or resized while hidden.
        // (The inset style keeps its own margins, so the list sizes the column itself.)
        fitColumn()
    }

    /// One column, exactly the width of the visible list, so rows and their highlight
    /// keep the same margin left and right from the first frame on.
    func fitColumn() {
        guard let col = outline.tableColumns.first, let clip = outline.enclosingScrollView?.contentView else { return }
        let w = clip.bounds.width - outline.intercellSpacing.width
        if w > 0, abs(col.width - w) > 0.5 { col.width = w }
        outline.sizeLastColumnToFit()
        outline.enumerateAvailableRowViews { r, _ in r.needsDisplay = true }
    }
    /// A navigation row you can type into, as in Claude: no capsule.
    let search = SidebarSearchRow()
    private var roots: [SidebarNode] = []
    private let contents = ContentSearch()
    private var searched = ""
    private var found: [String: String] = [:]
    private var syncing = false
    /// Settings, at the foot: the same kind of row as Archive above it, so the two line up.
    private(set) lazy var accountButton = SidebarRow("Settings", symbol: "gearshape") { [weak self] in self?.account() }
    /// The logo's centre, from the top: MainWindow lines it up with the window buttons.
    var logoY: NSLayoutConstraint!
    let connection = makeLabel("", size: 11, color: Theme.inkSoft)
    var showArchived = false
    var collapsed = Set<String>()

    // Supplied by the window.
    var workspaces: WorkspaceStore?
    var sessions: SessionStore?
    var selectedSession: String?
    var onSelect: ((String) -> Void)?
    var onNewSession: ((String?) -> Void)?
    var onAddWorkspace: (() -> Void)?
    var onSessionMenu: ((String) -> NSMenu)?
    var onWorkspaceMenu: ((String) -> NSMenu)?
    var onNav: ((String) -> Void)?

    // Mieru Teammates: the list is the Secretary, the meeting rooms and the bots.
    var onMode: ((Bool) -> Void)?
    var onBot: ((String) -> Void)?
    /// With the workspace it is to work in, when that is known.
    var onNewBot: ((String?) -> Void)?
    var onBotMenu: ((String) -> NSMenu)?
    var onStopTeam: (() -> Void)?
    var onRoom: ((String) -> Void)?
    var onNewRoom: (() -> Void)?
    var onRoomMenu: ((String) -> NSMenu)?
    var onSecretary: ((Bool) -> Void)?
    var botStatus: ((Bot) -> Backend.BotStatus)?
    private(set) var teamMode = mieruDefaults.bool(forKey: "teamMode")
    let modeSwitch = PillSwitch([("Mieru Desk", "desktopcomputer"), ("Mieru Teammates", "person.2")], label: "Sidebar: Mieru Desk or Mieru Teammates")
    private var newSessionRow: SidebarRow!, newBotRow: SidebarRow!
    private var noBotsTop: NSLayoutConstraint!
    private let listTitle = makeLabel("Mieru Desk", size: 11, weight: .semibold, color: Theme.inkSoft)
    private var addButton: ActionButton!, stopButton: ActionButton!, viewOptions: NSPopUpButton!
    let noBots = makeLabel("No bots yet. A bot is a teammate with a name and a job, which you message like a chat.", size: 12, color: Theme.inkSoft)

    /// `tell` false when the caller shows its own conversation next.
    func setTeamMode(_ on: Bool, tell: Bool = true) {
        modeSwitch.selectedSegment = on ? 1 : 0
        guard on != teamMode else { return }
        teamMode = on
        mieruDefaults.set(on, forKey: "teamMode")
        showMode()
        reload()
        if tell { onMode?(on) }
    }
    private func showMode() {
        newSessionRow.isHidden = teamMode
        newBotRow.isHidden = !teamMode
        listTitle.stringValue = teamMode ? "Mieru Teammates" : "Mieru Desk"
        search.what = teamMode ? "Search bots and rooms" : "Search sessions"
        addButton.isHidden = teamMode       // its sections have their own
        archiveRow?.isHidden = teamMode
    }

    /// Folders put away with Archive Folder: hidden from the list, kept by the harness.
    static var archivedWorkspaces: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: "archivedWorkspaces") ?? []) }
        set { UserDefaults.standard.set(Array(newValue).sorted(), forKey: "archivedWorkspaces") }
    }
    func archive(workspace id: String, _ on: Bool) {
        var a = SidebarView.archivedWorkspaces
        if on { a.insert(id) } else { a.remove(id) }
        SidebarView.archivedWorkspaces = a
        reload()
    }
    private var archivePopover: NSPopover?

    /// Room at the top for the window buttons, which sit inside the sidebar as in Finder.
    static let buttonRow: CGFloat = 44
    /// Space between the panel edge and the icons, and between icon and text.
    static let inset: CGFloat = 10

    override init(frame: NSRect) {
        super.init(frame: frame)
        // The plain white mark, beside the window buttons (dark in light mode).
        let logo = NSImageView()
        logoY = logo.centerYAnchor.constraint(equalTo: topAnchor, constant: 18)
        logoLead = logo.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 84)
        if let path = Bundle.main.path(forResource: "mieru-mark", ofType: "png"), let img = NSImage(contentsOfFile: path) {
            img.isTemplate = true
            logo.image = img
        } else {
            logo.image = NSApp.applicationIconImage
        }
        logo.imageScaling = .scaleProportionallyUpOrDown
        logo.contentTintColor = Theme.ink
        logo.setAccessibilityLabel("Mieru")
        logo.toolTip = "Mieru"
        logo.translatesAutoresizingMaskIntoConstraints = false
        addSubview(logo)

        search.onChange = { [weak self] in self?.reload() }
        newSessionRow = SidebarRow("New Session", symbol: "square.and.pencil") { [weak self] in self?.onNewSession?(nil) }
        newBotRow = SidebarRow("New Bot", symbol: "person.badge.plus") { [weak self] in self?.onNewBot?(nil) }
        let navs = vstack([
            newSessionRow, newBotRow,
            search,
            SidebarRow("Plugins", symbol: "puzzlepiece.extension") { [weak self] in self?.onNav?("plugins") },
            SidebarRow("Automation Tasks", symbol: "clock.arrow.circlepath") { [weak self] in self?.onNav?("automation") },
        ], spacing: 0)

        addButton = ActionButton("", symbol: "plus", size: 12) { [weak self] in
            self?.onAddWorkspace?()
        }
        addButton.toolTip = "Add a workspace folder"
        stopButton = ActionButton("", symbol: "stop.circle", size: 12) { [weak self] in self?.onStopTeam?() }
        stopButton.toolTip = "Stop all bots"
        stopButton.isHidden = true
        let view = NSPopUpButton(frame: .zero, pullsDown: true)
        view.isBordered = false
        view.addItem(withTitle: "")
        view.item(at: 0)?.image = symbol("line.3.horizontal.decrease", "View options", size: 12)
        (view.cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow
        view.contentTintColor = Theme.inkSoft
        let archived = ClosureMenuItem("Show Archived Sessions") { [weak self] in
            guard let self = self else { return }
            self.showArchived.toggle()
            self.reload()
        }
        view.menu?.addItem(archived)
        view.menu?.addItem(ClosureMenuItem("Expand All") { [weak self] in self?.collapsed = []; self?.reload() })
        view.menu?.addItem(ClosureMenuItem("Collapse All") { [weak self] in
            guard let self = self else { return }
            self.collapsed = Set(self.roots.map { $0.id }); self.reload()
        })
        view.menu?.addItem(ClosureMenuItem(SidebarView.useSecretary) { [weak self] in self?.onSecretary?(Team.secretary == nil) })
        view.menu?.delegate = self
        view.toolTip = "View options"
        viewOptions = view
        let wsBar = hstack([listTitle, NSView(), stopButton, view, addButton], spacing: 6)

        modeSwitch.selectedSegment = teamMode ? 1 : 0
        modeSwitch.onPick = { [weak self] i in self?.setTeamMode(i == 1) }
        addSubview(modeSwitch)


        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("c"))
        col.resizingMask = .autoresizingMask
        outline.addTableColumn(col)
        // One column, always as wide as the list: rows never run past its right edge.
        outline.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        outline.outlineTableColumn = col
        outline.autoresizesOutlineColumn = false      // it would grow by each level's indent
        outline.headerView = nil
        outline.backgroundColor = .clear
        outline.dataSource = self
        outline.delegate = self
        outline.rowSizeStyle = .custom
        outline.indentationPerLevel = 14
        outline.floatsGroupRows = false
        outline.intercellSpacing = NSSize(width: 0, height: 2)
        outline.target = self
        outline.doubleAction = #selector(doubleClick)
        outline.menu = NSMenu()
        outline.menu?.delegate = self
        outline.setAccessibilityLabel("Workspaces and sessions")
        // Not .sourceList: that style paints its own vibrant backdrop, which made the list
        // look different from the rest of the sidebar.
        if #available(macOS 11.0, *) { outline.style = .inset }
        outline.selectionHighlightStyle = .regular
        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.drawsBackground = false
        scroll.contentView.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsetsZero
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: scroll.contentView, queue: .main) { [weak self] _ in
            self?.fitColumn()
        }

        accountButton.toolTip = "Settings (⌘,)"
        let archiveRow = SidebarRow("Archive", symbol: "archivebox") { [weak self] in self?.showArchive() }
        archiveRow.toolTip = "Archived folders and sessions"
        self.archiveRow = archiveRow
        let foot = vstack([accountButton, connection], spacing: 2)
        foot.alignment = .leading
        accountButton.widthAnchor.constraint(equalTo: foot.widthAnchor).isActive = true
        let rule = NSBox()
        rule.boxType = .separator

        let i = SidebarView.inset
        noBots.maximumNumberOfLines = 0
        noBots.lineBreakMode = .byWordWrapping
        noBots.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        noBots.isHidden = true
        for v in [navs, wsBar, scroll, archiveRow, rule, foot, noBots] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        showMode()
        noBotsTop = noBots.topAnchor.constraint(equalTo: scroll.topAnchor, constant: 4)
        NSLayoutConstraint.activate([
            modeSwitch.centerYAnchor.constraint(equalTo: logo.centerYAnchor),
            modeSwitch.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -i),
            noBotsTop,
            noBots.leadingAnchor.constraint(equalTo: leadingAnchor, constant: i + 2),
            noBots.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -(i + 2)),
            logoLead,
            logoY,
            logo.heightAnchor.constraint(equalToConstant: 17),
            logo.widthAnchor.constraint(equalToConstant: 22),

            navs.topAnchor.constraint(equalTo: topAnchor, constant: SidebarView.buttonRow),
            navs.leadingAnchor.constraint(equalTo: leadingAnchor, constant: i - 4),
            navs.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -(i - 4)),

            wsBar.topAnchor.constraint(equalTo: navs.bottomAnchor, constant: 18),
            wsBar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: i + 2),
            wsBar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -(i + 6)),
            scroll.topAnchor.constraint(equalTo: wsBar.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 0),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: 0),
            scroll.bottomAnchor.constraint(equalTo: archiveRow.topAnchor, constant: -6),
            archiveRow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: i - 4),
            archiveRow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -(i - 4)),
            archiveRow.bottomAnchor.constraint(equalTo: rule.topAnchor, constant: -6),
            rule.leadingAnchor.constraint(equalTo: leadingAnchor, constant: i),
            rule.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -i),
            rule.bottomAnchor.constraint(equalTo: foot.topAnchor, constant: -8),
            foot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: i - 4),
            foot.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -(i - 4)),
            foot.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
        ])
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    private func account() { onNav?("account") }
    private weak var archiveRow: SidebarRow?

    /// Archived folders, each with Restore, and the switch for archived sessions.
    func showArchive() {
        guard let row = archiveRow else { return }
        let gone = SidebarView.archivedWorkspaces
        let folders = (workspaces?.ordered ?? []).filter { gone.contains($0.id) }
        var views: [NSView] = [makeLabel("Archive", size: 14, weight: .semibold)]
        views.append(makeLabel("Folders", size: 11, weight: .semibold, color: Theme.inkSoft))
        if folders.isEmpty {
            views.append(makeLabel("No archived folders. Right-click a folder and choose Archive Folder.", size: 12, color: Theme.inkSoft))
        }
        for w in folders {
            let icon = NSImageView(image: symbol("folder", "Folder", size: 14))
            icon.contentTintColor = Theme.inkSoft
            let name = makeLabel(w.title.isEmpty ? (w.path as NSString).lastPathComponent : w.title, size: 13)
            name.lineBreakMode = .byTruncatingTail
            name.toolTip = w.path
            name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let restore = pushButton("Restore") { [weak self] in
                self?.archive(workspace: w.id, false)
                self?.archivePopover?.close()
                self?.showArchive()
            }
            restore.controlSize = .small
            views.append(hstack([icon, name, NSView(), restore], spacing: 8))
        }
        let count = workspaces?.archived.count ?? 0
        views.append(makeLabel("Sessions", size: 11, weight: .semibold, color: Theme.inkSoft))
        let toggle = ClosureButton(title: "Show \(count) archived session\(count == 1 ? "" : "s") in the list") { }
        toggle.setButtonType(.switch)
        toggle.state = showArchived ? .on : .off
        toggle.setHandler { [weak self, weak toggle] in
            self?.showArchived = toggle?.state == .on
            self?.reload()
        }
        views.append(toggle)
        let stack = vstack(views, spacing: 10)
        let vc = NSViewController()
        let root = NSView()
        pin(stack, in: root, NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16))
        root.widthAnchor.constraint(equalToConstant: 300).isActive = true
        vc.view = root
        let pop = NSPopover()
        pop.behavior = .transient
        pop.contentViewController = vc
        archivePopover = pop
        pop.show(relativeTo: row.bounds, of: row, preferredEdge: .maxX)
    }

    // -- tree ---------------------------------------------------------------------

    func reload() {
        guard let ws = workspaces, let ss = sessions else { return }
        let q = search.text.lowercased()
        let gone = SidebarView.archivedWorkspaces
        // Titles match at once; what was said is looked through in the background.
        if q != searched {
            searched = q
            if q.count < 2 { found = [:] }
            let ids = q.count < 2 ? [] : ss.sessions.values.filter { !$0.subagent && $0.parent == nil }.map { $0.id }
            contents.find(q, in: ids, sessionsDir: AnteEngine.home() + "/sessions") { [weak self] hits in
                guard let self = self, self.searched == q else { return }
                self.found = hits
                self.reload()
            }
        }
        if teamMode {
            func hit(_ s: String...) -> Bool { q.isEmpty || s.contains { $0.lowercased().contains(q) } }
            let rooms = SidebarNode(.section, SidebarView.roomsId, "Meeting Rooms"), bots = SidebarNode(.section, SidebarView.botsId, "Teammates")
            rooms.children = Rooms.all.filter { r in hit(r.name) || r.messages.contains { hit($0.text) } }.map { SidebarNode(.room, $0.id, $0.name) }
            let folders = ws.ordered.map { (id: $0.id, title: $0.title.isEmpty ? ($0.path as NSString).lastPathComponent : $0.title) }
            for f in Team.byFolder(Team.bots, folders) {
                let g = SidebarNode(.group, SidebarView.botsId + f.id, f.title)
                g.workspaceId = f.id
                g.children = f.bots.filter { hit($0.name, $0.job, f.title) }.map { SidebarNode(.bot, $0.id, $0.name) }
                if !g.children.isEmpty { bots.children.append(g) }
            }
            noBots.isHidden = !Team.bots.isEmpty
            stopButton.isHidden = !Team.bots.contains { (botStatus?($0) ?? .idle) != .idle }
            roots = [Team.secretary].compactMap { $0 }.filter { hit($0.name) }.map { SidebarNode(.bot, $0.id, $0.name) }
                + [rooms, bots].filter { q.isEmpty || !$0.children.isEmpty }
            syncing = true
            outline.reloadData()
            for r in roots where !q.isEmpty || !collapsed.contains(r.id) { outline.expandItem(r); expandGroups(r, all: !q.isEmpty) }
            select(selectedSession)
            syncing = false
            noBotsTop.constant = outline.numberOfRows > 0 ? outline.rect(ofRow: outline.numberOfRows - 1).maxY + 6 : 4
            return
        }
        noBots.isHidden = true
        stopButton.isHidden = true
        func keep(_ id: String) -> Bool {
            // A bot's conversation is listed under Mieru Teammates.
            if Team.bot(session: id) != nil { return false }
            if !showArchived && ws.archived.contains(id) { return false }
            if let s = ss.sessions[id], s.subagent || s.parent != nil { return false }
            return q.isEmpty || ss.title(id).lowercased().contains(q) || found[id] != nil
        }
        func node(_ id: String, _ wsId: String?) -> SidebarNode {
            let n = SidebarNode(.session, id, ss.title(id))
            n.archived = ws.archived.contains(id)
            n.workspaceId = wsId
            if !q.isEmpty && !n.title.lowercased().contains(q) { n.found = found[id] }
            return n
        }
        var out: [SidebarNode] = []
        let pinned = ws.pinned.filter(keep)
        if !pinned.isEmpty {
            let p = SidebarNode(.section, "§pinned", "Pinned")
            p.children = pinned.map { node($0, ws.workspace(of: $0)?.id) }
            out.append(p)
        }
        for w in ws.ordered where !gone.contains(w.id) {
            let n = SidebarNode(.workspace, w.id, w.title.isEmpty ? (w.path as NSString).lastPathComponent : w.title)
            n.workspaceId = w.id
            let ids = w.sessionIds.filter { keep($0) && !pinned.contains($0) }
                .sorted { (ss.sessions[$0]?.updatedAt ?? 0) > (ss.sessions[$1]?.updatedAt ?? 0) }
            n.children = ids.map { node($0, w.id) }
            if q.isEmpty || !n.children.isEmpty { out.append(n) }
        }
        roots = out
        syncing = true
        outline.reloadData()
        for r in roots where !q.isEmpty || !collapsed.contains(r.id) { outline.expandItem(r) }
        select(selectedSession)
        syncing = false
    }

    private func expandGroups(_ n: SidebarNode, all: Bool = false) {
        for g in n.children where g.kind == .group && (all || !collapsed.contains(g.id)) { outline.expandItem(g) }
    }

    func select(_ id: String?) {
        selectedSession = id
        syncing = true
        defer { syncing = false }
        if teamMode {
            // A room by its own id, a bot by its conversation's.
            let want = id.flatMap { Team.bot(session: $0)?.id } ?? id
            var all: [SidebarNode] = roots
            for r in roots { all += r.children; for g in r.children { all += g.children } }
            let row = all.first { $0.id == want }.map { outline.row(forItem: $0) } ?? -1
            if row >= 0 { outline.selectRowIndexes([row], byExtendingSelection: false) } else { outline.deselectAll(nil) }
            return
        }
        for r in roots { for c in r.children where c.id == id {
            let row = outline.row(forItem: c)
            if row >= 0 { outline.selectRowIndexes([row], byExtendingSelection: false); outline.scrollRowToVisible(row) }
            return
        } }
        outline.deselectAll(nil)
    }


    func outlineView(_ o: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { (item as? SidebarNode)?.children.count ?? roots.count }
    func outlineView(_ o: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { (item as? SidebarNode)?.children[index] ?? roots[index] }
    func outlineView(_ o: NSOutlineView, isItemExpandable item: Any) -> Bool { let k = (item as? SidebarNode)?.kind; return k == .section || k == .workspace || k == .group }
    func outlineView(_ o: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat { { let k = (item as? SidebarNode)?.kind; return k == .bot || k == .room ? 42 : 28 }() }
    func outlineView(_ o: NSOutlineView, shouldSelectItem item: Any) -> Bool { let k = (item as? SidebarNode)?.kind; return k == .session || k == .bot || k == .room }
    func outlineViewItemDidCollapse(_ n: Notification) { if !syncing, let i = n.userInfo?["NSObject"] as? SidebarNode { collapsed.insert(i.id) } }
    func outlineViewItemDidExpand(_ n: Notification) { if !syncing, let i = n.userInfo?["NSObject"] as? SidebarNode { collapsed.remove(i.id); expandGroups(i) } }

    func outlineView(_ o: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? { SidebarRowView() }

    func outlineView(_ o: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let n = item as? SidebarNode else { return nil }
        switch n.kind {
        case .bot:
            return Team.bot(id: n.id).map(botCell)
        case .room:
            return Rooms.room(n.id).map(roomCell)
        case .group:
            let l = makeLabel(n.title, size: 11.5, weight: .medium, color: Theme.inkSoft)
            l.lineBreakMode = .byTruncatingMiddle
            l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let icon = NSImageView(image: symbol("folder", n.title, size: 11.5))
            icon.contentTintColor = Theme.inkSoft
            let plus = ActionButton("", symbol: "plus", size: 10) { [weak self] in self?.onNewBot?(n.workspaceId) }
            plus.toolTip = "New bot in \(n.title)"
            plus.setAccessibilityLabel(plus.toolTip)
            plus.isHidden = n.workspaceId?.isEmpty != false
            let cell = NSTableCellView()
            pin(hstack([icon, l, NSView(), plus], spacing: 6), in: cell, NSEdgeInsets(top: 4, left: 2, bottom: 4, right: 0))
            cell.toolTip = workspaces?.workspaces[n.workspaceId ?? ""]?.path
            return cell
        case .section, .workspace:
            let icon = NSImageView(image: symbol(n.kind == .workspace ? "folder" : n.id == SidebarView.roomsId ? "person.3" : n.id == SidebarView.botsId ? "person.2" : "pin", n.title, size: n.id == SidebarView.roomsId ? 12 : 15))
            icon.contentTintColor = Theme.inkSoft
            icon.widthAnchor.constraint(equalToConstant: 20).isActive = true
            let l = makeLabel(n.title, size: 13, weight: .medium, color: Theme.ink)
            l.lineBreakMode = .byTruncatingTail
            l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            var views: [NSView] = [icon, l, NSView()]
            if n.kind == .workspace {
                let plus = ActionButton("", symbol: "plus", size: 11) { [weak self] in self?.onNewSession?(n.id) }
                plus.toolTip = "New session in \(n.title)"
                views.append(plus)
            } else if n.id == SidebarView.roomsId || n.id == SidebarView.botsId {
                let rooms = n.id == SidebarView.roomsId
                let plus = ActionButton("", symbol: "plus", size: 11) { [weak self] in rooms ? self?.onNewRoom?() : self?.onNewBot?(nil) }
                plus.toolTip = rooms ? "New meeting room" : "New bot"
                plus.setAccessibilityLabel(plus.toolTip)
                views.append(plus)
            }
            let row = hstack(views, spacing: 8)
            let cell = NSTableCellView()
            // Ends inside the selection lane (8pt in from the list's edge), as the left side does.
            pin(row, in: cell, NSEdgeInsets(top: 4, left: 0, bottom: 4, right: 0))
            return cell
        case .session:
            let s = sessions?.sessions[n.id]
            let dot = NSView()
            dot.wantsLayer = true
            dot.layer?.cornerRadius = 3.5
            dot.layer?.backgroundColor = (s?.running ?? false) ? NSColor.systemBlue.cgColor : NSColor.clear.cgColor
            dot.widthAnchor.constraint(equalToConstant: 7).isActive = true
            dot.heightAnchor.constraint(equalToConstant: 7).isActive = true
            dot.toolTip = (s?.running ?? false) ? "Working" : nil
            let l = makeLabel(n.title, size: 13, color: n.archived ? Theme.inkSoft : Theme.ink)
            l.lineBreakMode = .byTruncatingTail
            l.toolTip = n.found
            l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let t = makeLabel(s.map { relativeTime($0.updatedAt) } ?? "", size: 11, color: Theme.inkSoft)
            t.setContentCompressionResistancePriority(.required, for: .horizontal)
            var parts: [NSView] = [dot, l, NSView(), t]
            // Archived sessions (shown with Show Archived Sessions): a box in place of the dot,
            // a dimmer title and an "Archived" tag, so they stand apart from the others.
            if n.archived {
                let box = NSImageView(image: symbol("archivebox", "Archived", size: 10))
                box.contentTintColor = Theme.inkSoft
                box.widthAnchor.constraint(equalToConstant: 12).isActive = true
                let tag = FillView(Theme.fill, radius: 4, border: Theme.hairline)
                let word = makeLabel("Archived", size: 10, weight: .medium, color: Theme.inkSoft)
                pin(word, in: tag, NSEdgeInsets(top: 1, left: 5, bottom: 1, right: 5))
                tag.setContentCompressionResistancePriority(.required, for: .horizontal)
                parts = [box, l, NSView(), tag]
            }
            let row = hstack(parts, spacing: 7)
            row.alignment = .centerY
            let cell = NSTableCellView()
            pin(row, in: cell, NSEdgeInsets(top: 4, left: 6, bottom: 4, right: 4))
            cell.setAccessibilityLabel(n.title + (n.archived ? ", archived" : "") + ((s?.running ?? false) ? ", working" : ""))
            return cell
        }
    }

    static let roomsId = "§rooms", botsId = "§bots", useSecretary = "Use the Secretary"

    /// A bot: its picture, name, job, and a dot while it works (blue) or waits for you (orange).
    private func botCell(_ b: Bot) -> NSView {
        let own = b.id == Team.secretaryId, status = botStatus?(b) ?? .idle
        let job = b.job.split(separator: "\n").first.map(String.init)
        let cell = SidebarView.faceCell(FaceView(b.look, side: 28), b.name, own ? "Shares out the work" : job ?? "No job written", status, unread: own && Rooms.unread.contains(b.id))
        cell.toolTip = status == .idle ? (b.job.isEmpty ? nil : b.job) : status.rawValue
        return cell
    }

    /// A meeting room: up to four of its bots, its name, and who is in it.
    private func roomCell(_ r: Room) -> NSView {
        let bots = Rooms.members(r), faces = bots.prefix(4).map { FaceView($0.look, side: bots.count == 1 ? 28 : 13) as NSView }
        let grid = vstack(stride(from: 0, to: faces.count, by: 2).map { hstack(Array(faces[$0..<min($0 + 2, faces.count)]), spacing: 2) }, spacing: 2)
        let box = NSView()
        box.translatesAutoresizingMaskIntoConstraints = false
        grid.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(grid)
        NSLayoutConstraint.activate([box.widthAnchor.constraint(equalToConstant: 28), box.heightAnchor.constraint(equalToConstant: 28),
                                     grid.centerXAnchor.constraint(equalTo: box.centerXAnchor), grid.centerYAnchor.constraint(equalTo: box.centerYAnchor)])
        let busy = r.tasks.filter { $0.started }.compactMap { Team.bot(id: $0.bot) }.map { botStatus?($0) ?? .idle }
        let status: Backend.BotStatus = busy.contains(.waiting) ? .waiting : r.tasks.isEmpty ? .idle : .working
        return SidebarView.faceCell(box, r.name, bots.isEmpty ? "No bots yet" : bots.map { $0.name }.joined(separator: ", "), status, unread: Rooms.unread.contains(r.id))
    }

    static func faceCell(_ face: NSView, _ title: String, _ under: String, _ status: Backend.BotStatus = .idle, unread: Bool = false) -> NSView {
        let name = makeLabel(title, size: 13, weight: unread ? .bold : .medium)
        let job = makeLabel(under, size: 11, color: Theme.inkSoft)
        for l in [name, job] { l.lineBreakMode = .byTruncatingTail; l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        let dot = FillView(status == .working ? .systemBlue : status == .waiting ? .systemOrange : unread ? Theme.ink : .clear, radius: 3.5)
        dot.widthAnchor.constraint(equalToConstant: 7).isActive = true
        dot.heightAnchor.constraint(equalToConstant: 7).isActive = true
        dot.isHidden = status == .idle && !unread       // its room goes to the words
        let text = vstack([name, job], spacing: 1)
        let row = hstack([face, text, NSView(), dot], spacing: 8)
        row.alignment = .centerY
        let cell = NSTableCellView()
        pin(row, in: cell, NSEdgeInsets(top: 4, left: 6, bottom: 4, right: 4))
        cell.setAccessibilityLabel(title + ", " + (status == .idle && unread ? "new answers" : status.rawValue))
        return cell
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !syncing, let n = outline.item(atRow: outline.selectedRow) as? SidebarNode else { return }
        if n.kind == .bot { onBot?(n.id); return }
        if n.kind == .room { onRoom?(n.id); return }
        guard n.kind == .session else { return }
        selectedSession = n.id
        onSelect?(n.id)
    }

    @objc private func doubleClick() {
        guard let n = outline.item(atRow: outline.clickedRow) as? SidebarNode, n.kind == .section || n.kind == .workspace || n.kind == .group else { return }
        if outline.isItemExpanded(n) { outline.collapseItem(n) } else { outline.expandItem(n) }
    }
}

extension SidebarView: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === outline.menu {
            menu.removeAllItems()
            guard let n = outline.item(atRow: outline.clickedRow) as? SidebarNode else { return }
            let built: NSMenu?
            switch n.kind {
            case .session: built = onSessionMenu?(n.id)
            case .workspace: built = onWorkspaceMenu?(n.id)
            case .section, .group: built = nil
            case .bot: built = onBotMenu?(n.id)
            case .room: built = onRoomMenu?(n.id)
            }
            for item in built?.items ?? [] { built?.removeItem(item); menu.addItem(item) }
        } else {
            // The view-options menu: only what this list has, with what is on ticked.
            for i in menu.items.dropFirst() { i.isHidden = (i.title == SidebarView.useSecretary) != teamMode }
            menu.items.first { $0.title == "Show Archived Sessions" }?.state = showArchived ? .on : .off
            menu.items.first { $0.title == SidebarView.useSecretary }?.state = Team.secretary == nil ? .off : .on
        }
    }
}


/// One Finder-style sidebar row: an icon and a label, highlighted under the pointer.
final class SidebarRow: NSView {
    private let action: () -> Void
    private var hovering = false { didSet { needsDisplay = true } }
    private var area: NSTrackingArea?
    private let label: NSTextField
    private let icon: NSImageView
    var title: String {
        get { label.stringValue }
        set { label.stringValue = newValue; setAccessibilityLabel(newValue) }
    }
    /// The colour of the words and icon (orange asks for attention).
    var tint: NSColor? {
        didSet { label.textColor = tint ?? Theme.ink; icon.contentTintColor = tint ?? Theme.inkSoft }
    }

    init(_ title: String, symbol name: String, _ action: @escaping () -> Void) {
        self.action = action
        icon = NSImageView(image: symbol(name, title, size: 15))
        label = makeLabel(title, size: 13, color: Theme.ink)
        super.init(frame: .zero)
        icon.contentTintColor = Theme.inkSoft
        icon.widthAnchor.constraint(equalToConstant: 20).isActive = true
        let row = hstack([icon, label, NSView()], spacing: 8)
        pin(row, in: self, NSEdgeInsets(top: 0, left: 6, bottom: 0, right: 6))
        heightAnchor.constraint(equalToConstant: 30).isActive = true
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let a = area { removeTrackingArea(a) }
        let a = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(a)
        area = a
    }
    override func mouseEntered(with event: NSEvent) { hovering = true; if let t = tip { HoverTip.shared.schedule(t, for: self) } }
    override func mouseExited(with event: NSEvent) { hovering = false; pressed = false; HoverTip.shared.hide(for: self) }
    private var pressed = false { didSet { needsDisplay = true } }
    /// Mieru's own tooltip, under the row (AppKit's drifted to the window corner).
    private var tip: String?
    override var toolTip: String? {
        get { tip }
        set { tip = newValue; super.toolTip = nil; setAccessibilityHelp(newValue) }
    }
    override func mouseDown(with event: NSEvent) { pressed = true }
    override func mouseDragged(with event: NSEvent) { pressed = bounds.contains(convert(event.locationInWindow, from: nil)) }
    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        pressed = false
        HoverTip.shared.hide(for: self)
        if inside { action() }
    }
    override func accessibilityPerformPress() -> Bool { action(); return true }
    override func draw(_ dirtyRect: NSRect) {
        guard hovering || pressed else { return }
        (pressed ? Theme.fillStrong : Theme.rowHover).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill()
    }
}

/// The selected session: a soft rounded fill, as in Finder, not the accent colour.
final class SidebarRowView: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        Theme.rowSelected.setFill()
        NSBezierPath(roundedRect: SidebarRowView.lane(self).insetBy(dx: 0, dy: 1), xRadius: 7, yRadius: 7).fill()
    }
    /// The part of the row inside the visible list, with equal margins on both sides,
    /// whatever width the column has before the list settles.
    static func lane(_ v: NSView) -> NSRect {
        var r = v.bounds
        if let clip = v.enclosingScrollView?.contentView {
            let visible = v.convert(clip.bounds, from: clip)
            r.origin.x = max(r.minX, visible.minX)
            r.size.width = min(r.maxX, visible.maxX) - r.origin.x
        }
        return r.insetBy(dx: 8, dy: 0)
    }
    override var isEmphasized: Bool { get { false } set {} }
    override func drawBackground(in dirtyRect: NSRect) {}
}

/// Search: a real text box (a soft filled field with a magnifier and ⌘F hint), so it no
/// longer reads as a button. Escape clears it.
final class SidebarSearchRow: NSView, NSTextFieldDelegate {
    private let field = NSTextField()
    private let clear: ActionButton
    private let hint = makeLabel("⌘F", size: 11, color: Theme.inkSoft)
    private var hovering = false { didSet { needsDisplay = true } }
    private var focused = false { didSet { needsDisplay = true; refresh() } }
    private var area: NSTrackingArea?
    var onChange: (() -> Void)?
    var text: String { field.stringValue }
    /// What it searches, shown while empty.
    var what = "" {
        didSet {
            field.placeholderAttributedString = NSAttributedString(string: what, attributes: [.foregroundColor: Theme.inkSoft, .font: NSFont.systemFont(ofSize: 13)])
            field.setAccessibilityLabel(what)
        }
    }

    override init(frame: NSRect) {
        clear = ActionButton("", symbol: "xmark.circle.fill", size: 12) {}
        super.init(frame: frame)
        let icon = NSImageView(image: symbol("magnifyingglass", "Search", size: 13))
        icon.contentTintColor = Theme.inkSoft
        icon.widthAnchor.constraint(equalToConstant: 16).isActive = true
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13)
        field.delegate = self
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        what = "Search sessions"
        clear.toolTip = "Clear"
        clear.isHidden = true
        clear.setHandler { [weak self] in self?.reset() }
        hint.setContentHuggingPriority(.required, for: .horizontal)
        let row = hstack([icon, field, hint, clear], spacing: 6)
        row.alignment = .centerY
        pin(row, in: self, NSEdgeInsets(top: 0, left: 9, bottom: 0, right: 8))
        heightAnchor.constraint(equalToConstant: 30).isActive = true
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    private func refresh() {
        clear.isHidden = field.stringValue.isEmpty
        hint.isHidden = focused || !field.stringValue.isEmpty
    }
    func focus() { window?.makeFirstResponder(field); focused = true }
    func reset() {
        field.stringValue = ""
        window?.makeFirstResponder(nil)
        focused = false
        onChange?()
    }
    func controlTextDidBeginEditing(_ obj: Notification) { focused = true }
    func controlTextDidChange(_ obj: Notification) {
        focused = true
        refresh()
        onChange?()
    }
    func controlTextDidEndEditing(_ obj: Notification) { focused = false }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        if sel == #selector(NSResponder.cancelOperation(_:)) { reset(); return true }
        return false
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let a = area { removeTrackingArea(a) }
        let a = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(a)
        area = a
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) { focus() }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .iBeam) }
    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: r, xRadius: 8, yRadius: 8)
        (hovering || focused ? Theme.fillStrong : Theme.fill).setFill()
        path.fill()
        path.lineWidth = focused ? 1.5 : 1
        (focused ? NSColor.controlAccentColor.withAlphaComponent(0.7) : Theme.hairline).setStroke()
        path.stroke()
    }
}

