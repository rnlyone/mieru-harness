// The right column: the session's files, terminals, background jobs, and its state
// (to-dos, plan, goal, context, subagents, skills, outline).

import AppKit
import UniformTypeIdentifiers
import PDFKit

/// The right column works like tabs: Files, Terminal, Jobs, Info, Browser, Changes and Memory open once each,
/// from the + menu or when something in the chat needs them; every previewed file gets a
/// tab of its own. Each tab closes on its own.
final class RightPanel: NSView {
    enum Kind: String, CaseIterable {
        case files, terminal, jobs, info, browser, changes, memory, preview
        var title: String { ["files": "Files", "terminal": "Terminal", "jobs": "Background tasks", "info": "Info", "browser": "Browser", "changes": "Changes", "memory": "Memory", "preview": "Preview"][rawValue]! }
        var icon: String { ["files": "folder", "terminal": "terminal", "jobs": "gearshape.2", "info": "info.circle", "browser": "globe", "changes": "plus.forwardslash.minus", "memory": "brain", "preview": "doc.text"][rawValue]! }
        /// The order of the old segmented control, kept for the View menu's ⌥⌘1…7.
        static let menuOrder: [Kind] = [.files, .terminal, .jobs, .info, .browser, .changes, .memory]
    }
    final class Tab {
        let id: String
        let kind: Kind
        var title: String
        let icon: String
        /// The file a preview shows.
        var file: URL?
        private let make: () -> NSView
        /// Made when the tab is first looked at: a tab nobody opens costs nothing.
        private(set) var made: NSView?
        var view: NSView { if let v = made { return v }; let v = make(); made = v; return v }
        var doc: DocView? { made as? DocView }
        init(id: String, kind: Kind, title: String, icon: String? = nil, file: URL? = nil, view: @escaping () -> NSView) { self.id = id; self.kind = kind; self.title = title; self.icon = icon ?? kind.icon; self.file = file; make = view }
        /// Lets go of a document or browser; it is made again when wanted.
        func rest() {
            guard kind == .preview || kind == .browser, doc?.dirty != true, (made as? BrowserPanel)?.agentWorks != true else { return }
            doc?.closing(); made?.removeFromSuperview(); made = nil
        }
    }

    let files = FilesPanel()
    let terminal = TerminalPanel()
    let jobs = JobsPanel()
    let info = InfoPanel()
    let changes = ChangesPanel()
    let memory = MemoryPanel()
    var browser: BrowserPanel { browser(of: session) }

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
    /// The folder of any session.
    var folder: ((String) -> String?)?
    /// Whether this session has the panel open.
    var opened = true { didSet { if opened != oldValue { save() } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        strip.orientation = .horizontal
        strip.spacing = 2
        strip.alignment = .centerY
        strip.distribution = .fill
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
        add.toolTip = "Open Files, Terminal, Background tasks, Info, Browser, Changes, Memory or a document"
        add.setAccessibilityLabel("Open a tab")
        for k in Kind.menuOrder {
            let item = ClosureMenuItem(k.title) { [weak self] in self?.show(k) }
            item.image = symbol(k.icon, k.title, size: 13)
            addMenu.addItem(item)
        }
        addMenu.addItem(.separator())
        addMenu.addItem(ClosureMenuItem("New Browser Tab") { [weak self] in self?.show(.browser); self?.browser.newTab() })
        addMenu.addItem(ClosureMenuItem("Open Document…") { [weak self] in self?.chooseDocument() })
        let make = NSMenu()
        for (title, icon, kind) in [("Whiteboard", "rectangle.3.group", "board"), ("Slides", "play.rectangle", "slides"), ("Document", "doc.text", "document"), ("Spreadsheet", "tablecells", "sheet")] {
            make.addItem(ClosureMenuItem(title, symbol: icon) { [weak self] in self?.create(kind) })
        }
        let creation = NSMenuItem(title: "New Creation", action: nil, keyEquivalent: "")
        creation.submenu = make
        addMenu.addItem(creation)
        add.translatesAutoresizingMaskIntoConstraints = false

        host.translatesAutoresizingMaskIntoConstraints = false
        empty.orientation = .vertical
        empty.spacing = 6
        empty.addArrangedSubview(makeLabel("Nothing open", size: 13, weight: .semibold, color: Theme.inkSoft))
        let hint = makeLabel("Use + to open Files, Terminal, Background tasks, Info, Browser, Changes, Memory or a document. Files and links from the chat open here too.", size: 12, color: Theme.inkSoft)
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
        changes.root = { [weak self] in self?.workspaceRoot?() }
        memory.root = { [weak self] in self?.workspaceRoot?() }
        memory.onOpen = { [weak self] p in self?.preview(p) }
        terminal.reveal = { [weak self] in self?.show(.terminal) }
        jobs.onCount = { [weak self] n in self?.jobsChanged(n) }

        // A session nobody opened before starts with the kinds of tab last used; a first launch with Files.
        tabs = (UserDefaults.standard.stringArray(forKey: "rightTabs") ?? ["files"]).compactMap(tab)
        rebuildStrip()
        select(tabs.first { $0.id == UserDefaults.standard.string(forKey: "rightTabSelected") }?.id ?? tabs.first?.id)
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
        case .changes: return changes
        case .memory: return memory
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
            tabs.append(tab(k))
            rebuildStrip()
        }
        if doSelect { select(k.rawValue) }
        save()
    }

