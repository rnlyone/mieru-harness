// Secondary windows: Settings (every DSH settings namespace, keys, account, models),
// Plugins (bundles, plugins, install), and Automation Tasks (schedules).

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
// Settings
// ---------------------------------------------------------------------------

final class SettingsWindow: PagedWindow {
    private weak var api: DSHAPI?
    private var namespaces: [J] = []
    /// Every namespace, empty ones too: the provider writes need `llm-pi-ai` even unset.
    private var allNamespaces: [J] = []
    private var account: J = [:]
    private var accountStream: RemoteStream?
    /// The everyday pages. Every other harness setting lives under Advanced.
    enum Page: Int { case account, providers, permissions, general, advanced }
    private let fixed = ["Account", "Models & Providers", "Permissions", "General", "Advanced"]
    /// The section Advanced shows, by namespace name.
    private var advancedNs: String?
    private var addSheet: AddProviderSheet?
    /// A page asked for before the list had loaded.
    var pendingPage: Int?
    var onRestart: (() -> Void)?

    init(api: DSHAPI) {
        self.api = api
        super.init(title: "Settings", size: NSSize(width: 860, height: 600))
        accountStream = api.stream("account/watch") { [weak self] v in
            self?.account = v as? J ?? [:]
            if self?.list.selectedRow == 0 { self?.showPage(0) }
        }
        reload()
    }

    func close() { accountStream?.cancel() }

    func reload(keep: Int? = nil) {
        api?.call("settings/describe") { [weak self] r in
            guard let self = self, case .success(let v) = r, let j = v as? J else { return }
            self.allNamespaces = j.objs("namespaces")
            self.namespaces = self.allNamespaces.filter { !self.isEmpty($0) }
                .sorted { humanize($0.str("ns") ?? "") < humanize($1.str("ns") ?? "") }
            self.titles = self.fixed
            self.list.reloadData()
            let row = keep ?? self.pendingPage ?? max(0, self.list.selectedRow)
            self.pendingPage = nil
            self.list.selectRowIndexes([row], byExtendingSelection: false)
            self.showPage(row)
        }
    }

    private func isEmpty(_ ns: J) -> Bool {
        let refs = ns.at("schema.refs") as? J ?? [:]
        let root = refs["\(ns.at("schema.uid") as? Int ?? -1)"] as? J
        return root?.str("type") == "object" && (root?.obj("dict") ?? [:]).isEmpty
    }

    override func showPage(_ i: Int) {
        switch Page(rawValue: i) {
        case .account: accountPage()
        case .providers: providersPage()
        case .permissions: permissionsPage()
        case .general: generalPage()
        case .advanced: advancedPage()
        case nil: break
        }
    }

    // -- account ------------------------------------------------------------------

    private func clientMeta() -> J {
        ["version": kAppVersion, "locale": Locale.preferredLanguages.first ?? "en", "timezoneOffsetSeconds": TimeZone.current.secondsFromGMT()]
    }

    private func accountPage() {
        let status = account.str("status") ?? "signed-out"
        let attempt = account.obj("attempt")
        var views: [NSView] = [heading("DeepSeek Account", "Sign in to use DeepSeek with your platform account instead of an API key.")]
        var body: [NSView] = []
        if status == "credential-stored" {
            body.append(makeLabel("Signed in", size: 13, weight: .semibold))
            let details = makeLabel("Loading account…", size: 12, color: Theme.inkSoft)
            body.append(details)
            api?.call("account/getProfile", ["client": clientMeta()]) { r in
                if case .success(let v) = r, let p = v as? J { details.stringValue = [p.str("name"), p.str("contact")].compactMap { $0 }.joined(separator: " · ") }
            }
            let balance = makeLabel("", size: 12, color: Theme.inkSoft)
            body.append(balance)
            api?.call("account/getBalance", ["client": clientMeta()]) { r in
                if case .success(let v) = r, let b = v as? J {
                    balance.stringValue = "Balance: " + b.map { "\(humanize($0.key)) \(jsonText($0.value, pretty: true))" }.sorted().joined(separator: ", ")
                }
            }
            body.append(pushButton("Sign Out") { [weak self] in
                guard let self = self else { return }
                confirm("Sign out of DeepSeek?", "Sessions that use your account will stop until you sign in again.", button: "Sign Out", in: self.window) {
                    self.api?.run("account/signOut", ["client": self.clientMeta()], in: self.window)
                }
            })
        } else if let a = attempt, ["initializing", "waiting-browser", "exchanging", "committing"].contains(a.str("phase") ?? "") {
            body.append(makeLabel("Finish signing in in your browser…", size: 13))
            if let u = a.str("authorizeUrl"), let url = URL(string: u) { body.append(pushButton("Open Browser Again") { NSWorkspace.shared.open(url) }) }
            body.append(pushButton("Cancel") { [weak self] in self?.api?.run("account/cancelSignIn", ["attemptId": a.str("id") ?? ""], in: self?.window) })
        } else {
            if let a = attempt, let phase = a.str("phase"), ["failed", "expired", "cancelled"].contains(phase) {
                body.append(makeLabel("Last sign-in \(phase)" + (a.str("errorCode").map { ": \($0)" } ?? "."), size: 12, color: .systemRed))
            }
            body.append(pushButton("Sign In with DeepSeek", primary: true) { [weak self] in self?.signIn() })
        }
        views.append(card(body))
        if let links = account.obj("links") {
            var l: [NSView] = []
            if let u = links.str("usageUrl"), let url = URL(string: u) { l.append(ActionButton("Usage", symbol: "chart.bar", size: 12) { NSWorkspace.shared.open(url) }) }
            if let u = links.str("topUpUrl"), let url = URL(string: u) { l.append(ActionButton("Top Up", symbol: "creditcard", size: 12) { NSWorkspace.shared.open(url) }) }
            views.append(hstack(l, spacing: 16))
        }
        setPage(views)
    }

    private func signIn() {
        guard let api = api else { return }
        var origin = "http://127.0.0.1"
        if let p = api.base.port { origin += ":\(p)" }
        api.run("account/startSignIn", ["client": clientMeta(), "callbackOrigin": origin, "loginSource": "desktop"], in: window) { [weak self] v in
            if let u = (v as? J)?.at("attempt.authorizeUrl") as? String, let url = URL(string: u) { NSWorkspace.shared.open(url) }
            self?.account = v as? J ?? self?.account ?? [:]
            self?.accountPage()
        }
    }

    // -- keys -----------------------------------------------------------------------

    // -- models & providers -----------------------------------------------------------

    /// The profile a provider entry points at, in the stored settings.
    private func profile(_ p: J) -> J? {
        guard let ns = allNamespaces.first(where: { $0.str("ns") == p.str("settingsNs") }) else { return nil }
        let path = p["settingsPath"] as? [String] ?? []
        var cur: Any? = ns["user"] ?? ns["value"]
        for k in path { cur = (cur as? J)?[k] }
        if path.isEmpty { return (ns["value"] as? J) ?? [:] }
        return cur as? J
    }
    private func isConfigured(_ p: J) -> Bool { profile(p) != nil }
    /// The credential a provider reads its key from: the profile's, or `<ROUTE>_API_KEY`.
    private func keyRef(_ p: J) -> String? {
        let id = p.str("provider") ?? ""
        if id == "deepseek-account" { return nil }
        if let named = profile(p)?.str("apiKeyEnv"), !named.isEmpty { return named }
        return deriveKeyRef(id)
    }

