// browser.swift — the right panel's Browser: web pages beside the session.
//
// Same rules as DSH's Sidebar Browser: HTTP(S) only, loopback included; a host
// without a scheme becomes HTTPS; file:, script, data and blob addresses, embedded
// credentials and the harness's own origin are refused. Each tab keeps its page
// while other tabs or sessions are shown. After a restart a tab shows its saved
// title and address and loads only when asked (Restore or Reload).

import AppKit
import PDFKit
import WebKit

/// Why an address was refused, in words for the notice line.
struct BrowserRefusal: Error, ExpressibleByStringLiteral {
    let message: String
    init(stringLiteral value: String) { message = value }
}

enum BrowserAddress {
    /// The harness origin (http://127.0.0.1:PORT); pages there are refused.
    static var appOrigin: URL?

    static func parse(_ input: String) -> Result<URL, BrowserRefusal> {
        var s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return .failure("Enter an address.") }
        // A file on this Mac: shown by LocalViewer (players, spreadsheets, Markdown, PDF…).
        // Schemes are the same in any case (HTTPS://, File://).
        if let r = s.range(of: "^[A-Za-z][A-Za-z0-9+.-]*:", options: .regularExpression) { s.replaceSubrange(r, with: s[r].lowercased()) }
        if s.hasPrefix("/") || s.hasPrefix("~") || s.hasPrefix("file://") {
            if let f = LocalViewer.parse(s) { return .success(f) }
            return .failure("There is no file at that path.")
        }
        if s.range(of: "^[A-Za-z][A-Za-z0-9+.-]*:", options: .regularExpression) == nil
            || s.range(of: "^[^/]+:[0-9]+(/|$)", options: .regularExpression) != nil {
            // This Mac and its network rarely have certificates: dev servers are plain http.
            let local = s.range(of: "^(localhost|127\\.[0-9.]+|0\\.0\\.0\\.0|\\[::1\\]|[^/:]+\\.(local|localhost|test))([:/?#]|$)", options: [.regularExpression, .caseInsensitive]) != nil
            s = (local ? "http://" : "https://") + s
        }
        guard let u = URL(string: s), let scheme = u.scheme?.lowercased() else { return .failure("That isn't a valid address.") }
        guard scheme == "http" || scheme == "https" else {
            return .failure("Only web pages (http, https) and files on this Mac open here.")
        }
        guard let host = u.host, !host.isEmpty else { return .failure("That isn't a valid address.") }
        if u.user != nil || u.password != nil { return .failure("Addresses with a user name or password are not allowed.") }
        if let app = appOrigin, app.host == u.host, (app.port ?? 80) == (u.port ?? (scheme == "https" ? 443 : 80)) {
            return .failure("Mieru Harness's own address can't be opened in the browser.")
        }
        return .success(u)
    }
}

/// Where ordinary clicks on chat links go: "sidebar" (default) or "external". With "sidebar", what
/// Mieru's browser cannot show still goes to the default browser; a mark after each link tells which.
enum LinkOpening {
    static let changed = Notification.Name("MieruLinkOpeningChanged")
    static var inSidebar: Bool {
        get { (UserDefaults.standard.string(forKey: "linkOpening") ?? "sidebar") == "sidebar" }
        set {
            UserDefaults.standard.set(newValue ? "sidebar" : "external", forKey: "linkOpening")
            NotificationCenter.default.post(name: changed, object: nil)
        }
    }

    // ponytail: known cases only; any other page that fails has a button to the default browser.
    /// Google lets nobody sign in inside another app's browser, and these are no use signed out. The App Store is an app.
    private static let signedIn = Set(["accounts", "myaccount", "docs", "drive", "mail", "calendar", "meet", "chat", "contacts", "photos", "keep", "gemini", "aistudio",
                                       "notebooklm", "colab.research", "console.cloud", "analytics", "ads"].map { $0 + ".google.com" } + ["apps.apple.com"])
    private static let downloads: Set<String> = ["dmg", "pkg", "zip", "gz", "tgz", "bz2", "xz", "7z", "rar", "iso", "exe", "msi", "deb", "rpm", "apk", "ipa", "jar", "torrent",
                                                 "doc", "docx", "xls", "xlsx", "ppt", "pptx", "epub"]
    static func needsSignIn(_ u: URL) -> Bool { u.host.map { signedIn.contains($0.lowercased()) } ?? false }

    /// Whether Mieru's browser can show it: a page, not a download, nor one that needs the browser the user is signed in with.
    static func fits(_ u: URL) -> Bool {
        guard !u.isFileURL, case .success(let p) = BrowserAddress.parse(u.absoluteString) else { return false }
        return !needsSignIn(p) && !downloads.contains(p.pathExtension.lowercased()) && !(p.query ?? "").contains("redirect_uri=")
    }
    static func inMieru(_ u: URL) -> Bool { inSidebar && fits(u) }
}

final class BrowserTab: NSObject {
    var url: URL?
    var title: String
    var web: WKWebView?
    /// The local file a viewer page shows; the address bar names it, not the page.
    var viewing: URL?
    /// A local file is being turned into a page (off the main thread).
    var preparing = false
    /// Why the last load did not show, in words; nil when it did. And its address, which the tab may not be at.
    var failure: String? { didSet { if failure == nil { failed = nil } } }
    var failed: URL?
    /// Nothing is on: the failure takes the page's place.
    var blank: Bool { failure != nil && web?.isLoading != true && (web?.backForwardList.currentItem == nil || web?.url?.scheme == "about") }
    /// What kind each address turned out to be: going back asks no server again.
    var mimes: [URL: String] = [:]
    var mime: String { web?.url.flatMap { mimes[$0] } ?? "" }
    var pdf: PDFDocument?
    var observers: [NSKeyValueObservation] = []
    init(url: URL?, title: String) { self.url = url; self.title = title }
}