    private func tab(_ k: Kind) -> Tab {
        let s = session
        return Tab(id: k.rawValue, kind: k, title: title(for: k), view: { [unowned self] in k == .browser ? self.browser(of: s) : self.view(for: k) })
    }
    /// The tab an id names, as saved.
    private func tab(_ id: String) -> Tab? {
        guard id.hasPrefix("preview:") else { return Kind(rawValue: id).map { tab($0) } }
        let f = String(id.dropFirst(8))
        return FileManager.default.fileExists(atPath: f) ? fileTab(URL(fileURLWithPath: f), f) : nil
    }

    private func title(for k: Kind) -> String {
        k == .jobs && jobsRunning > 0 ? "\(k.title) (\(jobsRunning))" : k.title
    }

    /// A file of this session's workspace: documents, code and pictures in a tab of their own,
    /// web pages in the Browser. Not `asked` for: it does not take the place of what is being watched.
    func preview(_ path: String, source: Bool = false, asked: Bool = true) {
        guard session != nil else { return }
        let abs = path.hasPrefix("/") ? path : workspaceRoot?().map { ($0 as NSString).appendingPathComponent(path) }, aside = !asked && watching
        if !source, let f = abs {
            if Documents.isDocument(f) { return openFile(URL(fileURLWithPath: f), f, aside: aside) }
            if LocalViewer.inBrowser(f) { if !aside { show(.browser); browser.openLocal(URL(fileURLWithPath: f)) }; return }
        }
        openFile(URL(fileURLWithPath: abs ?? path), path, aside: aside)
    }
    func openDocument(_ file: URL) { openFile(file, file.path) }
    /// A note the agent began to write: in front only of another document.
    func openNote(_ file: URL) { openFile(file, file.path, aside: watching || opened && tabs.contains { $0.id == selected && $0.kind != .preview }) }
    /// What is in front is being followed or worked in: files the agent opens by itself get their tab behind it.
    private var watching: Bool {
        guard opened, let t = tabs.first(where: { $0.id == selected }) else { return false }
        return t.kind == .terminal || t.kind == .jobs && jobsRunning > 0 || t.doc?.dirty == true
    }

