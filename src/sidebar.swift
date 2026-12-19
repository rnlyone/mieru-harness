// The left column: navigation, then workspaces with their sessions, then the account.

import AppKit

final class SidebarNode: NSObject {
    enum Kind { case section, workspace, session }
    let kind: Kind
    let id: String
    var title: String
    var children: [SidebarNode] = []
    var workspaceId: String?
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
                logoLead.animator().constant = fullScreen ? SidebarView.inset + 2 : 84
            }
        }
    }

    override func layout() {
        super.layout()
        // The list's single column fills it exactly, also after the sidebar is shown again
        // or resized while hidden.
        // (The inset style keeps its own margins, so the list sizes the column itself.)
        outline.sizeLastColumnToFit()
    }
    /// A navigation row you can type into, as in Claude: no capsule.
    let search = SidebarSearchRow()
    private var roots: [SidebarNode] = []
    private var syncing = false
    let accountButton = NSButton()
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
        let navs = vstack([
            SidebarRow("New Session", symbol: "square.and.pencil") { [weak self] in self?.onNewSession?(nil) },
            search,
            SidebarRow("Plugins", symbol: "puzzlepiece.extension") { [weak self] in self?.onNav?("plugins") },
            SidebarRow("Automation Tasks", symbol: "clock.arrow.circlepath") { [weak self] in self?.onNav?("automation") },
        ], spacing: 0)

        let wsTitle = makeLabel("Workspaces", size: 11, weight: .semibold, color: Theme.inkSoft)
        let addWs = ActionButton("", symbol: "plus", size: 12) { [weak self] in self?.onAddWorkspace?() }
        addWs.toolTip = "Add a workspace folder"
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
        view.menu?.delegate = self
        view.toolTip = "View options"
        let wsBar = hstack([wsTitle, NSView(), view, addWs], spacing: 6)


        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("c"))
        col.resizingMask = .autoresizingMask
        outline.addTableColumn(col)
        // One column, always as wide as the list: rows never run past its right edge.
        outline.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        outline.outlineTableColumn = col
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

        accountButton.isBordered = false
        accountButton.alignment = .left
        accountButton.font = .systemFont(ofSize: 13)
        accountButton.contentTintColor = Theme.ink
        accountButton.image = symbol("gearshape", "Settings", size: 15)
        accountButton.imagePosition = .imageLeading
        accountButton.title = "  Settings"
        accountButton.target = self
        accountButton.action = #selector(account)
        accountButton.toolTip = "Settings (⌘,)"
        let archiveRow = SidebarRow("Archive", symbol: "archivebox") { [weak self] in self?.showArchive() }
        archiveRow.toolTip = "Archived folders and sessions"
        self.archiveRow = archiveRow
        let foot = vstack([accountButton, connection], spacing: 2)
        let rule = NSBox()
        rule.boxType = .separator

        let i = SidebarView.inset
        for v in [navs, wsBar, scroll, archiveRow, rule, foot] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            logoLead,
            logo.centerYAnchor.constraint(equalTo: topAnchor, constant: 18),
            logo.heightAnchor.constraint(equalToConstant: 17),
            logo.widthAnchor.constraint(equalToConstant: 22),

            navs.topAnchor.constraint(equalTo: topAnchor, constant: SidebarView.buttonRow),
            navs.leadingAnchor.constraint(equalTo: leadingAnchor, constant: i - 4),
            navs.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -(i - 4)),

            wsBar.topAnchor.constraint(equalTo: navs.bottomAnchor, constant: 18),
            wsBar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: i + 2),
            wsBar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -i),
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
            foot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: i + 2),
            foot.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -i),
            foot.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
        ])
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    @objc private func account() { onNav?("account") }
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
        func keep(_ id: String) -> Bool {
            if !showArchived && ws.archived.contains(id) { return false }
            if let s = ss.sessions[id], s.subagent || s.parent != nil { return false }
            return q.isEmpty || ss.title(id).lowercased().contains(q)
        }
        func node(_ id: String, _ wsId: String?) -> SidebarNode {
            var title = ss.title(id)
            if ws.archived.contains(id) { title += "  (archived)" }
            let n = SidebarNode(.session, id, title)
            n.workspaceId = wsId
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
        for r in roots where !collapsed.contains(r.id) { outline.expandItem(r) }
        select(selectedSession)
        syncing = false
    }

    func select(_ id: String?) {
        selectedSession = id
        syncing = true
        defer { syncing = false }
        for r in roots { for c in r.children where c.id == id {
            let row = outline.row(forItem: c)
            if row >= 0 { outline.selectRowIndexes([row], byExtendingSelection: false); outline.scrollRowToVisible(row) }
            return
        } }
        outline.deselectAll(nil)
    }


    func outlineView(_ o: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { (item as? SidebarNode)?.children.count ?? roots.count }
    func outlineView(_ o: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { (item as? SidebarNode)?.children[index] ?? roots[index] }
    func outlineView(_ o: NSOutlineView, isItemExpandable item: Any) -> Bool { (item as? SidebarNode)?.kind != .session }
    func outlineView(_ o: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat { 28 }
    func outlineView(_ o: NSOutlineView, shouldSelectItem item: Any) -> Bool { (item as? SidebarNode)?.kind == .session }
    func outlineViewItemDidCollapse(_ n: Notification) { if !syncing, let i = n.userInfo?["NSObject"] as? SidebarNode { collapsed.insert(i.id) } }
    func outlineViewItemDidExpand(_ n: Notification) { if !syncing, let i = n.userInfo?["NSObject"] as? SidebarNode { collapsed.remove(i.id) } }

    func outlineView(_ o: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? { SidebarRowView() }

    func outlineView(_ o: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let n = item as? SidebarNode else { return nil }
        switch n.kind {
        case .section, .workspace:
            let icon = NSImageView(image: symbol(n.kind == .section ? "pin" : "folder", n.title, size: 15))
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
            }
            let row = hstack(views, spacing: 8)
            let cell = NSTableCellView()
            pin(row, in: cell, NSEdgeInsets(top: 4, left: 0, bottom: 4, right: 8))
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
            let l = makeLabel(n.title, size: 13)
            l.lineBreakMode = .byTruncatingTail
            l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let t = makeLabel(s.map { relativeTime($0.updatedAt) } ?? "", size: 11, color: Theme.inkSoft)
            t.setContentCompressionResistancePriority(.required, for: .horizontal)
            let row = hstack([dot, l, NSView(), t], spacing: 7)
            let cell = NSTableCellView()
            pin(row, in: cell, NSEdgeInsets(top: 4, left: 6, bottom: 4, right: 8))
            cell.setAccessibilityLabel(n.title + ((s?.running ?? false) ? ", working" : ""))
            return cell
        }
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !syncing, let n = outline.item(atRow: outline.selectedRow) as? SidebarNode, n.kind == .session else { return }
        selectedSession = n.id
        onSelect?(n.id)
    }

    @objc private func doubleClick() {
        guard let n = outline.item(atRow: outline.clickedRow) as? SidebarNode, n.kind != .session else { return }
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
            case .section: built = nil
            }
            for item in built?.items ?? [] { built?.removeItem(item); menu.addItem(item) }
        } else {
            // The view-options menu: tick the archived toggle.
            menu.items.first { $0.title == "Show Archived Sessions" }?.state = showArchived ? .on : .off
        }
    }
}