final class BrowserPanel: NSView, WKNavigationDelegate, WKUIDelegate, NSTextFieldDelegate {
    /// PDF, Word, sheets and slides on this Mac open in a tab of the side panel, not here.
    var onDocument: ((URL) -> Void)?
    var workspaceRoot: (() -> String?)?
    private(set) var tabs: [BrowserTab] = []
    private(set) var current: Int = -1
    /// Its pages and the one in front, kept with the session (RightPanel).
    var onChange: (() -> Void)?
    var pages: [[String: String]] { tabs.compactMap { t in t.url.map { ["url": $0.absoluteString, "title": t.title] } } }
    /// Counted among the pages that are kept.
    var page: Int { tabs.prefix(max(current, 0)).filter { $0.url != nil }.count }
    var agentWorks: Bool { agentTab != nil }
    let strip = BrowserTabStrip()
    private let address = NSTextField()
    private let back = ActionButton("", symbol: "chevron.left", size: 12) {}
    private let forward = ActionButton("", symbol: "chevron.right", size: 12) {}
    private let reload = ActionButton("", symbol: "arrow.clockwise", size: 12) {}
    private let external = ActionButton("", symbol: "safari", size: 12) {}
    /// An HTML file's own text, in a preview tab.
    private let source = ActionButton("", symbol: "chevron.left.forwardslash.chevron.right", size: 12) {}
    var onShowSource: ((URL) -> Void)?
    private let progress = NSProgressIndicator()
    private let notice = makeLabel("", size: 11.5, color: .systemOrange)
    /// Beside the notice, and in the card a page that did not open leaves: the same address, elsewhere.
    private let elsewhere = ActionButton(BrowserPanel.outside, symbol: "arrow.up.right", size: 11.5, tint: Theme.ink) {}
    private var noticeRow = NSStackView()
    private var away: URL?
    static let outside = "Open in Default Browser"
    private let host = NSView()
    private let guide = NSStackView()
    private let lost = NSStackView()
    private let lostWhy = makeLabel("", size: 12, color: Theme.inkSoft)
    private let lostOut = pushButton(BrowserPanel.outside) {}
    /// The tab the browser agent works in (see agent.swift), and its cursor over the page.
    private weak var agentTab: BrowserTab?
    /// The page's own dialog now on screen, in its words.
    private(set) var dialog: String?
    private let overlay = AgentOverlay()

    init(pages: [[String: String]], page: Int) {
        // A size of its own: the agent may open pages before the panel is ever on screen.
        super.init(frame: NSRect(x: 0, y: 0, width: 760, height: 720))
        strip.onSelect = { [weak self] i in self?.select(i) }
        strip.onClose = { [weak self] i in self?.close(at: i) }
        strip.onNew = { [weak self] in self?.newTab() }
        let top = strip

        back.setHandler { [weak self] in self?.currentWeb?.goBack() }
        back.toolTip = "Back"
        forward.setHandler { [weak self] in self?.currentWeb?.goForward() }
        forward.toolTip = "Forward"
        reload.setHandler { [weak self] in self?.reloadOrStop() }
        reload.toolTip = "Reload"
        external.setHandler { [weak self] in self?.openExternally() }
        external.toolTip = BrowserPanel.outside
        source.setHandler { [weak self] in if let f = self?.currentTab?.viewing { self?.onShowSource?(f) } }
        source.toolTip = "Show the HTML source"
        source.isHidden = true
        address.placeholderString = "Address, or a file path (/…, ~/…)"
        address.font = .systemFont(ofSize: 12)
        address.controlSize = .small
        address.bezelStyle = .roundedBezel
        address.lineBreakMode = .byTruncatingTail
        address.cell?.isScrollable = true
        address.delegate = self
        address.target = self
        address.action = #selector(go)
        address.setAccessibilityLabel("Address")
        // Lower than anything sizing the window: a long file URL scrolls in the field, it
        // never widens the panel or the window.
        address.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        address.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        let bar = hstack([back, forward, reload, address, source, external], spacing: 4)
        bar.heightAnchor.constraint(equalToConstant: 26).isActive = true

        progress.style = .bar
        progress.isIndeterminate = false
        progress.controlSize = .small
        progress.minValue = 0
        progress.maxValue = 1
        progress.isHidden = true
        progress.translatesAutoresizingMaskIntoConstraints = false
        notice.maximumNumberOfLines = 3
        notice.lineBreakMode = .byWordWrapping
        elsewhere.setHandler { [weak self] in if let u = self?.away { NSWorkspace.shared.open(u) } }
        noticeRow = vstack([notice, elsewhere], spacing: 2)
        noticeRow.isHidden = true

        host.wantsLayer = true
        host.layer?.cornerRadius = 10
        host.layer?.masksToBounds = true
        host.translatesAutoresizingMaskIntoConstraints = false

        let globe = NSImageView(image: symbol("globe", "Browser", size: 30) ?? NSImage())
        globe.contentTintColor = .systemBlue
        let openNew = pushButton("New Tab  ⌘T") { [weak self] in self?.newTab() }
        for v in [globe, makeLabel("Browser", size: 15, weight: .semibold),
                  makeLabel("Open web pages and local dev servers beside the session.", size: 12, color: Theme.inkSoft), openNew] {
            guide.addArrangedSubview(v)
        }

        // In place of a page that did not open.
        let sign = NSImageView(image: symbol("exclamationmark.triangle", "Not opened", size: 26))
        sign.contentTintColor = .systemOrange
        lostWhy.alignment = .center
        lostWhy.maximumNumberOfLines = 6
        lostWhy.lineBreakMode = .byWordWrapping
        lostWhy.preferredMaxLayoutWidth = 320
        (lostOut as? ClosureButton)?.setHandler { [weak self] in if let u = self?.away { NSWorkspace.shared.open(u) } }
        let again = pushButton("Try Again") { [weak self] in
            guard let self = self, let t = self.currentTab, let u = t.failed ?? t.viewing ?? t.url else { return }
            self.load(u, in: t)
        }
        for v in [sign, makeLabel("This page didn't open in Mieru", size: 15, weight: .semibold), lostWhy, hstack([again, lostOut], spacing: 8)] { lost.addArrangedSubview(v) }
        for s in [guide, lost] {
            s.orientation = .vertical
            s.alignment = .centerX
            s.spacing = 10
        }
        lost.isHidden = true

        let stack = vstack([top, bar, noticeRow], spacing: 6)
        for v in [stack, progress, host, guide, lost] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        for v in [top, bar, noticeRow] { v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            progress.topAnchor.constraint(equalTo: stack.bottomAnchor, constant: 2),
            progress.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            progress.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            progress.heightAnchor.constraint(equalToConstant: 3),
            host.topAnchor.constraint(equalTo: stack.bottomAnchor, constant: 6),
            host.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            host.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            host.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            guide.centerXAnchor.constraint(equalTo: host.centerXAnchor),
            guide.centerYAnchor.constraint(equalTo: host.centerYAnchor),
            guide.widthAnchor.constraint(lessThanOrEqualTo: host.widthAnchor, constant: -24),
            lost.centerXAnchor.constraint(equalTo: host.centerXAnchor),
            lost.centerYAnchor.constraint(equalTo: host.centerYAnchor),
            lost.widthAnchor.constraint(lessThanOrEqualTo: host.widthAnchor, constant: -24),
        ])
        overlay.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(overlay)
        NSLayoutConstraint.activate([
            overlay.topAnchor.constraint(equalTo: host.topAnchor), overlay.bottomAnchor.constraint(equalTo: host.bottomAnchor),
            overlay.leadingAnchor.constraint(equalTo: host.leadingAnchor), overlay.trailingAnchor.constraint(equalTo: host.trailingAnchor),
        ])
        overlay.onStop = { [weak self] in
            BrowserAgent.shared.stoppedUntil = Date().addingTimeInterval(120)
            self?.overlay.isHidden = true
        }
        for d in pages {
            if let s = d["url"], let u = URL(string: s), !(u.isFileURL && Documents.isDocument(u.path)) { tabs.append(BrowserTab(url: u, title: d["title"] ?? u.absoluteString)) }
        }
        current = tabs.isEmpty ? -1 : min(max(page, 0), tabs.count - 1)
        refresh()
        layoutSubtreeIfNeeded()
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    private var currentTab: BrowserTab? { tabs.indices.contains(current) ? tabs[current] : nil }
    private var currentWeb: WKWebView? { currentTab?.web }