    private func providersPage() {
        let head = heading("Models & Providers", "Add an API key for DeepSeek or another provider. Its models then appear in the model menu of the message box.")
        setPage([head])
        var catalog: J = [:], providers: [J] = []
        let group = DispatchGroup()
        group.enter()
        api?.call("session/modelCatalog") { r in if case .success(let v) = r { catalog = v as? J ?? [:] }; group.leave() }
        group.enter()
        api?.call("llm/listConfigurableProviders") { r in if case .success(let v) = r { providers = v as? [J] ?? [] }; group.leave() }
        group.notify(queue: .main) { [weak self] in
            guard let self = self, self.list.selectedRow == Page.providers.rawValue else { return }
            let configured = providers.filter { self.isConfigured($0) }
            let refs = configured.compactMap { self.keyRef($0) }
            self.api?.call("credentials/describe", ["refs": refs]) { [weak self] r in
                guard let self = self, self.list.selectedRow == Page.providers.rawValue else { return }
                let creds = (try? r.get()) as? J ?? [:]
                var views: [NSView] = [head]
                views.append(makeLabel("Providers", size: 13, weight: .semibold))
                for p in configured { views.append(self.providerCard(p, creds: creds)) }
                if configured.isEmpty {
                    views.append(makeLabel("No provider yet. Add one to start chatting.", size: 12, color: Theme.inkSoft))
                }
                let add = pushButton("Add Provider…") { [weak self] in self?.addProvider(providers) }
                views.append(hstack([add, NSView()], spacing: 8))
                views.append(self.defaultModelCard(catalog))
                for f in catalog.objs("failures") {
                    views.append(selectable(plain("\(f.str("provider") ?? ""): \(f.str("message") ?? jsonText(f))", size: 11.5, color: .systemRed)))
                }
                self.setPage(views)
            }
        }
    }

    private func providerCard(_ p: J, creds: J) -> NSView {
        let id = p.str("provider") ?? ""
        let name = p.str("displayName") ?? id
        let ref = keyRef(p)
        let info = ref.flatMap { creds.obj($0) } ?? [:]
        let hasKey = info.bool("configured")
        let title = NSMutableAttributedString(attributedString: plain(name, size: 13, weight: .semibold))
        if id != name { title.append(plain("   " + id, size: 11.5, color: Theme.inkSoft)) }
        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 4
        dot.layer?.backgroundColor = (ref == nil || hasKey ? NSColor.systemGreen : NSColor.systemOrange).cgColor
        dot.widthAnchor.constraint(equalToConstant: 8).isActive = true
        dot.heightAnchor.constraint(equalToConstant: 8).isActive = true
        let state = ref == nil ? "Uses your DeepSeek account (see Account)"
            : hasKey ? "API key set" + (info.str("source").map { " (\($0))" } ?? "")
            : "No API key yet"
        var rows: [NSView] = [hstack([dot, selectable(title)], spacing: 8), makeLabel(state, size: 12, color: Theme.inkSoft)]
        if let e = p.str("error") { rows.append(selectable(plain(e, size: 11.5, color: .systemRed))) }
        var buttons: [NSView] = []
        if let ref = ref {
            buttons.append(pushButton(hasKey ? "Replace Key…" : "Add Key…") { [weak self] in
                self?.setCredential(ref, label: name) { self?.providersPage() }
            })
        }
        buttons.append(pushButton("Choose Models…") { [weak self] in self?.chooseModels(p) })
        // Only routes this page added can go: DeepSeek's own sections stay.
        if p.str("settingsNs") == "llm-pi-ai" {
            buttons.append(pushButton("Remove…") { [weak self] in self?.removeProvider(p, ref: ref, hasKey: hasKey) })
        } else if let ref = ref, hasKey {
            buttons.append(pushButton("Remove Key") { [weak self] in
                confirm("Remove the \(name) key?", "Mieru will no longer use this key.", button: "Remove", in: self?.window) {
                    self?.api?.run("credentials/unset", ["ref": ref], in: self?.window) { _ in self?.providersPage() }
                }
            })
        }
        buttons.append(NSView())
        rows.append(hstack(buttons, spacing: 8))
        return card(rows)
    }

    private func defaultModelCard(_ cat: J) -> NSView {
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        var choices: [(String, String)] = []
        for g in cat.objs("groups") {
            for m in g.objs("models") {
                popup.addItem(withTitle: "\(ModelMenu.providerName(g.str("name") ?? "")) · \(m.str("name") ?? m.str("id") ?? "")")
                choices.append((g.str("id") ?? "", m.str("id") ?? ""))
            }
        }
        let def = cat.obj("default") ?? [:]
        if let i = choices.firstIndex(where: { $0.0 == def.str("provider") && $0.1 == def.str("model") }) { popup.selectItem(at: i) }
        let save = pushButton("Make Default") { [weak self] in
            guard let self = self, choices.indices.contains(popup.indexOfSelectedItem),
                  let ns = self.allNamespaces.first(where: { $0.str("ns") == "agent-default-model" }) else { return }
            let c = choices[popup.indexOfSelectedItem]
            self.update(ns, patch: ["provider": c.0, "model": c.1])
            NotificationCenter.default.post(name: ModelMenu.changed, object: nil)
        }
        return card([makeLabel("Default model for new sessions", size: 13, weight: .semibold), hstack([popup, save, NSView()], spacing: 8)])
    }

    /// Which of a provider's models the model menu lists. The list is the catalog the menu
    /// itself reads, so what is ticked here is what shows there.
    private func chooseModels(_ p: J) {
        let id = p.str("provider") ?? ""
        api?.call("session/modelCatalog") { [weak self] r in
            guard let self = self else { return }
            let cat = (try? r.get()) as? J ?? [:]
            let models = cat.objs("groups").filter { $0.str("id") == id }.flatMap { $0.objs("models") }
            let show = { (list: [J]) in
                let sheet = ModelPickerSheet(provider: id, name: p.str("displayName") ?? ModelMenu.providerName(id), models: list)
                self.picker = sheet
                sheet.begin(on: self.window)
            }
            if !models.isEmpty { show(models); return }
            // Not in the catalog yet (its adapter is still starting): ask the provider itself.
            self.api?.run("llm/discoverModels", ["settingsNs": p.str("settingsNs") ?? "", "request": ["provider": id] as J], in: self.window) { v in
                show(v as? [J] ?? [])
            }
        }
    }
    private var picker: ModelPickerSheet?