/// One Finder-style sidebar row: an icon and a label, highlighted under the pointer.
final class SidebarRow: NSView {
    private let action: () -> Void
    private var hovering = false { didSet { needsDisplay = true } }
    private var area: NSTrackingArea?

    init(_ title: String, symbol name: String, _ action: @escaping () -> Void) {
        self.action = action
        super.init(frame: .zero)
        let icon = NSImageView(image: symbol(name, title, size: 15))
        icon.contentTintColor = Theme.inkSoft
        icon.widthAnchor.constraint(equalToConstant: 20).isActive = true
        let label = makeLabel(title, size: 13, color: Theme.ink)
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
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { action() }
    }
    override func accessibilityPerformPress() -> Bool { action(); return true }
    override func draw(_ dirtyRect: NSRect) {
        guard hovering else { return }
        Theme.rowHover.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill()
    }
}

/// The selected session: a soft rounded fill, as in Finder, not the accent colour.
final class SidebarRowView: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        Theme.rowSelected.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 8, dy: 1), xRadius: 7, yRadius: 7).fill()
    }
    override var isEmphasized: Bool { get { false } set {} }
    override func drawBackground(in dirtyRect: NSRect) {}
}

/// "Search" in the navigation: a row with a magnifier that you type into. Escape clears it.
final class SidebarSearchRow: NSView, NSTextFieldDelegate {
    private let field = NSTextField()
    private let clear: ActionButton
    private var hovering = false { didSet { needsDisplay = true } }
    private var area: NSTrackingArea?
    var onChange: (() -> Void)?
    var text: String { field.stringValue }

    override init(frame: NSRect) {
        clear = ActionButton("", symbol: "xmark.circle.fill", size: 12) {}
        super.init(frame: frame)
        let icon = NSImageView(image: symbol("magnifyingglass", "Search", size: 15))
        icon.contentTintColor = Theme.inkSoft
        icon.widthAnchor.constraint(equalToConstant: 20).isActive = true
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13)
        field.placeholderAttributedString = NSAttributedString(string: "Search", attributes: [.foregroundColor: Theme.ink, .font: NSFont.systemFont(ofSize: 13)])
        field.delegate = self
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.setAccessibilityLabel("Search sessions")
        clear.toolTip = "Clear"
        clear.isHidden = true
        clear.setHandler { [weak self] in self?.reset() }
        let row = hstack([icon, field, clear], spacing: 8)
        pin(row, in: self, NSEdgeInsets(top: 0, left: 6, bottom: 0, right: 8))
        heightAnchor.constraint(equalToConstant: 30).isActive = true
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    func focus() { window?.makeFirstResponder(field) }
    func reset() {
        field.stringValue = ""
        clear.isHidden = true
        window?.makeFirstResponder(nil)
        onChange?()
    }
    func controlTextDidChange(_ obj: Notification) {
        clear.isHidden = field.stringValue.isEmpty
        field.placeholderAttributedString = NSAttributedString(string: "Search", attributes: [.foregroundColor: Theme.inkSoft, .font: NSFont.systemFont(ofSize: 13)])
        onChange?()
    }
    func controlTextDidEndEditing(_ obj: Notification) {
        field.placeholderAttributedString = NSAttributedString(string: "Search", attributes: [.foregroundColor: Theme.ink, .font: NSFont.systemFont(ofSize: 13)])
    }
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
    override func draw(_ dirtyRect: NSRect) {
        guard hovering || !field.stringValue.isEmpty else { return }
        Theme.rowHover.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill()
    }
}
