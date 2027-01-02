// The main window: sidebar, conversation (Chat or Trajectory), message box, right panel.

import AppKit

final class MainWindow: NSObject, NSWindowDelegate {
    let window: NSWindow
    private let sidebar = SidebarView()
    let transcript = TranscriptView()
    private let trajectory = TrajectoryView()
    let composer = ComposerView()
    let right = RightPanel()
    private let titleLabel = makeLabel("Mieru", size: 14, weight: .semibold)
    private let subtitle = makeLabel("", size: 11.5, color: Theme.inkSoft)
    private let tabs = PillSwitch([("Chat", nil), ("Trajectory", nil)], label: "What is shown")
    /// "in Mieru Workspace ⌄" under New Session: a quiet line of text that opens the folders.
    private let workspacePicker = NSButton()
    private let statusText = makeLabel("", size: 11.5, color: Theme.inkSoft)
    private let spinner = NSProgressIndicator()
    /// Idle: a circle with a check. Working: the spinner. Waiting for you: a raised hand.
    private let statusIcon = NSImageView()
    private let usageText = makeLabel("", size: 11.5, color: Theme.inkSoft)
    private let contextMeter = ContextMeter()
    /// The bot whose page this is, beside its name.
    private let titleFace = FaceView(Face.made(from: ""), side: 30)
    /// A bot's automation tasks, on its own page.
    private lazy var tasksButton: ActionButton = ActionButton("Tasks", symbol: "clock.arrow.circlepath") { [weak self] in
        guard let self = self, let b = self.pageBot else { return }
        self.taskMenu(b).popUp(positioning: nil, at: NSPoint(x: 0, y: self.tasksButton.bounds.height + 4), in: self.tasksButton)
    }
    /// In a room: whether the Secretary shares out what names nobody.
    private lazy var secretarySwitch = ActionButton("Secretary", symbol: "person.crop.circle.badge.checkmark", size: 11.5) { [weak self] in self?.toggleSecretary() }
    private lazy var footerFolder = ActionButton("Folder", symbol: "folder", size: 11.5) { [weak self] in self?.folderClicked() }
    private let footerBranch = ActionButton("main", symbol: "arrow.triangle.branch", size: 11.5) {}
    private var contextPopover: NSPopover?
    private let contextView = ContextPopoverView()
    private(set) var rightPanel: GlassPanel!
    private var sidePanel: SolidPanel!
    private var backdrop: NSView!
    // Side panels slide in and out: their widths stay put while the edge constraints
    // move, so contents never squash and the window keeps its size.
    private var rightWidth: NSLayoutConstraint!
    private var sideWidth: NSLayoutConstraint!
    // Each panel has a shown and a hidden position; exactly one of each pair is active.
    private var rightOn: NSLayoutConstraint!, rightOff: NSLayoutConstraint!
    private var sideOn: NSLayoutConstraint!, sideOff: NSLayoutConstraint!
    private(set) var sideShown = true
    private(set) var rightShown = true
    private let sideHandle = ResizeHandle()
    let rightHandle = ResizeHandle()
    static let mainMinWidth: CGFloat = 440
    /// Top gaps that leave room for the window buttons; smaller in full screen.
    /// Keeps the header clear of the window buttons when the sidebar is closed.
    private var headerClear: NSLayoutConstraint!
    /// The margin around the panels, and between them and the conversation.
    static let edge: CGFloat = 8
    private let overlay = makeLabel("", size: 13, color: Theme.inkSoft)

    private(set) var api: DSHAPI?
    private var hub: EventHub?
    private var workspaces: WorkspaceStore?
    private var sessions: SessionStore?
    private var projections: ProjectionStore?
    private var model: SessionModel?
    private var currentId: String?
    /// The meeting room shown (room.swift); then there is no session.
    private var roomId: String?
    /// A new session not created yet: the workspace it will go in.
    private var draft = false
    private var draftWorkspace: String?
    private var draftPreset: String?
    private var draftModel: (provider: String, model: String, effort: String?)?
    private var roomScheduled = false
    /// What the cards in a room are about, and the conversations of the bots that ask.
    private var roomCards: String?
    private var askModels: [String: SessionModel] = [:]
    private var draftAccess: String?
    private var draftSandbox: String?
    private var draftPlan: Bool?
    private var catalog: J = [:]
    private var presets: [J] = []
    private var commands: [String: [J]] = [:]
    private var feedback: [String: (rating: String, version: Any)] = [:]
    private var approvals: [String: [(request: J, reply: (Any?) -> Void)]] = [:]
    private var notices: [String: [Item]] = [:]
    private var renderScheduled = false
    private var accountStatus = "signed-out"
    private var keyConfigured = true
    private var accountStream: RemoteStream?

    var settings: SettingsWindow?
    var plugins: PluginsWindow?
    var automation: AutomationWindow?
    var onRestart: (() -> Void)?