    // -- tabs -----------------------------------------------------------------------

    /// Opens a new tab, loading `url` when given; otherwise focuses the address field.
    func newTab(_ url: URL? = nil, focus: Bool = true) {
        if let u = url, handOver(u) { return }
        let tab = BrowserTab(url: nil, title: "New Tab")
        tabs.append(tab)
        select(tabs.count - 1)
        if let u = url { load(u, in: tab) } else if focus { window?.makeFirstResponder(address) }
        onChange?()
    }

    private func handOver(_ u: URL) -> Bool {
        guard u.isFileURL, Documents.isDocument(u.path), let f = onDocument else { return false }
        f(u)
        return true
    }

    /// The same file, however the path was spelled (/tmp and /private/tmp are one folder).
    private func same(_ a: URL?, _ b: URL) -> Bool {
        guard let a = a else { return false }
        guard a.isFileURL, b.isFileURL else { return a == b }
        return a.resolvingSymlinksInPath().path == b.resolvingSymlinksInPath().path
    }

    func openLocal(_ file: URL) {
        if handOver(file) { return }
        if let i = tabs.firstIndex(where: { same($0.url, file) || same($0.viewing, file) }) {
            select(i)
            let t = tabs[i]
            if t.web == nil { load(file, in: t) }
            return
        }
        if let t = currentTab, t.url == nil, t.web == nil {
            load(file, in: t)
        } else {
            let tab = BrowserTab(url: nil, title: file.lastPathComponent)
            tabs.append(tab)
            select(tabs.count - 1)
            load(file, in: tab)
        }
        onChange?()
    }