    private func showModels(_ p: J) {
        let req: J = ["provider": p.str("provider") ?? ""]
        api?.run("llm/discoverModels", ["settingsNs": p.str("settingsNs") ?? "", "request": req], in: window) { [weak self] v in
            let names = (v as? [J] ?? []).map { m -> String in
                let id = m.str("id") ?? ""
                let n = m.str("name") ?? id
                return n == id ? id : "\(n)  (\(id))"
            }
            let a = NSAlert()
            a.messageText = "\(p.str("displayName") ?? "") models"
            a.informativeText = names.isEmpty ? "This provider lists no models." : names.prefix(60).joined(separator: "\n") + (names.count > 60 ? "\n… and \(names.count - 60) more" : "")
            if let w = self?.window { a.beginSheetModal(for: w) } else { a.runModal() }
        }
    }

    private func removeProvider(_ p: J, ref: String?, hasKey: Bool) {
        let name = p.str("displayName") ?? p.str("provider") ?? ""
        guard let ns = allNamespaces.first(where: { $0.str("ns") == "llm-pi-ai" }) else { return }
        confirm("Remove \(name)?", "Its models leave the model menu" + (hasKey ? " and its stored key is deleted." : "."), button: "Remove", in: window) { [weak self] in
            let path = p["settingsPath"] as? [String] ?? ["providers", p.str("provider") ?? ""]
            self?.api?.call("settings/mutate", ["ns": "llm-pi-ai", "ops": [["op": "unset", "path": path] as J], "expectedRevision": ns["revision"] ?? 0]) { [weak self] r in
                if case .failure(let e) = r { showError(e.description, in: self?.window); return }
                NotificationCenter.default.post(name: ModelMenu.changed, object: nil)
                // The key goes too, when it is the one this page made for the route.
                if hasKey, let ref = ref, ref == deriveKeyRef(p.str("provider") ?? "") {
                    self?.api?.call("credentials/unset", ["ref": ref]) { _ in self?.reload(keep: Page.providers.rawValue) }
                } else { self?.reload(keep: Page.providers.rawValue) }
            }
        }
    }

    private func addProvider(_ providers: [J]) {
        let dormant = providers.filter { $0.str("settingsNs") == "llm-pi-ai" && !isConfigured($0) }
            .sorted { ($0.str("displayName") ?? "").localizedCaseInsensitiveCompare($1.str("displayName") ?? "") == .orderedAscending }
        let taken = Set(providers.compactMap { $0.str("provider") })
        let sheet = AddProviderSheet(catalog: dormant, taken: taken, api: api)
        sheet.onAdd = { [weak self] route, profile, ref, key in
            guard let self = self else { return }
            let ns = self.allNamespaces.first { $0.str("ns") == "llm-pi-ai" }
            self.api?.call("settings/mutate", ["ns": "llm-pi-ai", "ops": [["op": "set", "path": route, "value": profile] as J], "expectedRevision": ns?["revision"] ?? 0]) { [weak self] r in
                if case .failure(let e) = r { sheet.fail(e.description); return }
                let done = { sheet.close(); self?.reload(keep: Page.providers.rawValue); NotificationCenter.default.post(name: ModelMenu.changed, object: nil) }
                guard !key.isEmpty else { done(); return }
                self?.api?.call("credentials/set", ["ref": ref, "value": key]) { r in
                    if case .failure(let e) = r { sheet.fail("The provider was added, but its key was not saved: " + e.description); return }
                    done()
                }
            }
        }
        addSheet = sheet
        sheet.begin(on: window)
    }

    func setCredential(_ ref: String = "DEEPSEEK_API_KEY", label: String = "DeepSeek", then: (() -> Void)? = nil) {
        let hint = ref == "DEEPSEEK_API_KEY" ? "Paste the key from platform.deepseek.com/api_keys." : "Paste the API key from your \(label) account."
        prompt("\(label) API key", hint, secure: true, in: window.isVisible ? window : nil) { [weak self] key in
            let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !k.isEmpty else { return }
            self?.api?.run("credentials/set", ["ref": ref, "value": k], in: self?.window) { _ in
                NotificationCenter.default.post(name: ModelMenu.changed, object: nil)
                if self?.list.selectedRow == Page.providers.rawValue { self?.providersPage() }
                then?()
            }
        }
    }

    // -- advanced ---------------------------------------------------------------------

    /// Every other harness setting, one section at a time.
    private func advancedPage() {
        guard !namespaces.isEmpty else { setPage([heading("Advanced", "Loading…")]); return }
        let current = namespaces.first { $0.str("ns") == advancedNs } ?? namespaces[0]
        advancedNs = current.str("ns")
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        for ns in namespaces { popup.addItem(withTitle: humanize(ns.str("ns") ?? "")); popup.lastItem?.representedObject = ns.str("ns") }
        popup.selectItem(withTitle: humanize(current.str("ns") ?? ""))
        let target = ClosureTarget { [weak self, weak popup] in
            self?.advancedNs = popup?.selectedItem?.representedObject as? String
            self?.advancedPage()
        }
        popup.target = target; popup.action = #selector(ClosureTarget.fire)
        objc_setAssociatedObject(popup, "t", target, .OBJC_ASSOCIATION_RETAIN)
        let top: [NSView] = [
            heading("Advanced", "Harness settings most people never need. Pick a section to edit it."),
            hstack([makeLabel("Section", size: 13), popup, NSView()], spacing: 8),
        ]
        setPage(top + namespaceViews(current))
    }

    private func generalPage() {
        let links = NSPopUpButton(frame: .zero, pullsDown: false)
        links.addItems(withTitles: ["In-App Sidebar", "Default Browser"])
        links.selectItem(at: LinkOpening.inSidebar ? 0 : 1)
        let target = ClosureTarget { LinkOpening.inSidebar = links.indexOfSelectedItem == 0 }
        links.target = target
        links.action = #selector(ClosureTarget.fire)
        objc_setAssociatedObject(links, "target", target, .OBJC_ASSOCIATION_RETAIN)
        let row = hstack([makeLabel("Open chat links in", size: 13), NSView(), links], spacing: 8)
        let crashes = NSPopUpButton(frame: .zero, pullsDown: false)
        let policies: [Reporter.CrashPolicy] = [.ask, .always, .never]
        crashes.addItems(withTitles: ["Ask Each Time", "Send Automatically", "Never Send"])
        crashes.selectItem(at: policies.firstIndex(of: Reporter.crashPolicy) ?? 0)
        let crashTarget = ClosureTarget { Reporter.crashPolicy = policies[max(0, crashes.indexOfSelectedItem)] }
        crashes.target = crashTarget
        crashes.action = #selector(ClosureTarget.fire)
        objc_setAssociatedObject(crashes, "target", crashTarget, .OBJC_ASSOCIATION_RETAIN)
        let crashRow = hstack([makeLabel("Crash reports", size: 13), NSView(), crashes], spacing: 8)
        let fonts = NSPopUpButton(frame: .zero, pullsDown: false)
        fonts.addItems(withTitles: ["System", "Lexend"])
        fonts.selectItem(at: InterfaceFont.lexend ? 1 : 0)
        let fontNote = makeLabel("", size: 11.5, color: Theme.inkSoft)
        let wasLexend = InterfaceFont.lexend
        let fontTarget = ClosureTarget {
            InterfaceFont.lexend = fonts.indexOfSelectedItem == 1
            fontNote.stringValue = InterfaceFont.lexend == wasLexend ? "" : "Applies the next time Mieru opens."
        }
        fonts.target = fontTarget
        fonts.action = #selector(ClosureTarget.fire)
        objc_setAssociatedObject(fonts, "target", fontTarget, .OBJC_ASSOCIATION_RETAIN)
        let fontRow = hstack([makeLabel("Interface font", size: 13), NSView(), fontNote, fonts], spacing: 8)
        setPage([heading("General", "How Mieru behaves on this Mac."),
                 card([fontRow, selectable(plain("Lexend is a typeface made for easy reading. Code always stays in a monospaced font.", size: 11.5, color: Theme.inkSoft))]),
                 card([row, selectable(plain("In-App Sidebar opens web links in a Browser tab of the side panel. Hold ⌘ while clicking to use your default browser once.", size: 11.5, color: Theme.inkSoft))]),
                 card([crashRow, selectable(plain("When Mieru or its harness quits unexpectedly, a report with the technical details goes to the Mieru developers. Conversations, your user name, e-mail addresses and keys are never included. Failures in a chat have a Report Bug button.", size: 11.5, color: Theme.inkSoft))])])
    }