    override init() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 820),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        super.init()
        window.title = "Mieru"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.minSize = NSSize(width: 820, height: 520)
        window.setFrameAutosaveName("DeepSeekMain")
        window.delegate = self
        window.isReleasedWhenClosed = false
        let tb = NSToolbar(identifier: "main")
        tb.showsBaselineSeparator = false
        window.toolbar = tb
        // A full-height toolbar puts the window buttons inside the sidebar, as in Finder.
        if #available(macOS 11.0, *) { window.toolbarStyle = .unified }
        build()
        if window.frame.origin == .zero { window.center() }
        keepOnScreen()
    }

    /// The window inside its screen and the panels inside the window: a frame saved on a
    /// bigger display, or panels saved too wide, never leave the window off-screen.
    private func keepOnScreen() {
        if let v = (window.screen ?? NSScreen.main)?.visibleFrame, !window.styleMask.contains(.fullScreen), !v.contains(window.frame) {
            var f = window.frame
            f.size = NSSize(width: min(f.width, v.width), height: min(f.height, v.height))
            f.origin = NSPoint(x: min(max(f.minX, v.minX), v.maxX - f.width), y: min(max(f.minY, v.minY), v.maxY - f.height))
            window.setFrame(f, display: true)
        }
        backdrop.layoutSubtreeIfNeeded()
        fitPanels()
    }

    // -- layout -------------------------------------------------------------------

    private var titleClicks: Any?
    private var handleDrags: Any?
    /// A double-click on a blank part of the top bar does what it does in other apps: zooms
    /// the window, or minimizes it, as set in System Settings > Desktop & Dock.
    private func watchTitleDoubleClicks() {
        // The toolbar lies over the top of the resize handles and would move the window
        // instead: a press on a handle there goes to the handle.
        handleDrags = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] e in
            guard let self = self, e.window === self.window,
                  let h = [self.sideHandle, self.rightHandle].first(where: { !$0.isHidden && $0.bounds.contains($0.convert(e.locationInWindow, from: nil)) }) else { return e }
            h.track(e)
            return nil
        }
        titleClicks = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp) { [weak self] e in
            guard let self = self, e.clickCount == 2, e.window === self.window, let content = self.window.contentView,
                  !self.window.styleMask.contains(.fullScreen) else { return e }
            let p = content.convert(e.locationInWindow, from: nil)
            guard content.bounds.height - p.y <= 52, MainWindow.isBlank(content.hitTest(p)) else { return e }
            let d = UserDefaults.standard
            let action = d.string(forKey: "AppleActionOnDoubleClick") ?? (d.bool(forKey: "AppleMiniaturizeOnDoubleClick") ? "Minimize" : "Maximize")
            switch action {
            case "Minimize": self.window.performMiniaturize(nil)
            case "None": break
            default: self.window.performZoom(nil)
            }
            return nil
        }
    }

    /// True for the window's backgrounds and labels; false for anything that takes a click.
    static func isBlank(_ hit: NSView?) -> Bool {
        var v = hit
        while let x = v {
            if x is NSControl && !(x is NSTextField && !(x as! NSTextField).isEditable && !(x as! NSTextField).isSelectable) { return false }
            if x is NSTextView || x is NSScrollView || x is SidebarRow || x is SidebarSearchRow { return false }
            let name = NSStringFromClass(type(of: x))
            if name.contains("Tab") || name.contains("Button") || name.contains("Chip") || name.contains("Toggle") { return false }
            v = x.superview
        }
        return hit != nil
    }

    private func build() {
        AppearanceMode.apply()
        watchTitleDoubleClicks()
        let back = SeaBackdrop()
        // The window alone sets the size of what is in it: tied by constraints, a column with no
        // room left (a panel dragged wide) pushed the window wider than the screen.
        window.contentView = WindowRoot(back)
        back.onDropFiles = { [weak self] urls in
            guard let self = self, self.api != nil else { return }
            urls.forEach { self.composer.attach($0) }
            self.window.makeFirstResponder(self.composer.text)
        }

        backdrop = back
        let side = SolidPanel(radius: 0)
        sidePanel = side
        side.translatesAutoresizingMaskIntoConstraints = false
        pin(sidebar, in: side.content)
        back.addSubview(side)

        rightPanel = GlassPanel(radius: 16)
        rightPanel.translatesAutoresizingMaskIntoConstraints = false
        pin(right, in: rightPanel.content)
        back.addSubview(rightPanel)

        let main = NSView()
        main.translatesAutoresizingMaskIntoConstraints = false
        back.addSubview(main)

        // Header
        tabs.onPick = { [weak self] _ in self?.switchView() }
        let more = NSPopUpButton(frame: .zero, pullsDown: true)
        more.isBordered = false
        more.addItem(withTitle: "")
        more.item(at: 0)?.image = symbol("ellipsis.circle", "Session actions", size: 14)
        (more.cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow
        more.menu?.delegate = self
        more.toolTip = "Session actions"
        more.setAccessibilityLabel("Session actions")
        moreMenu = more.menu
        let toggle = ActionButton("", symbol: "sidebar.right", size: 14) { [weak self] in self?.toggleRight(nil) }
        toggle.toolTip = "Show or hide the side panel (⌘B)"
        let sideToggle = ActionButton("", symbol: "sidebar.left", size: 14) { [weak self] in self?.toggleSide(nil) }
        sideToggle.toolTip = "Show or hide the sidebar (⌃⌘S)"
        workspacePicker.isBordered = false
        workspacePicker.imagePosition = .imageTrailing
        workspacePicker.image = symbol("folder", "Choose folder", size: 11)
        workspacePicker.contentTintColor = Theme.inkSoft
        workspacePicker.target = self
        workspacePicker.action = #selector(pickWorkspace)
        workspacePicker.toolTip = "Choose the folder this session works in"
        workspacePicker.isHidden = true
        let titleClick = NSClickGestureRecognizer(target: self, action: #selector(renameCurrent))
        titleClick.numberOfClicksRequired = 2
        titleLabel.addGestureRecognizer(titleClick)
        titleLabel.toolTip = "Double-click to rename"
        let titles = vstack([titleLabel, subtitle], spacing: 1)
        titles.detachesHiddenViews = true
        tasksButton.isHidden = true
        titleFace.isHidden = true
        let header = hstack([sideToggle, titleFace, titles, NSView(), tasksButton, tabs, more, toggle], spacing: 10)
        titles.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(250), for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(250), for: .horizontal)
        subtitle.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(250), for: .horizontal)
        main.addSubview(header)

        // Conversation
        transcript.translatesAutoresizingMaskIntoConstraints = false
        trajectory.translatesAutoresizingMaskIntoConstraints = false
        trajectory.isHidden = true
        main.addSubview(transcript)
        main.addSubview(trajectory)
        transcript.onFeedback = { [weak self] it, rating in self?.giveFeedback(it, rating) }
        transcript.onFork = { [weak self] it in self?.fork(atSeq: it.seq) }
        transcript.onQuote = { [weak self] text in self?.composer.quote(text) }
        transcript.onAskSide = { [weak self] text in self?.openSideChat(asking: text) }
        transcript.onRetry = { [weak self] it in self?.rewind(it, then: .resend) }
        transcript.onRewind = { [weak self] it in self?.rewind(it, then: .intoBox) }
        transcript.onEdit = { [weak self] it, text in
            guard let self = self, !self.composer.running else { NSSound.beep(); return false }
            self.rewind(it, then: .send(text))
            return true
        }
        transcript.onPinChapter = { [weak self] it in self?.pinChapter(it) }
        transcript.onOpenPath = { [weak self] p in self?.openPath(p) }
        transcript.resolvePath = { [weak self] p in
            guard let self = self, !p.hasPrefix("/") else { return p }
            let root = self.current().flatMap { self.workspaces?.workspace(of: $0)?.path } ?? self.model?.header.str("cwd") ?? NSHomeDirectory()
            return (root as NSString).appendingPathComponent(p)
        }
        Pictures.inSession = { [weak self] in
            guard let self = self, let m = self.model else { return [] }
            return Pictures.of(m.items()) { self.transcript.resolvePath?($0) ?? $0 }
        }
        transcript.onReport = { [weak self] it in self?.reportProblem(it) }

        // Footer and message box
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        // Under the message box, one clean line: status, folder and branch, approval and
        // sandbox on the left; the context meter on the right.
        footerFolder.toolTip = "The folder this session works in"
        footerBranch.toolTip = "Git branch"
        footerBranch.isHidden = true
        contextMeter.target = self
        contextMeter.action = #selector(showContext)
        for p in [composer.access, composer.sandbox] {
            p.isBordered = false
            p.font = .systemFont(ofSize: 11.5, weight: .medium)
            p.contentTintColor = Theme.inkSoft
            p.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(280), for: .horizontal)
        }
        for v in [footerFolder, footerBranch] as [NSView] { v.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(240), for: .horizontal) }
        statusIcon.translatesAutoresizingMaskIntoConstraints = false
        statusIcon.imageScaling = .scaleProportionallyDown
        let status = NSView()
        status.translatesAutoresizingMaskIntoConstraints = false
        spinner.translatesAutoresizingMaskIntoConstraints = false
        status.addSubview(statusIcon)
        status.addSubview(spinner)
        NSLayoutConstraint.activate([
            status.widthAnchor.constraint(equalToConstant: 18), status.heightAnchor.constraint(equalToConstant: 18),
            statusIcon.centerXAnchor.constraint(equalTo: status.centerXAnchor), statusIcon.centerYAnchor.constraint(equalTo: status.centerYAnchor),
            statusIcon.widthAnchor.constraint(equalToConstant: 15), statusIcon.heightAnchor.constraint(equalToConstant: 15),
            spinner.centerXAnchor.constraint(equalTo: status.centerXAnchor), spinner.centerYAnchor.constraint(equalTo: status.centerYAnchor),
        ])
        footerStatus = status
        secretarySwitch.isHidden = true
        let footer = hstack([status, secretarySwitch, footerFolder, footerBranch, composer.access, composer.sandbox, NSView(), contextMeter], spacing: 4)
        main.addSubview(footer)
        main.addSubview(composer)
        buildNewSessionHero(in: main)
        overlay.translatesAutoresizingMaskIntoConstraints = false
        overlay.alignment = .center
        overlay.lineBreakMode = .byWordWrapping
        overlay.maximumNumberOfLines = 6
        main.addSubview(overlay)

        composer.onSend = { [weak self] text, att, comments in
            guard let self = self else { return false }
            if self.roomId != nil { return self.sendToRoom(text, att, comments) }
            self.send(text, att, kept: comments.map { $0.block })
            return true
        }
        composer.text.recall = { [weak self] in self?.history() ?? [] }
        composer.onStop = { [weak self] in self?.stop(nil) }
        composer.onReturn = { [weak self] e in self?.transcript.answerCard(e) ?? false }
        composer.onUpload = { [weak self] url, done in self?.upload(url, done) }
        composer.suggest = { [weak self] token, start, done in self?.suggest(token, start, done) }
        composer.access.target = self
        composer.access.action = #selector(pickAccess)
        composer.sandbox.target = self
        composer.sandbox.action = #selector(pickSandbox)
        composer.plus.menu?.delegate = self
        plusMenu = composer.plus.menu
        composer.model.menu?.delegate = self
        // Provider names head their models and cannot be chosen themselves.
        composer.model.menu?.autoenablesItems = false
        modelMenu = composer.model.menu
        NotificationCenter.default.addObserver(forName: ModelMenu.changed, object: nil, queue: .main) { [weak self] _ in self?.reloadModelCatalog(again: true) }

        // Right panel
        right.files.onOpenExternally = { [weak self] p in self?.openPath(p) }
        right.jobs.items = { [weak self] in self?.model?.items() ?? [] }
        right.info.onJumpToSeq = { [weak self] seq in self?.jump(to: seq) }
        right.info.onOpenSession = { [weak self] id in self?.open(id) }
        right.onReveal = { [weak self] in if self?.rightShown == false { self?.toggleRight(nil) } }
        DocView.onComment = { [weak self] c in
            guard let self = self else { return }
            if !c.now { self.composer.comment(c) } else if self.roomId != nil { _ = self.sendToRoom("", [], [c]) } else { self.send("", [], kept: [c.block]) }
        }
        DocView.onOpen = { [weak self] f in self?.right.openDocument(f) }
        DocView.onDraft = { [weak self] u in
            guard let self = self else { return }
            self.composer.attach(u)
            let base = u.lastPathComponent.components(separatedBy: " review ").first ?? "the file"
            self.composer.suggest(text: "Revise \(base) using my review notes in the attached file.")
        }
        CodeBlockView.runner = { [weak self] cmd, run in
            guard let self = self else { return }
            self.right.show(.terminal)
            self.right.terminal.run(cmd, run)
        }
        right.workspaceRoot = { [weak self] in
            guard let self = self else { return nil }
            return self.current().flatMap { self.workspaces?.workspace(of: $0)?.path } ?? self.model?.header.str("cwd")
        }

        right.folder = { [weak self] s in self?.folder(of: s) }

        // Sidebar
        sidebar.onSelect = { [weak self] id in self?.open(id) }
        sidebar.onNewSession = { [weak self] ws in self?.newSession(in: ws) }
        sidebar.onAddWorkspace = { [weak self] in self?.addWorkspace(nil) }
        sidebar.onNav = { [weak self] key in self?.nav(key) }
        sidebar.onSessionMenu = { [weak self] id in self?.sessionMenu(id) ?? NSMenu() }
        sidebar.onWorkspaceMenu = { [weak self] id in self?.workspaceMenu(id) ?? NSMenu() }
        sidebar.onMode = { [weak self] team in self?.switchMode(team) }
        sidebar.onBot = { [weak self] id in self?.openBot(id) }
        sidebar.onNewBot = { [weak self] ws in self?.editBot(nil, in: ws) }
        sidebar.onRoom = { [weak self] id in self?.openRoom(id) }
        sidebar.onNewRoom = { [weak self] in self?.editRoom(nil) }
        sidebar.onRoomMenu = { [weak self] id in self?.roomMenu(id) ?? NSMenu() }
        sidebar.onSecretary = { [weak self] on in self?.useSecretary(on) }
        sidebar.onBotMenu = { [weak self] id in self?.botMenu(id) ?? NSMenu() }
        sidebar.onStopTeam = { [weak self] in self?.api?.backend.stopTeam() }
        sidebar.botStatus = { [weak self] b in self?.api?.backend.status(of: b) ?? .idle }
        Team.onChange = { [weak self] in
            guard let self = self, self.sidebar.teamMode else { return }
            self.sidebarSoon()
            self.roomSoon()
        }
        Rooms.onReply = { room, name in Rooms.room(room).map { Notify.post("\(name) replied", Rooms.title($0), session: room) } }
        transcript.onStopTask = { [weak self] task in self?.roomId.map { self?.api?.backend.stopRoom($0, task: task) } }
        transcript.onBot = { [weak self] id in self?.openBot(id) }
        transcript.onAnswer = { [weak self] name in
            guard let self = self else { return }
            self.window.makeFirstResponder(self.composer.text)
            self.composer.text.insertText("@\(name) ", replacementRange: self.composer.text.selectedRange())
        }

        let d = UserDefaults.standard
        rightShown = d.object(forKey: "rightPanel") as? Bool ?? true
        right.opened = rightShown
        sideShown = d.object(forKey: "sidePanel") as? Bool ?? true
        let rw = CGFloat(d.object(forKey: "rightPanelWidth") as? Double ?? 340)
        let sw = CGFloat(d.object(forKey: "sidePanelWidth") as? Double ?? 260)
        rightWidth = rightPanel.widthAnchor.constraint(equalToConstant: rw)
        sideWidth = side.widthAnchor.constraint(equalToConstant: sw)
        rightOn = back.trailingAnchor.constraint(equalTo: rightPanel.trailingAnchor, constant: MainWindow.edge)
        rightOff = rightPanel.leadingAnchor.constraint(equalTo: back.trailingAnchor, constant: 4)
        sideOn = side.leadingAnchor.constraint(equalTo: back.leadingAnchor, constant: 0)
        rightTop = rightPanel.topAnchor.constraint(equalTo: back.topAnchor, constant: MainWindow.edge)
        rightBottom = back.bottomAnchor.constraint(equalTo: rightPanel.bottomAnchor, constant: MainWindow.edge)
        rightRule.translatesAutoresizingMaskIntoConstraints = false
        rightRule.wantsLayer = true
        back.addSubview(rightRule)
        applyPanelStyle()
        NotificationCenter.default.addObserver(forName: MainWindow.panelStyleChanged, object: nil, queue: .main) { [weak self] _ in
            self?.applyPanelStyle()
        }
        // The links in the chat say where they open.
        NotificationCenter.default.addObserver(forName: LinkOpening.changed, object: nil, queue: .main) { [weak self] _ in
            guard let self = self, self.roomId != nil || self.model != nil else { return }
            self.transcript.clear()
            if self.roomId != nil { self.renderRoom() } else { self.render() }
        }
        sideOff = back.leadingAnchor.constraint(equalTo: side.trailingAnchor, constant: 4)
        rightPanel.isHidden = !rightShown
        side.isHidden = !sideShown
        for (h, isSide) in [(sideHandle, true), (rightHandle, false)] {
            h.translatesAutoresizingMaskIntoConstraints = false
            back.addSubview(h)
            h.onDrag = { [weak self] dx in self?.resizePanel(side: isSide, by: dx) }
            h.onEnd = { [weak self] in self?.savePanelWidths() }
            h.onReset = { [weak self] in self?.resetPanelWidth(side: isSide) }
        }
        sideHandle.isHidden = !sideShown
        rightHandle.isHidden = !rightShown
        // Both panels run the full height, with the same margin all round; the conversation's
        // header shares the row of the window buttons.
        let e = MainWindow.edge
        headerClear = header.leadingAnchor.constraint(greaterThanOrEqualTo: back.leadingAnchor, constant: 84)
        NSLayoutConstraint.activate([
            { let c = side.topAnchor.constraint(equalTo: back.topAnchor); sideTop = c; return c }(),
            rightTop,
            rightRule.topAnchor.constraint(equalTo: back.topAnchor),
            rightRule.bottomAnchor.constraint(equalTo: back.bottomAnchor),
            rightRule.widthAnchor.constraint(equalToConstant: 1),
            rightRule.trailingAnchor.constraint(equalTo: rightPanel.leadingAnchor, constant: -e / 2 + 1),
            main.topAnchor.constraint(equalTo: back.topAnchor, constant: e),
            headerClear,
            sideShown ? sideOn : sideOff, sideWidth, rightShown ? rightOn : rightOff, rightWidth,
            { let c = back.bottomAnchor.constraint(equalTo: side.bottomAnchor); sideBottom = c; return c }(),
            rightBottom,
            main.leadingAnchor.constraint(equalTo: side.trailingAnchor, constant: e),
            // Content that will not get narrower runs under the panel instead of moving it.
            { let c = main.trailingAnchor.constraint(equalTo: rightPanel.leadingAnchor, constant: -e); c.priority = NSLayoutConstraint.Priority(999); return c }(),
            sideHandle.centerXAnchor.constraint(equalTo: side.trailingAnchor, constant: e / 2),
            sideHandle.topAnchor.constraint(equalTo: side.topAnchor),
            sideHandle.bottomAnchor.constraint(equalTo: side.bottomAnchor, constant: -12),
            sideHandle.widthAnchor.constraint(equalToConstant: 10),
            rightHandle.centerXAnchor.constraint(equalTo: rightPanel.leadingAnchor, constant: -e / 2),
            rightHandle.topAnchor.constraint(equalTo: rightPanel.topAnchor),
            rightHandle.bottomAnchor.constraint(equalTo: rightPanel.bottomAnchor, constant: -12),
            rightHandle.widthAnchor.constraint(equalToConstant: 10),
            main.bottomAnchor.constraint(equalTo: back.bottomAnchor, constant: -e),
            { let c = header.centerYAnchor.constraint(equalTo: back.topAnchor, constant: 26); headerY = c; return c }(),
            header.leadingAnchor.constraint(equalTo: main.leadingAnchor, constant: 12),
            header.trailingAnchor.constraint(equalTo: main.trailingAnchor, constant: -8),
            transcript.topAnchor.constraint(equalTo: back.topAnchor, constant: 52),
            transcript.leadingAnchor.constraint(equalTo: main.leadingAnchor),
            transcript.trailingAnchor.constraint(equalTo: main.trailingAnchor),
            transcript.bottomAnchor.constraint(equalTo: composer.topAnchor, constant: -8),
            trajectory.topAnchor.constraint(equalTo: transcript.topAnchor),
            trajectory.leadingAnchor.constraint(equalTo: main.leadingAnchor),
            trajectory.trailingAnchor.constraint(equalTo: main.trailingAnchor),
            trajectory.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -4),
            // Centered, at most 820 wide, otherwise filling the column: a wide column
            // never pulls the window narrower.
            composer.centerXAnchor.constraint(equalTo: main.centerXAnchor),
            composer.leadingAnchor.constraint(greaterThanOrEqualTo: main.leadingAnchor, constant: 16),
            composer.widthAnchor.constraint(lessThanOrEqualToConstant: 820),
            { let c = composer.widthAnchor.constraint(equalTo: main.widthAnchor, constant: -32); c.priority = NSLayoutConstraint.Priority(490); return c }(),
            composer.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -6),
            footer.leadingAnchor.constraint(equalTo: composer.leadingAnchor, constant: 4),
            footer.trailingAnchor.constraint(equalTo: composer.trailingAnchor, constant: -2),
            { let c = footer.bottomAnchor.constraint(equalTo: main.bottomAnchor, constant: -4); footerDocked = c; return c }(),
            chipsRow.leadingAnchor.constraint(equalTo: composer.leadingAnchor, constant: 6),
            chipsRow.trailingAnchor.constraint(lessThanOrEqualTo: composer.trailingAnchor),
            chipsRow.bottomAnchor.constraint(equalTo: composer.topAnchor, constant: -10),
            hero.centerXAnchor.constraint(equalTo: composer.centerXAnchor),
            hero.bottomAnchor.constraint(equalTo: chipsRow.topAnchor, constant: -30),
            hero.widthAnchor.constraint(lessThanOrEqualTo: main.widthAnchor, constant: -40),
            footer.heightAnchor.constraint(equalToConstant: 24),
            overlay.centerXAnchor.constraint(equalTo: transcript.centerXAnchor),
            overlay.centerYAnchor.constraint(equalTo: transcript.centerYAnchor),
            overlay.widthAnchor.constraint(lessThanOrEqualTo: transcript.widthAnchor, constant: -80),
        ])
        applyPanelStyle()
        composer.isHidden = true
        DispatchQueue.main.async { [weak self] in self?.alignToWindowButtons() }
    }

    private var moreMenu: NSMenu?
    private var plusMenu: NSMenu?
    private var modelMenu: NSMenu?

    // -- connection -----------------------------------------------------------------

    private var lastStatus: (text: String, busy: Bool)?
    func setStatus(_ text: String, busy: Bool) {
        if let last = lastStatus, last.text == text, last.busy == busy { return }
        lastStatus = (text, busy)
        if api == nil {
            overlay.stringValue = text
            overlay.isHidden = text.isEmpty
            transcript.empty.isHidden = !text.isEmpty
        }
        statusText.stringValue = api == nil ? "" : text
        busy ? spinner.startAnimation(nil) : spinner.stopAnimation(nil)
        let waiting = !busy && !text.isEmpty
        statusIcon.isHidden = busy
        statusIcon.image = symbol(waiting ? "hand.raised.circle.fill" : "checkmark.circle", waiting ? text : "Ready", size: 13)
        statusIcon.contentTintColor = waiting ? .systemOrange : Theme.inkSoft
        footerStatus?.toolTip = busy ? (text.isEmpty ? "Working" : text) : waiting ? text : "Ready"
    }
    private var footerStatus: NSView?

    func attach(api: DSHAPI) {
        self.api = api
        lastStatus = nil
        BrowserAddress.appOrigin = nil
        LinkField.onOpen = { [weak self] u in self?.openLink(u) ?? false }
        LinkField.onBrowse = { [weak self] u in self?.browse(u) }
        overlay.isHidden = true
        composer.isHidden = false
        let hub = EventHub(api: api)
        self.hub = hub
        let ws = WorkspaceStore(api: api)
        let proj = ProjectionStore(api: api)
        let ss = SessionStore(api: api, hub: hub, projections: proj)
        workspaces = ws; projections = proj; sessions = ss
        sidebar.workspaces = ws
        sidebar.sessions = ss
        ws.onChange = { [weak self] in self?.sidebar.reload(); self?.refreshHeader(); self?.refreshWorkspacePicker() }
        ss.onChange = { [weak self] in
            guard let self = self else { return }
            self.sidebarSoon()
            self.refreshRunning()
        }
        ss.onError = { [weak self] id, msg in self?.notice(id, msg, error: true) }
        ss.onFinished = { [weak self, weak ss] id in
            if let self = self, id == self.currentId, self.projections?.get(id, "todos") != nil { self.renderCards() }
            if let self = self, id == self.currentId, self.right.selected == "changes" { self.right.changes.reload() }
            if let self = self, id == self.currentId, self.right.selected == "memory" { self.right.memory.reload() }
            // A turn that stopped to ask (plan approval) already said so.
            guard let self = self, let ss = ss, self.approvals[id]?.isEmpty ?? true else { return }
            // The room says it.
            if self.api?.backend.hosts[id]?.forRoom == true { return }
            Notify.post("Turn ended", ss.title(id), session: id)
        }
        proj.onChange = { [weak self] sid, key in
            guard let self = self else { return }
            if key == "title" || key == "*" { self.sidebarSoon() }
            if key == "userQuestions", let q = self.projections?.get(sid, key) as? J, !q.objs("active").isEmpty {
                Notify.post("Question for you", self.sessions?.title(sid) ?? "", session: sid)
            }
            if key == "userQuestions", self.roomId != nil { self.renderCards() }
            guard sid == self.currentId else { return }
            if key == "userQuestions" || key == "plan" || key == "todos" || key == "*" { self.renderCards() }
            if key == "inbox" || key == "*" { self.renderQueue() }
            if ["permissions", "approval", "agentPreset", "plan", "modelSelection", "*"].contains(key) { self.refreshControls() }
            if key == "title" || key == "*" { self.refreshHeader() }
            if ["tokenUsage", "contextPressure", "*"].contains(key) { self.refreshUsage() }
            self.infoSoon()
        }
        hub.onRequest = { [weak self] event, agent, request, reply in
            guard let self = self, event == "approval/request" else { reply(nil); return }
            self.approvals[agent, default: []].append((request, reply))
            if agent == self.currentId || self.roomId != nil { self.renderCards() }
            if !NSApp.isActive { NSApp.requestUserAttention(.criticalRequest) }
            Notify.post("Needs your approval", self.sessions?.title(agent) ?? "", session: agent)
            self.sidebarSoon()
        }
        // The turn ended without an answer: there is nothing left to allow.
        hub.on("approval/withdrawn") { [weak self] v in
            guard let self = self, let agent = (v as? [Any])?.first as? String ?? v as? String, self.approvals.removeValue(forKey: agent) != nil else { return }
            if agent == self.currentId || self.roomId != nil { self.renderCards() }
        }
        hub.on("deepseek-account/session-expired") { [weak self] _ in
            showError("Your DeepSeek account session has expired. Sign in again in Settings.", in: self?.window)
        }
        hub.on("deepseek-account/model-sign-in-required") { [weak self] _ in self?.askForKey() }
        hub.on("credentials/record-updated") { [weak self] _ in self?.checkKey(); self?.reloadModelCatalog(again: true) }
        hub.on("schedule/changed") { [weak self] _ in self?.refreshHeader() }
        hub.on("commands/change") { [weak self] _ in self?.commands = [:] }
        hub.on("agent-preset/selected") { [weak self] _ in self?.refreshControls() }
        hub.on("permission-presets/catalog-changed") { [weak self] _ in self?.loadCatalogs() }
        hub.on("llm/adapters-updated") { [weak self] _ in self?.loadCatalogs() }
        api.onConnection = { [weak self] up in self?.connectionChanged(up) }
        accountStream = api.stream("account/watch") { [weak self] v in
            self?.accountStatus = (v as? J)?.str("status") ?? "signed-out"
            self?.refreshAccount()
        }
        loadCatalogs()
        checkKey()
        // A new install gets ~/Documents/Mieru Workspace; an existing list is left alone.
        withWorkspace { _ in }
        if let last = UserDefaults.standard.string(forKey: "lastSession") { open(last) } else { newSession(in: nil) }
        if sidebar.teamMode { switchMode(true) }
        setStatus("", busy: false)
    }

    /// The harness went away (restart or crash).
    func detach() {
        model?.stop()
        api?.close()
        api = nil
        hub = nil
        workspaces = nil; sessions = nil; projections = nil; model = nil
        // Forget the open session, so attaching again loads it afresh instead of keeping the
        // cleared transcript ("Restart" left an empty chat until another session was opened).
        currentId = nil
        leaveRoom()
        accountStream = nil
        for (_, list) in approvals { for a in list { a.reply(nil) } }
        approvals = [:]
        settings?.window.close(); settings = nil
        plugins?.window.close(); plugins = nil
        automation?.window.close(); automation = nil
        composer.isHidden = true
        transcript.clear()
        right.bind(api: nil, session: nil, projections: nil)
    }

    /// The model menu's catalog, read again without a restart. Adapters for a new provider
    /// start in the background, so `again` asks once more a little later.
    func reloadModelCatalog(again: Bool = false) {
        api?.call("session/modelCatalog") { [weak self] r in
            guard let self = self, case .success(let v) = r else { return }
            self.catalog = v as? J ?? [:]
            self.refreshControls()
            if let m = self.modelMenu, self.modelMenuOpen { self.buildModelMenu(m) }
        }
        if again { DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in self?.reloadModelCatalog() } }
    }
    private var modelMenuOpen = false

    private func loadCatalogs() {
        api?.call("session/modelCatalog") { [weak self] r in if case .success(let v) = r { self?.catalog = v as? J ?? [:]; self?.refreshControls() } }
        reloadPresets()
        reloadPermissionDefaults()
    }

    private func checkKey() {
        api?.call("credentials/describe", ["refs": ["DEEPSEEK_API_KEY"]]) { [weak self] r in
            guard case .success(let v) = r else { return }
            self?.keyConfigured = ((v as? J)?.at("DEEPSEEK_API_KEY.configured") as? Bool) ?? false
            self?.refreshAccount()
        }
    }

    private func refreshAccount() {
        let signedIn = accountStatus == "credential-stored"
        sidebar.accountButton.title = signedIn || keyConfigured ? "Settings" : "Sign In or Add API Key"
        sidebar.accountButton.tint = signedIn || keyConfigured ? nil : .systemOrange
        if current() != nil || draft || roomId != nil { renderCards() }
    }

    func askForKey() {
        openSettings()?.setCredential { [weak self] in self?.checkKey() }
    }

    // -- sessions -----------------------------------------------------------------

    private func current() -> String? { draft ? nil : currentId }
    /// Whose "/" list this is: the session's, or in a draft that of the workspace it will start in.
    private func commandScope() -> String { current() ?? draftWorkspace ?? "" }

    func open(_ id: String) {
        guard api != nil else { return }
        if Rooms.room(id) != nil { return openRoom(id) }
        if id == currentId && !draft { return }
        leaveRoom()
        model?.stop()
        let wasDraft = draft
        draft = false
        currentId = id
        if wasDraft {
            applyDraftLayout()
        }
        // A bot's conversation is not what Chat comes back to.
        if Team.bot(session: id) == nil { UserDefaults.standard.set(id, forKey: "lastSession") }
        transcript.clear()
        transcript.empty.isHidden = true        // until it is known that there is nothing
        feedback = [:]
        let m = SessionModel(api: api!, sessionId: id)
        model = m
        m.onChange = { [weak self, weak m] in if self?.model === m { self?.renderSoon() } }
        m.onLive = { [weak self, weak m] in if self?.model === m { self?.renderSoon() } }
        m.onPresented = { [weak self, weak m] files in if self?.model === m { self?.autoPreview(files) } }
        m.onNoteWrite = { [weak self, weak m] path, text in if self?.model === m { self?.showNote(path, text) } }
        m.onNoteDone = { [weak self] path in
            let root = self?.current().flatMap { self?.workspaces?.workspace(of: $0)?.path } ?? self?.model?.header.str("cwd")
            NoteBridge.shared.finish(path.hasPrefix("/") ? path : ((root ?? NSHomeDirectory()) as NSString).appendingPathComponent(path))
        }
        m.onFailure = { [weak self] e in
            if e.code.contains("not-found") {
                UserDefaults.standard.removeObject(forKey: "lastSession")
                self?.newSession(in: nil)
            } else { self?.notice(id, e.description, error: true) }
        }
        openedAt = CFAbsoluteTimeGetCurrent()
        trace("open \(id)")
        m.start()
        // A spinner only when the history takes a moment.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self, weak m] in
            guard let self = self, let m = m, self.model === m, !m.loaded else { return }
            self.transcript.setLoading(true)
        }
        sidebar.select(id)
        workspacePicker.isHidden = true
        subtitle.isHidden = false
        right.bind(api: api, session: id, projections: projections)
        // Open or closed, as this session had it; where there is no room for both, the sidebar stays.
        if right.opened != rightShown { setPanels(side: sideShown, right: right.opened, opening: .side, remember: false) }
        loadFeedback()
        refreshHeader()
        refreshControls()
        refreshRunning()
        refreshUsage()
        renderCards()
        renderQueue()
        window.makeFirstResponder(composer.text)
    }

    // -- New Session: the box in the middle, under the mark, with the folder and preset ---------

    private let hero = NSStackView()
    private let chipsRow = NSStackView()
    private let presetChip = NSButton()
    private var footerDocked: NSLayoutConstraint!
    private var composerCentered: NSLayoutConstraint!

    private func buildNewSessionHero(in main: NSView) {
        let mark = NSImageView()
        if let path = Bundle.main.path(forResource: "mieru-mark", ofType: "png"), let img = NSImage(contentsOfFile: path) {
            img.isTemplate = true
            mark.image = img
        } else { mark.image = NSApp.applicationIconImage }
        mark.imageScaling = .scaleProportionallyUpOrDown
        mark.contentTintColor = Theme.ink
        mark.widthAnchor.constraint(equalToConstant: 44).isActive = true
        mark.heightAnchor.constraint(equalToConstant: 44).isActive = true
        let title = makeLabel("What should we build?", size: 26, weight: .semibold)
        let sub = makeLabel("Mieru works in the folder you choose below.", size: 13, color: Theme.inkSoft)
        for v in [mark, title, sub] as [NSView] { hero.addArrangedSubview(v) }
        hero.orientation = .vertical
        hero.alignment = .centerX
        hero.spacing = 10
        hero.setCustomSpacing(16, after: mark)
        hero.translatesAutoresizingMaskIntoConstraints = false
        hero.isHidden = true
        main.addSubview(hero, positioned: .below, relativeTo: composer)   // under the / list

        func chip(_ button: NSButton) -> NSView {
            let pill = FillView(Theme.fill, radius: 13, border: Theme.hairline)
            button.isBordered = false
            button.imagePosition = .imageLeading
            button.translatesAutoresizingMaskIntoConstraints = false
            pin(button, in: pill, NSEdgeInsets(top: 3, left: 10, bottom: 3, right: 10))
            pill.heightAnchor.constraint(equalToConstant: 26).isActive = true
            return pill
        }
        workspacePicker.imagePosition = .imageLeading
        presetChip.target = self
        presetChip.action = #selector(showPresetMenu)
        presetChip.toolTip = "The agent preset for this session. Set the default in Settings > Agent Presets."
        chipsRow.orientation = .horizontal
        chipsRow.spacing = 8
        chipsRow.addArrangedSubview(chip(workspacePicker))
        chipsRow.addArrangedSubview(chip(presetChip))
        chipsRow.translatesAutoresizingMaskIntoConstraints = false
        chipsRow.isHidden = true
        main.addSubview(chipsRow, positioned: .below, relativeTo: composer)
        composerCentered = composer.centerYAnchor.constraint(equalTo: main.centerYAnchor, constant: 40)
    }

    /// New Session puts the box in the middle; a session keeps it at the bottom.
    private func applyDraftLayout() {
        hero.isHidden = !draft
        chipsRow.isHidden = !draft
        guard let docked = footerDocked, let centered = composerCentered, docked.isActive == draft else { return }
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || window.contentView?.window == nil
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = reduce ? 0 : 0.3
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1)
            ctx.allowsImplicitAnimation = true
            if draft { docked.isActive = false; centered.isActive = true } else { centered.isActive = false; docked.isActive = true }
            window.contentView?.layoutSubtreeIfNeeded()
        }
    }

    private func refreshPresetChip() {
        guard draft else { return }
        let id = draftPreset ?? presets.first { $0.bool("isDefault") }?.str("id") ?? "standard"
        let name = presets.first { $0.str("id") == id }?.str("name") ?? presetName(id) ?? "Standard mode"
        let plan = draftPlan ?? planByDefault
        let t = NSMutableAttributedString(attributedString: plain(name + (plan ? " · Plan" : "") + " ", size: 12, color: Theme.ink, weight: .medium))
        presetChip.attributedTitle = t
        presetChip.image = symbol("square.stack.3d.up", "Agent preset", size: 11)
        presetChip.contentTintColor = Theme.inkSoft
        presetChip.setAccessibilityLabel("Agent preset: " + name)
    }
    private var planByDefault = false

    @objc private func showPresetMenu() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let cur = draftPreset ?? presets.first { $0.bool("isDefault") }?.str("id") ?? "standard"
        for p in presets.sorted(by: { ($0.int("order") ?? 0) < ($1.int("order") ?? 0) }) {
            let id = p.str("id") ?? ""
            let item = ClosureMenuItem(p.str("name") ?? presetName(id) ?? id) { [weak self] in self?.draftPreset = id; self?.refreshPresetChip() }
            item.state = id == cur ? .on : .off
            item.toolTip = p.str("description")
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let plan = ClosureMenuItem("Start in Plan Mode", symbol: "list.bullet.clipboard") { [weak self] in
            guard let self = self else { return }
            self.draftPlan = !(self.draftPlan ?? self.planByDefault)
            self.refreshPresetChip()
        }
        plan.state = (draftPlan ?? planByDefault) ? .on : .off
        menu.addItem(plan)
        menu.addItem(ClosureMenuItem("Agent Presets Settings…", symbol: "gearshape") { [weak self] in self?.openSettings()?.show(page: SettingsWindow.Page.presets.rawValue) })
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: presetChip.bounds.height + 4), in: presetChip)
    }

    /// Settings > Agent Presets > "Let the agent help me create a preset": a task in Creator mode.
    private func createPresetWithAgent() {
        window.makeKeyAndOrderFront(nil)
        newSession(in: nil)
        draftPreset = "cordis"
        refreshPresetChip()
        composer.text.string = "Help me create an agent preset for Mieru. Ask me what it is for, then pick its built-in plugins, write its instructions and save it to presets.json."
        composer.text.didChangeText()
    }

    func newSession(in workspace: String?) {
        leaveRoom()
        model?.stop()
        model = nil
        draft = true
        currentId = nil
        draftWorkspace = workspace ?? sidebar.selectedSession.flatMap { workspaces?.workspace(of: $0)?.id } ?? visibleWorkspaces.first?.id
        draftPreset = nil; draftModel = nil; draftAccess = nil; draftSandbox = nil; draftPlan = nil
        transcript.clear()
        transcript.show([], hasMore: false, loadEarlier: nil)
        sidebar.select(nil)
        right.bind(api: api, session: nil, projections: projections)
        if rightShown {
            setPanels(side: sideShown, right: false, opening: .right, remember: false)
        }
        refreshWorkspacePicker()
        workspacePicker.isHidden = false
        subtitle.isHidden = true
        applyDraftLayout()
        reloadPresets()
        reloadPermissionDefaults()
        refreshHeader()
        refreshControls()
        refreshRunning()
        usageText.stringValue = ""
        renderCards()
        renderQueue()
        window.makeFirstResponder(composer.text)
    }

    static var defaultWorkspacePath: String {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.path ?? NSHomeDirectory() + "/Documents"
        return docs + "/Mieru Workspace"
    }
    private var workspaceWaiters: [(String) -> Void]?

    /// Runs `then` with the draft's workspace. A session never starts without one: with no
    /// workspace at all, this makes ~/Documents/Mieru Workspace first.
    func withWorkspace(_ then: @escaping (String) -> Void) {
        guard let api = api, let store = workspaces else { return }
        store.whenLoaded { [weak self] in
            guard let self = self else { return }
            if let w = self.draftWorkspace, store.workspaces[w] != nil { then(w); return }
            if let first = self.visibleWorkspaces.first?.id ?? store.ordered.first?.id { self.draftWorkspace = first; self.refreshWorkspacePicker(); then(first); return }
            if self.workspaceWaiters != nil { self.workspaceWaiters?.append(then); return }
            self.workspaceWaiters = [then]
            let path = MainWindow.defaultWorkspacePath
            do { try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true) }
            catch { print("[Mieru] could not make \(path): \(error)") }
            api.call("workspace/create", ["request": ["path": path]]) { [weak self] r in
                guard let self = self else { return }
                let waiters = self.workspaceWaiters ?? []
                self.workspaceWaiters = nil
                switch r {
                case .failure(let e):
                    showError("Mieru needs a workspace folder before it can start a session, and could not add \(path).\n\n\(e.description)\n\nUse File > Add Workspace… to choose one.", in: self.window)
                case .success(let v):
                    let id = (v as? J)?.str("workspaceId") ?? (v as? J)?.obj("workspace")?.str("workspaceId")
                    guard let id = id else { return }
                    self.draftWorkspace = id
                    self.refreshWorkspacePicker()
                    waiters.forEach { $0(id) }
                }
            }
        }
    }

    /// Creates the draft session, then runs `then` with its id.
    private func ensureSession(_ then: @escaping (String) -> Void) {
        if let id = current() { then(id); return }
        guard api != nil else { return }
        withWorkspace { [weak self] w in self?.createSession(in: w, then) }
    }

    /// Messages sent while the first one is still making the session wait for it, so a quick
    /// second message joins the same session instead of making another.
    private var creating: [(String) -> Void]?

    private func createSession(in workspace: String, _ then: @escaping (String) -> Void) {
        guard let api = api, current() == nil else { if let id = current() { then(id) }; return }
        if creating != nil { creating?.append(then); return }
        creating = [then]
        var req: J = ["workspaceId": workspace]
        if let p = draftPreset { req["agentPreset"] = p }
        if let a = draftAccess { req["approval"] = a }
        if let b = draftSandbox { req["sandbox"] = b }
        if let p = draftPlan { req["planMode"] = p }
        setStatus("Creating session…", busy: true)
        api.call("session/create", ["request": req]) { [weak self] r in
            guard let self = self else { return }
            let waiting = self.creating ?? []
            self.creating = nil
            self.setStatus("", busy: false)
            switch r {
            case .failure(let e): self.restoreDraft(); showError(e.description, in: self.window)
            case .success(let v):
                guard let id = (v as? J)?.str("sessionId"), !id.isEmpty else {
                    self.restoreDraft()
                    showError("Mieru could not start this session. Your message is back in the box.", in: self.window)
                    return
                }
                let model = self.draftModel
                self.sessions?.reload()
                self.open(id)
                if let m = model { self.selectModel(provider: m.provider, model: m.model, effort: m.effort) }
                waiting.forEach { $0(id) }
            }
        }
    }

    /// A message that could not be sent goes back into an empty box.
    private func restoreDraft() {
        guard composer.text.string.isEmpty, let t = sentHistory[""], !t.isEmpty else { return }
        composer.text.string = t
        composer.text.didChangeText()
    }

    func demoSend(_ text: String) { newSession(in: nil); send(text, []) }

    /// What was last sent, per session ("" for a new one), for Up in an empty box.
    private var sentHistory: [String: String] = [:]

    /// The messages of this session, oldest first.
    private func history() -> [String] {
        if let r = roomId.flatMap(Rooms.room) { return r.messages.filter { $0.from.isEmpty && !$0.text.isEmpty }.map { $0.text } }
        var all = model?.items().filter { $0.kind == .user && !$0.text.isEmpty }.map { $0.text } ?? []
        // A command, or a message just sent, is not in the transcript (yet).
        if let t = sentHistory[current() ?? ""], !t.isEmpty, t != all.last { all.append(t) }
        return all
    }

    /// A message on its way: shown at once, until the session's own record of it arrives.
    /// `cut`: it replaces the messages from this seq on (an edit).
    private var pending: (session: String, item: Item, cut: Int?)?
    private func showPending(_ text: String, _ blocks: [J], replacing cut: Int? = nil) {
        guard let id = current() else { return }
        var it = Item(id: "pending-" + UUID().uuidString, kind: .user, text: text)
        it.live = true
        it.time = Date().timeIntervalSince1970 * 1000
        it.attachments = blocks
        pending = (id, it, cut)
        render()
        transcript.scrollToEnd()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.refreshRunning() }
    }
    /// It could not be sent: back into the box, unless something else is there by now.
    private func dropPending() {
        guard let p = pending else { return }
        pending = nil
        if current() == p.session, composer.text.string.isEmpty {
            composer.text.string = p.item.text
            composer.text.didChangeText()
        }
        render()
    }

    private func send(_ text: String, _ attachments: [ComposerView.Attachment], kept: [J] = [], replacing cut: Int? = nil) {
        if !text.isEmpty { sentHistory[current() ?? ""] = text }
        // A skill named anywhere in the message ("make this with /frontend-design"): the message
        // runs through the first one, and names any others, which the agent loads as well.
        let skill = MainWindow.firstSkill(in: text, among: Set((commands[commandScope()] ?? []).filter { $0["skill"] as? Bool == true }.compactMap { $0.str("name") }))
        // Slash commands run directly.
        if text.hasPrefix("/"), kept.isEmpty {
            let name = String(text.dropFirst().split(whereSeparator: { $0.isWhitespace }).first ?? "")
            let known = ["compact", "context", "export", "feedback", "goal", "permission", "plan", "rewind"]
            if known.contains(name) || (commands[commandScope()]?.contains { $0.str("name") == name && $0["skill"] as? Bool != true } ?? false) {
                if name == "export" { exportSession(nil); return }
                ensureSession { [weak self] _ in self?.runCommand(text) }
                return
            }
        }
        ensureSession { [weak self] id in
            guard let self = self else { return }
            var content: [J] = []
            if !text.isEmpty { content.append(["type": "text", "text": text]) }
            for a in attachments {
                if let img = a.image { content.append(["type": "image", "mediaType": a.mediaType, "data": img.base64EncodedString(), "name": a.name]) }
                else if let r = a.receipt { content.append(["type": "file", "receiptId": r]) }
            }
            content += kept
            if !self.composer.running || cut != nil {
                self.showPending(text, content.filter { $0.str("type") != "text" }.map { var b = $0; b["block"] = b["type"]; return b }, replacing: cut)
            }
            var req: J = ["requestId": UUID().uuidString.lowercased(), "sessionId": id, "mode": "queue", "content": content,
                          "clientTimeZone": TimeZone.current.identifier]
            if let k = skill { req["skill"] = k }
            self.api?.call("session/prompt", ["request": req]) { [weak self] r in
                switch r {
                case .success(let v): if (v as? J)?.bool("queued") == true { self?.pending = nil; self?.render() }
                case .failure(let e):
                    self?.dropPending()
                    if e.isMissingKey { self?.askForKey() } else { showError(e.description, in: self?.window) }
                }
            }
            self.transcript.scrollToEnd()
        }
    }

    /// The first `/name` in the text, after a space or a line break, that is one of `skills`.
    static func firstSkill(in text: String, among skills: Set<String>) -> String? {
        guard !skills.isEmpty else { return nil }
        let re = try! NSRegularExpression(pattern: "(?:^|\\s)/([A-Za-z0-9][A-Za-z0-9._:-]*)")
        for m in re.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length)) {
            let name = (text as NSString).substring(with: m.range(at: 1)).trimmingCharacters(in: CharacterSet(charactersIn: ".,:;"))
            if skills.contains(name) { return name }
        }
        return nil
    }

    private func runCommand(_ line: String, quiet: Bool = false) {
        guard let id = current() else { return }
        api?.call("commands/execute", ["agentId": id, "line": line]) { [weak self] r in
            switch r {
            case .success(let v):
                let res = (v as? J)?.obj("result") ?? [:]
                if !quiet || res.str("kind") == "error", let t = res.str("text"), !t.isEmpty { self?.notice(id, t, error: res.str("kind") == "error") }
                self?.refreshControls()
            case .failure(let e): showError(e.description, in: self?.window)
            }
        }
    }

    private func upload(_ url: URL, _ done: @escaping (String?) -> Void) {
        guard let data = try? Data(contentsOf: url) else { done(nil); return }
        let room = roomId
        func session(_ then: @escaping (String) -> Void) { if let r = room { then(r) } else { ensureSession(then) } }
        session { [weak self] id in
            self?.api?.call("fileUploads/upload", ["agentId": id, "request": ["data": data.base64EncodedString(), "name": url.lastPathComponent]]) { r in
                switch r {
                case .success(let v): done((v as? J)?.str("receiptId"))
                case .failure(let e): showError(e.description, in: self?.window); done(nil)
                }
            }
        }
    }

    @objc func stop(_ sender: Any?) {
        if let r = roomId { api?.backend.stopRoom(r); return }
        guard let id = current() else { return }
        api?.run("session/cancel", ["request": ["sessionId": id]], in: window)
    }

    private func selectModel(provider: String, model: String, effort: String?) {
        guard let id = current() else { draftModel = (provider, model, effort); refreshControls(); return }
        var req: J = ["sessionId": id, "provider": provider, "model": model]
        if let e = effort { req["reasoningEffort"] = e }
        api?.run("session/selectModel", ["request": req], in: window) { [weak self] _ in self?.refreshControls() }
    }

    /// Pins a message as a chapter of the session, or unpins it.
    private func pinChapter(_ it: Item) {
        guard let id = current() else { return }
        let words = it.text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        let title = words.isEmpty ? "Chapter" : String(words.prefix(60))
        api?.run("session/pinChapter", ["request": ["sessionId": id, "seq": it.seq, "title": title] as J], in: window) { [weak self] v in
            guard let self = self, self.current() == id else { return }
            self.transcript.chapterSeqs = Set(((v as? J)?.objs("chapters") ?? []).compactMap { $0.int("seq") })
            self.render()
            self.right.info.refresh()
        }
    }

    private func fork(atSeq seq: Int?) {
        guard let id = current() else { return }
        var req: J = ["sessionId": id]
        if let s = seq { req["atSeq"] = s }
        api?.run("session/fork", ["request": req], in: window) { [weak self] v in
            if let nid = (v as? J)?.str("sessionId") { self?.sessions?.reload(); self?.open(nid) }
        }
    }

    // -- rendering ------------------------------------------------------------------

    private func renderSoon() {
        guard !renderScheduled else { return }
        renderScheduled = true
        // Long live text is drawn less often, and a scroll in progress comes first.
        let wait = transcript.liveScrolling ? 0.3 : min(0.25, 0.04 + Double(model?.liveLength ?? 0) / 50_000)
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            self?.renderScheduled = false
            self?.render()
        }
    }

    private var sidebarScheduled = false
    private func sidebarSoon() {
        guard !sidebarScheduled else { return }
        sidebarScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.sidebarScheduled = false
            self?.sidebar.reload()
            self?.refreshHeader()
        }
    }

    private var infoScheduled = false
    private func infoSoon() {
        guard !infoScheduled else { return }
        infoScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.infoScheduled = false
            self?.right.info.refresh()
        }
    }

    private var openedAt: CFAbsoluteTime = 0
    /// MIERU_TRACE=1 prints how long opening a session takes, for measuring.
    private func trace(_ what: String) {
        guard ProcessInfo.processInfo.environment["MIERU_TRACE"] != nil else { return }
        FileHandle.standardError.write(String(format: "[trace %.3f] %@\n", CFAbsoluteTimeGetCurrent() - openedAt, what).data(using: .utf8)!)
    }

    private func render() {
        guard let m = model else { return }
        if m.loaded { transcript.setLoading(false) }
        let t0 = CFAbsoluteTimeGetCurrent()
        defer { if m.loaded, openedAt > 0 { trace(String(format: "render %.0f ms, %d events", (CFAbsoluteTimeGetCurrent() - t0) * 1000, m.events.count)); openedAt = 0 } }
        var items = m.items()
        if openedAt > 0 && m.loaded { trace(String(format: "items %.0f ms (%d)", (CFAbsoluteTimeGetCurrent() - t0) * 1000, items.count)) }
        if let id = currentId, let extra = notices[id] { items = merge(items, extra) }
        if let p = pending, p.session == currentId {
            if items.contains(where: { $0.kind == .user && $0.time >= p.item.time - 50 }) { pending = nil }
            else {
                if let c = p.cut { items.removeAll { $0.seq >= c } }
                items.append(p.item)
            }
        }
        transcript.feedback = feedback.mapValues { $0.rating }
        if let id = currentId {
            transcript.chapterSeqs = Set(((projections?.get(id, "chapters") as? [J]) ?? []).compactMap { $0.int("seq") })
        }
        let t1 = CFAbsoluteTimeGetCurrent()
        transcript.show(items, hasMore: m.hasMore) { [weak m] in m?.loadEarlier {} }
        if openedAt > 0 && m.loaded { trace(String(format: "show %.0f ms", (CFAbsoluteTimeGetCurrent() - t1) * 1000)) }
        if !trajectory.isHidden { trajectory.show(m.events) }
        right.jobs.refresh()
        // Missing key: offer to fix it right where the failure shows.
        if let last = items.last, last.kind == .error, APIError(code: "", message: last.text).isMissingKey { renderCards() }
        refreshRunning()
    }

    /// For the window test: shows `m` as a session just opened, or redraws the one shown.
    func demoShow(_ m: SessionModel?) {
        if let m = m { model = m; transcript.clear(); transcript.layoutSubtreeIfNeeded() }
        render()
    }

    /// Scrolls to the message at `seq`.
    func jump(to seq: Int) {
        transcript.scrollTo(seq: seq)
    }

    /// Local notices (command results, errors) slotted in by sequence.
    private func merge(_ items: [Item], _ extra: [Item]) -> [Item] {
        var out = items
        for n in extra {
            // The session log already holds this failure (api-session/error repeats turn/end).
            if n.kind == .error, items.contains(where: { $0.kind == .error && $0.text == n.text && $0.seq >= n.seq - 40 }) { continue }
            let i = out.firstIndex { $0.seq > n.seq && !$0.live } ?? out.firstIndex { $0.live } ?? out.count
            out.insert(n, at: i)
        }
        return out
    }

    /// Report Bug on a failure, or Mieru > Report a Problem… with no failure.
    func reportProblem(_ item: Item?) {
        let title = item.map { $0.text.components(separatedBy: "\n")[0] } ?? "Problem reported from the menu"
        var report = Reporter.base(kind: item == nil ? "manual" : "error", title: title, message: item?.text ?? "")
        if let it = item { report["code"] = it.code }
        if let m = model, let id = currentId {
            report["session"] = ["id": id, "events": Reporter.events(m.events)] as J
        }
        let prompt = item == nil ? "Report a problem with Mieru" : "Report this error?"
        Reporter.present(report, prompt: prompt, in: window) { [weak self] id in
            guard let self = self, let id = id else { return }
            if let it = item { self.transcript.reported.insert(it.id) }
            if let sid = self.currentId { self.notice(sid, "Report sent (\(id)). Thank you, it will be looked at.", error: false) }
            else { self.render() }
        }
    }

    /// The link to the harness dropped (sleep, a restart). Events sent meanwhile never arrive,
    /// so a running turn would look stuck forever: say so in the chat, and reload once back.
    private var offline = false
    private var offlineNotice: (session: String, id: String)?
    private func connectionChanged(_ up: Bool) {
        sidebar.connection.stringValue = up ? "" : "Reconnecting to the engine…"
        if !up {
            guard !offline else { return }
            offline = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                guard let self = self, self.offline, self.offlineNotice == nil, let id = self.currentId, !self.draft else { return }
                self.notice(id, "Lost the connection to the engine. Reconnecting… The chat catches up once it is back.", error: false)
                self.offlineNotice = (id, self.notices[id]?.last?.id ?? "")
            }
            return
        }
        guard offline else { return }
        offline = false
        if let n = offlineNotice { notices[n.session]?.removeAll { $0.id == n.id }; offlineNotice = nil }
        // Read the session again: whatever happened while we were away is in the log.
        if let id = currentId, !draft { currentId = nil; open(id) }
    }

    private func notice(_ session: String, _ text: String, error: Bool) {
        let seq = (session == currentId ? model?.cursor : nil) ?? Int.max / 2
        var it = Item(id: "n\(UUID().uuidString)", kind: error ? .error : .notice, text: text, seq: seq)
        it.time = Date().timeIntervalSince1970 * 1000
        notices[session, default: []].append(it)
        if error, pending?.session == session { dropPending() }
        if session == currentId { render() }
        if error && APIError(code: "", message: text).isMissingKey && session == currentId { renderCards() }
    }

    /// The bot whose page this is: one in its conversation, or the Secretary in its room.
    private var pageBot: Bot? {
        if let r = roomId { return r == Team.secretaryId ? Team.bot(id: r) : nil }
        return draft ? nil : currentId.flatMap { Team.bot(session: $0) }
    }

    /// What stands in for the messages until there are some: who is about to be written to.
    private var emptyFor: (faces: [Face], words: [String]) = ([], [])
    private func refreshEmpty(_ bot: Bot?) {
        var faces = bot.map { [$0.look] } ?? [], words: [String] = []
        if let r = roomId.flatMap(Rooms.room) {
            if bot == nil { faces = Rooms.members(r).prefix(6).map { $0.look } }
            words = [Rooms.title(r), bot == nil ? "Write to the bots in this room. Only their answers show here; click a bot's name to see its work."
                : "Write what you need. I give it to the right bots and bring you their answers. They do not see this chat."]
        } else if let b = bot {
            words = [b.name, b.job.isEmpty ? "No job written yet. Double-click the name above to give \(b.name) one." : b.job]
        }
        guard (faces, words) != emptyFor else { return }
        emptyFor = (faces, words)
        transcript.empty.arrangedSubviews.forEach { $0.removeFromSuperview() }
        composer.text.placeholder = roomId == Team.secretaryId ? "Describe the work, or type @ to pick a bot yourself" : roomId != nil ? "Message the room, @ to pick a bot"
            : bot.map { "Message \($0.name), / commands, @ files or sessions" } ?? ComposerText.usual
        composer.text.needsDisplay = true
        guard !words.isEmpty else { return }
        let hint = makeLabel(words[1], size: 13, color: Theme.inkSoft)
        hint.alignment = .center
        hint.lineBreakMode = .byWordWrapping
        hint.maximumNumberOfLines = 4
        hint.cell?.truncatesLastVisibleLine = true
        hint.preferredMaxLayoutWidth = 340
        for v in [hstack(faces.map { FaceView($0, side: faces.count == 1 ? 64 : 44) }, spacing: 8), makeLabel(words[0], size: 18, weight: .semibold), hint] as [NSView] { transcript.empty.addArrangedSubview(v) }
    }

    private func refreshHeader() {
        let bot = pageBot
        refreshEmpty(bot)
        titleFace.isHidden = bot == nil
        if let b = bot, b.look != titleFace.face { titleFace.face = b.look }
        titleLabel.toolTip = bot == nil && roomId == nil ? "Double-click to rename" : "Double-click to edit"
        tasksButton.isHidden = bot == nil
        if let b = bot {
            let n = api?.backend.schedules.of(b.id).filter { $0.str("status") == "active" }.count ?? 0
            tasksButton.title = n == 0 ? " Tasks" : " Tasks \(n)"
            tasksButton.toolTip = "What \(b.name) does by itself: at times you choose, or when another program calls"
            tasksButton.setAccessibilityLabel(n == 0 ? "Automation tasks" : "Automation tasks, \(n) on")
            tasksButton.invalidateIntrinsicContentSize()
        }
        if let r = roomId.flatMap(Rooms.room) {
            titleLabel.stringValue = Rooms.title(r)
            window.title = Rooms.title(r)
            let names = Rooms.members(r).map { $0.name }
            subtitle.stringValue = r.id == Team.secretaryId ? "Shares out what you write among your bots" : names.isEmpty ? "No bots yet" : names.joined(separator: ", ")
            secretarySwitch.title = Rooms.secretary(r) == nil ? " Secretary off" : " Secretary on"
            secretarySwitch.toolTip = Rooms.secretary(r) == nil ? "Name who a message is for with @. Turn on to have \(Team.bot(id: Team.secretaryId)?.name ?? "the Secretary") share it out."
                : "A message that names nobody is shared out by \(Team.secretary?.name ?? ""), for one small request to a model. Turn off to always pick with @."
            secretarySwitch.invalidateIntrinsicContentSize()
            return
        }
        if draft {
            titleLabel.stringValue = "New Session"
            subtitle.stringValue = ""
            window.title = "New Session"
            refreshFooter()
            return
        }
        guard let id = currentId else { return }
        if let b = Team.bot(session: id) {
            titleLabel.stringValue = b.name
            window.title = b.name
            let folder = workspaces?.workspaces[b.workspace].map { $0.title.isEmpty ? ($0.path as NSString).lastPathComponent : $0.title }
            subtitle.stringValue = [b.job.split(separator: "\n").first.map(String.init), folder].compactMap { $0 }.joined(separator: " · ")
            refreshFooter()
            return
        }
        // Its name has not arrived yet: say so, rather than "New Session".
        let t = model?.loaded == false && projections?.get(id, "title") == nil ? "Loading…" : sessions?.title(id) ?? "Session"
        titleLabel.stringValue = t
        window.title = t
        let ws = workspaces?.workspace(of: id)
        var sub: [String] = []
        if let w = ws { sub.append(w.title.isEmpty ? (w.path as NSString).lastPathComponent : w.title) }
        if let p = presetName(currentPreset()) { sub.append(p) }
        subtitle.stringValue = sub.joined(separator: " · ")
        refreshFooter()
    }

    /// Folders not archived, in the sidebar's order.
    private var visibleWorkspaces: [WorkspaceStore.Workspace] {
        let gone = SidebarView.archivedWorkspaces
        return (workspaces?.ordered ?? []).filter { !gone.contains($0.id) }
    }

    private func refreshWorkspacePicker() {
        let list = visibleWorkspaces
        if draftWorkspace == nil || workspaces?.workspaces[draftWorkspace ?? ""] == nil { draftWorkspace = list.first?.id }
        let w = draftWorkspace.flatMap { workspaces?.workspaces[$0] }
        let name = w.map { $0.title.isEmpty ? ($0.path as NSString).lastPathComponent : $0.title } ?? "Choose a folder"
        workspacePicker.attributedTitle = plain(name + " ", size: 12, color: Theme.ink, weight: .medium)
        workspacePicker.image = symbol("folder", "Folder", size: 11)
        workspacePicker.toolTip = w?.path
        workspacePicker.setAccessibilityLabel("Folder: " + name)
    }

    @objc private func pickWorkspace() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for w in visibleWorkspaces {
            let item = ClosureMenuItem(w.title.isEmpty ? (w.path as NSString).lastPathComponent : w.title, symbol: "folder") { [weak self] in
                self?.draftWorkspace = w.id
                self?.refreshWorkspacePicker()
            }
            item.state = w.id == draftWorkspace ? .on : .off
            item.toolTip = w.path
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem("Add Folder…", symbol: "plus") { [weak self] in self?.addWorkspace(nil) })
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: workspacePicker.bounds.height + 4), in: workspacePicker)
    }

    private func refreshRunning() {
        if let r = roomId.flatMap(Rooms.room) {
            composer.running = !r.tasks.isEmpty
            let asks = roomAsks(r).isEmpty == false
            return setStatus(asks ? "A bot needs you" : r.tasks.isEmpty ? "" : "Working…", busy: !asks && !r.tasks.isEmpty)
        }
        let id = current()
        let running = id.flatMap { sessions?.sessions[$0]?.running } ?? false
        let streaming = model?.isStreaming ?? false
        composer.running = running || streaming
        let waiting = id.map { !(approvals[$0] ?? []).isEmpty } ?? false
        if waiting { setStatus("Waiting for your approval", busy: false) }
        else if running || streaming { setStatus("Working…", busy: true) }
        else if model?.loaded == false { setStatus("Loading conversation…", busy: true) }
        else if let p = pending, p.session == id, p.item.time < Date().timeIntervalSince1970 * 1000 - 400 { setStatus("Starting the engine…", busy: true) }
        else { setStatus("", busy: false) }
    }

    private func refreshUsage() {
        guard let id = current(), let p = projections else { usageText.stringValue = ""; return }
        var parts: [String] = []
        if let u = p.get(id, "tokenUsage") as? J {
            let input = (u.num("uncachedInputTokens") ?? 0) + (u.num("cacheReadTokens") ?? 0) + (u.num("cacheWriteTokens") ?? 0)
            parts.append("\(formatTokens(input + (u.num("outputTokens") ?? 0))) tokens")
            if input > 0 { parts.append("cache hit \(Int(100 * (u.num("cacheReadTokens") ?? 0) / input))%") }
        }
        if let c = p.get(id, "contextPressure") as? J, let w = c.num("contextWindow"), w > 0 {
            contextMeter.fraction = (c.num("pressureTokens") ?? c.num("projectedTokens") ?? 0) / w
            contextMeter.known = true
        } else { contextMeter.known = false }
        usageText.stringValue = parts.joined(separator: " · ")
        contextMeter.toolTipText = parts.isEmpty ? "Context window: what the model sees" : "Context window · " + parts.joined(separator: " · ")
        if contextPopover?.isShown == true { fillContext() }
    }

    @objc private func showContext() {
        if let p = contextPopover, p.isShown { p.close(); return }
        let p = NSPopover()
        p.behavior = .transient
        let vc = NSViewController()
        vc.view = contextView
        p.contentViewController = vc
        contextView.onCompact = { [weak self, weak p] in
            p?.close()
            self?.runCommand("/compact", quiet: true)
        }
        contextPopover = p
        fillContext()
        p.show(relativeTo: contextMeter.bounds, of: contextMeter, preferredEdge: .maxY)
        if let id = current() { api?.call("session/contextReport", ["sessionId": id]) }
    }

    private func fillContext() {
        guard let id = current(), let p = projections else { contextView.show(breakdown: nil, pressure: nil, usage: nil, running: false); fitContext(); return }
        contextView.show(breakdown: p.get(id, "contextBreakdown") as? J, pressure: p.get(id, "contextPressure") as? J,
                         usage: p.get(id, "tokenUsage") as? J, running: composer.running)
        fitContext()
    }
    private func fitContext() {
        contextView.layoutSubtreeIfNeeded()
        contextPopover?.contentSize = NSSize(width: 340, height: contextView.fittingSize.height)
    }

    /// The footer's folder: shows it in the Files tab.
    private func folderClicked() {
        if draft { pickWorkspace(); return }
        right.show(.files)
        if !rightShown { toggleRight(nil) }
    }

    /// Folder name and git branch on the footer line.
    private func refreshFooter() {
        let ws = draft ? draftWorkspace.flatMap { workspaces?.workspaces[$0] } : current().flatMap { workspaces?.workspace(of: $0) }
        let path = ws?.path ?? model?.header.str("cwd")
        // The same name the sidebar shows: the workspace's title, else its folder's name.
        let name = ws.flatMap { $0.title.isEmpty ? nil : $0.title } ?? path.map { ($0 as NSString).lastPathComponent } ?? "Folder"
        footerFolder.title = " " + name
        footerFolder.toolTip = path ?? "The folder this session works in"
        footerFolder.invalidateIntrinsicContentSize()
        guard let dir = path, roomId == nil else { footerBranch.isHidden = true; return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let b = gitBranch(dir)
            DispatchQueue.main.async {
                guard let self = self, self.roomId == nil else { return }
                self.footerBranch.isHidden = b == nil
                if let b = b { self.footerBranch.title = " " + b; self.footerBranch.invalidateIntrinsicContentSize() }
            }
        }
    }

    // -- composer controls ---------------------------------------------------------

    /// Approval: strict, auto or yolo.
    private func currentAccess() -> String {
        if let id = current(), let v = (projections?.get(id, "approval") as? J)?.str("currentValue") { return Access.normalize(v) ?? Access.auto }
        return draftAccess ?? defaults.approval
    }
    /// Sandbox: read-only, workspace-write or danger-full-access.
    private func currentSandbox() -> String {
        if let id = current(), let v = (projections?.get(id, "permissions") as? J)?.str("currentValue") { return Sandbox.normalize(v) ?? Sandbox.workspace }
        return draftSandbox ?? defaults.sandbox
    }
    /// New sessions' defaults, from Settings > Permissions.
    private var defaults: (approval: String, sandbox: String) = (Access.auto, Sandbox.workspace)
    private func currentPreset() -> String? {
        if let id = current() {
            if let p = projections?.get(id, "agentPreset") as? String { return p }
            if let p = (projections?.get(id, "agentPreset") as? J)?.str("id") ?? (projections?.get(id, "agentPreset") as? J)?.str("agentPreset") { return p }
            return model?.header.str("agentPreset")
        }
        return draftPreset ?? presets.first { $0.bool("isDefault") }?.str("id")
    }
    private func presetName(_ id: String?) -> String? {
        guard let id = id else { return nil }
        if let n = presets.first(where: { $0.str("id") == id })?.str("name") { return n }
        switch id {
        case "standard": return "Standard mode"
        case "ptc": return "PTC mode"
        case "minimal": return "Minimal mode"
        case "cordis": return "Creator mode"
        default: return humanize(id) + " mode"
        }
    }
    private func currentModel() -> (provider: String, model: String, effort: String?)? {
        if let id = current(), let sel = projections?.get(id, "modelSelection") as? J {
            for key in ["next", "lastUsed"] {
                if let m = sel.obj(key), let p = m.str("provider"), let mo = m.str("model") { return (p, mo, m.str("reasoningEffort")) }
            }
        }
        if !draft || draftModel != nil { if let d = draftModel, draft { return d } }
        if let d = catalog.obj("default"), let p = d.str("provider"), let m = d.str("model") { return (p, m, d.str("effort")) }
        return nil
    }

    func reloadPresets() {
        api?.call("agentPresets/list") { [weak self] r in
            guard let self = self, case .success(let v) = r, let j = v as? J else { return }
            self.presets = j.objs("presets")
            self.planByDefault = j.bool("planByDefault")
            self.refreshControls()
        }
    }

    func reloadPermissionDefaults() {
        api?.call("permissionPresets/catalog") { [weak self] r in
            guard let self = self, case .success(let v) = r, let c = v as? J else { return }
            self.defaults = (Access.normalize(c.str("defaultApproval")) ?? Access.auto, Sandbox.normalize(c.str("defaultPreset")) ?? Sandbox.workspace)
            self.refreshControls()
        }
    }

    private func fill(_ popup: NSPopUpButton, _ values: [String], _ current: String, title: (String) -> String, symbol sym: (String) -> String) {
        popup.removeAllItems()
        for v in values {
            popup.addItem(withTitle: title(v))
            popup.lastItem?.representedObject = v
            popup.lastItem?.image = symbol(sym(v), "", size: 11)
        }
        if let i = values.firstIndex(of: current) { popup.selectItem(at: i) }
    }

    private func refreshControls() {
        // Approval and sandbox
        fill(composer.access, Access.all, currentAccess(), title: Approval.title, symbol: Approval.symbol)
        fill(composer.sandbox, Sandbox.all, currentSandbox(), title: Sandbox.title, symbol: Sandbox.symbol)
        composer.access.toolTip = Approval.detail(currentAccess())
        refreshPresetChip()
        // Model
        let cur = currentModel()
        var name = cur?.model ?? "Model"
        var effort = cur?.effort
        var effortName: String?
        for g in catalog.objs("groups") where g.str("id") == cur?.provider {
            if let m = g.objs("models").first(where: { $0.str("id") == cur?.model }) {
                name = m.str("name") ?? name
                if effort == nil { effort = m.at("reasoning.defaultEffort") as? String }
                effortName = ((m.at("reasoning.efforts") as? [J]) ?? []).first { $0.str("id") == effort }?.str("name")
            }
        }
        composer.model.removeAllItems()
        composer.model.addItem(withTitle: name + ((effortName ?? effort.map { humanize($0) }).map { " · \($0)" } ?? ""))
        refreshHeader()
    }

    @objc private func pickAccess() {
        guard let v = composer.access.selectedItem?.representedObject as? String else { return }
        let names = [Access.ask: "ask", Access.auto: "auto", Access.full: "allow"]
        if current() == nil { draftAccess = v; refreshControls() } else { runCommand("/approval \(names[v] ?? "auto")", quiet: true) }
    }

    @objc private func pickSandbox() {
        guard let v = composer.sandbox.selectedItem?.representedObject as? String else { return }
        let apply = { [weak self] in
            guard let self = self else { return }
            if self.current() == nil { self.draftSandbox = v; self.refreshControls() } else { self.runCommand("/permission \(v)", quiet: true) }
        }
        if v == Sandbox.full && currentSandbox() != Sandbox.full {
            confirm("Turn off the sandbox?", "With Full Access, commands Mieru runs can change any file on this Mac, not just this folder.", button: "Use Full Access", in: window, apply)
            refreshControls()
        } else { apply() }
    }

    func pickPreset(_ v: String) {
        guard let id = current() else { draftPreset = v; refreshControls(); return }
        api?.run("agentPresets/select", ["agentId": id, "agentPreset": v], in: window) { [weak self] _ in self?.refreshControls() }
    }

    private func buildModelMenu(_ menu: NSMenu) {
        while menu.items.count > 1 { menu.removeItem(at: 1) }
        let cur = currentModel()
        let hidden = ModelMenu.hidden
        var first = true
        for g in catalog.objs("groups") {
            let provider = g.str("id") ?? ""
            // Hidden in Settings, unless it is the one in use.
            let models = g.objs("models").filter { m in
                let id = m.str("id") ?? ""
                return !hidden.contains(ModelMenu.key(provider, id)) || (cur?.provider == provider && cur?.model == id)
            }
            if models.isEmpty { continue }
            if !first { menu.addItem(.separator()) }
            first = false
            menu.addItem(ModelMenu.header(ModelMenu.providerName(g.str("name") ?? provider)))
            for m in models {
                let id = m.str("id") ?? ""
                let efforts = (m.at("reasoning.efforts") as? [J]) ?? []
                if efforts.isEmpty {
                    let item = ClosureMenuItem(m.str("name") ?? id) { [weak self] in self?.selectModel(provider: provider, model: id, effort: nil) }
                    item.state = cur?.provider == provider && cur?.model == id ? .on : .off
                    item.toolTip = m.str("description")
                    item.indentationLevel = 1
                    menu.addItem(item)
                } else {
                    let item = NSMenuItem(title: m.str("name") ?? id, action: nil, keyEquivalent: "")
                    item.state = cur?.provider == provider && cur?.model == id ? .on : .off
                    item.toolTip = m.str("description")
                    item.indentationLevel = 1
                    let sub = NSMenu()
                    let def = m.at("reasoning.defaultEffort") as? String
                    for e in efforts {
                        let eid = e.str("id") ?? ""
                        let ei = ClosureMenuItem("Thinking: " + (e.str("name") ?? eid) + (eid == def ? " (default)" : "")) { [weak self] in
                            self?.selectModel(provider: provider, model: id, effort: eid)
                        }
                        ei.toolTip = e.str("description")
                        ei.state = cur?.model == id && (cur?.effort ?? def) == eid ? .on : .off
                        sub.addItem(ei)
                    }
                    item.submenu = sub
                    menu.addItem(item)
                }
            }
        }
        for f in catalog.objs("failures") {
            let i = NSMenuItem(title: "\(ModelMenu.providerName(f.str("provider") ?? "")): unavailable", action: nil, keyEquivalent: "")
            i.isEnabled = false
            menu.addItem(i)
        }
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem("Model Settings…") { [weak self] in self?.openSettings()?.show(page: SettingsWindow.Page.providers.rawValue) })
    }

    private func buildPlusMenu(_ menu: NSMenu) {
        while menu.items.count > 1 { menu.removeItem(at: 1) }
        menu.addItem(ClosureMenuItem("Attach Files…", symbol: "paperclip") { [weak self] in self?.attachFiles(nil) })
        if roomId != nil { return }
        menu.addItem(.separator())
        let list = commands[commandScope()] ?? []
        // Read again in the background, so a skill installed a moment ago is there next time.
        loadCommands(commandScope())
        let shown = list.isEmpty ? [["name": "compact", "description": "Compact older conversation history"], ["name": "plan", "description": "Enter or leave plan mode"],
                                    ["name": "goal", "description": "Set or view the goal"], ["name": "export", "description": "Download this session log"]] as [J] : list
        for c in shown {
            let name = c.str("name") ?? ""
            let item = ClosureMenuItem("/\(name)  —  \(c.str("description") ?? "")") { [weak self] in
                guard let self = self else { return }
                if c.obj("input") != nil || name == "goal" || name == "feedback" {
                    self.composer.text.string = "/\(name) "
                    self.window.makeFirstResponder(self.composer.text)
                    self.composer.text.didChangeText()
                } else if name == "export" { self.exportSession(nil) }
                else { self.ensureSession { _ in self.runCommand("/\(name)") } }
            }
            menu.addItem(item)
        }
    }

    /// File ▸ Attach Files… (Cmd+U) and the + menu.
    @objc func attachFiles(_ sender: Any?) {
        guard api != nil else { NSSound.beep(); return }
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true
        p.canChooseDirectories = false
        p.beginSheetModal(for: window) { [weak self] r in
            guard r == .OK else { return }
            for u in p.urls { self?.composer.attach(u) }
        }
    }

    /// Commands and the session's skills, both offered after "/". Skills come from the
    /// harness's catalog for this session, read again each time, so a skill installed a
    /// moment ago shows without a restart.
    private func loadCommands(_ id: String, then: (() -> Void)? = nil) {
        guard api != nil else { return }
        var cmds: [J]?, skills: [J]?
        let group = DispatchGroup()
        group.enter()
        api?.call("commands/list", ["agentId": id]) { r in if case .success(let v) = r { cmds = v as? [J] ?? [] }; group.leave() }
        group.enter()
        api?.call("skills/list", ["request": ["sessionId": id] as J]) { r in
            if case .success(let v) = r { skills = (v as? J)?.objs("skills") ?? [] }
            group.leave()
        }
        group.notify(queue: .main) { [weak self] in
            guard let self = self else { return }
            var list = cmds ?? self.commands[id]?.filter { $0["skill"] == nil } ?? []
            let names = Set(list.compactMap { $0.str("name") })
            for s in skills ?? [] where !names.contains(s.str("name") ?? "") {
                var e = s
                e["skill"] = true
                list.append(e)
            }
            if cmds != nil || skills != nil { self.commands[id] = list }
            then?()
        }
    }

    private var commandsReadAt: [String: Date] = [:]
    private func suggest(_ token: String, _ start: Int, _ done: @escaping ([Suggestion]) -> Void) {
        suggest(token, start, refresh: true, done)
    }
    private func suggest(_ token: String, _ start: Int, refresh: Bool, _ done: @escaping ([Suggestion]) -> Void) {
        let q = String(token.dropFirst()).lowercased()
        if let r = roomId.flatMap(Rooms.room) { return done(token.hasPrefix("@") ? roomNames(r, q, start) : []) }
        if token.hasPrefix("/") {
            let id = commandScope(), list = commands[id] ?? []
            // Read again while "/" is being typed (at most every few seconds): show what is
            // known now, then the fresh list, which has any skill installed meanwhile.
            if refresh, Date().timeIntervalSince(commandsReadAt[id] ?? .distantPast) > 3 {
                commandsReadAt[id] = Date()
                loadCommands(id) { [weak self] in
                    guard let self = self, self.commandScope() == id, !(self.commands[id] ?? []).isEmpty else { return }
                    self.suggest(token, start, refresh: false, done)
                }
            }
            let all = list.isEmpty ? [["name": "compact", "description": "Compact older conversation history"], ["name": "export", "description": "Download this session log"],
                                       ["name": "feedback", "description": "Record feedback about this session"], ["name": "goal", "description": "Set or view the goal"],
                                       ["name": "permission", "description": "Switch the sandbox"], ["name": "plan", "description": "Enter or leave plan mode"]] as [J] : list
            // Inside a message only skills apply: commands run only as the whole message.
            let base = start == 0 ? all : all.filter { $0["skill"] as? Bool == true }
            // Names that start with what was typed first, then names that contain it.
            let starts = base.filter { ($0.str("name") ?? "").lowercased().hasPrefix(q) }
            let contains = q.isEmpty ? [] : base.filter { let n = ($0.str("name") ?? "").lowercased(); return !n.hasPrefix(q) && n.contains(q) }
            done((starts + contains).map {
                let skill = $0["skill"] as? Bool == true
                let detail = [skill ? "Skill ·" : nil, $0.str("description"), $0.at("input.hint") as? String].compactMap { $0 }.joined(separator: "  ")
                return Suggestion(title: "/" + ($0.str("name") ?? ""), detail: detail, insert: "/" + ($0.str("name") ?? "") + " ", replaceFrom: start)
            })
            return
        }
        guard let id = current() else { done([]); return }
        api?.call("fileReferences/list", ["agentId": id, "query": q]) { [weak self] r in
            var out: [Suggestion] = []
            if case .success(let v) = r {
                for f in (v as? [J] ?? []).prefix(8) {
                    let p = f.str("path") ?? ""
                    out.append(Suggestion(title: "@" + p + (f.str("kind") == "directory" ? "/" : ""), detail: f.str("kind") == "directory" ? "folder" : "file",
                                          insert: "@" + p + " ", replaceFrom: start))
                }
            }
            self?.api?.call("sessionReferenceResolver/candidates", ["agentId": id, "query": q]) { r in
                if case .success(let v) = r {
                    let list = (v as? [J]) ?? ((v as? J)?.objs("candidates") ?? [])
                    for c in list.prefix(4) {
                        let ref = c.str("reference") ?? c.str("text") ?? c.str("insert") ?? ("@session:" + (c.str("sessionId") ?? ""))
                        out.append(Suggestion(title: c.str("title") ?? ref, detail: "session", insert: (ref.hasPrefix("@") ? ref : "@" + ref) + " ", replaceFrom: start))
                    }
                }
                done(out)
            }
        }
    }

    // -- cards: approvals, questions, missing key --------------------------------------

    private func renderCards() {
        if let r = roomId.flatMap(Rooms.room) { return renderRoomCards(r) }
        var cards: [NSView] = []
        var asks = false
        if let id = current() {
            if let todos = todoCard(id) { cards.append(todos) }
            let listed = cards.count
            for (i, a) in (approvals[id] ?? []).enumerated() { cards.append(approvalCard(id, i, a.request)) }
            if let q = projections?.get(id, "userQuestions") as? J {
                for active in q.objs("active") where active.str("state") != "answered" { cards.append(questionCard(id, active)) }
            }
            asks = cards.count > listed
        }
        let lastError = model?.items().last { $0.kind == .error }
        let keyProblem = (lastError.map { APIError(code: "", message: $0.text).isMissingKey } ?? false)
        if keyProblem || (!keyConfigured && accountStatus != "credential-stored" && (draft || model?.events.isEmpty == true)) {
            cards.append(keyCard())
        }
        // Only a question pulls the chat down to it; the step list does not.
        transcript.setCards(cards, reveal: asks || keyProblem)
        refreshRunning()
    }

    /// The agent's step list under the latest message: ticked, spinning, or still to come.
    /// It goes once every step is done and the agent has stopped.
    private func todoCard(_ session: String) -> NSView? {
        let todos = (projections?.get(session, "todos") as? [J]) ?? []
        let done = todos.filter { $0.str("status") == "completed" }.count
        let running = sessions?.sessions[session]?.running ?? false
        guard !todos.isEmpty, running || done < todos.count else { return nil }
        var views: [NSView] = [makeLabel("\(done) of \(todos.count) steps done", size: 13, weight: .medium)]
        for t in todos {
            let status = t.str("status") ?? "pending"
            let text = (status == "in_progress" ? t.str("activeForm") : nil) ?? t.str("content") ?? t.str("title") ?? t.str("text") ?? ""
            let mark: NSView
            if status == "in_progress" && running {
                let spin = NSProgressIndicator()
                spin.style = .spinning
                spin.controlSize = .small
                spin.startAnimation(nil)
                mark = spin
            } else {
                let icon = NSImageView(image: symbol(status == "completed" ? "checkmark.circle.fill" : status == "in_progress" ? "circle" : "circle.dashed", "", size: 14))
                icon.contentTintColor = Theme.inkSoft
                mark = icon
            }
            mark.setAccessibilityLabel(status == "completed" ? "Done" : status == "in_progress" ? "In progress" : "Not started")
            mark.widthAnchor.constraint(equalToConstant: 16).isActive = true
            mark.heightAnchor.constraint(equalToConstant: 16).isActive = true
            let label = makeLabel(text, size: 13, color: status == "in_progress" ? Theme.ink : Theme.inkSoft)
            label.lineBreakMode = .byWordWrapping
            label.cell?.wraps = true
            label.maximumNumberOfLines = 0
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            views.append(hstack([mark, label], spacing: 10))
        }
        return cardFrame(views, strong: false)
    }

    private func cardFrame(_ views: [NSView], strong: Bool = true) -> NSView {
        let card = FillView(Theme.fillStrong, radius: 14, border: strong ? Theme.ink.withAlphaComponent(0.6) : Theme.hairline)
        let st = vstack([], spacing: 10)
        for v in views { addFull(v, to: st) }
        pin(st, in: card, NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14))
        return card
    }

    private func approvalCard(_ session: String, _ index: Int, _ req: J) -> NSView {
        let tool = req.str("toolName") ?? "tool"
        var views: [NSView] = [makeLabel(req.str("title") ?? (tool == "full_access" ? "Allow Full Access for this turn?" : "Allow \(humanize(tool.replacingOccurrences(of: "_", with: " ")))?"), size: 14, weight: .semibold)]
        let reason = (req.obj("displayReason")?.str("en")) ?? req.str("reason")
        if let r = reason, !r.isEmpty { views.append(selectable(plain(r, size: 12.5, color: Theme.inkSoft))) }
        if let d = req.str("detail") { views.append(CodeBlockView(String(d.prefix(Team.maxText)), language: tool == "bash" ? "bash" : "text", header: false)) }
        else if let cid = req.str("callId"), let it = (session == currentId ? model : askModels[session])?.items().first(where: { $0.kind == .tool && $0.id == "c" + cid }) {
            let detail = ToolText.body(it) ?? it.args.str("file_path") ?? it.args.str("url") ?? ToolText.title(it).detail
            if !detail.isEmpty {
                let lang = it.name == "bash" ? "bash" : it.name == "pwsh" ? "powershell" : Highlighter.language(forPath: it.args.str("file_path") ?? "")
                views.append(CodeBlockView(String(detail.prefix(4000)), language: lang, header: false))
            }
        }
        if tool == "exit_plan_mode", let plan = (projections?.get(session, "plan") as? J)?.obj("pending"), let text = plan.str("plan") ?? plan.str("text") {
            for b in Markdown.blocks(text) { if case .text(let t) = b { views.append(selectable(t)) } }
        }
        let allow = pushButton(tool == "exit_plan_mode" ? "Approve Plan" : tool == "full_access" || req.bool("turn") ? "Allow This Turn" : "Allow Once", primary: true) { [weak self] in self?.answerApproval(session, index, "allowed-once") }
        let reject = pushButton("Reject") { [weak self] in self?.answerApproval(session, index, "rejected") }
        reject.keyEquivalent = "\u{1b}"
        views.append(hstack([allow, reject, makeLabel("Return allows, Esc rejects", size: 11, color: Theme.inkSoft)], spacing: 8))
        return cardFrame(views)
    }

    private func answerApproval(_ session: String, _ index: Int, _ outcome: String) {
        guard var list = approvals[session], list.indices.contains(index) else { return }
        let a = list.remove(at: index)
        approvals[session] = list
        a.reply(outcome)
        renderCards()
        window.makeFirstResponder(composer.text)
    }

    private func questionCard(_ session: String, _ active: J) -> NSView {
        let callId = active.str("callId") ?? ""
        var views: [NSView] = []
        var collect: [() -> J] = []
        for q in active.objs("questions") {
            let qid = q.str("id") ?? ""
            if let h = q.str("header") { views.append(makeLabel(h.uppercased(), size: 10.5, weight: .semibold, color: Theme.inkSoft)) }
            views.append(selectable(plain(q.str("question") ?? "", size: 14, weight: .semibold)))
            if let d = q.str("detail") { views.append(selectable(plain(d, size: 12, color: Theme.inkSoft))) }
            let multi = q.bool("multiSelect")
            var buttons: [NSButton] = []
            for o in q.objs("options") {
                let b = multi ? NSButton(checkboxWithTitle: o.str("label") ?? "", target: nil, action: nil)
                              : NSButton(radioButtonWithTitle: o.str("label") ?? "", target: nil, action: nil)
                b.toolTip = o.str("description")
                buttons.append(b)
                var row: [NSView] = [b]
                if let d = o.str("description") { row.append(makeLabel(d, size: 11.5, color: Theme.inkSoft)) }
                views.append(hstack(row, spacing: 6))
            }
            if !multi {
                for b in buttons {
                    let t = ClosureTarget { for o in buttons where o !== b { o.state = .off } }
                    b.target = t; b.action = #selector(ClosureTarget.fire)
                    objc_setAssociatedObject(b, "t", t, .OBJC_ASSOCIATION_RETAIN)
                }
            }
            let other = NSTextField(string: "")
            other.placeholderString = "Other answer (optional)"
            views.append(other)
            collect.append {
                var a: J = ["id": qid, "selected": buttons.filter { $0.state == .on }.map { $0.title }]
                let o = other.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if !o.isEmpty { a["custom"] = o }
                return a
            }
        }
        views.append(pushButton("Submit Answer", primary: true) { [weak self] in
            self?.api?.run("userQuestions/answer", ["agentId": session, "callId": callId, "answer": ["answers": collect.map { $0() }]], in: self?.window)
        })
        return cardFrame(views)
    }

    private func keyCard() -> NSView {
        cardFrame([
            makeLabel("Connect a model", size: 14, weight: .semibold),
            selectable(plain("Add your DeepSeek API key, or sign in with Antix, so sessions can reach a model. Other providers' keys are under Settings ▸ Models & Providers.", size: 12.5, color: Theme.inkSoft)),
            hstack([pushButton("Add DeepSeek Key…", primary: true) { [weak self] in self?.askForKey() },
                    pushButton("Sign In with Antix…") { [weak self] in self?.openSettings()?.show(page: 0) }], spacing: 8),
        ], strong: false)
    }

    private func renderQueue() {
        guard let id = current(), let inbox = projections?.get(id, "inbox") as? J else {
            composer.showQueue([], edit: { _, _ in }, remove: { _ in }, steer: { _ in })
            return
        }
        var items: [J] = []
        for key in ["next-turn", "next-step"] {
            if let a = inbox[key] as? [J] { items += a } else if let o = inbox.obj(key), let a = o["items"] as? [J] { items += a }
        }
        func act(_ it: J, _ action: J) {
            guard let itemId = it.str("itemId") ?? it.str("id") else { return }
            api?.run("session/updateQueue", ["request": ["sessionId": id, "itemId": itemId, "action": action]], in: window)
        }
        composer.showQueue(items, edit: { it, text in act(it, ["kind": "edit", "content": [["type": "text", "text": text]]]) },
                           remove: { act($0, ["kind": "remove"]) }, steer: { act($0, ["kind": "steer"]) })
    }

    // -- feedback --------------------------------------------------------------------

    private func loadFeedback() {
        guard let id = current() else { return }
        api?.call("messageFeedback/list", ["request": ["sessionId": id]]) { [weak self] r in
            guard let self = self, id == self.currentId, case .success(let v) = r else { return }
            for i in (v as? J)?.objs("items") ?? [] {
                if let m = i.str("messageId"), let rating = i.str("rating") { self.feedback[m] = (rating, i["version"] ?? NSNull()) }
            }
            self.render()
        }
    }

    private func giveFeedback(_ it: Item, _ rating: String) {
        guard let id = current() else { return }
        let mid = it.messageId.replacingOccurrences(of: "!", with: "")
        let existing = feedback[mid]
        if existing?.rating == rating {
            api?.run("messageFeedback/delete", ["request": ["sessionId": id, "messageId": mid, "ifVersion": existing!.version]], in: window) { [weak self] _ in
                self?.feedback[mid] = nil; self?.render()
            }
            return
        }
        let send: (String?) -> Void = { [weak self] note in
            var req: J = ["sessionId": id, "messageId": mid, "rating": rating, "ifVersion": existing?.version ?? NSNull()]
            if let n = note, !n.isEmpty { req["note"] = n }
            self?.api?.run("messageFeedback/put", ["request": req], in: self?.window) { v in
                self?.feedback[mid] = (rating, (v as? J)?["version"] ?? (v as? J)?.obj("item")?["version"] ?? NSNull())
                self?.render()
            }
        }
        if rating == "negative" { prompt("What went wrong?", "Optional. Your note is stored with this session.", in: window) { send($0) } } else { send(nil) }
    }

    // -- menus -----------------------------------------------------------------------

    private func sessionMenu(_ id: String) -> NSMenu {
        let pinned = workspaces?.pinned.contains(id) ?? false
        let archived = workspaces?.archived.contains(id) ?? false
        return makeMenu([
            ClosureMenuItem("Open") { [weak self] in self?.open(id) },
            ClosureMenuItem("Rename…", symbol: "pencil") { [weak self] in self?.rename(id) },
            ClosureMenuItem(pinned ? "Unpin" : "Pin", symbol: pinned ? "pin.slash" : "pin") { [weak self] in
                self?.api?.run(pinned ? "workspace/unpinSession" : "workspace/pinSession", ["request": ["sessionId": id]], in: self?.window)
            },
            ClosureMenuItem("Fork", symbol: "arrow.triangle.branch") { [weak self] in
                self?.api?.run("session/fork", ["request": ["sessionId": id]], in: self?.window) { v in
                    if let nid = (v as? J)?.str("sessionId") { self?.sessions?.reload(); self?.open(nid) }
                }
            },
            ClosureMenuItem("Export Session Log…", symbol: "square.and.arrow.up") { [weak self] in self?.export(id) },
            nil,
            ClosureMenuItem(archived ? "Unarchive" : "Archive", symbol: "archivebox") { [weak self] in
                self?.api?.run(archived ? "workspace/unarchiveSession" : "workspace/archiveSession", ["request": ["sessionId": id]], in: self?.window) { _ in
                    if !archived && id == self?.currentId { self?.newSession(in: nil) }
                }
            },
            ClosureMenuItem("Copy Session ID") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(id, forType: .string) },
        ])
    }

    private func workspaceMenu(_ id: String) -> NSMenu {
        let w = workspaces?.workspaces[id]
        let order = workspaces?.ordered.map { $0.id } ?? []
        let i = order.firstIndex(of: id) ?? 0
        return makeMenu([
            ClosureMenuItem("New Session Here", symbol: "square.and.pencil") { [weak self] in self?.newSession(in: id) },
            ClosureMenuItem("Rename…", symbol: "pencil") { [weak self] in
                prompt("Rename workspace", value: w?.title ?? "", in: self?.window) { t in
                    self?.api?.run("workspace/rename", ["request": ["workspaceId": id, "title": t]], in: self?.window)
                }
            },
            ClosureMenuItem("Show in Finder", symbol: "folder") { if let p = w?.path { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)]) } },
            ClosureMenuItem("Move Up") { [weak self] in
                guard i > 0 else { return }
                self?.api?.run("workspace/insertBefore", ["request": ["workspaceId": id, "beforeWorkspaceId": order[i - 1]]], in: self?.window)
            },
            ClosureMenuItem("Move Down") { [weak self] in
                guard i + 1 < order.count else { return }
                var req: J = ["workspaceId": order[i + 1]]
                req["beforeWorkspaceId"] = id
                self?.api?.run("workspace/insertBefore", ["request": req], in: self?.window)
            },
            nil,
            ClosureMenuItem("Archive Folder", symbol: "archivebox") { [weak self] in
                self?.sidebar.archive(workspace: id, true)
                if self?.draftWorkspace == id { self?.draftWorkspace = self?.visibleWorkspaces.first?.id; self?.refreshWorkspacePicker() }
            },
            ClosureMenuItem("Remove Workspace…", symbol: "trash") { [weak self] in
                confirm("Remove “\(w?.title ?? "workspace")” from Mieru?", "The folder and its files stay on disk; only the workspace entry is removed.", button: "Remove", in: self?.window) {
                    self?.api?.run("workspace/delete", ["request": ["workspaceId": id]], in: self?.window)
                }
            },
        ])
    }

    private func buildMoreMenu(_ menu: NSMenu) {
        while menu.items.count > 1 { menu.removeItem(at: 1) }
        if let r = roomId {
            let built = roomMenu(r)
            for item in built.items { built.removeItem(item); menu.addItem(item) }
            return
        }
        guard let id = current() else {
            menu.addItem(ClosureMenuItem("Add Workspace…") { [weak self] in self?.addWorkspace(nil) })
            return
        }
        // On a bot's page what is done to the bot, with Delete last.
        let bot = pageBot
        var own = bot.map { botMenu($0.id).items } ?? Array(sessionMenu(id).items.dropFirst())
        let end = bot == nil ? [] : Array(own.suffix(2))
        own.removeLast(end.count)
        for item in own { item.menu?.removeItem(item); menu.addItem(item) }
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem("Side Chat", symbol: "bubble.left.and.bubble.right") { [weak self] in self?.openSideChat(nil) })
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem("Compact Conversation", symbol: "rectangle.compress.vertical") { [weak self] in self?.runCommand("/compact") })
        menu.addItem(ClosureMenuItem("Toggle Plan Mode", symbol: "list.bullet.rectangle") { [weak self] in self?.runCommand("/plan") })
        menu.addItem(ClosureMenuItem("Set Goal…", symbol: "target") { [weak self] in
            prompt("Set a goal", "Mieru keeps working toward it across turns.", in: self?.window) { t in self?.runCommand("/goal \(t)") }
        })
        menu.addItem(ClosureMenuItem("Session Feedback…", symbol: "bubble.left") { [weak self] in
            prompt("Feedback about this session", in: self?.window) { t in self?.runCommand("/feedback \(t)") }
        })
        for item in end { item.menu?.removeItem(item); menu.addItem(item) }
    }

    @objc func renameCurrent() { if let r = roomId { r == Team.secretaryId ? editBot(Team.bot(id: r)) : editRoom(Rooms.room(r)) } else if let b = pageBot { editBot(b) } else if let id = current() { rename(id) } }

    private func rename(_ id: String) {
        prompt("Rename session", value: sessions?.title(id) ?? "", in: window) { [weak self] t in
            self?.api?.run("session/rename", ["request": ["sessionId": id, "title": t]], in: self?.window)
        }
    }

    @objc func exportSession(_ sender: Any?) { if let id = current() { export(id) } }

    private func export(_ id: String) {
        guard let api = api else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "deepseek-session-\(id.prefix(8)).zip"
        panel.beginSheetModal(for: window) { [weak self] r in
            guard r == .OK, let url = panel.url else { return }
            self?.setStatus("Exporting…", busy: true)
            api.download("api/session.export", query: [URLQueryItem(name: "sessionId", value: id), URLQueryItem(name: "includeDescendants", value: "true")], to: url) { err in
                self?.setStatus("", busy: false)
                if let e = err { showError(e.description, in: self?.window) } else { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
        }
    }

    // -- navigation ------------------------------------------------------------------

    private func nav(_ key: String) {
        switch key {
        case "plugins": openPlugins(nil)
        case "automation": openAutomation(nil)
        case "account": openSettings()?.show(page: 0)
        default: openSettings(nil)
        }
    }

    /// Nil while the harness is not running yet: Settings reads everything from it.
    @discardableResult @objc func openSettings(_ sender: Any? = nil) -> SettingsWindow? {
        if settings == nil, let api = api {
            settings = SettingsWindow(api: api)
            settings?.onRestart = { [weak self] in self?.onRestart?() }
            settings?.onCreatePreset = { [weak self] in self?.createPresetWithAgent() }
        }
        guard let settings = settings else {
            let a = NSAlert()
            a.messageText = "Settings aren't available yet"
            a.informativeText = "Mieru is still starting its engine. Try again in a moment. If this stays, quit and reopen Mieru."
            a.beginSheetModal(for: window)
            return nil
        }
        settings.window.makeKeyAndOrderFront(nil)
        return settings
    }

    @objc func openPlugins(_ sender: Any?) {
        if plugins == nil, let api = api, let hub = hub {
            plugins = PluginsWindow(api: api, hub: hub)
            plugins?.onRestart = { [weak self] in self?.onRestart?() }
        }
        plugins?.window.makeKeyAndOrderFront(nil)
        plugins?.refresh()
    }

    /// Opens on the side the sidebar is on, at the bot whose page this is.
    @objc func openAutomation(_ sender: Any?) { showAutomation(bot: pageBot?.id) }
    private func showAutomation(bot: String?) {
        if automation == nil, let api = api, let hub = hub {
            automation = AutomationWindow(api: api, hub: hub)
            automation?.onOpenSession = { [weak self] id in self?.window.makeKeyAndOrderFront(nil); self?.open(id) }
            automation?.onOpenBot = { [weak self] id in self?.window.makeKeyAndOrderFront(nil); self?.openBot(id) }
            automation?.onHook = { [weak self] id in self?.automation.map { self?.editHook(id, in: $0.window) } }
            automation?.onNewTask = { [weak self] prompt in
                guard let self = self else { return }
                self.window.makeKeyAndOrderFront(nil)
                self.newSessionAction(nil)
                self.composer.text.string = prompt
                self.composer.text.didChangeText()
                self.composer.text.setSelectedRange(NSRange(location: (prompt as NSString).length, length: 0))
                self.window.makeFirstResponder(self.composer.text)
            }
            automation?.sessionTitle = { [weak self] id in self?.sessions?.title(id) ?? id }
        }
        automation?.window.makeKeyAndOrderFront(nil)
        automation?.show(team: bot != nil || sidebar.teamMode, bot: bot)
    }

    @objc func newSessionAction(_ sender: Any?) {
        sidebar.setTeamMode(false, tell: false)
        newSession(in: nil)
    }

    @objc func addWorkspace(_ sender: Any?) {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.prompt = "Add Workspace"
        p.message = "Choose a folder Mieru can work in."
        p.beginSheetModal(for: window) { [weak self] r in
            guard r == .OK, let url = p.url else { return }
            self?.api?.run("workspace/create", ["request": ["path": url.path]], in: self?.window) { v in
                let id = (v as? J)?.str("workspaceId") ?? (v as? J)?.obj("workspace")?.str("workspaceId")
                self?.newSession(in: id)
            }
        }
    }

    @objc func toggleRight(_ sender: Any?) { setPanels(side: sideShown, right: !rightShown, opening: .right) }
    /// Edit ▸ Find Session (⌘F): the sidebar's search box, showing the sidebar if hidden.
    @objc func findSession(_ sender: Any?) {
        if !sideShown { setPanels(side: true, right: rightShown, opening: .side) }
        sidebar.search.focus()
    }

    @objc func toggleSide(_ sender: Any?) { setPanels(side: !sideShown, right: rightShown, opening: .side) }

    private enum Opening { case side, right }

    /// Width the main column would get with these panels shown.
    private func mainWidth(side: Bool, right: Bool) -> CGFloat {
        backdrop.bounds.width - (side ? sideWidth.constant + MainWindow.edge : 4) - (right ? rightWidth.constant + MainWindow.edge + rightOn.constant : 4)
    }

    static let panelStyleChanged = Notification.Name("MieruPanelStyleChanged")
    /// The side panel as a card (glass, inset) or, by default, straight on the window with
    /// one divider line: more room, and no card inside a card.
    static var panelCards: Bool { UserDefaults.standard.string(forKey: "sidePanelStyle") == "card" }
    private var rightTop: NSLayoutConstraint!
    private var rightBottom: NSLayoutConstraint!
    private let rightRule = RuleView()

    private var sideTop: NSLayoutConstraint?
    private var sideBottom: NSLayoutConstraint?
    static var sidebarCards: Bool { UserDefaults.standard.string(forKey: "sidebarStyle") == "card" }

    private func applyPanelStyle() {
        defer { backdrop?.layoutSubtreeIfNeeded(); alignToWindowButtons() }
        // The sidebar, on its own setting.
        let left = MainWindow.sidebarCards
        sidePanel.card = left
        let m: CGFloat = left ? MainWindow.edge : 0
        sideOn.constant = m
        sideTop?.constant = m
        sideBottom?.constant = m
        // The side panel on the right.
        let cards = MainWindow.panelCards
        rightPanel.plain = !cards
        rightRule.isHidden = cards || !rightShown
        let e = MainWindow.edge
        rightOn.constant = cards ? e : 0
        rightTop.constant = cards ? e : 0
        rightBottom.constant = cards ? e : 0
    }

    /// Keeps the panels inside the window while it gets narrower: the side panel gives up
    /// width first, then the sidebar, then the side panel closes. Before, the conversation's
    /// minimum width won and pushed the side panel past the window's right edge.
    private func fitPanels() {
        guard backdrop != nil, sideWidth != nil, rightWidth != nil else { return }
        var short = MainWindow.mainMinWidth - mainWidth(side: sideShown, right: rightShown)
        guard short > 0 else { return }
        if rightShown {
            let take = min(short, max(0, rightWidth.constant - ResizeHandle.rightMin))
            rightWidth.constant -= take
            short -= take
        }
        if short > 0, sideShown {
            let take = min(short, max(0, sideWidth.constant - ResizeHandle.sideMin))
            sideWidth.constant -= take
            short -= take
        }
        if short > 0, rightShown { setPanels(side: sideShown, right: false, opening: .right) }
        else if short > 0, sideShown { setPanels(side: false, right: rightShown, opening: .side) }
    }

    func windowDidResize(_ notification: Notification) {
        fitPanels()
        alignToWindowButtons()
    }

    /// The sidebar button and title sit on the window buttons' line, one button-gap after
    /// the green button, wherever the system puts them (they move between macOS versions).
    private func alignToWindowButtons() {
        guard headerClear != nil, sidebar.logoY != nil, let back = backdrop, let zoom = window.standardWindowButton(.zoomButton),
              let mini = window.standardWindowButton(.miniaturizeButton), zoom.superview != nil else { return }
        // Full screen hides the buttons, and their frames say nothing: fixed places instead.
        if window.styleMask.contains(.fullScreen) || sidebar.fullScreen {
            headerY?.constant = 26
            sidebar.logoY.constant = 26
            return
        }
        let z = zoom.convert(zoom.bounds, to: nil), m = mini.convert(mini.bounds, to: nil)
        let gap = max(6, z.minX - m.maxX)
        let fromTop = back.bounds.height - back.convert(z, from: nil).midY
        headerClear.constant = z.maxX + gap - 4
        headerY?.constant = max(14, fromTop)
        // The logo beside the buttons, on their centre line.
        let close = window.standardWindowButton(.closeButton).map { $0.convert($0.bounds, to: nil) } ?? z
        let sideX = sidebar.convert(NSPoint.zero, to: nil).x
        // The gap after the green button is the close button's own margin from the sidebar's
        // edge, so the row of buttons and the logo sit evenly inside the flush sidebar or the card.
        let margin = min(22, max(12, close.minX - sideX))
        sidebar.logoX = max(SidebarView.inset, (z.maxX + margin - sideX).rounded())
        sidebar.logoY.constant = max(12, sidebar.bounds.height - sidebar.convert(NSPoint(x: 0, y: close.midY), from: nil).y)
    }
    private var headerY: NSLayoutConstraint?

    /// Shows or hides the side panels with a slide. The window never changes size:
    /// when opening one panel would leave the conversation too narrow, the other closes.
    private func setPanels(side: Bool, right: Bool, opening: Opening, remember: Bool = true) {
        var side = side, right = right
        if side && right && mainWidth(side: true, right: true) < MainWindow.mainMinWidth {
            if opening == .right { side = false } else { right = false }
        }
        if right, mainWidth(side: side, right: true) < MainWindow.mainMinWidth {
            rightWidth.constant = max(ResizeHandle.rightMin, rightWidth.constant - (MainWindow.mainMinWidth - mainWidth(side: side, right: true)))
        }
        if side, mainWidth(side: true, right: right) < MainWindow.mainMinWidth {
            sideWidth.constant = max(ResizeHandle.sideMin, sideWidth.constant - (MainWindow.mainMinWidth - mainWidth(side: true, right: right)))
        }
        let changes: [(panel: NSView, handle: NSView, on: NSLayoutConstraint, off: NSLayoutConstraint, show: Bool, was: Bool)] = [
            (sidePanel, sideHandle, sideOn, sideOff, side, sideShown),
            (rightPanel, rightHandle, rightOn, rightOff, right, rightShown),
        ]
        sideShown = side
        rightShown = right
        if remember {
            UserDefaults.standard.set(side, forKey: "sidePanel")
            UserDefaults.standard.set(right, forKey: "rightPanel")
            self.right.opened = right
        }
        let moving = changes.filter { $0.show != $0.was }
        guard !moving.isEmpty else { return }
        for c in moving where c.show { c.panel.isHidden = false; c.panel.alphaValue = 0 }
        for c in moving { c.handle.isHidden = true }
        if right && !MainWindow.panelCards { rightRule.isHidden = false }
        backdrop.layoutSubtreeIfNeeded()
        let reduce = Theme.minimal || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = reduce ? 0 : 0.28
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1)
            ctx.allowsImplicitAnimation = true
            for c in moving {
                (c.show ? c.off : c.on).isActive = false
                (c.show ? c.on : c.off).isActive = true
                c.panel.animator().alphaValue = c.show ? 1 : 0
            }
            backdrop.layoutSubtreeIfNeeded()
        }, completionHandler: { [weak self] in
            guard let self = self else { return }
            for c in moving {
                let shown = c.panel === self.sidePanel ? self.sideShown : self.rightShown
                c.panel.isHidden = !shown
                c.panel.alphaValue = 1
                c.handle.isHidden = !shown
            }
            self.rightRule.isHidden = MainWindow.panelCards || !self.rightShown
        })
    }

    func resizePanel(side: Bool, by dx: CGFloat) {
        let c = side ? sideWidth! : rightWidth!
        let room = mainWidth(side: sideShown, right: rightShown) - MainWindow.mainMinWidth
        let delta = side ? dx : -dx
        // A wide screen lets the right panel go past its usual most, up to 60% of the window.
        let maxW = min(side ? ResizeHandle.sideMax : max(ResizeHandle.rightMax, backdrop.bounds.width * 0.6), c.constant + max(0, room))
        c.constant = min(maxW, max(side ? ResizeHandle.sideMin : ResizeHandle.rightMin, c.constant + delta))
    }

    private func resetPanelWidth(side: Bool) {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.2
            ctx.allowsImplicitAnimation = true
            (side ? sideWidth! : rightWidth!).animator().constant = side ? 260 : 340
            backdrop.layoutSubtreeIfNeeded()
        }
        savePanelWidths()
    }

    private func savePanelWidths() {
        UserDefaults.standard.set(Double(sideWidth.constant), forKey: "sidePanelWidth")
        UserDefaults.standard.set(Double(rightWidth.constant), forKey: "rightPanelWidth")
    }

    /// A chat link: web pages go to the Browser tab when that is the preference and it can show
    /// them (LinkOpening), files go to Files; anything else is left to the system.
    func openLink(_ u: URL) -> Bool {
        if u.isFileURL { openPath(u.path); return true }
        guard LinkOpening.inMieru(u) else { return false }
        browse(u)
        return true
    }
    private func browse(_ u: URL) {
        right.show(.browser)
        right.browser.open(u.absoluteString)
    }

    @objc func newBrowserTab(_ sender: Any?) {
        right.show(.browser)
        right.browser.newTab()
    }

    @objc func showPanelTab(_ sender: NSMenuItem) {
        right.show(sender.tag)
    }

    private func switchView() {
        let traj = tabs.selectedSegment == 1
        trajectory.isHidden = !traj
        transcript.isHidden = traj
        composer.isHidden = traj || api == nil
        if traj, let m = model { trajectory.show(m.events) }
    }
    @objc func showChat(_ sender: Any?) { tabs.selectedSegment = 0; switchView() }
    @objc func showTrajectory(_ sender: Any?) { tabs.selectedSegment = 1; switchView() }

    /// The folder a session works in.
    func folder(of session: String) -> String? { workspaces?.workspace(of: session)?.path }
    func shows(_ session: String) -> Bool { current() == session }

    private func openPath(_ path: String) {
        var p = path
        let reveal = p.hasPrefix("reveal:")
        if reveal { p = String(p.dropFirst(7)) }
        let present = p.hasPrefix("present:")
        if present { p = String(p.dropFirst(8)) }
        // "thread:<id>:<path>": a comment on a whiteboard or slides.
        if p.hasPrefix("thread:"), let cut = p.dropFirst(7).firstIndex(of: ":") {
            let file = String(p[p.index(after: cut)...])
            guard FileManager.default.fileExists(atPath: file) else { return showAlert("“\((file as NSString).lastPathComponent)” is no longer there", "It was moved, renamed or deleted since the comment was made.", in: window) }
            right.openDocument(URL(fileURLWithPath: file))
            (right.document as? WebDoc)?.openThread(String(p[p.index(p.startIndex, offsetBy: 7)..<cut]))
            return
        }
        if p.hasPrefix("file://") { p = URL(string: p)?.path ?? p }
        if p.contains("://") { if let u = URL(string: p) { NSWorkspace.shared.open(u) }; return }
        let root = current().flatMap { workspaces?.workspace(of: $0)?.path } ?? model?.header.str("cwd")
        let abs = p.hasPrefix("/") ? p : ((root ?? NSHomeDirectory()) as NSString).appendingPathComponent(p)
        if reveal { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: abs)]); return }
        if present { right.openDocument(URL(fileURLWithPath: abs)); (right.document as? WebDoc)?.present(); return }
        // Pictures open over the window, as in Claude.
        if Pictures.isPicture(abs), FileManager.default.fileExists(atPath: abs) { ImageViewer.show(path: abs, in: window); return }
        // Documents, and all in the workspace: a tab of the side panel. Elsewhere, what the
        // Browser shows opens there; only other kinds go to their own app.
        let ext = (abs as NSString).pathExtension.lowercased()
        if let r = root, abs.hasPrefix(r + "/") {
            if !rightShown { toggleRight(nil) }
            right.preview(String(abs.dropFirst(r.count + 1)))
        } else if FileManager.default.fileExists(atPath: abs), Documents.isDocument(abs) { right.openDocument(URL(fileURLWithPath: abs))
        } else if FileManager.default.fileExists(atPath: abs), LocalViewer.inBrowser(abs) || ["txt", "json"].contains(ext) {
            if !rightShown { toggleRight(nil) }
            right.show(.browser)
            right.browser.openLocal(URL(fileURLWithPath: abs))
        } else { NSWorkspace.shared.open(URL(fileURLWithPath: abs)) }
    }

    /// The file a turn ended with opens in the side panel by itself (Settings ▸ General).
    /// Only files that preview there: nothing opens in another app unasked.
    static var autoPreviewOutputs: Bool {
        get { UserDefaults.standard.object(forKey: "autoPreviewOutputs") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "autoPreviewOutputs") }
    }

    /// The agent writing a Markdown note: it shows in the side panel as it arrives.
    private func showNote(_ path: String, _ text: String) {
        let root = current().flatMap { workspaces?.workspace(of: $0)?.path } ?? model?.header.str("cwd")
        let abs = path.hasPrefix("/") ? path : ((root ?? NSHomeDirectory()) as NSString).appendingPathComponent(path)
        guard MainWindow.autoPreviewOutputs, !AnteEngine.owns(abs) else { return }
        if text.isEmpty { NoteBridge.shared.finish(abs) } else { NoteBridge.shared.write(abs, text) }
        right.openNote(URL(fileURLWithPath: abs))
    }

    private func autoPreview(_ files: [J]) {
        guard MainWindow.autoPreviewOutputs, window.isKeyWindow || window.isVisible else { return }
        let root = current().flatMap { workspaces?.workspace(of: $0)?.path } ?? model?.header.str("cwd")
        let paths = files.compactMap { $0.str("path") }.map { p -> String in
            p.hasPrefix("/") ? p : ((root ?? NSHomeDirectory()) as NSString).appendingPathComponent(p)
        }.filter { FileManager.default.fileExists(atPath: $0) && !AnteEngine.owns($0) && !$0.lowercased().hasSuffix(".svg") }   // an SVG is mostly a part of something else: its card opens it
        if let deck = paths.first(where: { Creation.editable($0) }) { right.preview(deck, asked: false); return }
        let rank = ["md", "pdf", "html", "htm", "xlsx", "csv", "docx", "pptx", "png", "jpg", "jpeg", "mp4", "mov"]
        guard let pick = paths.min(by: { (rank.firstIndex(of: ($0 as NSString).pathExtension.lowercased()) ?? 99) < (rank.firstIndex(of: ($1 as NSString).pathExtension.lowercased()) ?? 99) }) else { return }
        if LocalViewer.inBrowser(pick) || Documents.isDocument(pick) || root.map({ pick.hasPrefix($0 + "/") }) == true {
            right.preview(root.map { pick.hasPrefix($0 + "/") ? String(pick.dropFirst($0.count + 1)) : pick } ?? pick, asked: false)
        }
    }

    private var sideChat: SideChat?

    /// A side chat beside this session: a fork that stays out of the sidebar.
    @objc func openSideChat(_ sender: Any?) { openSideChat(asking: nil) }

    func demoAnnotate(_ file: String) {
        // A picture opens as from the chat: over the window.
        if Pictures.isPicture(file), ProcessInfo.processInfo.environment["MIERU_DEMO_TAB"] == nil { return openPath(file) }
        if !rightShown { toggleRight(nil) }
        right.preview(file)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.right.demoAnnotate() }
    }

    func demoSelection() {
        composer.quote("The cache keeps the parsed history, so the second open reads only what was added.")
        composer.comment(DocComment(file: URL(fileURLWithPath: "/launch/talk.deck.json"), title: "Kyoto Tea Map", place: "Slide 2", quote: "Shops by district", text: "Sort the bars from high to low."))
        transcript.demoSelection()
    }

    /// With `asking`, the side chat opens with that text quoted in its box, ready for a question.
    func openSideChat(asking: String?) {
        let draft = asking.map { $0.components(separatedBy: "\n").map { "> " + $0 }.joined(separator: "\n") + "\n\n" }
        if let s = sideChat { s.focus(); if let d = draft { s.draft(d) }; return }
        guard let id = current(), let api = api else { NSSound.beep(); return }
        let chat = SideChat(api: api, parent: window, from: id, title: sessions?.title(id) ?? "Session")
        chat.onClose = { [weak self] in self?.sideChat = nil }
        chat.onOpenSession = { [weak self] nid in self?.sessions?.reload(); self?.open(nid) }
        chat.onOpenPath = { [weak self] p in self?.openPath(p) }
        sideChat = chat
        if let d = draft { chat.draft(d) }
    }

    /// Closing the window quits: documents with unsaved changes are asked about first.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !right.unsaved.isEmpty else { return true }
        NSApp.terminate(nil)
        return false
    }

    // In full screen the toolbar would sit over the content as an opaque strip, and the
    // window buttons are gone: drop the toolbar and close the gap left for the buttons.
    private var savedToolbar: NSToolbar?
    func windowWillEnterFullScreen(_ notification: Notification) {
        sidebar.fullScreen = true
        savedToolbar = window.toolbar
        window.toolbar = nil
        headerClear.isActive = false
    }
    func windowWillExitFullScreen(_ notification: Notification) {
        sidebar.fullScreen = false
        headerClear.isActive = true
    }
    func windowDidExitFullScreen(_ notification: Notification) {
        if let tb = savedToolbar { window.toolbar = tb }
        keepOnScreen()
        alignToWindowButtons()
    }
}

