// The right column: the session's files, terminals, background jobs, and its state
// (to-dos, plan, goal, context, subagents, skills, outline).

import AppKit
import UniformTypeIdentifiers
import PDFKit

/// The right column works like tabs: Files, Terminal, Jobs, Info and Browser open once each,
/// from the + menu or when something in the chat needs them; every previewed file gets a
/// tab of its own. Each tab closes on its own.
final class RightPanel: NSView {
    enum Kind: String, CaseIterable {
        case files, terminal, jobs, info, browser, preview
        var title: String { ["files": "Files", "terminal": "Terminal", "jobs": "Jobs", "info": "Info", "browser": "Browser", "preview": "Preview"][rawValue]! }
        var icon: String { ["files": "folder", "terminal": "terminal", "jobs": "gearshape.2", "info": "info.circle", "browser": "globe", "preview": "doc.text"][rawValue]! }
        /// The order of the old segmented control, kept for the View menu's ⌥⌘1…5.
        static let menuOrder: [Kind] = [.files, .terminal, .jobs, .info, .browser]
    }
    final class Tab {
        let id: String
        let kind: Kind
        var title: String
        let view: NSView
        init(id: String, kind: Kind, title: String, view: NSView) { self.id = id; self.kind = kind; self.title = title; self.view = view }
    }

    let files = FilesPanel()
    let terminal = TerminalPanel()
    let jobs = JobsPanel()
    let info = InfoPanel()
    let browser = BrowserPanel()

    private(set) var tabs: [Tab] = []
    private(set) var selected: String?
    private let strip = NSStackView()
    /// The rounded track the tabs sit in, as in Terminal and Finder.
    private let track = FillView(Theme.tabTrack, radius: RightPanel.trackRadius)
    private let addWell = FillView(Theme.tabTrack, radius: RightPanel.trackHeight / 2)
    /// A capsule track, as in Safari and Finder tabs: its corner is half its height, and
    /// the tabs 3 inside it are capsules too, so the two curves stay concentric.
    static let trackInset: CGFloat = 8
    static let trackHeight: CGFloat = 30
    static let trackRadius: CGFloat = trackHeight / 2
    static let tabInset: CGFloat = 3
    /// A plain button that pops its menu: the plus sits exactly in the middle of its circle
    /// (a pop-up button leaves room for an arrow and draws its image off centre).
    private let add = NSButton()
    private let addMenu = NSMenu()
    private let host = NSView()
    private let empty = NSStackView()
    private weak var api: DSHAPI?
    private var session: String?
    private var jobsRunning = 0
    /// Something asked to be seen while the panel is closed: the window opens it.
    var onReveal: (() -> Void)?
    /// The current session's workspace folder, for files given relative to it.
    var workspaceRoot: (() -> String?)?
    /// A review draft made in a preview's annotation mode, to attach to the next message.
    var onDraftAttachment: ((URL) -> Void)? { didSet { browser.onDraftAttachment = onDraftAttachment } }
    /// Files that open in a Browser tab: media in a player, spreadsheets in the grid.

    override init(frame: NSRect) {
        super.init(frame: frame)
        strip.orientation = .horizontal
        strip.spacing = 2
        strip.alignment = .centerY
        strip.distribution = .fillEqually
        strip.translatesAutoresizingMaskIntoConstraints = false
        track.translatesAutoresizingMaskIntoConstraints = false
        track.addSubview(strip)
        addWell.translatesAutoresizingMaskIntoConstraints = false

        add.isBordered = false
        add.bezelStyle = .regularSquare
        add.title = ""
        add.image = symbol("plus", "Open a tab", size: 13, weight: .medium)
        add.imagePosition = .imageOnly
        add.imageScaling = .scaleNone
        add.target = self
        add.action = #selector(showAddMenu)
        add.contentTintColor = Theme.inkSoft
        add.toolTip = "Open Files, Terminal, Jobs, Info or Browser"
        add.setAccessibilityLabel("Open a tab")
        for k in Kind.menuOrder {
            let item = ClosureMenuItem(k.title) { [weak self] in self?.show(k) }
            item.image = symbol(k.icon, k.title, size: 13)
            addMenu.addItem(item)
        }
        addMenu.addItem(.separator())
        addMenu.addItem(ClosureMenuItem("New Browser Tab") { [weak self] in self?.show(.browser); self?.browser.newTab() })
        add.translatesAutoresizingMaskIntoConstraints = false

        host.translatesAutoresizingMaskIntoConstraints = false
        empty.orientation = .vertical
        empty.spacing = 6
        empty.addArrangedSubview(makeLabel("Nothing open", size: 13, weight: .semibold, color: Theme.inkSoft))
        let hint = makeLabel("Use + to open Files, Terminal, Jobs, Info or Browser. Files and links from the chat open here too.", size: 12, color: Theme.inkSoft)
        hint.alignment = .center
        hint.lineBreakMode = .byWordWrapping
        hint.cell?.wraps = true
        hint.cell?.truncatesLastVisibleLine = true
        hint.maximumNumberOfLines = 3
        hint.preferredMaxLayoutWidth = 220
        empty.addArrangedSubview(hint)
        empty.translatesAutoresizingMaskIntoConstraints = false

        addWell.addSubview(add)
        for v in [track, addWell, host, empty] { addSubview(v) }
        let e = RightPanel.trackInset, h = RightPanel.trackHeight, t = RightPanel.tabInset
        NSLayoutConstraint.activate([
            // The same inset on the top, the side and between track and +: every gap matches.
            track.topAnchor.constraint(equalTo: topAnchor, constant: e),
            track.heightAnchor.constraint(equalToConstant: h),
            track.leadingAnchor.constraint(equalTo: leadingAnchor, constant: e),
            track.trailingAnchor.constraint(equalTo: addWell.leadingAnchor, constant: -6),
            strip.topAnchor.constraint(equalTo: track.topAnchor, constant: t),
            strip.bottomAnchor.constraint(equalTo: track.bottomAnchor, constant: -t),
            strip.leadingAnchor.constraint(equalTo: track.leadingAnchor, constant: t),
            strip.trailingAnchor.constraint(equalTo: track.trailingAnchor, constant: -t),
            addWell.topAnchor.constraint(equalTo: track.topAnchor),
            addWell.widthAnchor.constraint(equalToConstant: h),
            addWell.heightAnchor.constraint(equalToConstant: h),
            addWell.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -e),
            add.centerXAnchor.constraint(equalTo: addWell.centerXAnchor),
            add.centerYAnchor.constraint(equalTo: addWell.centerYAnchor),
            add.widthAnchor.constraint(equalToConstant: h),
            add.heightAnchor.constraint(equalToConstant: h),
            host.topAnchor.constraint(equalTo: track.bottomAnchor, constant: 8),
            host.leadingAnchor.constraint(equalTo: leadingAnchor),
            host.trailingAnchor.constraint(equalTo: trailingAnchor),
            host.bottomAnchor.constraint(equalTo: bottomAnchor),
            empty.centerXAnchor.constraint(equalTo: host.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: host.centerYAnchor, constant: -30),
        ])

        files.onPreview = { [weak self] p in self?.preview(p) }
        browser.onShowSource = { [weak self] f in self?.preview(f.path, source: true) }
        terminal.reveal = { [weak self] in self?.show(.terminal) }
        jobs.onCount = { [weak self] n in self?.jobsChanged(n) }

        // Reopen what was open last time; a first launch starts with Files.
        let saved = UserDefaults.standard.stringArray(forKey: "rightTabs") ?? ["files"]
        for k in saved.compactMap(Kind.init(rawValue:)) where k != .preview { open(k, select: false) }
        let sel = UserDefaults.standard.string(forKey: "rightTabSelected")
        select(tabs.first { $0.id == sel }?.id ?? tabs.first?.id)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    @objc private func showAddMenu() {
        addMenu.popUp(positioning: nil, at: NSPoint(x: 0, y: add.bounds.height + 4), in: add)
    }

    private func view(for k: Kind) -> NSView {
        switch k {
        case .files: return files
        case .terminal: return terminal
        case .jobs: return jobs
        case .info: return info
        case .browser: return browser
        case .preview: return NSView()
        }
    }