    /// Shown in the panel: never an empty strip, there is always at least a New Tab.
    func activate() {
        if tabs.isEmpty { newTab(focus: false) }
        wake()
    }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); wake() }
    override func viewDidUnhide() { super.viewDidUnhide(); wake() }
    /// A page kept from before loads once it is really looked at.
    private func wake() {
        guard window != nil, !isHiddenOrHasHiddenAncestor, let t = currentTab, t.web == nil, let u = t.viewing ?? t.url else { return }
        load(u, in: t)
    }
    /// The session is left: nothing goes on playing out of sight.
    func hush() { for t in tabs { t.web?.evaluateJavaScript("document.querySelectorAll('video,audio').forEach(m => m.pause())") } }

    /// Opens an address from a chat link or a plugin. Returns false when refused.
    @discardableResult
    func open(_ text: String) -> Bool {
        switch BrowserAddress.parse(text) {
        case .success(let u):
            // An empty tab in front is used, not left behind.
            if let t = currentTab, t.url == nil, t.web == nil, !handOver(u) { load(u, in: t) } else { newTab(u) }
            return true
        case .failure(let m): newTab(); show(notice: m.message, URL(string: text)); address.stringValue = text; return false
        }
    }

    private func select(_ i: Int) {
        current = i
        for (k, t) in tabs.enumerated() { t.web?.isHidden = k != i }
        noticeRow.isHidden = true
        if let t = currentTab, let why = t.failure { show(notice: why, t.failed) }
        refresh()
        wake()
        onChange?()
    }

    func closeCurrent() { close(at: current) }

    func close(at i: Int) {
        guard tabs.indices.contains(i) else { return }
        let tab = tabs[i]
        tab.observers = []
        tab.web?.stopLoading()
        tab.web?.removeFromSuperview()
        tabs.remove(at: i)
        if i < current || current >= tabs.count { current -= 1 }
        // Closing the last tab leaves a fresh one, as a browser window would show.
        if tabs.isEmpty { newTab(); return }
        select(max(min(current, tabs.count - 1), 0))
        onChange?()
    }

    private func webView(for tab: BrowserTab) -> WKWebView {
        if let w = tab.web { return w }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        // Full screen for videos (public from macOS 12.3 only).
        config.preferences.setValue(true, forKey: "fullScreenEnabled")
        config.mediaTypesRequiringUserActionForPlayback = []
        let w = WKWebView(frame: host.bounds, configuration: config)
        w.navigationDelegate = self
        w.uiDelegate = self
        w.allowsBackForwardNavigationGestures = true
        w.allowsMagnification = true
        w.setValue(false, forKey: "drawsBackground")
        w.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(w, positioned: .below, relativeTo: overlay)
        NSLayoutConstraint.activate([
            w.topAnchor.constraint(equalTo: host.topAnchor),
            w.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            w.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            w.bottomAnchor.constraint(equalTo: host.bottomAnchor),
        ])
        tab.web = w
        tab.observers.append(w.observe(\.estimatedProgress) { [weak self] w, _ in self?.webChanged(w) })
        tab.observers.append(w.observe(\.isLoading) { [weak self] w, _ in self?.webChanged(w) })
        tab.observers.append(w.observe(\.title) { [weak self] w, _ in self?.webChanged(w) })
        tab.observers.append(w.observe(\.url) { [weak self] w, _ in self?.webChanged(w) })
        tab.observers.append(w.observe(\.canGoBack) { [weak self] w, _ in self?.webChanged(w) })
        return w
    }

    private func load(_ u: URL, in tab: BrowserTab) {
        if handOver(u) { return refresh() }
        tab.url = u
        tab.failure = nil
        tab.pdf = nil
        if tab.title == "New Tab" || tab.title.isEmpty { tab.title = u.isFileURL ? u.lastPathComponent : (u.host ?? u.absoluteString) }
        let w = webView(for: tab)
        w.isHidden = tabs.firstIndex(of: tab) != current
        if u.isFileURL {
            tab.viewing = u
            tab.title = u.lastPathComponent
            let root = workspaceRoot?()
            // A big file takes a moment to read: not on the main thread.
            tab.preparing = true
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let r = LocalViewer.page(for: u)
                DispatchQueue.main.async {
                    guard tab.viewing == u, tab.web === w else { return }
                    tab.preparing = false
                    switch r {
                    case .success(let (page, access)): w.loadFileURL(page, allowingReadAccessTo: page == u ? BrowserPanel.reach(u, root) : access)
                    case .failure(let f): self?.fail(tab, f.message)
                    }
                    self?.refresh()
                }
            }
        } else {
            tab.viewing = nil
            w.load(URLRequest(url: u))
        }
        refresh()
        onChange?()
    }

    /// What a local page may show and link to: the session's folder when it lies there, else its own.
    static func reach(_ file: URL, _ root: String?) -> URL {
        let own = file.deletingLastPathComponent()
        guard let r = root.map({ URL(fileURLWithPath: $0, isDirectory: true).resolvingSymlinksInPath() }) else { return own }
        return file.resolvingSymlinksInPath().path.hasPrefix(r.path + "/") ? URL(fileURLWithPath: root!, isDirectory: true) : own
    }

    /// A page is on: the tab takes its address from it, wherever it came from (a link, Back, Forward).
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard let tab = tabs.first(where: { $0.web === webView }), let u = webView.url else { return }
        // WebKit puts an empty page, and no error, in place of an address whose port it blocks (6000, 10080…).
        if u.scheme == "about" { return fail(tab, "WebKit, the engine of this browser, blocks this address, most likely for its port. Use another port.") }
        // A page without a colour of its own is written for a white one; Mieru's pages sit on the glass.
        webView.setValue(!LocalViewer.isViewerPage(u), forKey: "drawsBackground")
        let file = LocalViewer.source(of: u) ?? (u.isFileURL && !LocalViewer.isViewerPage(u) ? u : nil)
        if file != nil || !u.isFileURL { tab.viewing = file; tab.url = file ?? u }
        if let f = file { tab.title = f.lastPathComponent }
        webChanged(webView)
        if tab === currentTab, tab.failure == nil, LinkOpening.needsSignIn(u) { show(notice: "This site may not let you sign in here.", u) }
    }

    private func webChanged(_ w: WKWebView) {
        guard let tab = tabs.first(where: { $0.web === w }) else { return }
        if let u = w.url, !u.isFileURL, u.scheme != "about" {
            tab.url = u
            if let t = w.title, !t.isEmpty { tab.title = t }
        } else if let v = tab.viewing, LocalViewer.html.contains(v.pathExtension.lowercased()), let t = w.title, !t.isEmpty { tab.title = t }
        if tab === currentTab { refresh() } else { refreshPicker() }
        if !w.isLoading { onChange?() }
    }

    // -- toolbar --------------------------------------------------------------------

    @objc private func go() {
        let text = address.stringValue
        guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        switch BrowserAddress.parse(text) {
        case .success(let u):
            noticeRow.isHidden = true
            if currentTab == nil { newTab(u) } else { load(u, in: currentTab!) }
        case .failure(let m):
            show(notice: m.message, URL(string: text))
        }
    }

    private func reloadOrStop() {
        guard let tab = currentTab else { return }
        if let w = tab.web, w.isLoading { w.stopLoading(); return }
        // A file is read again from disk, not only its page.
        if tab.web == nil || tab.viewing != nil, let u = tab.viewing ?? tab.url { load(u, in: tab); return }
        tab.web?.reload()
    }

    private func openExternally() {
        if let u = currentTab?.url ?? URL(string: address.stringValue) { NSWorkspace.shared.open(u) }
    }

    /// A line under the address. With the address it is about comes the way to open that outside Mieru.
    private func show(notice text: String, _ u: URL? = nil) {
        notice.stringValue = text
        lostWhy.stringValue = text
        away = u.flatMap { ["http", "https", "file"].contains($0.scheme?.lowercased() ?? "") ? $0 : nil }
        elsewhere.title = " " + (away?.isFileURL == true ? "Open with Default App" : BrowserPanel.outside)
        lostOut.title = elsewhere.title.trimmingCharacters(in: .whitespaces)
        elsewhere.isHidden = away == nil
        lostOut.isHidden = away == nil
        noticeRow.isHidden = false
    }

    private func refreshPicker() {
        strip.update(tabs.map { ($0.title, $0.preparing || $0.web?.isLoading ?? false) }, current: current)
    }

    private func refresh() {
        refreshPicker()
        let tab = currentTab
        let w = tab?.web
        // A new tab with nothing loaded shows the start card.
        guide.isHidden = tab?.url != nil
        lost.isHidden = tab?.blank != true
        if tab?.failure != nil { noticeRow.isHidden = !lost.isHidden }
        if window?.firstResponder != address.currentEditor() || tab?.web?.isLoading == true {
            address.stringValue = tab?.url?.absoluteString ?? ""
        }
        back.isEnabled = w?.canGoBack ?? false
        forward.isEnabled = w?.canGoForward ?? false
        reload.isEnabled = tab?.url != nil
        external.isEnabled = tab?.url != nil
        source.isHidden = !(tab?.viewing.map { LocalViewer.html.contains($0.pathExtension.lowercased()) } ?? false)
        let loading = w?.isLoading ?? false
        reload.image = symbol(loading ? "xmark" : "arrow.clockwise", loading ? "Stop" : "Reload", size: 12)
        reload.toolTip = loading ? "Stop" : "Reload"
        progress.isHidden = !loading
        progress.doubleValue = w?.estimatedProgress ?? 0
    }

    // -- WebKit ---------------------------------------------------------------------

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let u = action.request.url, let scheme = u.scheme?.lowercased() else { decisionHandler(.cancel); return }
        if ["about", "blob", "data"].contains(scheme), action.targetFrame?.isMainFrame == false { decisionHandler(.allow); return }
        if scheme == "about" { decisionHandler(.allow); return }
        // A file opened here: itself, and what lies in the folder it may reach (an HTML page's own links).
        if scheme == "file", let tab = tabs.first(where: { $0.web === webView }), let mine = tab.viewing ?? tab.url, mine.isFileURL {
            let near = u.resolvingSymlinksInPath().path.hasPrefix(BrowserPanel.reach(mine, workspaceRoot?()).resolvingSymlinksInPath().path + "/")
            if same(u, mine) || LocalViewer.isViewerPage(u) { decisionHandler(.allow); return }
            if near {
                // In a frame a page shows what it likes; on its own a document gets its tab.
                let own = action.targetFrame?.isMainFrame == false
                if !own, Documents.isDocument(u.path) {
                    decisionHandler(.cancel)
                    var f = URLComponents(url: u, resolvingAgainstBaseURL: false)
                    f?.fragment = nil; f?.query = nil
                    let file = f?.url ?? u
                    if FileManager.default.fileExists(atPath: file.path) { load(file, in: tab) } else { show(notice: "There is no file \(file.lastPathComponent) at that link.") }
                    return
                }
                decisionHandler(.allow); return
            }
        }
        guard scheme == "http" || scheme == "https" else {
            // mailto:, app links and the like belong to the system.
            if action.navigationType == .linkActivated { NSWorkspace.shared.open(u) }
            decisionHandler(.cancel)
            return
        }
        if action.targetFrame?.isMainFrame ?? true, case .failure(let m) = BrowserAddress.parse(u.absoluteString) {
            show(notice: m.message, u)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if response.isForMainFrame, let tab = tabs.first(where: { $0.web === webView }) {
            if let u = response.response.url { tab.mimes[u] = response.response.mimeType ?? "" }
            let status = (response.response as? HTTPURLResponse)?.statusCode ?? 200
            tab.failure = nil
            if status >= 400 { fail(tab, "The server answered with an error (HTTP \(status)).", response.response.url) }
            if !response.canShowMIMEType {
                fail(tab, response.response.url?.isFileURL == true ? "This kind of file (\(response.response.mimeType ?? "unknown")) can't be shown here."
                    : "This address is a download (\(response.response.mimeType ?? "a file")), not a page. Your default browser can download it.", response.response.url)
                decisionHandler(.cancel)
                return
            }
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        if let tab = tabs.first(where: { $0.web === webView }) { tab.failure = nil; tab.pdf = nil }
        if webView === currentWeb { noticeRow.isHidden = true; lost.isHidden = true }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed(webView, error) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(webView, error) }

    private func failed(_ w: WKWebView, _ error: Error) {
        let e = error as NSError
        // 102: frame load interrupted; 204: "Plug-in handled load", which WebKit reports for
        // media it plays itself: neither is a failure the user should see.
        if e.code == NSURLErrorCancelled || (e.domain == "WebKitErrorDomain" && (e.code == 102 || e.code == 204)) { return }
        if let tab = tabs.first(where: { $0.web === w }) { fail(tab, "Couldn't load the page: \(e.localizedDescription)", e.userInfo[NSURLErrorFailingURLErrorKey] as? URL) }
        refresh()
    }

    private func fail(_ tab: BrowserTab, _ why: String, _ u: URL? = nil) {
        tab.failure = why
        tab.failed = u ?? tab.viewing ?? tab.url
        if tab === currentTab { show(notice: why, tab.failed); refresh() }
    }

    /// Pages that open a new window (target=_blank) get a new tab.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let u = action.request.url {
            switch BrowserAddress.parse(u.absoluteString) {
            case .success(let ok): newTab(ok)
            case .failure(let m): show(notice: m.message, u)
            }
        }
        return nil
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        ask(message, frame, cancel: false) { _ in completionHandler() }
    }
    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        ask(message, frame) { completionHandler($0) }
    }
    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        let field = NSTextField(string: defaultText ?? "")
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        ask(prompt, frame, field: field) { completionHandler($0 ? field.stringValue : nil) }
    }

    /// A page's own dialog, as a sheet. While it is up the page's scripts wait, so the agent is told about it instead.
    private func ask(_ message: String, _ frame: WKFrameInfo, cancel: Bool = true, field: NSTextField? = nil, _ done: @escaping (Bool) -> Void) {
        let a = NSAlert()
        a.messageText = frame.request.url?.host ?? "Web page"
        a.informativeText = message
        a.accessoryView = field
        a.addButton(withTitle: "OK")
        if cancel { a.addButton(withTitle: "Cancel") }
        dialog = message
        let end: (NSApplication.ModalResponse) -> Void = { [weak self] r in self?.dialog = nil; done(r == .alertFirstButtonReturn) }
        if let w = window { a.beginSheetModal(for: w, completionHandler: end); a.window.initialFirstResponder = field } else { end(a.runModal()) }
    }

    /// `<input type=file>`: the user picks, in the usual panel.
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = parameters.allowsMultipleSelection
        p.canChooseDirectories = parameters.allowsDirectories
        p.canChooseFiles = true
        p.message = "Choose what to upload to \(frame.request.url?.host ?? "this page")"
        dialog = "Choose a file to upload"
        let end: (NSApplication.ModalResponse) -> Void = { [weak self] r in self?.dialog = nil; completionHandler(r == .OK ? p.urls : nil) }
        if let w = window { p.beginSheetModal(for: w, completionHandler: end) } else { end(p.runModal()) }
    }
}