extension MainWindow: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === moreMenu { buildMoreMenu(menu) }
        else if menu === plusMenu { buildPlusMenu(menu) }
        else if menu === modelMenu { buildModelMenu(menu) }
    }
    func menuWillOpen(_ menu: NSMenu) {
        // Show what is known at once, then refresh it while the menu is open.
        if menu === modelMenu { modelMenuOpen = true; reloadModelCatalog() }
    }
    func menuDidClose(_ menu: NSMenu) {
        if menu === modelMenu { modelMenuOpen = false }
    }
}

extension SettingsWindow {
    func show(page: Int) {
        window.makeKeyAndOrderFront(nil)
        guard list.numberOfRows > page else { pendingPage = page; return }
        list.selectRowIndexes([page], byExtendingSelection: false)
        showPage(page)
    }
}

/// The model menu's shared bits: which models are hidden, and how its headers look.
enum ModelMenu {
    static let changed = Notification.Name("MieruModelsChanged")
    static func key(_ provider: String, _ model: String) -> String { provider + "/" + model }
    static var hidden: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: "hiddenModels") ?? []) }
        set { UserDefaults.standard.set(Array(newValue).sorted(), forKey: "hiddenModels"); NotificationCenter.default.post(name: changed, object: nil) }
    }
    /// "anthropic" reads as Anthropic.
    static func providerName(_ raw: String) -> String {
        let known = ["anthropic": "Anthropic", "openai": "OpenAI", "openrouter": "OpenRouter", "google": "Google", "gemini": "Gemini",
                     "deepseek": "DeepSeek", "xai": "xAI", "groq": "Groq", "mistral": "Mistral", "ollama": "Ollama", "azure": "Azure",
                     "deepseek-account": "DeepSeek Account", "moonshot": "Moonshot", "qwen": "Qwen", "zai": "Z.ai", "cerebras": "Cerebras"]
        if let k = known[raw.lowercased()] { return k }
        guard raw == raw.lowercased(), let f = raw.first else { return raw }
        return f.uppercased() + raw.dropFirst()
    }
    /// A section title: small, grey, never chosen.
    static func header(_ title: String) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.attributedTitle = NSAttributedString(string: title.uppercased(), attributes: [
            .font: NSFont.systemFont(ofSize: 10.5, weight: .semibold), .foregroundColor: NSColor.secondaryLabelColor, .kern: 0.4])
        i.isEnabled = false
        return i
    }
}