    private func openFile(_ file: URL, _ path: String, aside: Bool = false) {
        if !aside { onReveal?() }
        let id = "preview:" + file.standardizedFileURL.path
        if !tabs.contains(where: { $0.id == id }) { tabs.append(fileTab(file, path)); rebuildStrip() }
        if !aside { select(id) }
        save()
    }
    private func fileTab(_ file: URL, _ path: String) -> Tab {
        let doc = Documents.isDocument(file.path), s = session ?? ""
        return Tab(id: "preview:" + file.standardizedFileURL.path, kind: .preview, title: Creation.isBoard(file.path) ? Creation.name(file) : Deck.isDeck(file.path) ? Deck.name(file) : file.lastPathComponent, icon: doc ? Documents.icon(file.path) : Pictures.isPicture(file.path) ? "photo" : nil, file: file) { [weak self] in
            if Pictures.isPicture(file.path) { return ImageDoc(file) }
            guard doc else { return FilePreview(api: self?.api, scope: s, path: path) }
            let v = Documents.view(file)
            v.onDirty = { [weak self] in self?.markDirty() }
            return v
        }
    }
    /// Mieru Creation: a new, empty one in the session's folder, opened.
    private func create(_ kind: String) {
        guard session != nil, let root = workspaceRoot?() else { return NSSound.beep() }
        switch Creation.new(kind, in: URL(fileURLWithPath: root)) {
        case .success(let f): openDocument(f)
        case .failure(let f): showError(f.message, in: window)
        }
    }
    private func chooseDocument() {
        let p = NSOpenPanel()
        p.allowedFileTypes = Documents.types
        p.directoryURL = workspaceRoot?().map { URL(fileURLWithPath: $0) }
        let end: (NSApplication.ModalResponse) -> Void = { [weak self] r in if r == .OK, let u = p.url { self?.preview(u.path) } }
        if let w = window { p.beginSheetModal(for: w, completionHandler: end) } else { end(p.runModal()) }
    }

    /// The document in front, and all with changes nobody saved, in any session.
    var document: DocView? { tabs.first { $0.id == selected }?.doc }
    var unsaved: [DocView] { (tabs + parked.values.flatMap { $0.tabs }).compactMap { $0.doc }.filter { $0.dirty } }
    var hasDocuments: Bool { (tabs + parked.values.flatMap { $0.tabs }).contains { $0.doc != nil } }
    func flush() { for t in tabs + parked.values.flatMap({ $0.tabs }) { t.doc?.closing() } }
    private func markDirty() {
        for case let b as PanelTabButton in strip.arrangedSubviews { if let t = tabs.first(where: { $0.id == b.tabId }), t.doc != nil { b.setTitle(t.title + (t.doc?.dirty == true ? " •" : "")) } }
    }

    func demoAnnotate() { (document as? PDFDocView)?.demo() }

    func close(_ id: String) {
        guard let d = tabs.first(where: { $0.id == id })?.doc, d.dirty else { return drop(id) }
        select(id)
        Documents.settle([d], in: window) { [weak self] ok in if ok { self?.drop(id) } }
    }
    private func drop(_ id: String) {
        guard let i = tabs.firstIndex(where: { $0.id == id }) else { return }
        let t = tabs.remove(at: i)
        t.doc?.closing()
        t.made?.removeFromSuperview()
        if selected == id { select(tabs.indices.contains(i) ? tabs[i].id : tabs.last?.id) }
        rebuildStrip()
        save()
    }