// ---------------------------------------------------------------------------
// Tab strip, in the manner of Finder and Terminal tabs: equal-width pills in a
// track, the current one raised, a spinner while loading, a close button on hover,
// and a round + at the end.
// ---------------------------------------------------------------------------

// -- the browser agent's actions (agent.swift) -------------------------------------------

extension BrowserPanel {
    /// The page the agent works on: its own tab, or the one the user has open (which it never replaces).
    private func agentPage() -> BrowserTab? {
        if let t = agentTab, tabs.contains(t), t.web != nil { return t }
        if let t = currentTab, t.web != nil, t.url != nil { return t }
        return nil
    }
    func agentWeb() -> WKWebView? { agentPage()?.web }

    func agentActive() { overlay.touch() }

    /// Runs when the page has settled after an action: nothing loading for a moment (15 s at most).
    private func settled(_ then: @escaping () -> Void) {
        let start = Date()
        var quiet = 0
        func poll() {
            guard let t = agentPage(), let w = t.web, dialog == nil, Date().timeIntervalSince(start) < 15 else { return then() }
            quiet = w.isLoading || t.preparing ? 0 : quiet + 1
            if quiet >= 3 { return then() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: poll)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: poll)
    }

    func agentOpen(_ u: URL, then: @escaping () -> Void) {
        if let t = agentTab, let i = tabs.firstIndex(of: t) {
            select(i)
            load(u, in: t)
        } else {
            newTab(u)
            agentTab = tabs.last
        }
        overlay.touch()
        settled(then)
    }