/// The current branch of the git repository at `dir`, read from .git/HEAD (no git process).
func gitBranch(_ dir: String) -> String? {
    var d = URL(fileURLWithPath: dir)
    let home = NSHomeDirectory()
    for _ in 0..<12 {
        // A home folder that is itself a repository says nothing about the folders in it.
        if d.path == home || d.path == "/" { return nil }
        let git = d.appendingPathComponent(".git")
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: git.path, isDirectory: &isDir) {
            var headPath = git.appendingPathComponent("HEAD").path
            if !isDir.boolValue, let s = try? String(contentsOf: git, encoding: .utf8), s.hasPrefix("gitdir:") {
                let gd = s.dropFirst(7).trimmingCharacters(in: .whitespacesAndNewlines)
                headPath = ((gd.hasPrefix("/") ? gd : d.appendingPathComponent(gd).path) as NSString).appendingPathComponent("HEAD")
            }
            guard let head = try? String(contentsOfFile: headPath, encoding: .utf8) else { return nil }
            let h = head.trimmingCharacters(in: .whitespacesAndNewlines)
            if h.hasPrefix("ref: refs/heads/") { return String(h.dropFirst(16)) }
            return String(h.prefix(7))
        }
        d.deleteLastPathComponent()
    }
    return nil
}