    /// Opens (or brings forward) the one tab of a kind.
    func show(_ k: Kind) {
        onReveal?()
        open(k, select: true)
    }
    /// The View menu's numbered items.
    func show(_ index: Int) { if Kind.menuOrder.indices.contains(index) { show(Kind.menuOrder[index]) } }

    private func open(_ k: Kind, select doSelect: Bool) {
        if tabs.first(where: { $0.id == k.rawValue }) == nil {
            tabs.append(Tab(id: k.rawValue, kind: k, title: title(for: k), view: view(for: k)))
            rebuildStrip()
        }
        if doSelect { select(k.rawValue) }
        save()
    }

    private func title(for k: Kind) -> String {
        k == .jobs && jobsRunning > 0 ? "Jobs (\(jobsRunning))" : k.title
    }

    /// A file of this session's workspace, in a tab of its own.
    func preview(_ path: String, source: Bool = false) {
        guard let s = session else { return }
        if !source, LocalViewer.inBrowser(path), let root = workspaceRoot?() ?? (path.hasPrefix("/") ? "/" : nil) {
            let abs = path.hasPrefix("/") ? path : (root as NSString).appendingPathComponent(path)
            onReveal?()
            show(.browser)
            browser.openLocal(URL(fileURLWithPath: abs))
            return
        }
        let id = "preview:" + path
        onReveal?()
        if tabs.first(where: { $0.id == id }) == nil {
            let v = FilePreview(api: api, scope: s, path: path)
            v.absolutePath = path.hasPrefix("/") ? path : workspaceRoot?().map { ($0 as NSString).appendingPathComponent(path) }
            v.onDraft = { [weak self] u in self?.onDraftAttachment?(u) }
            tabs.append(Tab(id: id, kind: .preview, title: (path as NSString).lastPathComponent, view: v))
            rebuildStrip()
        }
        select(id)
    }

    func demoAnnotate() { (tabs.first { $0.id == selected }?.view as? FilePreview)?.demoAnnotate() }

    func close(_ id: String) {
        guard let i = tabs.firstIndex(where: { $0.id == id }) else { return }
        let t = tabs.remove(at: i)
        t.view.removeFromSuperview()
        if selected == id { select(tabs.indices.contains(i) ? tabs[i].id : tabs.last?.id) }
        rebuildStrip()
        save()
    }

    func select(_ id: String?) {
        selected = id
        for t in tabs where t.id != id { t.view.removeFromSuperview() }
        if let t = tabs.first(where: { $0.id == id }) {
            if t.view.superview !== host {
                t.view.translatesAutoresizingMaskIntoConstraints = false
                t.view.isHidden = false
                host.addSubview(t.view)
                NSLayoutConstraint.activate([
                    t.view.topAnchor.constraint(equalTo: host.topAnchor),
                    t.view.leadingAnchor.constraint(equalTo: host.leadingAnchor),
                    t.view.trailingAnchor.constraint(equalTo: host.trailingAnchor),
                    t.view.bottomAnchor.constraint(equalTo: host.bottomAnchor),
                ])
            }
            if t.kind == .terminal { terminal.activate() }
            if t.kind == .files { files.activate() }
            if t.kind == .info { info.refresh() }
            if t.kind == .browser { browser.activate() }
        }
        empty.isHidden = id != nil
        for case let b as PanelTabButton in strip.arrangedSubviews { b.isSelected = b.tabId == id }
        if let id = id, !id.hasPrefix("preview:") { UserDefaults.standard.set(id, forKey: "rightTabSelected") }
    }

    private func rebuildStrip() {
        strip.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for t in tabs {
            let b = PanelTabButton(id: t.id, title: t.title, icon: t.kind.icon,
                                   select: { [weak self] in self?.select(t.id) },
                                   close: { [weak self] in self?.close(t.id) })
            b.isSelected = t.id == selected
            if t.kind == .preview { b.fullTip = (t.view as? FilePreview)?.path }
            strip.addArrangedSubview(b)
            // Every tab the same width, whatever its title (fillEqually alone yields to a long one).
            if let first = strip.arrangedSubviews.first, first !== b { b.widthAnchor.constraint(equalTo: first.widthAnchor).isActive = true }
        }
        track.isHidden = tabs.isEmpty
    }

    private func save() {
        UserDefaults.standard.set(tabs.filter { $0.kind != .preview }.map { $0.id }, forKey: "rightTabs")
    }

    /// A job started from the chat brings the Jobs tab forward.
    private func jobsChanged(_ n: Int) {
        let started = n > jobsRunning
        jobsRunning = n
        if let t = tabs.first(where: { $0.kind == .jobs }) {
            t.title = title(for: .jobs)
            for case let b as PanelTabButton in strip.arrangedSubviews where b.tabId == t.id { b.setTitle(t.title) }
        }
        if started && !binding { show(.jobs) }
    }
    private var binding = false

    func bind(api: DSHAPI?, session: String?, projections: ProjectionStore?) {
        let changed = session != self.session
        self.api = api
        self.session = session
        if changed {
            // Previews belong to the session's workspace.
            for t in tabs where t.kind == .preview { close(t.id) }
            jobsRunning = 0
        }
        binding = true
        files.bind(api: api, session: session)
        terminal.bind(api: api, session: session)
        jobs.bind(api: api, session: session)
        info.bind(api: api, session: session, projections: projections)
        // The job list loads asynchronously: counts that arrive just after a switch are not "new".
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.binding = false }
    }
}

/// One tab in the right panel's strip, as in Terminal: the close button on the left (shown
/// on hover and on the selected tab), the icon and title centred. Narrow tabs keep only
/// the icon, with the title in the tooltip.
final class PanelTabButton: NSView {
    let tabId: String
    private let label: NSTextField
    private let icon: NSImageView
    private let closeButton: ActionButton
    private let content: NSStackView
    private let onSelect: () -> Void
    private var hovering = false { didSet { update() } }
    private var area: NSTrackingArea?
    var isSelected = false { didSet { update() } }
    var fullTip: String? { didSet { update() } }
    private var compact = false
    /// Whether the icon still fits beside the whole title.
    private var roomForIcon = true

    init(id: String, title: String, icon iconName: String, select: @escaping () -> Void, close: @escaping () -> Void) {
        tabId = id
        onSelect = select
        label = makeLabel(title, size: 12, color: Theme.ink)
        label.lineBreakMode = .byTruncatingMiddle
        // Full title while the tab has room; the edge constraints shorten it when it hasn't.
        label.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(740), for: .horizontal)
        closeButton = ActionButton("", symbol: "xmark", size: 8.5) { close() }
        icon = NSImageView(image: symbol(iconName, title, size: 11.5))
        content = hstack([icon, label], spacing: 5)
        content.detachesHiddenViews = true
        // The stack hugs its content harder than the title resists shrinking unless told otherwise.
        content.setHuggingPriority(NSLayoutConstraint.Priority(200), for: .horizontal)
        icon.setContentCompressionResistancePriority(.required, for: .horizontal)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = RightPanel.trackRadius - RightPanel.tabInset
        layer?.cornerCurve = .continuous
        icon.contentTintColor = Theme.inkSoft
        closeButton.toolTip = "Close \(title)"
        for v in [content, closeButton] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            closeButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5),
            closeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 16),
            closeButton.heightAnchor.constraint(equalToConstant: 16),
            // Centred while there is room; a long title may lean right of centre rather than shrink.
            { let c = content.centerXAnchor.constraint(equalTo: centerXAnchor); c.priority = NSLayoutConstraint.Priority(700); return c }(),
            content.centerYAnchor.constraint(equalTo: centerYAnchor),
            content.leadingAnchor.constraint(greaterThanOrEqualTo: closeButton.trailingAnchor, constant: 3),
            content.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            heightAnchor.constraint(equalToConstant: RightPanel.trackHeight - 2 * RightPanel.tabInset),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(title)
        update()
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    func setTitle(_ t: String) { label.stringValue = t; setAccessibilityLabel(t); update() }

    override func layout() {
        super.layout()
        let c = bounds.width < 84
        // Room beside the close button (24) and the right edge (8) for icon, gap and the whole title.
        // (The icon's own width plus a little slack: titles in a wider font must not be cut.)
        let r = bounds.width - 32 >= label.intrinsicContentSize.width + 5 + max(icon.intrinsicContentSize.width, 12) + 3
        // Showing or hiding the title changes what the row holds: lay it out again.
        if c != compact || r != roomForIcon {
            compact = c; roomForIcon = r; update()
            DispatchQueue.main.async { [weak self] in self?.needsLayout = true; self?.layoutSubtreeIfNeeded() }
        }
    }

    private func update() {
        let saved = NSAppearance.current
        NSAppearance.current = effectiveAppearance
        layer?.backgroundColor = isSelected ? Theme.tabSelected.cgColor : hovering ? Theme.rowHover.cgColor : NSColor.clear.cgColor
        layer?.shadowOpacity = isSelected ? 1 : 0
        layer?.shadowColor = NSColor.black.withAlphaComponent(0.18).cgColor
        layer?.shadowRadius = 1.5
        layer?.shadowOffset = CGSize(width: 0, height: -0.5)
        NSAppearance.current = saved
        label.textColor = isSelected ? Theme.ink : Theme.inkSoft
        label.isHidden = compact
        // A narrow tab has no room for both: hovering it shows the close button instead of the icon.
        closeButton.isHidden = !(hovering || (isSelected && !compact))
        icon.isHidden = compact ? hovering : !roomForIcon
        toolTip = compact ? label.stringValue : fullTip
        setAccessibilityValue(isSelected ? 1 : 0)
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); update() }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let a = area { removeTrackingArea(a) }
        let a = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(a)
        area = a
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func mouseDown(with event: NSEvent) { onSelect() }
    override func otherMouseUp(with event: NSEvent) { if event.buttonNumber == 2 { closeButton.performClick(nil) } }
    override func accessibilityPerformPress() -> Bool { onSelect(); return true }
}