    private func permissionsPage() {
        var views: [NSView] = [heading("Permissions", "Access modes decide what Mieru may do without asking. Each session can change its own in the message box.")]
        api?.call("permissionPresets/catalog") { [weak self] r in
            guard let self = self, self.list.selectedRow == Page.permissions.rawValue, case .success(let v) = r, let cat = v as? J else { return }
            let popup = NSPopUpButton(frame: .zero, pullsDown: false)
            let opts = cat.objs("options")
            for o in opts { popup.addItem(withTitle: accessTitle(o.str("value") ?? "")) }
            let ns = self.namespaces.first { $0.str("ns") == "permission" }
            let current = (ns?.obj("value")?.str("defaultPreset")) ?? cat.str("defaultPreset") ?? ""
            if let i = opts.firstIndex(where: { $0.str("value") == current }) { popup.selectItem(at: i) }
            let save = pushButton("Save") { [weak self] in
                guard let ns = ns, opts.indices.contains(popup.indexOfSelectedItem) else { return }
                self?.update(ns, patch: ["defaultPreset": opts[popup.indexOfSelectedItem].str("value") ?? ""])
            }
            views.append(self.card([makeLabel("Default access for new sessions", size: 13, weight: .semibold), hstack([popup, save], spacing: 8),
                                    selectable(plain("Read only: reads files, asks before every change.\nWorkspace write: edits the workspace freely, asks for anything outside it.\nFull access: no sandbox and no questions. Use with care.", size: 11.5, color: Theme.inkSoft))]))
            self.setPage(views)
        }
        setPage(views)
    }

    // -- any namespace: a form built from its schema ---------------------------------

    private func namespaceViews(_ ns: J) -> [NSView] {
        let name = ns.str("ns") ?? ""
        let applies = ns.str("applies") == "restart" ? "Changes apply after Mieru Harness restarts." : "Changes apply right away."
        var views: [NSView] = [makeLabel(applies, size: 12, color: Theme.inkSoft)]
        let refs = ns.at("schema.refs") as? J ?? [:]
        let rootId = ns.at("schema.uid") as? Int ?? -1
        let value = ns.obj("value") ?? [:]
        let secretPaths = ns.objs("secrets").map { ($0["path"] as? [Any] ?? []).map { "\($0)" }.joined(separator: ".") }
        var fields: [NSView] = []
        func field(_ refId: Int, path: [String], current: Any?) {
            guard let node = refs["\(refId)"] as? J else { return }
            let label = humanize(path.last ?? name)
            let key = path.joined(separator: ".")
            if secretPaths.contains(key) { return }
            let meta = node.obj("meta") ?? [:]
            let cur = (current == nil || current is NSNull) ? meta["default"] : current
            switch node.str("type") {
            case "object":
                if path.isEmpty {
                    for (k, child) in (node.obj("dict") ?? [:]).sorted(by: { $0.key < $1.key }) {
                        if let c = child as? Int { field(c, path: path + [k], current: (cur as? J)?[k]) }
                    }
                } else {
                    fields.append(makeLabel(label, size: 12.5, weight: .semibold))
                    for (k, child) in (node.obj("dict") ?? [:]).sorted(by: { $0.key < $1.key }) {
                        if let c = child as? Int { field(c, path: path + [k], current: (cur as? J)?[k]) }
                    }
                }
            case "boolean":
                let b = ClosureButton(title: label) { }
                b.setButtonType(.switch)
                b.state = (cur as? Bool ?? false) ? .on : .off
                let target = ClosureTarget { [weak self, weak b] in self?.mutate(ns, path: path, value: b?.state == .on) }
                b.target = target; b.action = #selector(ClosureTarget.fire)
                objc_setAssociatedObject(b, "t", target, .OBJC_ASSOCIATION_RETAIN)
                fields.append(b)
            case "union":
                let options = (node["list"] as? [Int] ?? []).compactMap { refs["\($0)"] as? J }
                if options.allSatisfy({ $0.str("type") == "const" }) {
                    let popup = NSPopUpButton(frame: .zero, pullsDown: false)
                    let values = options.map { $0["value"] ?? NSNull() }
                    for v in values { popup.addItem(withTitle: humanize(jsonText(v, pretty: true))) }
                    if let i = values.firstIndex(where: { jsonText($0) == jsonText(cur) }) { popup.selectItem(at: i) }
                    let target = ClosureTarget { [weak self, weak popup] in
                        guard let p = popup, values.indices.contains(p.indexOfSelectedItem) else { return }
                        self?.mutate(ns, path: path, value: values[p.indexOfSelectedItem])
                    }
                    popup.target = target; popup.action = #selector(ClosureTarget.fire)
                    objc_setAssociatedObject(popup, "t", target, .OBJC_ASSOCIATION_RETAIN)
                    fields.append(hstack([makeLabel(label, size: 12.5), NSView(), popup], spacing: 8))
                } else { fields.append(jsonField(ns, label, path, cur)) }
            case "number", "string":
                let isNum = node.str("type") == "number"
                let f = NSTextField(string: cur.map { isNum ? "\($0)" : ($0 as? String ?? "") } ?? "")
                f.placeholderString = meta["default"].map { "\($0)" }
                var hint: [String] = []
                if let mn = meta["min"] { hint.append("min \(mn)") }
                if let mx = meta["max"] { hint.append("max \(mx)") }
                f.toolTip = hint.joined(separator: ", ")
                let target = ClosureTarget { [weak self, weak f] in
                    guard let f = f else { return }
                    if isNum {
                        guard let d = Double(f.stringValue) else { NSSound.beep(); return }
                        self?.mutate(ns, path: path, value: d.rounded() == d ? Int(d) as Any : d as Any)
                    } else { self?.mutate(ns, path: path, value: f.stringValue) }
                }
                f.target = target; f.action = #selector(ClosureTarget.fire)
                objc_setAssociatedObject(f, "t", target, .OBJC_ASSOCIATION_RETAIN)
                f.widthAnchor.constraint(greaterThanOrEqualToConstant: 220).isActive = true
                fields.append(hstack([makeLabel(label, size: 12.5), NSView(), f], spacing: 8))
            default:
                fields.append(jsonField(ns, label, path, cur))
            }
        }
        field(rootId, path: [], current: value)
        // Keys kept inside this section (web search and the like): set, never shown.
        for sec in ns.objs("secrets") {
            let path = sec["path"] as? [Any] ?? []
            let label = humanize(path.map { "\($0)" }.last ?? "key")
            let set = pushButton(sec.bool("set") ? "Replace…" : "Set…") { [weak self] in
                prompt("Set \(label)", secure: true, in: self?.window) { value in self?.mutate(ns, path: path, value: value) }
            }
            fields.append(hstack([makeLabel(label, size: 12.5), NSView(), makeLabel(sec.bool("set") ? "Set" : "Not set", size: 12, color: Theme.inkSoft), set], spacing: 8))
        }
        if fields.isEmpty { fields.append(makeLabel("Nothing to configure here.", size: 12, color: Theme.inkSoft)) }
        views.append(card(fields))
        views.append(selectable(plain("Press Return in a text field to save it.", size: 11, color: Theme.inkSoft)))
        return views
    }