extension MainWindow {
    enum AfterRewind { case resend, intoBox, send(String) }

    /// Rewinds the session to before the message `it` (a reply: the message it answered),
    /// then sends it again, puts it back in the box, or sends the edited text.
    func rewind(_ it: Item, then after: AfterRewind) {
        guard let id = current() else { return }
        if composer.running { NSSound.beep(); return }
        api?.call("session/rewind", ["sessionId": id, "atSeq": it.seq]) { [weak self] r in
            guard let self = self else { return }
            switch r {
            case .failure(let e): showAlert("Can't rewind", e.message, in: self.window)
            case .success(let v):
                let content = (v as? J)?.objs("content") ?? []
                let comments = content.filter { $0.str("type") == "comment" }
                let old = content.filter { $0.str("type") == "text" }.compactMap { $0.str("text") }.joined(separator: "\n")
                // The message's own pictures, files and comments go along again.
                let kept = content.filter { $0["attachment"] != nil } + comments
                let cut = (v as? J)?.int("seq")
                switch after {
                case .resend: self.send(old, [], kept: kept, replacing: cut)
                case .send(let t): self.send(t, [], kept: kept, replacing: cut)
                case .intoBox:
                    self.composer.text.string = old
                    self.composer.text.didChangeText()
                    comments.forEach { self.composer.comment(DocComment($0)) }
                    self.window.makeFirstResponder(self.composer.text)
                }
            }
        }
    }
}