// ---------------------------------------------------------------------------
// Files
// ---------------------------------------------------------------------------

final class FileNode: NSObject {
    let path: String
    let name: String
    let isDir: Bool
    var children: [FileNode]?
    init(path: String, name: String, isDir: Bool) { self.path = path; self.name = name; self.isDir = isDir }
}

final class FilesPanel: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate {
    private weak var api: DSHAPI?
    private var session: String?
    private let outline = NSOutlineView()
    private var root: [FileNode] = []
    private let title = makeLabel("", size: 13, weight: .semibold)
    private var watch: RemoteStream?
    private var loadedFor: String?
    var onOpenExternally: ((String) -> Void)?
    /// A file was chosen: the panel opens it in a preview tab.
    var onPreview: ((String) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("f"))
        outline.addTableColumn(col)
        outline.outlineTableColumn = col
        outline.headerView = nil
        outline.backgroundColor = .clear
        outline.dataSource = self
        outline.delegate = self
        // Finder's list: roomy rows, its own file icons, a soft rounded selection.
        outline.rowSizeStyle = .custom
        outline.rowHeight = 28
        outline.intercellSpacing = NSSize(width: 0, height: 2)
        outline.indentationPerLevel = 16
        if #available(macOS 11.0, *) { outline.style = .inset }
        outline.selectionHighlightStyle = .regular
        outline.setAccessibilityLabel("Workspace files")
        let menu = NSMenu()
        menu.addItem(ClosureMenuItem("Open") { [weak self] in self?.openClicked() })
        menu.addItem(ClosureMenuItem("Reveal in Finder") { [weak self] in self?.revealClicked() })
        menu.addItem(ClosureMenuItem("Copy Path") { [weak self] in
            guard let self = self, let n = self.outline.item(atRow: self.outline.clickedRow) as? FileNode else { return }
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(n.path, forType: .string)
        })
        outline.menu = menu
        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let refresh = ActionButton("", symbol: "arrow.clockwise", size: 12) { [weak self] in self?.reload() }
        refresh.toolTip = "Refresh"
        let top = hstack([title, NSView(), refresh], spacing: 6)
        top.heightAnchor.constraint(equalToConstant: 26).isActive = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(top)
        addSubview(scroll)
        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: topAnchor),
            top.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            top.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            scroll.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 0),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: 0),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
        ])
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    func bind(api: DSHAPI?, session: String?) {
        guard session != self.session else { return }
        self.api = api
        self.session = session
        loadedFor = nil
        root = []
        outline.reloadData()
        watch?.cancel()
        watch = nil
        if !isHidden { activate() }
    }

    func activate() {
        guard let s = session, loadedFor != s else { return }
        loadedFor = s
        reload()
        // Refresh when files change on disk.
        watch?.cancel()
        watch = api?.stream("workspaceFiles/changes", ["workspaceFileScopeId": s, "path": "."], persistent: false) { [weak self] v in
            guard let f = v as? J, f.str("kind") != "ready" else { return }
            NSObject.cancelPreviousPerformRequests(withTarget: self as Any, selector: #selector(FilesPanel.reload), object: nil)
            self?.perform(#selector(FilesPanel.reload), with: nil, afterDelay: 0.6)
        }
    }

    private func list(_ path: String, _ done: @escaping ([FileNode]) -> Void) {
        guard let s = session else { return }
        api?.call("workspaceFiles/list", ["workspaceFileScopeId": s, "path": path.isEmpty ? "." : path]) { r in
            guard case .success(let v) = r, let j = v as? J else { done([]); return }
            let base = j.str("path") ?? ""
            let nodes = j.objs("entries").map { e -> FileNode in
                let name = e.str("name") ?? ""
                return FileNode(path: base.isEmpty ? name : base + "/" + name, name: name, isDir: e.str("type") == "directory")
            }.sorted { ($0.isDir ? 0 : 1, $0.name.lowercased()) < ($1.isDir ? 0 : 1, $1.name.lowercased()) }
            done(nodes)
        }
    }

    @objc func reload() {
        let expanded = (0..<outline.numberOfRows).compactMap { outline.item(atRow: $0) as? FileNode }.filter { outline.isItemExpanded($0) }.map { $0.path }
        list("") { [weak self] nodes in
            guard let self = self else { return }
            self.root = nodes
            self.title.stringValue = nodes.isEmpty ? "No files" : "Workspace"
            self.outline.reloadData()
            self.reexpand(expanded, in: nodes)
        }
    }

    private func reexpand(_ paths: [String], in nodes: [FileNode]) {
        for n in nodes where n.isDir && paths.contains(n.path) {
            list(n.path) { [weak self] kids in
                n.children = kids
                self?.outline.reloadItem(n, reloadChildren: true)
                self?.outline.expandItem(n)
                self?.reexpand(paths, in: kids)
            }
        }
    }

    func outlineView(_ o: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let n = item as? FileNode else { return root.count }
        return n.children?.count ?? 0
    }
    func outlineView(_ o: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { (item as? FileNode)?.children?[index] ?? root[index] }
    func outlineView(_ o: NSOutlineView, isItemExpandable item: Any) -> Bool { (item as? FileNode)?.isDir ?? false }
    func outlineView(_ o: NSOutlineView, shouldExpandItem item: Any) -> Bool {
        guard let n = item as? FileNode, n.children == nil else { return true }
        list(n.path) { [weak self] kids in
            n.children = kids
            self?.outline.reloadItem(n, reloadChildren: true)
            self?.outline.expandItem(n)
        }
        return false
    }
    func outlineView(_ o: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let n = item as? FileNode else { return nil }
        let icon = NSImageView(image: fileIcon(n.name, isDir: n.isDir))
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.widthAnchor.constraint(equalToConstant: 18).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 18).isActive = true
        let l = makeLabel(n.name, size: 13, color: n.name.hasPrefix(".") ? Theme.inkSoft : Theme.ink)
        l.lineBreakMode = .byTruncatingMiddle
        l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let cell = NSTableCellView()
        pin(hstack([icon, l], spacing: 8), in: cell, NSEdgeInsets(top: 3, left: 2, bottom: 3, right: 10))
        cell.setAccessibilityLabel(n.name + (n.isDir ? ", folder" : ""))
        return cell
    }
    func outlineView(_ o: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? { SidebarRowView() }
    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard let n = outline.item(atRow: outline.selectedRow) as? FileNode, !n.isDir else { return }
        onPreview?(n.path)
    }

    private func clicked() -> FileNode? { outline.item(atRow: outline.clickedRow) as? FileNode }
    private func openClicked() { if let n = clicked() { onOpenExternally?(n.path) } }
    private func revealClicked() { if let n = clicked() { onOpenExternally?("reveal:" + n.path) } }

}

// ---------------------------------------------------------------------------
// Terminal
// ---------------------------------------------------------------------------

final class TerminalPanel: NSView {
    private weak var api: DSHAPI?
    private var session: String?
    private let picker = NSPopUpButton(frame: .zero, pullsDown: false)
    private let term = TerminalView(frame: NSRect(x: 0, y: 0, width: 300, height: 300))
    private let scroll = TermScroll()
    private var attach: RemoteStream?
    private var terminalId: String?
    private var sequence = 0
    private var terminals: [J] = []
    private var shells: [J] = []
    private let empty = makeLabel("No terminal yet.", size: 12, color: Theme.inkSoft)

    override init(frame: NSRect) {
        super.init(frame: frame)
        picker.target = self
        picker.action = #selector(pick)
        picker.controlSize = .small
        let new = NSPopUpButton(frame: .zero, pullsDown: true)
        new.isBordered = false
        new.addItem(withTitle: "")
        new.item(at: 0)?.image = symbol("plus", "New terminal", size: 12)
        (new.cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow
        new.toolTip = "New terminal"
        new.menu?.delegate = self
        let rename = ActionButton("", symbol: "pencil", size: 11) { [weak self] in self?.renameCurrent() }
        rename.toolTip = "Rename terminal"
        let close = ActionButton("", symbol: "xmark", size: 11) { [weak self] in self?.closeCurrent() }
        close.toolTip = "Close terminal"
        let bar = hstack([picker, NSView(), new, rename, close], spacing: 6)
        bar.heightAnchor.constraint(equalToConstant: 26).isActive = true
        empty.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = term
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let frame = FillView(Theme.color(Theme.rgb(0xFBFCFD), Theme.rgb(0x101318)), radius: 10, border: Theme.hairline)
        frame.translatesAutoresizingMaskIntoConstraints = false
        pin(scroll, in: frame, NSEdgeInsets(top: 2, left: 2, bottom: 2, right: 2))
        addSubview(bar)
        addSubview(frame)
        addSubview(empty)
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: topAnchor),
            bar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            bar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            frame.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 6),
            frame.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            frame.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            frame.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            empty.centerXAnchor.constraint(equalTo: frame.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: frame.centerYAnchor),
        ])
        scroll.onTile = { [weak self] in guard let self = self else { return }; self.term.fit(to: self.scroll.contentSize) }
        term.onInput = { [weak self] s in self?.write(s) }
        term.onResize = { [weak self] c, r in
            guard let self = self, let a = self.attach else { return }
            self.sequence += 1
            a.send(["type": "resize", "sequence": self.sequence, "cols": c, "rows": r] as J)
        }
    }
    required init?(coder: NSCoder) { fatalError("not used") }


    func bind(api: DSHAPI?, session: String?) {
        guard session != self.session else { return }
        self.api = api
        self.session = session
        detach()
        terminals = []
        refreshPicker()
        if !isHidden { activate() }
    }

    func activate() {
        guard let s = session else { return }
        api?.call("terminal/shells", ["agentId": s]) { [weak self] r in if case .success(let v) = r { self?.shells = v as? [J] ?? [] } }
        reloadList(select: terminalId)
    }

    private func reloadList(select: String?) {
        guard let s = session else { return }
        api?.call("terminal/list", ["sessionId": s]) { [weak self] r in
            guard let self = self, case .success(let v) = r else { return }
            self.terminals = (v as? [J]) ?? ((v as? J)?.objs("terminals") ?? [])
            self.refreshPicker()
            let id = select ?? self.terminals.first?.str("id")
            if let id = id, id != self.terminalId || self.attach == nil { self.attachTo(id) }
        }
    }

    private func refreshPicker() {
        picker.removeAllItems()
        for t in terminals {
            picker.addItem(withTitle: t.str("title") ?? t.str("name") ?? t.str("id") ?? "Terminal")
            picker.lastItem?.representedObject = t.str("id")
        }
        if let id = terminalId, let i = terminals.firstIndex(where: { $0.str("id") == id }) { picker.selectItem(at: i) }
        picker.isHidden = terminals.isEmpty
        empty.isHidden = !terminals.isEmpty
    }

    @objc private func pick() {
        if let id = picker.selectedItem?.representedObject as? String { attachTo(id) }
    }

    func create(shell: String?) {
        guard let s = session else { return }
        let id = "t-" + UUID().uuidString.prefix(8).lowercased()
        var req: J = ["id": id, "cols": term.cols, "rows": term.rows]
        if let sh = shell { req["shellPath"] = sh }
        api?.run("terminal/create", ["agentId": s, "request": req], in: window) { [weak self] _ in self?.reloadList(select: id) }
    }

    /// Runs a chat snippet in a new terminal. The snippet holds its own attachment, which
    /// types the command and keeps receiving output after this panel attaches and takes
    /// over the input.
    func run(_ command: String, _ r: SnippetRun) {
        guard let s = session, let api = api else { r.fail("Open a session first."); return }
        let id = "t-" + UUID().uuidString.prefix(8).lowercased()
        let first = command.components(separatedBy: "\n").first ?? command
        let title = "Run: " + (first.count > 28 ? String(first.prefix(27)) + "…" : first)
        let req: J = ["id": id, "cols": max(term.cols, 80), "rows": max(term.rows, 24)]
        r.reveal = { [weak self] in self?.reveal?(); self?.reloadList(select: id) }
        r.interrupt = { [weak self] in
            guard let self = self else { return }
            if self.terminalId != id { self.reloadList(select: id) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { if self.terminalId == id { self.write("\u{3}") } }
        }
        api.call("terminal/create", ["agentId": s, "request": req]) { [weak self, weak r] res in
            guard let self = self, let r = r else { return }
            if case .failure(let e) = res { r.fail(e.description); return }
            api.call("terminal/rename", ["agentId": s, "id": id, "title": title]) { _ in }
            r.began(title: title)
            var typed = false
            var handed = false
            let stream = api.stream("terminal/attach", ["agentId": s, "id": id], persistent: false) { [weak self, weak r] v in
                guard let f = v as? J, let r = r else { return }
                switch f.str("type") {
                case "snapshot":
                    guard !typed else { return }
                    typed = true
                    // Lines typed together run one after another, as pasted into a shell.
                    let data = command.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r") + "\r"
                    r.stream?.send(["type": "write", "sequence": 1, "data": data] as J)
                case "ack":
                    // The command is in: show the terminal, which takes over typing.
                    if !handed { handed = true; self?.reloadList(select: id) }
                case "output": r.feed(f.str("data") ?? "")
                case "state":
                    if let st = f.at("info.status") as? String, st != "running" { r.ended(st) }
                default: break
                }
            }
            stream.onEnd = { [weak r] e in if let e = e, r?.finished == false { r?.fail(e.description) } }
            r.stream = stream
        }
    }
    /// Brings the Terminal tab forward; set by the right panel.
    var reveal: (() -> Void)?

    private func attachTo(_ id: String) {
        guard let s = session else { return }
        detach()
        terminalId = id
        sequence = 0      // input is numbered from 1 on every attachment
        term.reset()
        refreshPicker()
        attach = api?.stream("terminal/attach", ["agentId": s, "id": id], persistent: false) { [weak self] v in
            guard let self = self, let f = v as? J else { return }
            switch f.str("type") {
            case "snapshot":
                self.term.reset()
                self.term.feed(f.str("screen") ?? "")
                self.term.writable = f.bool("writable")
                self.term.onResize?(self.term.cols, self.term.rows)
            case "output": self.term.feed(f.str("data") ?? "")
            case "state":
                self.term.writable = f.bool("writable")
                if let st = f.at("info.status") as? String, st != "running" { self.term.feed("\r\n[\(st)]\r\n") }
            default: break
            }
        }
        attach?.onEnd = { [weak self] _ in self?.attach = nil }
        window?.makeFirstResponder(term)
    }

    private func detach() {
        attach?.cancel()
        attach = nil
        terminalId = nil
    }

    private func write(_ s: String) {
        guard let a = attach else { return }
        sequence += 1
        a.send(["type": "write", "sequence": sequence, "data": s] as J)
    }

    private func renameCurrent() {
        guard let s = session, let id = terminalId else { return }
        prompt("Rename terminal", value: picker.titleOfSelectedItem ?? "", in: window) { [weak self] title in
            self?.api?.run("terminal/rename", ["agentId": s, "id": id, "title": title], in: self?.window) { _ in self?.reloadList(select: id) }
        }
    }

    private func closeCurrent() {
        guard let s = session, let id = terminalId else { return }
        api?.run("terminal/close", ["agentId": s, "id": id], in: window) { [weak self] _ in
            self?.detach()
            self?.term.reset()
            self?.reloadList(select: nil)
        }
    }
}