    /// What the page shows, as text for the model, from character `offset` (or PDF page `page`) on; or why it can't be read.
    func agentRead(page: Int, offset: Int, _ done: @escaping (Result<String, BrowserRefusal>) -> Void) {
        guard let t = agentPage(), let w = t.web else { return done(.failure("No page is open. Use browser_open first.")) }
        if let d = dialog { return done(.success("A dialog is open on the page and waits for the user: “\(d)”. Ask them to answer it, then read again.")) }
        if t.mime == "application/pdf", t.failure == nil { return readPDF(t, from: page, done) }
        w.evaluateJavaScript(AgentScripts.snapshot(from: offset)) { r, _ in
            let text = (r as? String).flatMap(AgentScripts.describe)
            if let f = t.failure { return done(.failure(BrowserRefusal(stringLiteral: f + (f.contains("HTTP") ? "\n\n" + (text ?? "") : "")))) }
            done(text.map { .success($0) } ?? .failure("The page could not be read."))
        }
    }

    private func readPDF(_ t: BrowserTab, from page: Int, _ done: @escaping (Result<String, BrowserRefusal>) -> Void) {
        guard let u = t.viewing ?? t.url else { return done(.failure("The page could not be read.")) }
        let known = t.pdf
        DispatchQueue.global(qos: .userInitiated).async {
            let doc = known ?? (try? Data(contentsOf: u)).flatMap { PDFDocument(data: $0) }
            let text = doc.map { PDFText.read($0, name: u.lastPathComponent, from: page) }
            DispatchQueue.main.async { t.pdf = doc; done(text ?? .failure("This PDF is damaged or empty and could not be opened.")) }
        }
    }

    /// Where the agent points: an element by ref or text, or a point of the page as shown.
    struct Spot {
        var ref: Int?, text: String?, x: Double?, y: Double?
        init(_ a: J, _ prefix: String = "", textKey: String = "text") {
            ref = a.num(prefix + "ref").map { Int($0) }
            text = a.str(prefix + textKey)
            x = a.num(prefix + "x"); y = a.num(prefix + "y")
        }
        var isEmpty: Bool { ref == nil && (text ?? "").isEmpty && (x == nil || y == nil) }
    }

    /// Finds the spot, glides the cursor onto it, then runs `action` with its place in the web view.
    private func agentAt(_ spot: Spot, field: Bool = false, _ action: @escaping (WKWebView, NSPoint, J) -> Void, fail: @escaping (String) -> Void) {
        guard let w = agentWeb() else { return fail("No page is open. Use browser_open first.") }
        if let i = tabs.firstIndex(where: { $0.web === w }), i != current { select(i) }
        guard !spot.isEmpty else { return fail("Give a ref from browser_read, the element's text, or x and y.") }
        w.evaluateJavaScript(AgentScripts.locate(spot, field: field)) { [weak self] r, _ in
            guard (r as? String) == "ok" else { return fail("No such element on the page now. Read the page again (browser_read) for current refs.") }
            // Measured until it stands still: a page may be scrolling or opening a menu.
            var last = NSPoint(x: -1, y: -1), tries = 0
            func measure() {
                w.evaluateJavaScript(AgentScripts.target) { r, _ in
                    guard let self = self, let j = (r as? String).flatMap({ parseJSON($0) as? J }) else { return fail("The element went away.") }
                    let at = NSPoint(x: j.num("x") ?? 0, y: j.num("y") ?? 0)
                    tries += 1
                    if at != last, tries < 12 { last = at; DispatchQueue.main.asyncAfter(deadline: .now() + 0.04, execute: measure); return }
                    let m = w.magnification
                    let inWeb = NSPoint(x: at.x * m, y: w.isFlipped ? at.y * m : w.bounds.height - at.y * m)
                    var p = w.convert(inWeb, to: self.overlay)
                    p.x = min(max(p.x, 4), self.overlay.bounds.width - 20)
                    p.y = min(max(p.y, 4), self.overlay.bounds.height - 30)
                    self.overlay.move(to: p) { action(w, inWeb, j) }
                }
            }
            measure()
        }
    }