    func select(_ id: String?) {
        selected = id
        for t in tabs where t.id != id { t.made?.removeFromSuperview() }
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
            if t.kind == .changes { changes.reload() }
            if t.kind == .memory { memory.reload() }
            if t.kind == .browser { browser.activate() }
        }
        empty.isHidden = id != nil
        for case let b as PanelTabButton in strip.arrangedSubviews { b.isSelected = b.tabId == id }
        sizeTabs()
        if let id = id, !id.hasPrefix("preview:") { UserDefaults.standard.set(id, forKey: "rightTabSelected") }
        save()
    }

    private func rebuildStrip() {
        strip.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for t in tabs {
            let b = PanelTabButton(id: t.id, title: t.title, icon: t.icon,
                                   select: { [weak self] in self?.select(t.id) },
                                   close: { [weak self] in self?.close(t.id) })
            b.isSelected = t.id == selected
            b.fullTip = t.file?.path
            strip.addArrangedSubview(b)
        }
        sizeTabs()
        track.isHidden = tabs.isEmpty
        markDirty()
    }

    // -- one state for each session ------------------------------------------------------------

    // Its tabs, the one in front, its web pages and whether the panel is open: all come back
    // with the session, also after a restart.
    private var parked: [String: (tabs: [Tab], front: String?)] = [:]
    /// Sessions shown lately, newest last: their documents and pages stay as they were left.
    private var lately: [String] = []
    private var browsers: [String: BrowserPanel] = [:]
    private static let stateKey = "sessionPanels"
    private static func saved(_ s: String?) -> J? { (UserDefaults.standard.dictionary(forKey: stateKey) ?? [:]).obj(s ?? "") }

    /// A session's own browser: an agent works in it, whatever session is on screen.
    func browser(of s: String?) -> BrowserPanel {
        if let b = browsers[s ?? ""] { return b }
        let d = UserDefaults.standard, r = RightPanel.saved(s)
        // Before sessions had their own, there was one list of pages: the first session opened gets it.
        let old = r == nil ? d.array(forKey: "browserTabs") as? [[String: String]] : nil
        if old != nil { d.removeObject(forKey: "browserTabs") }
        let b = BrowserPanel(pages: r?["web"] as? [[String: String]] ?? old ?? [], page: r?.int("page") ?? 0)
        b.workspaceRoot = { [weak self] in s.flatMap { self?.folder?($0) } ?? self?.workspaceRoot?() }
        b.onShowSource = { [weak self] f in self?.preview(f.path, source: true) }
        b.onDocument = { [weak self] f in if self?.session == s { self?.openDocument(f) } }
        b.onChange = { [weak self, weak b] in if let self = self, let b = b { self.save(self.browsers.first { $0.value === b }?.key) } }
        browsers[s ?? ""] = b
        return b
    }
    /// The agent of session `s` opens a page: its Browser tab comes forward there.
    func showBrowser(of s: String) {
        if s == session { return show(.browser) }
        if parked[s] == nil { let now = session; session = s; parked[s] = kept(s) ?? ([], nil); session = now }
        if !parked[s]!.tabs.contains(where: { $0.kind == .browser }) {
            parked[s]!.tabs.append(Tab(id: Kind.browser.rawValue, kind: .browser, title: Kind.browser.title, view: { [unowned self] in self.browser(of: s) }))
        }
        parked[s]!.front = Kind.browser.rawValue
        save(s)
    }

    /// What `s` (the session being switched to) had open.
    private func kept(_ s: String) -> (tabs: [Tab], front: String?)? {
        parked.removeValue(forKey: s) ?? RightPanel.saved(s).map { r in ((r["tabs"] as? [String] ?? []).compactMap(tab), r.str("front")) }
    }

    private func switchState(to next: String?) {
        let old = session ?? "", new = next ?? "", kinds = tabs.compactMap { $0.kind == .preview ? nil : $0.kind }, front = selected
        for t in tabs { t.made?.removeFromSuperview() }
        browsers[old]?.hush()
        parked[old] = (tabs, front)
        lately = lately.filter { $0 != old && $0 != new } + [old]
        session = next
        let own = kept(new)
        // A new session goes on with what was opened before its first message: the documents
        // too, unsaved changes and all.
        var carried: [Tab] = []
        if own == nil, old.isEmpty {
            if let b = browsers.removeValue(forKey: old) { browsers[new] = b }
            carried = parked.removeValue(forKey: old)?.tabs.filter { $0.kind == .preview } ?? []
        }
        tabs = own?.tabs ?? kinds.map { tab($0) } + carried
        for (k, l) in parked where !lately.suffix(2).contains(k) {
            l.tabs.forEach { $0.rest() }
            if browsers[k]?.agentWorks == false { browsers[k] = nil }
        }
        rebuildStrip()
        if let o = RightPanel.saved(next)?["open"] as? Bool { opened = o }
        let want = own == nil ? front : own?.front
        select(tabs.first { $0.id == want }?.id ?? tabs.first?.id)
    }

    private var tabWidths: [NSLayoutConstraint] = []
    /// Every tab the same width, whatever its title; when they get narrow the one in front keeps room for its name.
    private func sizeTabs() {
        NSLayoutConstraint.deactivate(tabWidths)
        tabWidths = []
        let all = strip.arrangedSubviews, front = all.first { ($0 as? PanelTabButton)?.isSelected == true } ?? all.first
        guard let f = front, let other = all.first(where: { $0 !== f }) else { return }
        for b in all where b !== f && b !== other { tabWidths.append(b.widthAnchor.constraint(equalTo: other.widthAnchor)) }
        let same = f.widthAnchor.constraint(equalTo: other.widthAnchor), room = f.widthAnchor.constraint(greaterThanOrEqualToConstant: 132)
        same.priority = NSLayoutConstraint.Priority(500)
        room.priority = NSLayoutConstraint.Priority(600)
        tabWidths += [f.widthAnchor.constraint(greaterThanOrEqualTo: other.widthAnchor), same, room]
        NSLayoutConstraint.activate(tabWidths)
    }

    private func save() { save(session) }
    private func save(_ s: String?) {
        let d = UserDefaults.standard, here = s == session, state = here ? (tabs: tabs, front: selected) : parked[s ?? ""]
        if here { d.set(tabs.filter { $0.kind != .preview }.map { $0.id }, forKey: "rightTabs") }
        guard let s = s, !s.isEmpty, let now = state else { return }
        var all = d.dictionary(forKey: RightPanel.stateKey) ?? [:], r = all.obj(s) ?? [:]
        r["tabs"] = now.tabs.map { $0.id }
        r["front"] = now.front
        if here { r["open"] = opened }
        if let b = browsers[s] { r["web"] = b.pages; r["page"] = b.page }
        r["at"] = Date().timeIntervalSince1970
        all[s] = r
        // The 100 sessions used last are remembered.
        if all.count > 100, let k = all.keys.min(by: { (all.obj($0)?.num("at") ?? 0) < (all.obj($1)?.num("at") ?? 0) }) { all[k] = nil }
        d.set(all, forKey: RightPanel.stateKey)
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
        if changed {
            switchState(to: session)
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
        layer?.shadowOpacity = isSelected && !Theme.minimal ? 1 : 0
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
        if let s = self.session { last[s] = terminalId }
        self.session = session
        detach()
        terminals = []
        refreshPicker()
        if !isHidden { activate() }
    }

    func activate() {
        guard let s = session else { return }
        api?.call("terminal/shells", ["agentId": s]) { [weak self] r in if case .success(let v) = r { self?.shells = v as? [J] ?? [] } }
        reloadList(select: terminalId ?? last[s])
    }
    /// The terminal each session had in front.
    private var last: [String: String] = [:]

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

/// What ran for this session: commands and subagents that took a while or failed, and commands
/// Ante moved to the background. What runs is on top, the rest below, newest first; a click opens one.
final class JobsPanel: NSView {
    struct Row: Equatable {
        enum State { case running, done, failed, stopped }
        let id: String, title: String, start: Double, end: Double, state: State
        /// Ante runs it in the background: it has an output of its own, and can be stopped alone.
        let job: Bool
        func length(_ now: Double) -> String { StepHeader.duration(((state == .running ? now : end) - start) / 1000) }
    }
    /// Seconds a step takes before it is worth a row here.
    static let long = 3.0
    private static let page = 20

    /// The conversation's steps, asked for only while the tab is on screen.
    var items: (() -> [Item])?
    var onCount: ((Int) -> Void)?

    private weak var api: DSHAPI?
    private var session: String?
    private var jobs: [J] = []
    private var rows: [Row] = []
    private var shown = JobsPanel.page, folded = false
    /// Steps up to here were cleared from the list, by session.
    private var cleared: Double {
        get { (UserDefaults.standard.dictionary(forKey: "jobsCleared")?[session ?? ""] as? Double) ?? 0 }
        set {
            var all = (UserDefaults.standard.dictionary(forKey: "jobsCleared") as? [String: Double] ?? [:]).filter { $0.value > newValue - 90 * 86_400_000 }
            all[session ?? ""] = newValue
            UserDefaults.standard.set(all, forKey: "jobsCleared")
        }
    }
    private let list = vstack([], spacing: 7)
    private let scroll = NSScrollView()
    private let detail = NSStackView(), heading = makeLabel("", size: 13, weight: .semibold), stop: ActionButton
    private let output: NSTextView
    private var opened: Row?
    private var clocks: [(NSTextField, Row)] = []
    private var timer: Timer?
    private var listStream: RemoteStream?
    private var follow: RemoteStream?

    override init(frame: NSRect) {
        let area = textArea(NSAttributedString())
        output = area.1
        stop = ActionButton("Stop", symbol: "stop.fill", size: 11) {}
        super.init(frame: frame)
        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(list)
        scroll.documentView = doc
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        pin(scroll, in: self)
        let back = ActionButton("", symbol: "chevron.left", size: 12) { [weak self] in self?.close() }
        back.toolTip = "Back to the list"
        back.setAccessibilityLabel("Back to the list")
        heading.lineBreakMode = .byTruncatingTail
        heading.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        stop.setHandler { [weak self] in if let r = self?.opened { self?.kill(r.id) } }
        let top = hstack([back, heading, NSView(), stop], spacing: 6)
        detail.orientation = .vertical
        detail.alignment = .leading
        detail.spacing = 6
        for v in [top, area.0] as [NSView] { detail.addArrangedSubview(v); v.widthAnchor.constraint(equalTo: detail.widthAnchor).isActive = true }
        pin(detail, in: self, NSEdgeInsets(top: 0, left: 10, bottom: 8, right: 10))
        detail.isHidden = true
        NSLayoutConstraint.activate([
            doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            list.topAnchor.constraint(equalTo: doc.topAnchor, constant: 4),
            list.leadingAnchor.constraint(equalTo: doc.leadingAnchor, constant: 10),
            list.trailingAnchor.constraint(equalTo: doc.trailingAnchor, constant: -10),
            list.bottomAnchor.constraint(equalTo: doc.bottomAnchor, constant: -12),
        ])
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    deinit { timer?.invalidate() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        timer?.invalidate()
        timer = nil
        guard window != nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        refresh()
    }

    func bind(api: DSHAPI?, session: String?) {
        guard session != self.session else { return }
        self.api = api
        self.session = session
        listStream?.cancel()
        jobs = []
        shown = JobsPanel.page
        close()
        guard let s = session else { return }
        listStream = api?.stream("job/list", ["request": ["sessionId": s]]) { [weak self] v in
            guard let self = self, let f = v as? J, f.str("type") == "rows" else { return }
            self.jobs = f.objs("jobs")
            self.refresh()
            self.onCount?(self.jobs.filter { $0.str("status") == "running" }.count)
        }
    }

    /// Everything worth a row, newest first.
    static func rows(_ items: [Item], _ jobs: [J], since: Double) -> [Row] {
        let own = jobs.compactMap { j -> Row? in
            guard let id = j.str("id") else { return nil }
            let s = j.str("status") ?? ""
            return Row(id: id, title: j.str("label") ?? id, start: j.num("startedAt") ?? 0, end: j.num("endedAt") ?? 0, state: s == "running" ? .running : s == "failed" ? .failed : s == "stopped" ? .stopped : .done, job: true)
        }
        let steps = items.compactMap { it -> Row? in
            guard it.kind == .tool, ["bash", "pwsh", "subagent", "subagent_fork"].contains(it.name), !it.live else { return nil }
            let state: Row.State = it.status == "running" || it.status == "waiting" ? .running : it.status == "error" ? .failed : it.status == "stopped" ? .stopped : .done
            guard state != .done || it.ended - it.time >= long * 1000 else { return nil }
            // Moved to the background: its job is the row.
            if state == .done, own.contains(where: { it.output.contains($0.id) }) { return nil }
            var plain = it
            plain.status = ""        // the title without the step a subagent is on
            let t = ToolText.title(plain)
            return Row(id: it.id, title: it.name == "bash" || it.name == "pwsh" ? t.detail : [t.verb, t.detail].filter { !$0.isEmpty }.joined(separator: " · "), start: it.time, end: it.ended, state: state, job: false)
        }
        return (own + steps).filter { $0.state == .running || max($0.start, $0.end) > since }.sorted { $0.start > $1.start }
    }

    /// Called when the conversation or the jobs change.
    func refresh() {
        guard window != nil else { return }
        let now = JobsPanel.rows(session == nil ? [] : items?() ?? [], jobs, since: cleared)
        if let o = opened { fill(now.first { $0.id == o.id } ?? o) }
        guard now != rows || list.arrangedSubviews.isEmpty else { return }
        rows = now
        rebuild()
    }

    private func rebuild() {
        for v in list.arrangedSubviews { v.removeFromSuperview() }
        clocks = []
        let running = rows.filter { $0.state == .running }, rest = rows.filter { $0.state != .running }
        func add(_ v: NSView, gap: CGFloat = 7) {
            list.addArrangedSubview(v)
            v.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
            list.setCustomSpacing(gap, after: v)
        }
        if rows.isEmpty {
            let none = makeLabel("Commands and subagents that take a while show here.", size: 12, color: Theme.inkSoft)
            none.alignment = .center
            none.lineBreakMode = .byWordWrapping
            none.cell?.wraps = true
            none.maximumNumberOfLines = 3
            return add(none)
        }
        if !running.isEmpty {
            add(makeLabel("Running \(running.count)", size: 12, color: Theme.inkSoft))
            for r in running { add(card(r), gap: r == running.last && !rest.isEmpty ? 20 : 7) }
        }
        guard !rest.isEmpty else { return }
        let head = ActionButton("Finished \(rest.count)", symbol: folded ? "chevron.right" : "chevron.down", size: 12) { [weak self] in
            guard let self = self else { return }
            self.folded.toggle()
            self.rebuild()
        }
        head.imagePosition = .imageTrailing
        head.setAccessibilityValue(folded ? "Collapsed" : "Expanded")
        let clear = ActionButton("", symbol: "trash", size: 12) { [weak self] in
            guard let self = self else { return }
            self.cleared = nowMs()
            self.refresh()
        }
        clear.toolTip = "Clear the finished ones from this list"
        clear.setAccessibilityLabel("Clear finished")
        let bar = hstack([head, NSView(), clear], spacing: 6)
        bar.edgeInsets.left = -10       // the button's own margin: its words line up with "Running"
        add(bar)
        if folded { return }
        for r in rest.prefix(shown) { add(card(r)) }
        if rest.count > shown {
            list.addArrangedSubview(ActionButton("Show more", size: 12) { [weak self] in
                guard let self = self else { return }
                self.shown += 50
                self.rebuild()
            })
        }
    }

    private func card(_ r: Row) -> NSView {
        let end = makeLabel(r.state == .failed ? "Failed" : r.state == .stopped ? "Stopped" : r.length(nowMs()), size: 12, color: r.state == .failed ? .systemRed : Theme.inkSoft)
        end.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        if r.state == .running { clocks.append((end, r)) }
        return JobCard(r, end, stop: r.job && r.state == .running ? { [weak self] in self?.kill(r.id) } : nil) { [weak self] in self?.open(r) }
    }

    private func tick() {
        for (label, r) in clocks { label.stringValue = r.length(nowMs()) }
    }

    // -- one of them, opened ---------------------------------------------------------------------

    private func open(_ r: Row) {
        opened = nil
        output.string = ""
        fill(r)
        scroll.isHidden = true
        detail.isHidden = false
        guard r.job else { return }
        var req: J = ["jobId": r.id]
        if let s = session { req["sessionId"] = s }
        follow = api?.stream("job/follow", ["request": req], persistent: false) { [weak self] v in
            guard let self = self, let f = v as? J, f.str("type") == "output" else { return }
            for c in f.objs("chunks") { self.write(c.str("text") ?? "", c.str("channel") == "stderr" ? .systemRed : Theme.ink) }
        }
    }

    private func fill(_ r: Row) {
        opened = r
        heading.stringValue = r.title
        stop.isHidden = !(r.job && r.state == .running)
        guard !r.job, let it = items?().first(where: { $0.id == r.id }) else { return }
        let text = [ToolText.body(it) ?? "", it.output].filter { !$0.isEmpty }.joined(separator: "\n\n")
        guard text != output.string else { return }
        output.string = ""
        write(text, Theme.ink)
        if r.state != .running { output.scrollToBeginningOfDocument(nil) }
    }

    private func write(_ s: String, _ color: NSColor) {
        let atEnd = output.visibleRect.maxY >= output.bounds.maxY - 20
        output.textStorage?.append(plain(s, size: 11.5, color: color, mono: true))
        if atEnd { output.scrollToEndOfDocument(nil) }
    }

    private func close() {
        follow?.cancel()
        follow = nil
        opened = nil
        detail.isHidden = true
        scroll.isHidden = false
        refresh()
    }

    private func kill(_ id: String) {
        guard let s = session else { return }
        api?.run("job/kill", ["request": ["sessionId": s, "jobId": id]], in: window)
    }
}

/// One row of the Jobs tab: the whole card is a button, with Stop beside it while it runs.
final class JobCard: AdaptiveView {
    private final class Face: NSButton {
        lazy var states: HoverStates = { let h = HoverStates(self); h.radius = 9; return h }()
        var run: (() -> Void)?
        override func updateTrackingAreas() { super.updateTrackingAreas(); states.update() }
        override func mouseEntered(with e: NSEvent) { states.entered() }
        override func mouseExited(with e: NSEvent) { states.exited() }
        @objc func fire() { run?() }
    }
    private let face = Face(frame: .zero)
    private var stopper: ActionButton?

    init(_ r: JobsPanel.Row, _ end: NSTextField, stop: (() -> Void)?, open: @escaping () -> Void) {
        super.init(frame: .zero)
        layer?.cornerRadius = 9
        face.title = ""
        face.isBordered = false
        face.focusRingType = .exterior
        face.run = open
        face.target = face
        face.action = #selector(Face.fire)
        face.states.tip = r.title
        face.setAccessibilityLabel("\(r.title), \(r.state == .running ? "running" : r.state == .failed ? "failed" : r.state == .stopped ? "stopped" : "finished in " + end.stringValue)")
        pin(face, in: self)
        let title = makeLabel(r.title.components(separatedBy: "\n").first ?? "", size: 13)
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        end.setContentCompressionResistancePriority(.required, for: .horizontal)
        let more = NSImageView(image: symbol("chevron.right", "", size: 9))
        more.contentTintColor = Theme.inkSoft
        let row = hstack([title, more, NSView(), end], spacing: 8)
        if let s = stop {
            let b = ActionButton("", symbol: "stop.fill", size: 11, tint: Theme.ink, s)
            b.toolTip = "Stop"
            b.setAccessibilityLabel("Stop \(r.title)")
            row.addArrangedSubview(b)
            stopper = b
        }
        pin(row, in: self, NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12))
        heightAnchor.constraint(equalToConstant: 38).isActive = true
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override func applyColors() { layer?.backgroundColor = Theme.fill.cgColor }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return stopper.map { hit === $0 || hit.isDescendant(of: $0) } == true ? hit : face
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
// One file, shown in its own tab: text. (Documents: docs.swift, pictures: picture.swift.)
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
        let path = self.path
        show(makeLabel("Loading \((path as NSString).lastPathComponent)…", size: 12, color: Theme.inkSoft))
        if ["ppt", "key", "pages", "numbers"].contains(ext) {
            api?.call("officeToPdf/render", ["workspaceFileScopeId": s, "path": path, "priority": "foreground"]) { [weak self] r in
                guard let self = self else { return }
                if case .success(let v) = r, let j = v as? J, let d = (j["data"] as? Data) ?? (j["bytes"] as? Data) ?? (j["pdf"] as? Data), let doc = PDFDocument(data: d) {
                    let p = PDFView()
                    p.document = doc
                    p.autoScales = true
                    p.backgroundColor = .clear
                    self.show(p)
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