extension TerminalPanel: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        while menu.items.count > 1 { menu.removeItem(at: 1) }
        menu.addItem(ClosureMenuItem("Default Shell") { [weak self] in self?.create(shell: nil) })
        for sh in shells {
            let path = sh.str("path")
            menu.addItem(ClosureMenuItem(sh.str("name") ?? path ?? "Shell") { [weak self] in self?.create(shell: path) })
        }
    }
}

// ---------------------------------------------------------------------------
// Background jobs
// ---------------------------------------------------------------------------

final class JobsPanel: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private weak var api: DSHAPI?
    private var session: String?
    private var rows: [J] = []
    private let table = NSTableView()
    private var listStream: RemoteStream?
    private var follow: RemoteStream?
    private let output: NSTextView
    private let outputScroll: NSScrollView
    private let kill = NSButton()
    private var followed: String?

    override init(frame: NSRect) {
        (outputScroll, output) = textArea(NSAttributedString())
        super.init(frame: frame)
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("j"))
        table.addTableColumn(col)
        table.headerView = nil
        table.backgroundColor = .clear
        table.dataSource = self
        table.delegate = self
        table.rowHeight = 40
        table.setAccessibilityLabel("Background jobs")
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        kill.title = "Stop Job"
        kill.bezelStyle = .rounded
        kill.controlSize = .small
        kill.target = self
        kill.action = #selector(killJob)
        kill.isEnabled = false
        let split = NSSplitView()
        split.isVertical = false
        split.dividerStyle = .thin
        split.addArrangedSubview(scroll)
        split.addArrangedSubview(outputScroll)
        split.translatesAutoresizingMaskIntoConstraints = false
        addSubview(split)
        addSubview(kill)
        kill.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            split.topAnchor.constraint(equalTo: topAnchor),
            split.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            split.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            split.bottomAnchor.constraint(equalTo: kill.topAnchor, constant: -6),
            kill.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            kill.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 100),
        ])
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    var onCount: ((Int) -> Void)?

    func bind(api: DSHAPI?, session: String?) {
        guard session != self.session else { return }
        self.api = api
        self.session = session
        listStream?.cancel()
        follow?.cancel()
        rows = []
        followed = nil
        output.string = ""
        table.reloadData()
        guard let s = session else { return }
        listStream = api?.stream("job/list", ["request": ["sessionId": s]]) { [weak self] v in
            guard let self = self, let f = v as? J, f.str("type") == "rows" else { return }
            self.rows = f.objs("jobs").sorted { ($0.num("startedAt") ?? 0) > ($1.num("startedAt") ?? 0) }
            self.table.reloadData()
            if let id = self.followed, let i = self.rows.firstIndex(where: { $0.str("id") == id }) {
                self.table.selectRowIndexes([i], byExtendingSelection: false)
            }
            self.kill.isEnabled = self.rows.first { $0.str("id") == self.followed }?.str("status") == "running"
            self.onCount?(self.rows.filter { $0.str("status") == "running" }.count)
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let j = rows[row]
        let status = j.str("status") ?? ""
        let icon = NSImageView(image: symbol(status == "running" ? "circle.dotted" : status == "completed" ? "checkmark.circle" : "xmark.octagon", status, size: 12))
        icon.contentTintColor = status == "failed" ? .systemRed : Theme.inkSoft
        let title = makeLabel(j.str("label") ?? j.str("id") ?? "", size: 12.5, weight: .medium)
        let sub = makeLabel([j.str("kind") ?? "", status, j.str("progress") ?? "", relativeTime(j.num("startedAt") ?? 0)].filter { !$0.isEmpty }.joined(separator: " · "), size: 11, color: Theme.inkSoft)
        let cell = NSTableCellView()
        pin(hstack([icon, vstack([title, sub], spacing: 1)], spacing: 6), in: cell, NSEdgeInsets(top: 3, left: 4, bottom: 3, right: 4))
        return cell
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard rows.indices.contains(table.selectedRow), let id = rows[table.selectedRow].str("id"), id != followed else { return }
        followed = id
        kill.isEnabled = rows[table.selectedRow].str("status") == "running"
        output.string = ""
        follow?.cancel()
        var req: J = ["jobId": id]
        if let s = session { req["sessionId"] = s }
        follow = api?.stream("job/follow", ["request": req], persistent: false) { [weak self] v in
            guard let self = self, let f = v as? J else { return }
            if f.str("type") == "output" {
                let atEnd = self.output.visibleRect.maxY >= self.output.bounds.maxY - 20
                for c in f.objs("chunks") {
                    let err = c.str("channel") == "stderr"
                    self.output.textStorage?.append(plain(c.str("text") ?? "", size: 11.5, color: err ? .systemRed : Theme.ink, mono: true))
                }
                if atEnd { self.output.scrollToEndOfDocument(nil) }
            }
        }
    }
    @objc private func killJob() {
        guard let s = session, let id = followed else { return }
        api?.run("job/kill", ["request": ["sessionId": s, "jobId": id]], in: window)
    }
}