    /// A real mouse event at a point of the web view, so hover styles, menus, canvases and
    /// maps answer as they do to the user's own pointer. False when the page is in no window.
    @discardableResult
    private func mouse(_ w: WKWebView, _ type: NSEvent.EventType, _ p: NSPoint) -> Bool {
        guard let win = w.window, !w.isHidden,
              let e = NSEvent.mouseEvent(with: type, location: w.convert(p, to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                         windowNumber: win.windowNumber, context: nil, eventNumber: 0, clickCount: type == .mouseMoved ? 0 : 1,
                                         pressure: type == .leftMouseDown || type == .leftMouseDragged ? 1 : 0) else { return false }
        switch type {
        case .mouseMoved:
            // Newer WebKit follows the pointer in its tracking area's owner, not in the view.
            let owner = w.trackingAreas.first { $0.options.contains(.mouseMoved) }?.owner as? NSObject
            if let o = owner, o !== w, o.responds(to: #selector(NSResponder.mouseMoved(with:))) { o.perform(#selector(NSResponder.mouseMoved(with:)), with: e) }
            else { w.mouseMoved(with: e) }
        case .leftMouseDown: w.mouseDown(with: e)
        case .leftMouseDragged: w.mouseDragged(with: e)
        default: w.mouseUp(with: e)
        }
        return true
    }

    func agentClick(_ spot: Spot, done: @escaping (String?) -> Void) {
        agentAt(spot, { [weak self] w, p, j in
            guard let self = self else { return }
            // A list opens a system menu nobody could answer.
            if j.bool("list") { return done("This is a list. Choose with browser_type: its ref and the option's name as text.") }
            self.overlay.pulse()
            if j.bool("hit"), self.mouse(w, .mouseMoved, p) {
                self.mouse(w, .leftMouseDown, p)
                self.mouse(w, .leftMouseUp, p)
                self.settled { done(nil) }
            } else {
                // Something lies over it (a sticky bar): the element itself is clicked.
                w.evaluateJavaScript(AgentScripts.click) { r, _ in
                    guard (r as? String) == "ok" else { return done("The element went away before the click.") }
                    self.settled { done(nil) }
                }
            }
        }, fail: done)
    }

    func agentHover(_ spot: Spot, done: @escaping (String?) -> Void) {
        agentAt(spot, { [weak self] w, p, _ in
            self?.mouse(w, .mouseMoved, NSPoint(x: p.x - 3, y: p.y - 3))
            self?.mouse(w, .mouseMoved, p)
            // WebKit ignores the pointer in a window that isn't in front, as when the user works in another app.
            if !NSApp.isActive || w.window?.isKeyWindow != true { w.evaluateJavaScript(AgentScripts.hover, completionHandler: nil) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { done(nil) }     // menus fade in
        }, fail: done)
    }

    func agentDrag(_ from: Spot, _ to: Spot, done: @escaping (String?) -> Void) {
        agentAt(from, { [weak self] w, a, j in
            guard let self = self else { return }
            // HTML drag and drop would start a system drag that follows the user's own mouse: scripted instead.
            let html = j.bool("draggable")
            w.evaluateJavaScript("window.__mieruFrom = window.__mieruTarget; 1") { _, _ in
                if !html { self.mouse(w, .mouseMoved, a); self.mouse(w, .leftMouseDown, a) }
                self.agentAt(to, { w, b, _ in
                    if html {
                        w.evaluateJavaScript(AgentScripts.drop) { _, _ in self.settled { done(nil) } }
                        return
                    }
                    for i in 1...12 {
                        DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.016) {
                            let t = CGFloat(i) / 12
                            self.mouse(w, .leftMouseDragged, NSPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
                            if i == 12 { self.mouse(w, .leftMouseUp, b); self.settled { done(nil) } }
                        }
                    }
                }, fail: { e in if !html { self.mouse(w, .leftMouseUp, a) }; done(e) })
            }
        }, fail: done)
    }

    func agentType(_ spot: Spot, text: String, submit: Bool, done: @escaping (String?) -> Void) {
        agentAt(spot, field: true, { [weak self] w, _, _ in
            self?.overlay.pulse()
            w.evaluateJavaScript(AgentScripts.type(text, submit: submit)) { r, _ in
                switch r as? String {
                case "ok": self?.settled { done(nil) }
                case "no option": done("That list has no option named \(text).")
                default: done("The field went away before typing.")
                }
            }
        }, fail: done)
    }

    func agentScroll(_ direction: String, then: @escaping () -> Void) {
        guard let w = agentWeb() else { return then() }
        overlay.touch()
        w.evaluateJavaScript(AgentScripts.scroll(direction)) { _, _ in DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: then) }
    }

    func agentBack(then: @escaping () -> Void) {
        guard let w = agentWeb() else { return then() }
        overlay.touch()
        if w.canGoBack { w.goBack() }
        settled(then)
    }

    /// Waits until the page shows `text`, or for `seconds`; whether the text came.
    func agentWait(_ text: String?, seconds: Double, _ done: @escaping (Bool) -> Void) {
        let end = Date().addingTimeInterval(min(max(seconds, 0.2), 60))
        func poll() {
            overlay.touch()
            guard let want = text, let w = agentWeb() else {
                DispatchQueue.main.asyncAfter(deadline: .now() + max(0, end.timeIntervalSinceNow)) { done(true) }
                return
            }
            w.evaluateJavaScript("(document.body ? document.body.innerText : '').includes(\(jsonString(want)))") { r, _ in
                if r as? Bool == true { return done(true) }
                if Date() > end { return done(false) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: poll)
            }
        }
        poll()
    }

    /// The page as a picture, one pixel per page point, so its coordinates are the ones browser_click takes.
    func agentScreenshot(_ done: @escaping (String?, NSSize) -> Void) {
        guard let w = agentWeb() else { return done(nil, .zero) }
        w.takeSnapshot(with: nil) { img, _ in
            let size = w.bounds.size
            guard let img = img, let png = img.png(size) else { return done(nil, size) }
            let dir = mieruDataDir() + "/shots"
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let path = dir + "/page-\(Int(Date().timeIntervalSince1970)).png"
            done((try? png.write(to: URL(fileURLWithPath: path))) == nil ? nil : path, size)
        }
    }

    /// The open tabs as text; `pick` (from 1) makes one of them the agent's.
    func agentTabs(pick: Int?) -> String {
        if let p = pick, tabs.indices.contains(p - 1) {
            select(p - 1)
            if tabs[p - 1].web == nil, let u = tabs[p - 1].url { load(u, in: tabs[p - 1]) }
            agentTab = tabs[p - 1]
        }
        let mine = agentPage()
        return tabs.enumerated().map { i, t in "\(i + 1). \(t.title)  \(t.url?.absoluteString ?? "(empty)")\(t === mine ? "  [yours]" : "")" }.joined(separator: "\n")
    }
}

extension NSImage {
    /// A PNG of `size` pixels.
    func png(_ size: NSSize) -> Data? {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: max(1, Int(size.width)), pixelsHigh: max(1, Int(size.height)), bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        draw(in: NSRect(x: 0, y: 0, width: rep.pixelsWide, height: rep.pixelsHigh))
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }
}

/// A PDF's text by page, for the agent.
enum PDFText {
    static let limit = 7000
    static func read(_ doc: PDFDocument, name: String, from: Int) -> Result<String, BrowserRefusal> {
        if doc.isLocked { return .failure("This PDF is protected with a password. Ask the user to open it themselves; never ask for or type the password.") }
        let n = doc.pageCount
        guard n > 0 else { return .failure("This PDF has no pages.") }
        let first = min(max(from, 1), n)
        var out = "", last = first, empty = 0
        for i in first...n {
            let t = (doc.page(at: i - 1)?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if i > first, out.count + t.count > limit { break }
            if t.isEmpty { empty += 1 }
            out += "\n\n--- Page \(i) ---\n" + (t.isEmpty ? "(no text)" : String(t.prefix(limit * 2)))
            last = i
        }
        var head = "PDF: \(name), \(n) page\(n == 1 ? "" : "s"). Showing \(first == last ? "page \(first)" : "pages \(first)–\(last)")."
        if last < n { head += " Continue with browser_read page=\(last + 1)." }
        if empty == last - first + 1 { head += " These pages hold no text: they are scans or pictures. Use browser_screenshot to look at them." }
        return .success(head + out)
    }
}

final class BrowserTabStrip: NSView {
    var onSelect: ((Int) -> Void)?
    var onClose: ((Int) -> Void)?
    var onNew: (() -> Void)?
    private let track = FillView(Theme.color(Theme.rgb(0x14181F, 0.06), Theme.rgb(0x000000, 0.28)), radius: 16)
    private let row = NSStackView()
    private let plus = NSButton()

    override init(frame: NSRect) {
        super.init(frame: frame)
        row.orientation = .horizontal
        row.distribution = .fillEqually
        row.spacing = 4
        plus.bezelStyle = .regularSquare
        plus.isBordered = false
        plus.image = symbol("plus", "New tab", size: 12, weight: .semibold)
        plus.contentTintColor = Theme.ink
        plus.wantsLayer = true
        plus.layer?.cornerRadius = 13
        plus.layer?.backgroundColor = Theme.fillStrong.cgColor
        plus.target = self
        plus.action = #selector(newTab)
        plus.toolTip = "New browser tab (⌘T)"
        plus.setAccessibilityLabel("New tab")
        for v in [track, row, plus] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 32),
            track.leadingAnchor.constraint(equalTo: leadingAnchor),
            track.topAnchor.constraint(equalTo: topAnchor),
            track.bottomAnchor.constraint(equalTo: bottomAnchor),
            track.trailingAnchor.constraint(equalTo: plus.leadingAnchor, constant: -6),
            row.leadingAnchor.constraint(equalTo: track.leadingAnchor, constant: 3),
            row.trailingAnchor.constraint(equalTo: track.trailingAnchor, constant: -3),
            row.topAnchor.constraint(equalTo: track.topAnchor, constant: 3),
            row.bottomAnchor.constraint(equalTo: track.bottomAnchor, constant: -3),
            plus.trailingAnchor.constraint(equalTo: trailingAnchor),
            plus.centerYAnchor.constraint(equalTo: centerYAnchor),
            plus.widthAnchor.constraint(equalToConstant: 26),
            plus.heightAnchor.constraint(equalToConstant: 26),
        ])
        setAccessibilityRole(.tabGroup)
        setAccessibilityLabel("Browser tabs")
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.drawing { self.plus.layer?.backgroundColor = Theme.fillStrong.cgColor }
    }