/// Session ▸ Stop only while something runs; Rename and Export only for a saved session.
extension MainWindow: NSMenuItemValidation {
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(stop(_:)): return (current() != nil || roomId != nil) && composer.running
        case #selector(renameCurrent), #selector(exportSession(_:)), #selector(openSideChat(_:)): return current() != nil
        default: return true
        }
    }
}

// -- Mieru Teammates ----------------------------------------------------------------------

extension MainWindow {
    /// The sidebar went to Mieru Teammates or back: the conversation shown goes with it.
    /// Teammates opens on the Secretary's chat.
    private func switchMode(_ team: Bool) {
        let onBot = currentId.flatMap { Team.bot(session: $0) } != nil
        if team {
            if onBot { sidebar.select(currentId); return }
            if Team.secretary != nil { return openRoom(Team.secretaryId) }
            if let b = mieruDefaults.string(forKey: "lastBot").flatMap({ Team.bot(id: $0) }) ?? Team.bots.first { openBot(b.id) }
        } else if onBot || roomId != nil {
            if let last = UserDefaults.standard.string(forKey: "lastSession"), Team.bot(session: last) == nil { open(last) } else { newSession(in: nil) }
        } else {
            sidebar.select(currentId)
        }
    }

    func openBot(_ id: String) {
        if id == Team.secretaryId { return openRoom(id) }
        guard let api = api, let b = Team.bot(id: id) else { return }
        mieruDefaults.set(id, forKey: "lastBot")
        api.backend.botHost(b) { [weak self] r in
            guard let self = self else { return }
            switch r {
            case .success(let h):
                self.sessions?.reload()
                self.open(h.id)
                self.sidebar.select(h.id)
                self.refreshHeader()
            case .failure(let e): showError(e.message, in: self.window)
            }
        }
    }