// ---------------------------------------------------------------------------
// Session info: to-dos, plan, goal, context, subagents, skills, outline
// ---------------------------------------------------------------------------

final class InfoPanel: NSView {
    private weak var api: DSHAPI?
    private weak var projections: ProjectionStore?
    private var session: String?
    private let stack = vstack([], spacing: 14)
    private var skills: [J] = []
    var onJumpToSeq: ((Int) -> Void)?
    var onOpenSession: ((String) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        let scroll = NSScrollView()
        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)
        scroll.documentView = doc
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        pin(scroll, in: self)
        NSLayoutConstraint.activate([
            doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.topAnchor.constraint(equalTo: doc.topAnchor, constant: 4),
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor, constant: -12),
            stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor, constant: -12),
        ])
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    func bind(api: DSHAPI?, session: String?, projections: ProjectionStore?) {
        let changed = session != self.session
        self.api = api
        self.projections = projections
        self.session = session
        if changed, let s = session {
            skills = []
            api?.call("skills/list", ["request": ["sessionId": s]]) { [weak self] r in
                if case .success(let v) = r { self?.skills = (v as? J)?.objs("skills") ?? []; self?.refresh() }
            }
        }
        refresh()
    }

    private func section(_ title: String, _ body: [NSView]) {
        guard !body.isEmpty else { return }
        let head = makeLabel(title.uppercased(), size: 10.5, weight: .semibold, color: Theme.inkSoft)
        addFull(head, to: stack)
        for v in body { addFull(v, to: stack) }
    }

    private func text(_ s: String, size: CGFloat = 12.5, color: NSColor = Theme.ink, mono: Bool = false) -> NSTextField {
        selectable(plain(s, size: size, color: color, mono: mono))
    }

    func refresh() {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard let s = session, let p = projections else {
            addFull(text("Open a session to see its details.", color: Theme.inkSoft), to: stack)
            return
        }
        // Goal
        if let g = p.get(s, "goal") as? J, !g.isEmpty {
            let obj = g.str("objective") ?? g.str("text") ?? jsonText(g)
            let status = g.str("status") ?? g.str("state") ?? ""
            let buttons = hstack([
                ActionButton(status == "paused" ? "Resume" : "Pause", size: 11) { [weak self] in self?.goal(status == "paused" ? "resume" : "pause", g) },
                ActionButton("Complete", size: 11) { [weak self] in self?.goal("complete", g) },
                ActionButton("Edit", size: 11) { [weak self] in
                    prompt("Edit goal", value: obj, in: self?.window) { t in
                        self?.api?.run("goals/edit", ["agentId": s, "ref": self?.goalRef(g) ?? NSNull(), "request": ["objective": t]], in: self?.window)
                    }
                },
                ActionButton("Clear", size: 11) { [weak self] in self?.goal("clear", g) },
            ], spacing: 10)
            section("Goal", [text(obj), text(status, size: 11, color: Theme.inkSoft), buttons])
        } else {
            section("Goal", [ActionButton("Set a goal…", symbol: "target", size: 11.5) { [weak self] in
                prompt("Set a goal", "Mieru keeps working toward it across turns.", in: self?.window) { t in
                    self?.api?.run("goals/create", ["agentId": s, "request": ["objective": t]], in: self?.window)
                }
            }])
        }
        // To-dos
        if let todos = (p.get(s, "todos") as? [J]) ?? ((p.get(s, "todos") as? J)?.objs("items")), !todos.isEmpty {
            section("To-dos", [selectable(todoText(todos))])
        }
        // Plan
        if let plan = p.get(s, "plan") as? J {
            var views: [NSView] = []
            if let a = plan["active"], !(a is NSNull), (a as? Bool) != false { views.append(text("Plan mode is on.", color: Theme.inkSoft)) }
            if let pending = plan["pending"] as? J, let body = pending.str("plan") ?? pending.str("text") {
                views.append(contentsOf: Markdown.blocks(body).map { b -> NSView in
                    switch b {
                    case .text(let t): return selectable(t)
                    case .code(let c, let lang): return CodeBlockView(c, language: lang, size: 11)
                    case .table(let rows): return TableBlockView(rows) { selectable($0) }
                    }
                })
            } else if let pending = plan["pending"] as? String { views.append(text(pending)) }
            section("Plan", views)
        }
        // Context and usage
        var usage: [String] = []
        if let u = p.get(s, "tokenUsage") as? J {
            let input = (u.num("uncachedInputTokens") ?? 0) + (u.num("cacheReadTokens") ?? 0) + (u.num("cacheWriteTokens") ?? 0)
            usage.append("Input \(formatTokens(input)) · output \(formatTokens(u.num("outputTokens") ?? 0))")
            if input > 0 { usage.append("Cache hit \(Int(100 * (u.num("cacheReadTokens") ?? 0) / input))%") }
        }
        if let c = p.get(s, "contextPressure") as? J, let w = c.num("contextWindow"), w > 0 {
            let used = c.num("pressureTokens") ?? c.num("projectedTokens") ?? 0
            usage.append("Context \(formatTokens(used)) of \(formatTokens(w)) (\(Int(100 * used / w))%)")
        }
        if let b = p.get(s, "contextBreakdown") as? J {
            for (k, v) in b.sorted(by: { $0.key < $1.key }) {
                if let n = (v as? NSNumber)?.doubleValue { usage.append("  \(humanize(k)): \(formatTokens(n))") }
                else if let o = v as? J, let n = o.num("tokens") { usage.append("  \(humanize(k)): \(formatTokens(n))") }
            }
        }
        if let st = p.get(s, "sessionStats") as? J {
            for (k, v) in st.sorted(by: { $0.key < $1.key }) where v is NSNumber { usage.append("\(humanize(k)): \(v)") }
        }
        if !usage.isEmpty { section("Context", [text(usage.joined(separator: "\n"), size: 12)]) }
        // Working directory and permissions
        var where_: [String] = []
        if let wd = p.get(s, "workingDirectory") as? String { where_.append(wd) } else if let wd = (p.get(s, "workingDirectory") as? J)?.str("path") { where_.append(wd) }
        if let perm = (p.get(s, "permissions") as? J)?.str("currentValue") { where_.append("Access: \(perm)") }
        if !where_.isEmpty { section("Workspace", [text(where_.joined(separator: "\n"), size: 12)]) }
        // Subagents
        if let cat = p.get(s, "subagentCatalog") as? J, !cat.isEmpty {
            let agents = (cat["agents"] as? [J]) ?? (cat["items"] as? [J]) ?? cat.values.compactMap { $0 as? J }
            let views: [NSView] = agents.map { a in
                let id = a.str("sessionId") ?? a.str("agentId") ?? a.str("id") ?? ""
                let title = a.str("description") ?? a.str("title") ?? id
                let state = a.str("status") ?? a.str("state") ?? ""
                return ActionButton("\(title)  \(state)", symbol: "person.2", size: 11.5) { [weak self] in if !id.isEmpty { self?.onOpenSession?(id) } }
            }
            section("Subagents", views)
        }
        // Skills
        if !skills.isEmpty {
            section("Skills", skills.map { sk in
                let t = NSMutableAttributedString(attributedString: plain(sk.str("name") ?? "", size: 12.5, weight: .medium))
                if let d = sk.str("description") { t.append(plain("\n" + d, size: 11.5, color: Theme.inkSoft)) }
                return selectable(t)
            })
        }
        // Chapters the user pinned
        if let chapters = p.get(s, "chapters") as? [J], !chapters.isEmpty {
            section("Chapters", chapters.map { c in
                let seq = c.int("seq") ?? 0
                let b = ActionButton(String((c.str("title") ?? "Chapter").prefix(80)), symbol: "bookmark.fill", size: 11.5, tint: Theme.ink) { [weak self] in self?.onJumpToSeq?(seq) }
                b.lineBreakMode = .byTruncatingTail
                b.alignment = .left
                return b
            })
        }
        // Outline of turns
        if let outline = p.get(s, "turnOutline") as? [J], !outline.isEmpty {
            section("Outline", outline.suffix(40).map { t in
                let seq = t.int("seq") ?? 0
                let prompt = (t.str("prompt") ?? "").replacingOccurrences(of: "\n", with: " ")
                let b = ActionButton(String(prompt.prefix(80)), size: 11.5, tint: Theme.ink) { [weak self] in self?.onJumpToSeq?(seq) }
                b.lineBreakMode = .byTruncatingTail
                b.alignment = .left
                return b
            })
        }
    }

    private func goalRef(_ g: J) -> Any { g["ref"] ?? g["id"] ?? g["goalId"] ?? NSNull() }
    private func goal(_ action: String, _ g: J) {
        guard let s = session else { return }
        api?.run("goals/" + action, ["agentId": s, "ref": goalRef(g)], in: window)
    }
}