    /// Lists, dictionaries and mixed values: edited as JSON.
    private func jsonField(_ ns: J, _ label: String, _ path: [String], _ cur: Any?) -> NSView {
        let (scroll, tv) = textArea(plain(jsonText(cur ?? NSNull(), pretty: true), size: 11.5, mono: true), editable: true)
        scroll.heightAnchor.constraint(equalToConstant: 110).isActive = true
        let border = FillView(Theme.fillStrong, radius: 8, border: Theme.hairline)
        pin(scroll, in: border)
        let save = ActionButton("Save", size: 11.5) { [weak self] in
            guard let v = parseJSON(tv.string) else { showError("This is not valid JSON.", in: self?.window); return }
            self?.mutate(ns, path: path, value: v)
        }
        return vstack([hstack([makeLabel(label, size: 12.5), NSView(), save], spacing: 8), border], spacing: 4)
    }

    private func mutate(_ ns: J, path: [Any], value: Any) {
        guard let name = ns.str("ns") else { return }
        api?.call("settings/mutate", ["ns": name, "ops": [["op": "set", "path": path, "value": value] as J], "expectedRevision": ns["revision"] ?? 0]) { [weak self] r in
            self?.saved(r)
        }
    }
    private func update(_ ns: J, patch: J) {
        guard let name = ns.str("ns") else { return }
        api?.call("settings/update", ["ns": name, "patch": patch, "expectedRevision": ns["revision"] ?? 0]) { [weak self] r in self?.saved(r) }
    }
    private func saved(_ r: Result<Any, APIError>) {
        switch r {
        case .success(let v):
            if (v as? J)?.str("applies") == "restart" || jsonText(v).contains("restart") {
                confirm("Restart Mieru Harness?", "This change takes effect after a restart.", button: "Restart", destructive: false, in: window) { [weak self] in self?.onRestart?() }
            }
            reload(keep: list.selectedRow)
        case .failure(let e):
            showError(e.description, in: window)
            reload(keep: list.selectedRow)
        }
    }
}

/// Target/action that runs a closure.
final class ClosureTarget: NSObject {
    let f: () -> Void
    init(_ f: @escaping () -> Void) { self.f = f }
    @objc func fire() { f() }
}

func accessTitle(_ v: String) -> String {
    switch v {
    case "read-only": return "Read Only"
    case "workspace-write": return "Workspace Write"
    case "danger-full-access": return "Full Access"
    default: return humanize(v)
    }
}

// ---------------------------------------------------------------------------
// Plugins
// ---------------------------------------------------------------------------

final class PluginsWindow: PagedWindow {
    private weak var api: DSHAPI?
    private var log = ""
    private var installing: String?
    var onRestart: (() -> Void)?

    init(api: DSHAPI, hub: EventHub) {
        self.api = api
        super.init(title: "Plugins", size: NSSize(width: 860, height: 600))
        titles = ["Bundles", "Plugins", "Install", "Registry"]
        list.reloadData()
        list.selectRowIndexes([0], byExtendingSelection: false)
        hub.on("plugin-manager/changed") { [weak self] _ in self?.refresh() }
        hub.on("plugin-manager/install-log") { [weak self] a in
            guard let self = self, let c = (a as? [Any])?.first as? J else { return }
            self.log += c.str("text") ?? ""
            if self.list.selectedRow == 2 { self.showPage(2) }
        }
        hub.on("plugin-manager/install-state") { [weak self] a in
            guard let self = self, let p = (a as? [Any])?.first as? J else { return }
            self.log += "\n[\(p.str("phase") ?? p.str("state") ?? jsonText(p))]\n"
            if self.list.selectedRow == 2 { self.showPage(2) }
        }
    }

    func refresh() { if list.selectedRow >= 0 { showPage(list.selectedRow) } }

    override func showPage(_ i: Int) {
        switch i {
        case 0: bundles()
        case 1: plugins()
        case 2: install()
        default: registry()
        }
    }

    private func title(_ meta: Any?) -> String? {
        let m = meta as? J
        if let t = m?["title"] as? String { return t }
        return (m?["title"] as? J)?.str("en")
    }
    private func description(_ meta: Any?) -> String? {
        let m = meta as? J
        if let t = m?["description"] as? String { return t }
        return (m?["description"] as? J)?.str("en")
    }

    private func changed(_ v: Any) {
        let r = v as? J ?? [:]
        if let e = r.obj("error") { showError(e.str("message") ?? jsonText(e), in: window) }
        if r.str("application") == "restart-required" {
            confirm("Restart Mieru Harness?", "This change takes effect after a restart.", button: "Restart", destructive: false, in: window) { [weak self] in self?.onRestart?() }
        }
        refresh()
    }