    private func editBot(_ old: Bot?, in workspace: String? = nil) {
        let folders = visibleWorkspaces.map { (id: $0.id, title: $0.title.isEmpty ? ($0.path as NSString).lastPathComponent : $0.title) }
        guard !folders.isEmpty || old?.id == Team.secretaryId else { showError("Add a folder under Mieru Desk first: a bot works in one.", in: window); return }
        let start = workspace.map { Bot(id: "", name: "", job: "", workspace: $0, color: 0, face: .random()) }
        BotForm.ask(old, folders: folders, catalog: api?.backend.modelCatalog() ?? catalog, skills: { [weak self] in self?.api?.backend.skills(for: $0) ?? [] }, in: window, typed: start) { [weak self] made in
            guard let self = self else { return }
            guard let old = old else {
                Team.bots.append(made)
                self.sidebar.reload()
                self.openBot(made.id)
                return
            }
            // A conversation stays in the folder it started in, so a new folder means a new one.
            let moved = made.workspace != old.workspace && old.id != Team.secretaryId
            Team.update(old.id) { b in
                let session = b.session
                b = made
                b.session = moved ? nil : session
            }
            if !moved, let s = Team.bot(id: old.id)?.session, let h = self.api?.backend.hosts[s] {
                if (made.provider, made.model) != (old.provider, old.model) || made.effort != old.effort, let b = self.api?.backend { h.useModel(b.model(of: made)) }
                h.reloadExtensions(added: [])     // the new name and job, from the next turn
            }
            self.sidebar.reload()
            self.refreshHeader()
            self.automation?.reload()
            if moved { self.openBot(old.id) }
        }
    }