// ---------------------------------------------------------------------------
// One file, shown in its own tab: images, PDF, Office documents (as PDF), text.
// ---------------------------------------------------------------------------

final class FilePreview: NSView {
    let path: String
    private weak var api: DSHAPI?
    private let scope: String

    init(api: DSHAPI?, scope: String, path: String) {
        self.api = api
        self.scope = scope
        self.path = path
        super.init(frame: .zero)
        load()
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    private func load() {
        let s = scope
        let ext = (path as NSString).pathExtension.lowercased()
        let images = ["png", "jpg", "jpeg", "gif", "webp", "heic", "tiff", "bmp", "ico"]
        let office = ["doc", "docx", "xls", "xlsx", "ppt", "pptx"]
        let path = self.path
        show(makeLabel("Loading \((path as NSString).lastPathComponent)…", size: 12, color: Theme.inkSoft))
        if images.contains(ext) || ext == "pdf" || ext == "svg" {
            api?.readBytes(scope: s, path: path) { [weak self] data in
                guard let self = self else { return }
                if ext == "pdf", let d = data, let doc = PDFDocument(data: d) { self.showPDF(doc) }
                else if let d = data, let img = NSImage(data: d) {
                    let v = NSImageView(image: img)
                    v.imageScaling = .scaleProportionallyDown
                    self.show(v)
                } else { self.show(makeLabel("This file cannot be previewed.", size: 12, color: Theme.inkSoft)) }
            }
        } else if office.contains(ext) {
            api?.call("officeToPdf/render", ["workspaceFileScopeId": s, "path": path, "priority": "foreground"]) { [weak self] r in
                guard let self = self else { return }
                if case .success(let v) = r, let j = v as? J, let d = (j["data"] as? Data) ?? (j["bytes"] as? Data) ?? (j["pdf"] as? Data), let doc = PDFDocument(data: d) {
                    self.showPDF(doc)
                } else if case .failure(let e) = r {
                    self.show(selectable(plain("Preview failed: \(e.description)", size: 12, color: Theme.inkSoft)))
                } else { self.show(makeLabel("This document cannot be previewed.", size: 12, color: Theme.inkSoft)) }
            }
        } else {
            api?.call("workspaceFiles/read", ["workspaceFileScopeId": s, "path": path, "range": ["offset": 1, "limit": 4000] as J]) { [weak self] r in
                guard let self = self else { return }
                switch r {
                case .success(let v):
                    let j = v as? J ?? [:]
                    var text = j.str("text") ?? ""
                    if !j.bool("eof") { text += "\n…" }
                    let (sv, tv) = textArea(Highlighter.highlight(text, language: Highlighter.language(forPath: path), size: 11.5))
                    // Source previews use the same fixed dark code surface as chat.
                    sv.appearance = NSAppearance(named: .darkAqua)
                    tv.drawsBackground = true
                    tv.backgroundColor = CodeTheme.background
                    tv.insertionPointColor = CodeTheme.plain
                    sv.wantsLayer = true
                    sv.layer?.cornerRadius = 8
                    sv.layer?.masksToBounds = true
                    self.show(sv)
                case .failure(let e):
                    self.show(selectable(plain(e.description, size: 12, color: Theme.inkSoft)))
                }
            }
        }
    }

    // -- annotation mode -------------------------------------------------------------------

    /// The file on disk, for placing comments back in it (slide, paragraph, cell).
    var absolutePath: String?
    var onDraft: ((URL) -> Void)?
    private struct Note { let page: Int; let quote: String; let comment: String; let location: String; let marks: [PDFAnnotation] }
    private var notes: [Note] = []
    private var annotating = false
    private weak var pdf: AnnotatingPDFView?
    private let annotateButton = NSButton()
    private let notesButton = NSPopUpButton(frame: .zero, pullsDown: true)
    private let draftButton = NSButton()
    private var commentPopover: NSPopover?

    private func showPDF(_ doc: PDFDocument) {
        let v = AnnotatingPDFView()
        v.document = doc
        v.autoScales = true
        v.backgroundColor = .clear
        v.onSelectionDone = { [weak self] in self?.selectionDone() }
        v.onRegion = { [weak self] page, rect in self?.regionDone(page, rect) }
        pdf = v
        show(v)
        addToolbar(above: v)
    }

    /// Annotate, the comments made so far, and Draft as Attachment, over the document.
    private func addToolbar(above v: NSView) {
        guard let card = v.superview else { return }
        annotateButton.title = " Annotate"
        annotateButton.image = symbol("highlighter", "Annotate", size: 12)
        annotateButton.imagePosition = .imageLeading
        annotateButton.setButtonType(.pushOnPushOff)
        annotateButton.bezelStyle = .recessed
        annotateButton.font = .systemFont(ofSize: 12, weight: .medium)
        annotateButton.target = self
        annotateButton.action = #selector(toggleAnnotate)
        annotateButton.toolTip = "Select text, or drag a box around anything else, then comment on it"
        notesButton.isBordered = false
        notesButton.font = .systemFont(ofSize: 12)
        (notesButton.cell as? NSPopUpButtonCell)?.arrowPosition = .arrowAtBottom
        draftButton.title = "Draft as Attachment"
        draftButton.bezelStyle = .recessed
        draftButton.font = .systemFont(ofSize: 12, weight: .medium)
        draftButton.target = self
        draftButton.action = #selector(draftNotes)
        draftButton.toolTip = "Write the comments into a review file and attach it to your next message"
        let hint = makeLabel("Select text, or drag a box around a picture (⌥ over text)", size: 11.5, color: Theme.inkSoft)
        hint.identifier = NSUserInterfaceItemIdentifier("hint")
        let bar = hstack([annotateButton, hint, NSView(), notesButton, draftButton], spacing: 8)
        bar.alignment = .centerY
        bar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bar)
        // The card moves down to make room for the bar.
        for c in constraints where (c.firstItem as? NSView) === card && c.firstAttribute == .top { c.isActive = false }
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            bar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            bar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            card.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 6),
        ])
        refreshToolbar()
    }

    private func refreshToolbar() {
        annotateButton.state = annotating ? .on : .off
        annotateButton.contentTintColor = annotating ? .controlAccentColor : Theme.ink
        (annotateButton.superview?.subviews.first { $0.identifier?.rawValue == "hint" })?.isHidden = !annotating || !notes.isEmpty
        notesButton.isHidden = notes.isEmpty
        draftButton.isHidden = notes.isEmpty
        notesButton.removeAllItems()
        notesButton.addItem(withTitle: "\(notes.count) comment\(notes.count == 1 ? "" : "s")")
        for (i, n) in notes.enumerated() {
            let title = "p. \(n.page): " + (n.comment.isEmpty ? "“" + n.quote.prefix(40) + "”" : String(n.comment.prefix(60)))
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let sub = NSMenu()
            sub.addItem(ClosureMenuItem("Go to Comment") { [weak self] in
                guard let self = self, let mark = self.notes[safe: i]?.marks.first, let page = mark.page else { return }
                self.pdf?.go(to: mark.bounds, on: page)
            })
            sub.addItem(ClosureMenuItem("Remove Comment") { [weak self] in self?.removeNote(i) })
            item.submenu = sub
            notesButton.menu?.addItem(item)
        }
        if notes.count > 1 {
            notesButton.menu?.addItem(.separator())
            notesButton.menu?.addItem(ClosureMenuItem("Remove All Comments") { [weak self] in
                guard let self = self else { return }
                while !self.notes.isEmpty { self.removeNote(0) }
            })
        }
    }

    /// Turns annotation on, comments on one phrase and opens the box for another (visual checks).
    func demoAnnotate() {
        guard let doc = pdf?.document else { return }
        toggleAnnotate()
        if let a = doc.findString("cara hidup", withOptions: .caseInsensitive).first { addNote(a, quote: a.string ?? "", comment: "Make this the title.") }
        if let b = doc.findString("120 shops in the city", withOptions: .caseInsensitive).first { pdf?.setCurrentSelection(b, animate: false); selectionDone() }
        else if let p = doc.page(at: 0) { let b = p.bounds(for: .cropBox); regionDone(p, NSRect(x: b.minX + b.width * 0.2, y: b.midY, width: b.width * 0.5, height: b.height * 0.2)) }
    }

    @objc private func toggleAnnotate() {
        annotating.toggle()
        pdf?.annotating = annotating
        refreshToolbar()
    }

    private func removeNote(_ i: Int) {
        guard notes.indices.contains(i) else { return }
        for m in notes[i].marks { m.page?.removeAnnotation(m) }
        notes.remove(at: i)
        refreshToolbar()
    }

    /// Text selected while annotating: ask for the comment beside it.
    private func selectionDone() {
        guard annotating, let v = pdf, let sel = v.currentSelection, let page = sel.pages.first,
              let quote = sel.string?.trimmingCharacters(in: .whitespacesAndNewlines), !quote.isEmpty else { return }
        askComment(quote, at: sel.bounds(for: page), on: page) { [weak self] in self?.addNote(sel, quote: quote, comment: $0) }
    }

    /// A box drawn while annotating: it is marked at once and goes away if no comment is made.
    private func regionDone(_ page: PDFPage, _ rect: NSRect) {
        guard annotating, let doc = pdf?.document else { return }
        let all = page.bounds(for: .cropBox), n = doc.index(for: page) + 1
        let quote = page.selection(for: rect)?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let place = String(format: "Page %d, region x=%.2f y=%.2f w=%.2f h=%.2f (fractions of the page, from its top left)", n,
                           (rect.minX - all.minX) / all.width, (all.maxY - rect.maxY) / all.height, rect.width / all.width, rect.height / all.height)
        let mark = PDFAnnotation(bounds: rect, forType: .square, withProperties: nil)
        mark.color = .systemOrange
        mark.interiorColor = NSColor.systemYellow.withAlphaComponent(0.18)
        page.addAnnotation(mark)
        askComment(quote.isEmpty ? "Region of page \(n)" : quote, at: rect, on: page, cancelled: { page.removeAnnotation(mark) }) { [weak self] c in
            mark.contents = c
            self?.add(Note(page: n, quote: quote, comment: c, location: place, marks: [mark]))
        }
    }

    private func askComment(_ quote: String, at area: NSRect, on page: PDFPage, cancelled: (() -> Void)? = nil, _ done: @escaping (String) -> Void) {
        guard let v = pdf else { return }
        commentPopover?.close()
        let field = NSTextField(string: "")
        field.placeholderString = "What should change here?"
        field.font = .systemFont(ofSize: 13)
        field.widthAnchor.constraint(equalToConstant: 280).isActive = true
        let quoteLabel = makeLabel("“" + String(quote.prefix(140)) + (quote.count > 140 ? "…”" : "”"), size: 11.5, color: Theme.inkSoft)
        quoteLabel.maximumNumberOfLines = 3
        quoteLabel.preferredMaxLayoutWidth = 280
        let pop = NSPopover()
        pop.behavior = .transient
        var kept = false
        let add = pushButton("Comment", primary: true) { [weak pop] in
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
        add.keyEquivalent = "\r"
        let cancel = pushButton("Cancel") { [weak pop] in pop?.close() }
        let box = vstack([quoteLabel, field, hstack([NSView(), cancel, add], spacing: 8)], spacing: 8)
        box.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        let vc = NSViewController()
        vc.view = box
        pop.contentViewController = vc
        let rect = v.convert(area, from: page)
        pop.show(relativeTo: rect.insetBy(dx: -2, dy: -2), of: v, preferredEdge: .maxY)
        commentPopover = pop
        DispatchQueue.main.async { field.window?.makeFirstResponder(field) }
    }

    private func addNote(_ sel: PDFSelection, quote: String, comment: String) {
        guard let doc = pdf?.document else { return }
        var marks: [PDFAnnotation] = []
        for line in sel.selectionsByLine() {
            guard let page = line.pages.first else { continue }
            let mark = PDFAnnotation(bounds: line.bounds(for: page), forType: .highlight, withProperties: nil)
            mark.color = NSColor.systemYellow.withAlphaComponent(0.45)
            if !comment.isEmpty { mark.contents = comment }
            page.addAnnotation(mark)
            marks.append(mark)
        }
        let first = sel.pages.first.map { doc.index(for: $0) + 1 } ?? 1
        add(Note(page: first, quote: quote, comment: comment, location: "", marks: marks))
        pdf?.clearSelection()
    }

    private func add(_ n: Note) { notes.append(n); refreshToolbar() }

    /// The comments as a review file (Rust places each in the source file), then attached.
    @objc private func draftNotes() {
        guard !notes.isEmpty else { return }
        let file = absolutePath ?? path
        let name = (file as NSString).lastPathComponent
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let out = mieruDataDir() + "/annotations/\((name as NSString).deletingPathExtension) review \(stamp.prefix(19)).md"
        let input: J = ["out": out, "notes": notes.map { ["page": $0.page, "quote": $0.quote, "comment": $0.comment, "location": $0.location] as J }]
        draftButton.isEnabled = false
        let notes = self.notes
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var made: String?
            if case .success(let d) = Kit.run(["annotate", file], input: Data(jsonText(input, pretty: false).utf8), timeout: 30),
               let j = try? JSONSerialization.jsonObject(with: d) as? J { made = j.str("path") }
            // Without the kit, the same draft with pages only.
            if made == nil { made = FilePreview.writeDraft(file: file, notes: notes.map { ($0.page, $0.quote, ($0.location.isEmpty ? "" : $0.location + ": ") + $0.comment) }, to: out) }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.draftButton.isEnabled = true
                guard let p = made else { NSSound.beep(); return }
                self.onDraft?(URL(fileURLWithPath: p))
            }
        }
    }

    static func writeDraft(file: String, notes: [(Int, String, String)], to out: String) -> String? {
        var md = "# Review notes: \((file as NSString).lastPathComponent)\n\nFile: `\(file)`\n\nComments made on this file in the preview. Use them to revise it.\n"
        for (i, n) in notes.enumerated() {
            let quote: String = n.1.components(separatedBy: "\n").map { "> " + $0 }.joined(separator: "\n")
            let comment: String = n.2.isEmpty ? "(No comment: revisit this part.)" : n.2
            md += "\n## \(i + 1). Page \(n.0)\n\n\(quote)\n\n\(comment)\n"
        }
        try? FileManager.default.createDirectory(atPath: (out as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        return (try? md.write(toFile: out, atomically: true, encoding: .utf8)) == nil ? nil : out
    }

    private func show(_ v: NSView) {
        subviews.forEach { $0.removeFromSuperview() }
        guard v is NSTextField else {
            // PDFs, pictures and documents sit in a card with rounded corners.
            let card = RoundedClip()
            pin(v, in: card)
            pin(card, in: self, NSEdgeInsets(top: 4, left: 8, bottom: 8, right: 8))
            return
        }
        // A message sits at the top. Pinned to the bottom as well, its height would hold the
        // whole window to that size.
        v.translatesAutoresizingMaskIntoConstraints = false
        addSubview(v)
        NSLayoutConstraint.activate([
            v.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            v.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            v.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
            v.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -8),
        ])
    }
}