    @objc private func newTab() { onNew?() }

    func update(_ tabs: [(title: String, loading: Bool)], current: Int) {
        let views = row.arrangedSubviews.compactMap { $0 as? BrowserTabPill }
        for (i, t) in tabs.enumerated() {
            let pill: BrowserTabPill
            if i < views.count { pill = views[i] } else {
                pill = BrowserTabPill()
                row.addArrangedSubview(pill)
            }
            pill.index = i
            pill.onSelect = { [weak self] k in self?.onSelect?(k) }
            pill.onClose = { [weak self] k in self?.onClose?(k) }
            pill.set(title: t.title, loading: t.loading, active: i == current)
        }
        for v in views.dropFirst(tabs.count) { row.removeArrangedSubview(v); v.removeFromSuperview() }
        track.isHidden = tabs.isEmpty
    }
}

final class BrowserTabPill: NSView {
    var index = 0
    var onSelect: ((Int) -> Void)?
    var onClose: ((Int) -> Void)?
    private let label = makeLabel("", size: 11.5, color: Theme.inkSoft)
    private let close = NSButton()
    private let spinner = NSProgressIndicator()
    private var active = false
    private var hover = false { didSet { restyle() } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 13
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        label.alignment = .center
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(200), for: .horizontal)
        close.isBordered = false
        close.image = symbol("xmark", "Close tab", size: 9, weight: .bold)
        close.contentTintColor = Theme.inkSoft
        close.target = self
        close.action = #selector(closeTab)
        close.toolTip = "Close tab"
        close.isHidden = true
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        for v in [label, close, spinner] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            close.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            close.centerYAnchor.constraint(equalTo: centerYAnchor),
            close.widthAnchor.constraint(equalToConstant: 16),
            close.heightAnchor.constraint(equalToConstant: 16),
            spinner.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            spinner.centerYAnchor.constraint(equalTo: centerYAnchor),
            spinner.widthAnchor.constraint(equalToConstant: 14),
            spinner.heightAnchor.constraint(equalToConstant: 14),
            label.leadingAnchor.constraint(equalTo: close.trailingAnchor, constant: 2),
            label.trailingAnchor.constraint(equalTo: spinner.leadingAnchor, constant: -2),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            widthAnchor.constraint(greaterThanOrEqualToConstant: 54),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    func set(title: String, loading: Bool, active: Bool) {
        label.stringValue = title
        toolTip = title
        setAccessibilityLabel(title)
        setAccessibilityValue(active)
        self.active = active
        if loading { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        restyle()
    }

    private func restyle() {
        effectiveAppearance.drawing {
            self.layer?.backgroundColor = (self.active ? Theme.fillStrong : self.hover ? Theme.fill : NSColor.clear).cgColor
            self.layer?.borderColor = (self.active ? Theme.hairline : NSColor.clear).cgColor
        }
        label.textColor = active ? Theme.ink : Theme.inkSoft
        label.font = .systemFont(ofSize: 11.5, weight: active ? .semibold : .regular)
        close.isHidden = !hover
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); restyle() }
    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hover = true }
    override func mouseExited(with event: NSEvent) { hover = false }
    override func mouseDown(with event: NSEvent) { onSelect?(index) }
    override func otherMouseUp(with event: NSEvent) { if event.buttonNumber == 2 { onClose?(index) } }
    override func accessibilityPerformPress() -> Bool { onSelect?(index); return true }
    @objc private func closeTab() { onClose?(index) }
}

extension NSAppearance {
    /// Runs `body` with this appearance current, for colours that resolve by appearance
    /// (performAsCurrentDrawingAppearance where there is one, macOS 11; the older way on 10.15).
    func drawing(_ body: () -> Void) {
        if #available(macOS 11.0, *) { performAsCurrentDrawingAppearance(body); return }
        let saved = NSAppearance.current
        NSAppearance.current = self
        body()
        NSAppearance.current = saved
    }
}