    /// A bot's automation tasks: make one, and what can be done with each.
    private func taskMenu(_ b: Bot) -> NSMenu {
        guard let api = api else { return NSMenu() }
        let mine = api.backend.schedules.of(b.id).map { e -> NSMenuItem in
            let name = String((e.str("title") ?? "Task").prefix(50)), i = NSMenuItem(title: name, action: nil, keyEquivalent: "")
            let failed = e.obj("lastDelivery")?.str("error"), detail = TaskForm.when(e) + "  " + (failed.map { "Did not go: \($0)" } ?? TaskForm.state(e))
            let words = NSMutableAttributedString(string: name, attributes: [.font: NSFont.menuFont(ofSize: 0)])
            words.append(NSAttributedString(string: "\n" + detail, attributes: [.font: NSFont.menuFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]))
            i.attributedTitle = words
            i.image = symbol(TaskForm.icon(e), name, size: 13)
            i.submenu = makeMenu(TaskForm.actions(e, api: api, in: window).map { ClosureMenuItem($0.title, symbol: $0.symbol, $0.run) })
            return i
        }
        let new = ClosureMenuItem("New Task…", symbol: "plus") { [weak self] in
            if let w = self?.window { TaskForm.create(for: b, api: api, in: w) }
        }
        let hook = ClosureMenuItem("Webhook…", symbol: "link") { [weak self] in if let s = self { s.editHook(b.id, in: s.window) } }
        hook.state = Team.bot(id: b.id)?.hook?.on == true ? .on : .off
        return makeMenu([new, hook] + (mine.isEmpty ? [] : [nil] + mine) + [nil, ClosureMenuItem("All Automation Tasks…") { [weak self] in self?.showAutomation(bot: b.id) }])
    }
    private func editHook(_ id: String, in window: NSWindow) {
        guard let api = api, let b = Team.bot(id: id) else { return }
        let free = (b.session.flatMap { api.backend.hosts[$0]?.access } ?? api.backend.defaultAccess) == Access.full
        HookForm.ask(b, open: free && id != Team.secretaryId, in: window) { [weak self] in
            Hooks.serve(api.backend)
            self?.automation?.reload()
            if let why = Hooks.problem, Team.bot(id: id)?.hook?.on == true { showError(why, in: window) }
        }
    }
    private func taskItem(_ b: Bot) -> NSMenuItem {
        let i = NSMenuItem(title: "Automation Tasks", action: nil, keyEquivalent: "")
        i.image = symbol("clock.arrow.circlepath", "Automation Tasks", size: 13)
        i.submenu = taskMenu(b)
        return i
    }

    private func botMenu(_ id: String) -> NSMenu {
        if id == Team.secretaryId { return roomMenu(id) }
        guard let b = Team.bot(id: id) else { return NSMenu() }
        let fresh = ClosureMenuItem("New Conversation", symbol: "square.and.pencil") { [weak self] in
            self?.api?.backend.leaveRooms(id)
            Team.update(id) { $0.session = nil }
            self?.openBot(id)
        }
        fresh.toolTip = "The earlier one stays, under Mieru Desk"
        return makeMenu([
            ClosureMenuItem("Edit Bot…", symbol: "pencil") { [weak self] in self?.editBot(b) },
            taskItem(b),
            fresh,
            nil,
            ClosureMenuItem("Delete Bot…", symbol: "trash") { [weak self] in
                guard let self = self else { return }
                let a = NSAlert()
                a.messageText = "Delete \(b.name)?"
                a.informativeText = "Its conversation is kept and appears under Mieru Desk. Its automation tasks and its webhook are deleted."
                a.addButton(withTitle: "Delete")
                a.addButton(withTitle: "Cancel")
                a.beginSheetModal(for: self.window) { r in
                    guard r == .alertFirstButtonReturn else { return }
                    self.api?.backend.leaveRooms(id)
                    self.api?.backend.hosts[b.session ?? ""]?.stopTeamWork()
                    self.api?.backend.schedules.forget(bot: id)
                    Hooks.save(id, token: nil, out: nil)
                    Team.bots.removeAll { $0.id == id }
                    for r in Rooms.all where r.bots.contains(id) { Rooms.update(r.id) { $0.bots.removeAll { $0 == id } } }
                    self.sidebar.reload()
                    self.refreshHeader()
                }
            },
        ])
    }
}

// -- meeting rooms (room.swift) -------------------------------------------------------------

extension MainWindow {
    func openRoom(_ id: String) {
        guard api != nil, id != roomId, let r = Rooms.room(id) else { return }
        leaveRoom()
        model?.stop()
        model = nil
        draft = false
        currentId = nil
        applyDraftLayout()
        roomId = id
        if tabs.selectedSegment != 0 { showChat(nil) }
        if !sidebar.teamMode { sidebar.setTeamMode(true, tell: false) }
        transcript.clear()
        // Its own tabs, but no folder, terminal or jobs of a session.
        right.bind(api: nil, session: id, projections: nil)
        if rightShown { setPanels(side: sideShown, right: false, opening: .right, remember: false) }
        workspacePicker.isHidden = true
        subtitle.isHidden = false
        for v in [footerFolder, footerBranch, composer.access, composer.sandbox, contextMeter, tabs] as [NSView] { v.isHidden = true }
        secretarySwitch.isHidden = id == Team.secretaryId
        composer.inRoom = true
        transcript.onAskSide = nil
        sidebar.select(id)
        refreshHeader()
        usageText.stringValue = ""
        renderQueue()
        renderRoom()
        transcript.scrollToEnd()
        window.makeFirstResponder(composer.text)
    }

    /// Before a session or a new one is shown.
    private func leaveRoom() {
        guard roomId != nil else { return }
        roomId = nil
        roomCards = nil
        dropAskModels(keep: [])
        for v in [footerFolder, composer.access, composer.sandbox, contextMeter, tabs] as [NSView] { v.isHidden = false }
        secretarySwitch.isHidden = true
        composer.inRoom = false
        transcript.onAskSide = { [weak self] text in self?.openSideChat(asking: text) }
    }

    private func roomSoon() {
        guard roomId != nil, !roomScheduled else { return }
        roomScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.roomScheduled = false
            self?.renderRoom()
        }
    }

    private func renderRoom() {
        guard let id = roomId else { return }
        guard let r = Rooms.room(id) else {     // deleted, or the Secretary was turned off
            leaveRoom()
            return switchMode(true)
        }
        if Rooms.unread.remove(id) != nil { sidebarSoon() }
        transcript.show(Rooms.items(r) { [weak self] b in
            (self?.approvals[b.session ?? ""] ?? []).isEmpty ? self?.api?.backend.status(of: b) ?? .idle : .waiting
        }, hasMore: false, loadEarlier: nil)
        refreshHeader()
        renderCards()
    }

    private func sendToRoom(_ text: String, _ files: [ComposerView.Attachment], _ comments: [DocComment]) -> Bool {
        guard let id = roomId, let backend = api?.backend else { return false }
        var kept: [RoomFile] = []
        for a in files {
            if let r = a.receipt.flatMap(backend.upload) { kept.append(RoomFile(path: r.path, name: r.name)) }
            else if let d = a.image, let p = try? backend.keepUpload(d, a.name.replacingOccurrences(of: "/", with: "_"), "img_" + ULID.make()) { kept.append(RoomFile(path: p, name: a.name, image: true)) }
        }
        let said = (comments.map { $0.quoted } + [text] + comments.map { "File: \($0.file.path). \($0.context)" }).filter { !$0.isEmpty }.joined(separator: "\n\n")
        // One comment and nothing else: the room draws its card, and answers go into its thread.
        let card = comments.count == 1 && text.isEmpty && files.isEmpty ? jsonText(comments[0].block) : nil
        if let why = backend.post(id, text: said, files: kept, comment: card) { showError(why, in: window); return false }
        renderRoom()
        transcript.scrollToEnd()
        return true
    }

    /// The room's bots after "@", and all of them at once.
    private func roomNames(_ r: Room, _ q: String, _ start: Int) -> [Suggestion] {
        let bots = Rooms.members(r).filter { q.isEmpty || $0.name.lowercased().split(separator: " ").contains { $0.hasPrefix(q) } || $0.name.lowercased().hasPrefix(q) }
        var out = bots.map { b in
            Suggestion(title: b.name, detail: b.job.split(separator: "\n").first.map(String.init) ?? "", insert: "@\(b.name) ", replaceFrom: start, image: b.look.image(18))
        }
        if Rooms.members(r).count > 1, Rooms.everyone.hasPrefix(q) {
            out.append(Suggestion(title: Rooms.everyone, detail: "Every bot here", insert: "@\(Rooms.everyone) ", replaceFrom: start, image: symbol("person.3", "Everyone", size: 12)))
        }
        return out
    }

    // -- what bots need from the user --

    /// The bots at work here that wait for an answer, each with its approvals and questions.
    private func roomAsks(_ r: Room) -> [(bot: Bot, session: String, approvals: [J], questions: [J])] {
        var seen = Set<String>()
        return r.tasks.filter { $0.started && seen.insert($0.bot).inserted }.compactMap { t in
            guard let b = Team.bot(id: t.bot), let s = b.session else { return nil }
            let asks = (approvals[s] ?? []).map { $0.request }
            let questions = ((projections?.get(s, "userQuestions") as? J)?.objs("active") ?? []).filter { $0.str("state") != "answered" }
            return asks.isEmpty && questions.isEmpty ? nil : (b, s, asks, questions)
        }
    }

    private func renderRoomCards(_ r: Room) {
        let asks = roomAsks(r)
        dropAskModels(keep: Set(asks.filter { !$0.approvals.isEmpty }.map { $0.session }))
        for a in asks where !a.approvals.isEmpty && askModels[a.session] == nil {
            // What is to be allowed (the command, the file) is in the bot's own conversation.
            guard let api = api else { break }
            let m = SessionModel(api: api, sessionId: a.session)
            askModels[a.session] = m
            m.onChange = { [weak self, weak m] in
                guard let m = m, m.loaded else { return }
                m.onChange = nil
                self?.renderCards()
            }
            m.start()
        }
        let noKey = !keyConfigured && accountStatus != "credential-stored" && r.messages.isEmpty
        // Only when they change: an answer being typed must not be wiped by another bot's news.
        let now = asks.map { a in a.session + a.approvals.map { ($0.str("callId") ?? "") + "\(askModels[a.session]?.loaded == true)" }.joined() + a.questions.map { $0.str("callId") ?? "" }.joined() }.joined(separator: "|") + "\(noKey)"
        defer { refreshRunning() }
        guard now != roomCards else { return }
        roomCards = now
        var cards: [NSView] = []
        for a in asks {
            let who = hstack([FaceView(a.bot.look, side: 20), makeLabel("\(a.bot.name) needs your \(a.approvals.isEmpty ? "answer" : "approval")", size: 12.5, weight: .medium)], spacing: 8)
            who.alignment = .centerY
            cards.append(who)
            for (i, q) in a.approvals.enumerated() { cards.append(approvalCard(a.session, i, q)) }
            cards += a.questions.map { questionCard(a.session, $0) }
        }
        if noKey { cards.append(keyCard()) }
        transcript.setCards(cards, reveal: !asks.isEmpty)
    }

    private func dropAskModels(keep: Set<String>) {
        for (s, m) in askModels where !keep.contains(s) { m.stop(); askModels[s] = nil }
    }

    // -- making and changing rooms --

    private func editRoom(_ old: Room?) {
        guard !Team.bots.isEmpty else { showError("Make a bot first, with New Bot: a room needs someone in it.", in: window); return }
        RoomForm.ask(old, in: window) { [weak self] made in
            guard let self = self else { return }
            if let o = old {
                for b in o.bots where !made.bots.contains(b) { for t in Rooms.room(o.id)?.tasks ?? [] where t.bot == b { self.api?.backend.stopRoom(o.id, task: t.id) } }
                Rooms.update(o.id) { $0.name = made.name; $0.bots = made.bots; $0.secretary = made.secretary }
            } else { Rooms.save(made) }
            if made.secretary, Team.secretary == nil { Team.useSecretary(true) }
            self.sidebar.reload()
            old == nil ? self.openRoom(made.id) : self.renderRoom()
        }
    }

    private func roomMenu(_ id: String) -> NSMenu {
        guard let r = Rooms.room(id) else { return NSMenu() }
        let own = id == Team.secretaryId
        return makeMenu([
            own ? ClosureMenuItem("Edit Secretary…", symbol: "pencil") { [weak self] in self?.editBot(Team.bot(id: id)) }
                : ClosureMenuItem("Edit Room…", symbol: "pencil") { [weak self] in self?.editRoom(Rooms.room(id)) },
        ] + (own ? Team.bot(id: id).map { [taskItem($0)] } ?? [] : []) + [
            r.tasks.isEmpty ? nil : ClosureMenuItem("Stop Work", symbol: "stop.circle") { [weak self] in self?.api?.backend.stopRoom(id) },
            ClosureMenuItem("Clear Messages…", symbol: "eraser") { [weak self] in
                confirm("Clear the messages in \(Rooms.title(r))?", "What the bots did stays in their own conversations, and so do their files.", button: "Clear", in: self?.window) {
                    self?.api?.backend.stopRoom(id)
                    Rooms.update(id) { $0.messages = [] }
                }
            },
            own ? ClosureMenuItem("Turn Off Secretary", symbol: "power") { [weak self] in self?.useSecretary(false) }
                : ClosureMenuItem("Delete Room…", symbol: "trash") { [weak self] in
                    confirm("Delete \(r.name)?", "Its messages are deleted. The bots, their own conversations and their files stay.", button: "Delete", in: self?.window) {
                        self?.api?.backend.stopRoom(id)
                        Rooms.delete(id)
                    }
                },
        ])
    }

    /// Off: no message is shared out anywhere, and no tokens go to it.
    private func useSecretary(_ on: Bool) {
        if !on { for r in Rooms.all + [Rooms.room(Team.secretaryId)].compactMap({ $0 }) { for t in r.tasks where t.bot == Team.secretaryId { api?.backend.stopRoom(r.id, task: t.id) } } }
        Team.useSecretary(on)
        sidebar.reload()
        guard roomId == Team.secretaryId, !on else { return refreshHeader() }
        leaveRoom()
        if let b = Team.bots.first { openBot(b.id) } else if let r = Rooms.all.first { openRoom(r.id) } else { sidebar.setTeamMode(false) }
    }

    private func toggleSecretary() {
        guard let r = roomId.flatMap(Rooms.room) else { return }
        let on = Rooms.secretary(r) == nil
        if on, Team.secretary == nil { Team.useSecretary(true) }
        Rooms.update(r.id) { $0.secretary = on }
        refreshHeader()
    }
}