    private func bundles() {
        api?.call("pluginManager/listBundles") { [weak self] r in
            guard let self = self, self.list.selectedRow == 0 else { return }
            var views: [NSView] = [self.heading("Bundles", "Plugin bundles installed in Mieru Harness's profile.")]
            for b in (try? r.get()) as? [J] ?? [] {
                let name = b.str("name") ?? ""
                let t = NSMutableAttributedString(attributedString: plain(self.title(b["meta"]) ?? name, size: 13, weight: .semibold))
                t.append(plain("  \(b.str("version") ?? "")", size: 11.5, color: Theme.inkSoft))
                if let d = b.str("description") ?? self.description(b["meta"]) { t.append(plain("\n" + d, size: 12, color: Theme.inkSoft)) }
                if let ro = b.str("readOnlyReason") { t.append(plain("\nManaged: \(humanize(ro))", size: 11, color: Theme.inkSoft)) }
                let toggle = NSButton(checkboxWithTitle: "Enabled", target: nil, action: nil)
                toggle.state = b.bool("enabled") ? .on : .off
                toggle.isEnabled = b["readOnlyReason"] == nil || b.bool("optional")
                let tgt = ClosureTarget { [weak self, weak toggle] in
                    self?.api?.run("pluginManager/setBundleEnabled", ["name": name, "enabled": toggle?.state == .on], in: self?.window) { self?.changed($0) }
                }
                toggle.target = tgt; toggle.action = #selector(ClosureTarget.fire)
                objc_setAssociatedObject(toggle, "t", tgt, .OBJC_ASSOCIATION_RETAIN)
                var controls: [NSView] = [toggle]
                if b.bool("removable") {
                    controls.append(pushButton("Remove") { [weak self] in
                        confirm("Remove \(name)?", "The bundle and its plugins are uninstalled.", button: "Remove", in: self?.window) {
                            self?.api?.run("pluginManager/removeBundle", ["name": name], in: self?.window) { self?.changed($0) }
                        }
                    })
                }
                views.append(self.card([selectable(t), hstack(controls, spacing: 10)]))
            }
            self.setPage(views)
        }
    }

    private func plugins() {
        api?.call("pluginManager/listPlugins") { [weak self] r in
            guard let self = self, self.list.selectedRow == 1 else { return }
            var views: [NSView] = [self.heading("Plugins", "Every plugin loaded by Mieru Harness, and whether it is running.")]
            for p in (try? r.get()) as? [J] ?? [] where p.str("entryId") != "include" {
                let id = p.str("entryId") ?? ""
                let t = NSMutableAttributedString(attributedString: plain(self.title(p["meta"]) ?? p.str("moduleName") ?? id, size: 12.5, weight: .medium))
                t.append(plain("  \(p.str("fiberPhase") ?? "stopped")", size: 11, color: Theme.inkSoft))
                if let d = self.description(p["meta"]) { t.append(plain("\n" + d, size: 11.5, color: Theme.inkSoft)) }
                t.append(plain("\n" + (p.str("moduleName") ?? ""), size: 10.5, color: Theme.inkSoft, mono: true))
                let toggle = NSButton(checkboxWithTitle: "", target: nil, action: nil)
                toggle.state = p.bool("enabled") ? .on : .off
                toggle.isEnabled = p["readOnlyReason"] == nil
                toggle.toolTip = p.str("readOnlyReason").map { "Managed: \(humanize($0))" } ?? "Enable or disable"
                let tgt = ClosureTarget { [weak self, weak toggle] in
                    self?.api?.run("pluginManager/setPluginEnabled", ["id": id, "enabled": toggle?.state == .on], in: self?.window) { self?.changed($0) }
                }
                toggle.target = tgt; toggle.action = #selector(ClosureTarget.fire)
                objc_setAssociatedObject(toggle, "t", tgt, .OBJC_ASSOCIATION_RETAIN)
                let row = hstack([toggle, selectable(t)], spacing: 8)
                row.alignment = .top
                views.append(row)
            }
            self.setPage(views)
        }
    }

    /// What people paste, as the plugin manager reads it: `npm install -g @x/y` and
    /// `npx @x/y` become `@x/y`, a GitHub page becomes its git URL, `~/…` a folder.
    static func normalizeSpec(_ input: String) -> String {
        var t = input.trimmingCharacters(in: .whitespacesAndNewlines)
        t = t.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        let tools = "^(sudo )?(npm (install|i|add)|pnpm (add|install|i)|yarn (global )?add|bun (add|install|i)|npx( -y| --yes)?|pnpx|bunx)( |$)"
        if let r = t.range(of: tools, options: .regularExpression) {
            t.removeSubrange(r)
            // Flags (-g, --global, -D …) say nothing about which package.
            t = t.split(separator: " ").filter { !$0.hasPrefix("-") }.joined(separator: " ")
            t = t.split(separator: " ").first.map(String.init) ?? t
        }
        if let m = t.range(of: "^https?://(www\\.)?github\\.com/([^/\\s]+)/([^/\\s#?]+)", options: .regularExpression) {
            var repo = String(t[m]).replacingOccurrences(of: "^https?://(www\\.)?", with: "https://", options: .regularExpression)
            if !repo.hasSuffix(".git") { repo += ".git" }
            return "git+" + repo
        }
        if t.hasPrefix("~") { t = (t as NSString).expandingTildeInPath }
        return t
    }

    private var installField: NSTextField?
    private var previewTimer: Timer?
    private var previewSpec = ""
    private var previewBox: NSView?
    private var fieldObserver: NSObjectProtocol?

    private func install() {
        let field = NSTextField(string: installField?.stringValue ?? "")
        field.placeholderString = "npm package, GitHub URL, git URL, tarball or folder"
        // One line: Return installs, it never adds a line.
        field.usesSingleLineMode = true
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.lineBreakMode = .byTruncatingTail
        installField = field
        let preview = NSView()
        preview.translatesAutoresizingMaskIntoConstraints = false
        previewBox = preview
        let go = pushButton("Install", primary: true) { [weak self] in self?.startInstall() }
        field.target = self
        field.action = #selector(installFromField)
        if let o = fieldObserver { NotificationCenter.default.removeObserver(o) }
        fieldObserver = NotificationCenter.default.addObserver(forName: NSControl.textDidChangeNotification, object: field, queue: .main) { [weak self] _ in self?.schedulePreview() }
        var views: [NSView] = [heading("Install a Plugin", "Install a Mieru Harness plugin bundle from npm, GitHub, a git URL, a tarball or a folder. Pasting an install command works too."),
                               card([hstack([field, go], spacing: 8), preview])]
        if let id = installing {
            views.append(pushButton("Cancel Install") { [weak self] in self?.api?.run("pluginManager/cancelInstall", ["requestId": id], in: self?.window) })
        }
        if !log.isEmpty {
            let (scroll, tv) = textArea(plain(log, size: 11, mono: true))
            scroll.heightAnchor.constraint(equalToConstant: 260).isActive = true
            tv.scrollToEndOfDocument(nil)
            views.append(scroll)
        }
        setPage(views)
        previewSpec = ""
        showPreview(nil, spec: PluginsWindow.normalizeSpec(field.stringValue))
        if !field.stringValue.isEmpty { schedulePreview() }
        window.makeFirstResponder(field)
    }

    @objc private func installFromField() { startInstall() }