/// A PDF view that says when a selection made with the mouse is finished.
final class AnnotatingPDFView: PDFView {
    var annotating = false
    var onSelectionDone: (() -> Void)?
    var onRegion: ((PDFPage, NSRect) -> Void)?
    private var opened = false

    /// PDFKit laid the pages out before the view had a size, which leaves it at the end of the file.
    override func layout() {
        super.layout()
        guard !opened, bounds.height > 50, let p = document?.page(at: 0) else { return }
        opened = true
        DispatchQueue.main.async { self.go(to: PDFDestination(page: p, at: NSPoint(x: 0, y: p.bounds(for: .cropBox).maxY))) }
    }

    /// While annotating, a drag that starts off the text (or with ⌥) draws a box.
    override func mouseDown(with event: NSEvent) {
        let from = convert(event.locationInWindow, from: nil)
        guard annotating, event.modifierFlags.contains(.option) || !areaOfInterest(for: from).contains(.textArea),
              let page = page(for: from, nearest: false), let win = window else { return super.mouseDown(with: event) }
        let box = NSBox(frame: .zero)
        box.boxType = .custom
        box.borderColor = .systemOrange
        box.fillColor = NSColor.systemYellow.withAlphaComponent(0.18)
        addSubview(box)
        let limit = convert(page.bounds(for: .cropBox), from: page)
        while let e = win.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            let to = convert(e.locationInWindow, from: nil)
            box.frame = NSRect(x: min(from.x, to.x), y: min(from.y, to.y), width: abs(to.x - from.x), height: abs(to.y - from.y)).intersection(limit)
            if e.type == .leftMouseUp { break }
        }
        box.removeFromSuperview()
        if box.frame.width > 6, box.frame.height > 6 { onRegion?(page, convert(box.frame, to: page)) }
    }

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        if annotating { onSelectionDone?() }
    }
}

/// The icon Finder shows for a file of this name, or for a folder.
/// Clips what it holds to rounded corners, with a hairline edge.
final class RoundedClip: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        translatesAutoresizingMaskIntoConstraints = false
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateLayer()
    }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        let saved = NSAppearance.current
        NSAppearance.current = effectiveAppearance
        layer?.borderColor = Theme.hairline.cgColor
        layer?.backgroundColor = Theme.fill.cgColor
        NSAppearance.current = saved
    }
}

func fileIcon(_ name: String, isDir: Bool) -> NSImage {
    let img: NSImage
    let ext = (name as NSString).pathExtension
    if #available(macOS 11.0, *) {
        if isDir { img = NSWorkspace.shared.icon(for: .folder) }
        else if !ext.isEmpty, let t = UTType(filenameExtension: ext) { img = NSWorkspace.shared.icon(for: t) }
        else { img = NSWorkspace.shared.icon(for: .data) }
    } else {
        // 10.15: the same icons by file type.
        img = NSWorkspace.shared.icon(forFileType: isDir ? NSFileTypeForHFSTypeCode(OSType(kGenericFolderIcon)) : (ext.isEmpty ? "public.data" : ext))
    }
    img.size = NSSize(width: 18, height: 18)
    return img
}