    private func schedulePreview() {
        previewTimer?.invalidate()
        previewTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: false) { [weak self] _ in self?.inspectForPreview() }
    }

    private func inspectForPreview() {
        let spec = PluginsWindow.normalizeSpec(installField?.stringValue ?? "")
        guard spec != previewSpec else { return }
        previewSpec = spec
        guard !spec.isEmpty else { showPreview(nil, spec: ""); return }
        showPreview(["status": "loading"], spec: spec)
        api?.call("pluginManager/inspect", ["spec": spec]) { [weak self] r in
            guard let self = self, self.previewSpec == spec else { return }
            switch r {
            case .success(let v): self.showPreview(v as? J ?? [:], spec: spec)
            case .failure(let e): self.showPreview(["status": "refused", "problem": "unknown", "reason": e.description], spec: spec)
            }
        }
    }

    /// The card under the field: where the plugin comes from and what it is.
    private func showPreview(_ info: J?, spec: String) {
        guard let box = previewBox else { return }
        box.subviews.forEach { $0.removeFromSuperview() }
        let kind = info?.str("kind") ?? PluginsWindow.guessKind(spec)
        let source: (icon: String, label: String) = {
            if spec.contains("github.com") || spec.hasPrefix("github:") { return ("chevron.left.forwardslash.chevron.right", "GitHub") }
            switch kind {
            case "git": return ("arrow.triangle.branch", "Git repository" + (info?.str("host").map { " · \($0)" } ?? ""))
            case "tarball": return ("shippingbox", "Tarball" + (info?.str("host").map { " · \($0)" } ?? ""))
            case "path": return ("folder", "Folder on this Mac")
            default: return ("cube.box", "npm package")
            }
        }()
        var rows: [NSView] = []
        if info == nil {
            rows.append(makeLabel("Type or paste what to install. A card about the package shows here.", size: 12, color: Theme.inkSoft))
            rows.append(makeLabel("Examples:  @scope/dsh-plugin   ·   https://github.com/owner/repo   ·   ~/plugins/my-bundle", size: 11.5, color: Theme.inkSoft))
        } else {
            let icon = NSImageView(image: symbol(source.icon, source.label, size: 20))
            icon.contentTintColor = Theme.ink
            let tile = FillView(Theme.fillStrong, radius: 10)
            tile.translatesAutoresizingMaskIntoConstraints = false
            tile.widthAnchor.constraint(equalToConstant: 44).isActive = true
            tile.heightAnchor.constraint(equalToConstant: 44).isActive = true
            icon.translatesAutoresizingMaskIntoConstraints = false
            tile.addSubview(icon)
            icon.centerXAnchor.constraint(equalTo: tile.centerXAnchor).isActive = true
            icon.centerYAnchor.constraint(equalTo: tile.centerYAnchor).isActive = true
            let title = NSMutableAttributedString(attributedString: plain(info?.str("name") ?? spec, size: 14, weight: .semibold))
            if let v = info?.str("version") { title.append(plain("  " + v, size: 12, color: Theme.inkSoft)) }
            var text: [NSView] = [selectable(title), makeLabel(source.label, size: 11.5, color: Theme.inkSoft)]
            switch info?.str("status") {
            case "loading":
                text.append(makeLabel("Looking it up…", size: 12, color: Theme.inkSoft))
            case "accepted":
                if let d = info?.str("description"), !d.isEmpty { text.append(selectable(plain(d, size: 12, color: Theme.ink))) }
                if info?["bundle"] as? Bool == false {
                    text.append(selectable(plain("This package is not a Mieru Harness plugin bundle. MCP servers and command-line tools are added elsewhere; installing it here will not add a plugin.", size: 11.5, color: .systemOrange)))
                } else if info?["bundle"] as? Bool == true {
                    text.append(makeLabel("Mieru Harness plugin bundle · ready to install", size: 11.5, color: .systemGreen))
                } else {
                    text.append(makeLabel("Checked when it is fetched.", size: 11.5, color: Theme.inkSoft))
                }
            default:
                let why = humanize(info?.str("problem") ?? "refused")
                text.append(selectable(plain("Cannot install: \(why). \(info?.str("reason") ?? "")", size: 11.5, color: .systemRed)))
            }
            let col = vstack(text, spacing: 3)
            for v in text { v.widthAnchor.constraint(lessThanOrEqualTo: col.widthAnchor).isActive = true }
            let row = hstack([tile, col], spacing: 12)
            row.alignment = .top
            rows.append(row)
        }
        let st = vstack(rows, spacing: 6)
        for r in rows { r.widthAnchor.constraint(lessThanOrEqualTo: st.widthAnchor).isActive = true }
        pin(st, in: box, NSEdgeInsets(top: 6, left: 2, bottom: 4, right: 2))
    }

    static func guessKind(_ spec: String) -> String {
        if spec.hasPrefix("/") || spec.hasPrefix(".") { return "path" }
        if spec.hasPrefix("git+") || spec.hasPrefix("git@") || spec.hasPrefix("github:") || spec.hasSuffix(".git") { return "git" }
        if spec.hasSuffix(".tgz") || spec.hasSuffix(".tar.gz") { return "tarball" }
        return "registry"
    }

    private func startInstall() {
        let spec = PluginsWindow.normalizeSpec(installField?.stringValue ?? "")
        guard !spec.isEmpty else { return }
        api?.call("pluginManager/inspect", ["spec": spec]) { [weak self] r in
            guard let self = self else { return }
            guard case .success(let v) = r, let j = v as? J else { if case .failure(let e) = r { showError(e.description, in: self.window) }; return }
            guard j.str("status") == "accepted" else { showError("Cannot install \(spec): \(humanize(j.str("problem") ?? j.str("reason") ?? "refused")).", in: self.window); return }
            let what = [j.str("name"), j.str("version")].compactMap { $0 }.joined(separator: " ")
            confirm("Install \(what.isEmpty ? spec : what)?", (j.str("description") ?? "") + "\n\nPlugins run with your permissions. Install only packages you trust.", button: "Install", destructive: false, in: self.window) {
                let id = UUID().uuidString
                self.installing = id
                self.log = "Installing \(spec)…\n"
                self.showPage(2)
                self.api?.call("pluginManager/installBundle", ["spec": spec, "options": ["requestId": id, "enabled": true] as J]) { r in
                    self.installing = nil
                    switch r {
                    case .success(let v): self.log += "\nDone.\n"; self.changed(v)
                    case .failure(let e): self.log += "\nFailed: \(e.description)\n"; self.showPage(2)
                    }
                }
            }
        }
    }

    private func registry() {
        api?.call("pluginManager/registries") { [weak self] r in
            guard let self = self, self.list.selectedRow == 3 else { return }
            let reg = (try? r.get()) as? J ?? [:]
            var views: [NSView] = [self.heading("Registry", "Where plugins are downloaded from.")]
            views.append(self.card([selectable(plain(jsonText(reg, pretty: true), size: 11.5, mono: true))]))
            views.append(pushButton("Find Fastest Mirror") { [weak self] in
                self?.api?.run("pluginRegistryProbe/fastest", in: self?.window) { v in showError("Fastest registry:\n" + jsonText(v, pretty: true), in: self?.window) }
            })
            self.api?.call("pluginManager/listVersionExemptions") { r in
                if case .success(let v) = r, let a = v as? [Any], !a.isEmpty {
                    views.append(self.card([makeLabel("Version exemptions", size: 13, weight: .semibold), selectable(plain(jsonText(a, pretty: true), size: 11, mono: true))]))
                    self.setPage(views)
                }
            }
            self.setPage(views)
        }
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

/// Adds a provider: one pi-ai already knows (pick it, paste the key) or any endpoint that
/// speaks the OpenAI or Anthropic API (name, address, models).
final class AddProviderSheet: NSObject {
    private let panel: NSPanel
    private let catalog: [J]
    private let taken: Set<String>
    private weak var api: DSHAPI?
    private let picker = NSPopUpButton(frame: .zero, pullsDown: false)
    private let key = NSSecureTextField()
    private let name = NSTextField()
    private let baseURL = NSTextField()
    private let proto = NSPopUpButton(frame: .zero, pullsDown: false)
    private let models = NSTextField()
    private let custom = NSStackView()
    private let status = makeLabel("", size: 11.5, color: Theme.inkSoft)
    private let addButton = NSButton()
    private static let protocols: [(String, String)] = [("openai-completions", "OpenAI Chat Completions"), ("openai-responses", "OpenAI Responses"), ("anthropic-messages", "Anthropic Messages")]
    /// route path, profile, credential name, key.
    var onAdd: (([String], J, String, String) -> Void)?

    init(catalog: [J], taken: Set<String>, api: DSHAPI?) {
        self.catalog = catalog
        self.taken = taken
        self.api = api
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 460, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        super.init()
        for p in catalog { picker.addItem(withTitle: p.str("displayName") ?? p.str("provider") ?? "") }
        if !catalog.isEmpty { picker.menu?.addItem(.separator()) }
        picker.addItem(withTitle: "Other (OpenAI- or Anthropic-compatible)…")
        picker.target = self
        picker.action = #selector(changed)
        key.placeholderString = "API key"
        name.placeholderString = "Name, e.g. OpenRouter"
        baseURL.placeholderString = "https://api.example.com/v1"
        for (_, t) in AddProviderSheet.protocols { proto.addItem(withTitle: t) }
        models.placeholderString = "model-a, model-b"
        let find = pushButton("Find Models") { [weak self] in self?.discover() }
        func row(_ l: String, _ v: NSView) -> NSView {
            let label = makeLabel(l, size: 12.5)
            label.alignment = .right
            label.widthAnchor.constraint(equalToConstant: 80).isActive = true
            return hstack([label, v], spacing: 10)
        }
        for v in [row("Name", name), row("Address", baseURL), row("Speaks", proto), row("Models", hstack([models, find], spacing: 6))] { custom.addArrangedSubview(v) }
        custom.orientation = .vertical
        custom.alignment = .leading
        custom.spacing = 10
        addButton.title = "Add"
        addButton.bezelStyle = .rounded
        addButton.keyEquivalent = "\r"
        addButton.target = self
        addButton.action = #selector(add)
        let cancel = pushButton("Cancel") { [weak self] in self?.close() }
        cancel.keyEquivalent = "\u{1b}"
        status.maximumNumberOfLines = 4
        status.preferredMaxLayoutWidth = 420
        let title = makeLabel("Add a Provider", size: 15, weight: .semibold)
        let sub = makeLabel("Its models appear in the model menu once the key is saved.", size: 12, color: Theme.inkSoft)
        let stack = vstack([title, sub, row("Provider", picker), row("API key", key), custom, status, hstack([NSView(), cancel, addButton], spacing: 8)], spacing: 12)
        for v in [key, name, baseURL] { v.widthAnchor.constraint(equalToConstant: 300).isActive = true }
        models.widthAnchor.constraint(equalToConstant: 196).isActive = true
        let content = NSView()
        pin(stack, in: content, NSEdgeInsets(top: 20, left: 20, bottom: 18, right: 20))
        panel.contentView = content
        changed()
    }

    private var isCustom: Bool { picker.indexOfSelectedItem >= catalog.count || catalog.isEmpty }

    @objc private func changed() {
        custom.isHidden = !isCustom
        status.stringValue = ""
        if !isCustom, let env = (catalog[picker.indexOfSelectedItem].at("nativeAuth.env") as? [String])?.first {
            status.stringValue = "Leave the key empty to use \(env) from your environment."
        }
        panel.layoutIfNeeded()
        panel.setContentSize(panel.contentView!.fittingSize)
    }

    func begin(on window: NSWindow) { window.beginSheet(panel) }
    func close() { panel.sheetParent?.endSheet(panel); panel.orderOut(nil) }
    func fail(_ text: String) {
        addButton.isEnabled = true
        status.textColor = .systemRed
        status.stringValue = text
        panel.setContentSize(panel.contentView!.fittingSize)
    }

    private var protocolId: String { AddProviderSheet.protocols[max(0, proto.indexOfSelectedItem)].0 }
    private var keyValue: String { key.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func discover() {
        let url = baseURL.stringValue.trimmingCharacters(in: .whitespaces)
        guard url.hasPrefix("http") else { fail("Enter the provider's address first, starting with https://."); return }
        var req: J = ["baseURL": url, "api": protocolId]
        if !keyValue.isEmpty { req["apiKey"] = keyValue }
        status.textColor = Theme.inkSoft
        status.stringValue = "Asking the provider for its models…"
        api?.call("llm/discoverModels", ["settingsNs": "llm-pi-ai", "request": req]) { [weak self] r in
            switch r {
            case .success(let v):
                let ids = (v as? [J] ?? []).compactMap { $0.str("id") }
                self?.models.stringValue = ids.joined(separator: ", ")
                self?.status.stringValue = ids.isEmpty ? "The provider listed no models. Type their IDs instead." : "Found \(ids.count) models. Remove the ones you don't want."
            case .failure(let e): self?.fail(e.description)
            }
        }
    }

    @objc private func add() {
        status.textColor = Theme.inkSoft
        if !isCustom {
            let p = catalog[picker.indexOfSelectedItem]
            let id = p.str("provider") ?? ""
            let ref = deriveKeyRef(id)
            let path = (p["settingsPath"] as? [String]).flatMap { $0.isEmpty ? nil : $0 } ?? ["providers", id]
            addButton.isEnabled = false
            onAdd?(path, keyValue.isEmpty ? [:] : ["apiKeyEnv": ref], ref, keyValue)
            return
        }
        let display = name.stringValue.trimmingCharacters(in: .whitespaces)
        var route = display.lowercased().replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if let f = route.first, !f.isLetter { route = "p-" + route }
        let url = baseURL.stringValue.trimmingCharacters(in: .whitespaces)
        let ids = models.stringValue.split(whereSeparator: { $0 == "," || $0 == "\n" || $0 == " " }).map(String.init).filter { !$0.isEmpty }
        if route.isEmpty { fail("Give the provider a name."); return }
        if taken.contains(route) { fail("A provider called \(route) exists already. Choose another name."); return }
        if !(url.hasPrefix("https://") || url.hasPrefix("http://")) { fail("The address must start with https:// or http://."); return }
        if ids.isEmpty { fail("Add at least one model ID, or use Find Models."); return }
        let ref = deriveKeyRef(route)
        var profile: J = ["displayName": display, "api": protocolId, "baseURL": url, "models": ids.map { ["id": $0] as J }]
        if !keyValue.isEmpty { profile["apiKeyEnv"] = ref }
        addButton.isEnabled = false
        onAdd?(["providers", route], profile, ref, keyValue)
    }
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
