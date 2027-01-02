// Settings and Plugins: the windows of Mieru 1.4, answered by the Ante engine
// (see compat.swift for how each dsh call maps onto Ante).
//
//   Settings  Account (Antix sign-in), Models & Providers (keys, default model, which
//             models show, Add Provider…), Permissions (default access), General (Mieru's
//             own preferences), Advanced (every section of Ante's settings.json).
//   Plugins   Bundles (skills), Plugins (MCP servers), Install, Registry.

import AppKit

/// ANTE_HOME/settings.json, read and written as a whole.
enum AnteSettings {
    static var path: String { AnteEngine.home() + "/settings.json" }
    static func read() -> J { JSONFile.read(path) as? J ?? [:] }
    /// Settings and the MCP token refresh both write: one read-change-write at a time.
    private static let lock = NSRecursiveLock()
    static func update(_ change: (inout J) -> Void) {
        lock.lock(); defer { lock.unlock() }
        var s = read()
        change(&s)
        JSONFile.write(path, s)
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
    enum Page: Int { case account, deepseek, providers, permissions, presets, plugins, general, appearance, advanced }
    private let fixed = ["Antix Account", "DeepSeek API", "Models & Providers", "Permissions", "Agent Presets", "Built-in Plugins", "General", "Appearance", "Advanced"]
    /// "Let the agent help me create a preset": a new task in Creator mode.
    var onCreatePreset: (() -> Void)?
    /// The preset Built-in Plugins shows.
    private var pluginPreset = Presets.defaultId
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
        case .deepseek: deepSeekPage()
        case .providers: providersPage()
        case .permissions: permissionsPage()
        case .presets: presetsPage()
        case .plugins: pluginsPage()
        case .general: generalPage()
        case .appearance: appearancePage()
        case .advanced: advancedPage()
        case nil: break
        }
    }

    // -- account ------------------------------------------------------------------

    private func clientMeta() -> J {
        ["version": kAppVersion, "locale": Locale.preferredLanguages.first ?? "en", "timezoneOffsetSeconds": TimeZone.current.secondsFromGMT()]
    }

    private func accountPage() {
        let status = account.str("accountStatus") ?? account.str("status") ?? "signed-out"
        let attempt = account.obj("attempt")
        var views: [NSView] = [heading("Antix Account", "Sign in with Antix to use its models without an API key.")]
        var body: [NSView] = []
        if status == "credential-stored" {
            body.append(makeLabel("Signed in", size: 13, weight: .semibold))
            let details = makeLabel("Loading account…", size: 12, color: Theme.inkSoft)
            body.append(details)
            api?.call("account/getProfile", ["client": clientMeta()]) { r in
                if case .success(let v) = r, let p = v as? J { details.stringValue = [p.str("name"), p.str("contact")].compactMap { $0 }.joined(separator: " · ") }
            }
            body.append(pushButton("Sign Out") { [weak self] in
                guard let self = self else { return }
                confirm("Sign out of Antix?", "Sessions that use your Antix account will stop until you sign in again.", button: "Sign Out", in: self.window) {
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
            body.append(pushButton("Sign In with Antix", primary: true) { [weak self] in self?.signIn() })
        }
        views.append(card(body))
        views.append(card([selectable(plain("An Antix account is separate from a DeepSeek API key: Antix bills its own plan, and the DeepSeek API bills the balance on platform.deepseek.com. Either one is enough to chat; set up the key under DeepSeek API.", size: 11.5, color: Theme.inkSoft))]))
        setPage(views)
    }

    // -- DeepSeek API ------------------------------------------------------------------

    private func deepSeekPage() {
        let hasKey = Keys.get("DEEPSEEK_API_KEY") != nil
        var views: [NSView] = [heading("DeepSeek API", "Your own key from platform.deepseek.com. Requests are billed to the balance on that account.")]
        let keyState = makeLabel(hasKey ? "API key saved on this Mac" : "No API key yet", size: 13, weight: .semibold)
        let keyNote = makeLabel(hasKey ? "Stored in a file only your user can read. It is sent only to DeepSeek." : "Create one at platform.deepseek.com/api_keys, then paste it here.", size: 11.5, color: Theme.inkSoft)
        var buttons: [NSView] = [pushButton(hasKey ? "Replace Key…" : "Add Key…", primary: !hasKey) { [weak self] in
            self?.setCredential { self?.showPage(Page.deepseek.rawValue) }
        }]
        if hasKey {
            buttons.append(pushButton("Remove Key") { [weak self] in
                guard let self = self else { return }
                confirm("Remove the DeepSeek API key?", "Sessions that use DeepSeek models stop working until you add a key again.", button: "Remove", in: self.window) {
                    self.api?.call("credentials/unset", ["ref": "DEEPSEEK_API_KEY"]) { _ in
                        NotificationCenter.default.post(name: ModelMenu.changed, object: nil)
                        self.showPage(Page.deepseek.rawValue)
                    }
                }
            })
        }
        buttons.append(NSView())
        buttons.append(ActionButton("API Keys", symbol: "key", size: 12) { NSWorkspace.shared.open(URL(string: "https://platform.deepseek.com/api_keys")!) })
        views.append(card([keyState, keyNote, hstack(buttons, spacing: 8)]))

        guard hasKey else { setPage(views); return }
        let figures = hstack([makeLabel("Loading balance…", size: 12, color: Theme.inkSoft)], spacing: 24)
        figures.alignment = .top
        let chart = BalanceChart()
        chart.heightAnchor.constraint(equalToConstant: 150).isActive = true
        let caption = makeLabel("", size: 11, color: Theme.inkSoft)
        let refresh = ActionButton("Refresh", symbol: "arrow.clockwise", size: 12) { [weak self] in self?.showPage(Page.deepseek.rawValue) }
        let actions = hstack([caption, NSView(), refresh,
                              ActionButton("Usage", symbol: "chart.bar", size: 12) { NSWorkspace.shared.open(URL(string: "https://platform.deepseek.com/usage")!) },
                              ActionButton("Top Up", symbol: "creditcard", size: 12) { NSWorkspace.shared.open(URL(string: "https://platform.deepseek.com/top_up")!) }], spacing: 4)
        views.append(card([makeLabel("Balance", size: 13, weight: .semibold), figures, chart, actions]))
        setPage(views)

        api?.call("account/getBalance", ["client": clientMeta()]) { r in
            figures.arrangedSubviews.forEach { $0.removeFromSuperview() }
            switch r {
            case .failure(let e):
                figures.addArrangedSubview(makeLabel("Couldn't read the balance: " + e.message, size: 12, color: .systemRed))
            case .success(let v):
                let j = v as? J ?? [:]
                let balances = j.objs("balances")
                for b in balances {
                    let cur = b.str("currency") ?? ""
                    func money(_ x: Double) -> String { String(format: cur == "CNY" ? "¥%.2f" : cur == "USD" ? "$%.2f" : "%.2f " + cur, x) }
                    let big = makeLabel(money(b.num("total") ?? 0), size: 24, weight: .semibold)
                    let parts = makeLabel("Topped up \(money(b.num("toppedUp") ?? 0))  ·  Granted \(money(b.num("granted") ?? 0))", size: 11.5, color: Theme.inkSoft)
                    figures.addArrangedSubview(vstack([makeLabel(cur, size: 11, weight: .medium, color: Theme.inkSoft), big, parts], spacing: 2))
                }
                if j["available"] as? Bool == false {
                    figures.addArrangedSubview(makeLabel("The balance is too low for new requests.", size: 12, color: .systemOrange))
                }
                let cur = balances.first?.str("currency") ?? ""
                let points = j.objs("history").filter { $0.str("c") == cur }.map { (t: $0.num("t") ?? 0, v: $0.num("v") ?? 0) }
                chart.points = points
                chart.currency = cur
                caption.stringValue = points.count < 2 ? "The chart fills in as Mieru reads the balance (every hour while it runs)."
                    : "\(points.count) readings since \(DateFormatter.localizedString(from: Date(timeIntervalSince1970: points[0].t), dateStyle: .medium, timeStyle: .none))"
            }
        }
    }

    private func signIn() {
        // The engine opens the browser itself; account/watch reports how it goes.
        api?.run("account/startSignIn", ["provider": "antix", "client": clientMeta()], in: window)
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
        if p.bool("accountOnly") { return nil }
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
        let state = ref == nil ? "Uses your sign-in with this provider"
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
        if ref == nil, let o = p.str("signIn") {
            buttons.append(pushButton("Sign In…") { [weak self] in self?.api?.run("account/startSignIn", ["provider": o], in: self?.window) })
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
            heading("Advanced", "Engine settings most people never need. Pick a section to edit it."),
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
        let auto = NSButton(checkboxWithTitle: "Preview the files a reply ends with in the side panel", target: nil, action: nil)
        auto.state = MainWindow.autoPreviewOutputs ? .on : .off
        let autoTarget = ClosureTarget { MainWindow.autoPreviewOutputs = auto.state == .on }
        auto.target = autoTarget
        auto.action = #selector(ClosureTarget.fire)
        objc_setAssociatedObject(auto, "target", autoTarget, .OBJC_ASSOCIATION_RETAIN)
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
        _ = fontRow
        setPage([heading("General", "How Mieru behaves on this Mac."),
                 card([row, selectable(plain("In-App Sidebar opens web links in a Browser tab of the side panel. Downloads and sites that need your own sign-in, such as Google Docs, open in your default browser. The mark after each link tells which: a panel for Mieru, an arrow for your browser. Hold ⌘ while clicking to use your default browser once.", size: 11.5, color: Theme.inkSoft))]),
                 card([auto, selectable(plain("When the agent finishes with a document, sheet, picture or video, it opens in the side panel right away.", size: 11.5, color: Theme.inkSoft))]),
                 card([crashRow, selectable(plain("When Mieru or its harness quits unexpectedly, a report with the technical details goes to the Mieru developers. Conversations, your user name, e-mail addresses and keys are never included. Failures in a chat have a Report Bug button.", size: 11.5, color: Theme.inkSoft))])])
    }

    private func appearancePage() {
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

        func choice(_ title: String, _ items: [String], _ selected: Int, _ changed: @escaping (Int) -> Void) -> NSView {
            let p = NSPopUpButton(frame: .zero, pullsDown: false)
            p.addItems(withTitles: items)
            p.selectItem(at: selected)
            let t = ClosureTarget { [weak p] in changed(max(0, p?.indexOfSelectedItem ?? 0)) }
            p.target = t
            p.action = #selector(ClosureTarget.fire)
            objc_setAssociatedObject(p, "target", t, .OBJC_ASSOCIATION_RETAIN)
            return hstack([makeLabel(title, size: 13), NSView(), p], spacing: 8)
        }
        let modes = [AppearanceMode.system, AppearanceMode.light, AppearanceMode.dark]
        let modeRow = choice("Appearance", ["System", "Light", "Dark"], modes.firstIndex(of: AppearanceMode.current) ?? 0) { i in
            AppearanceMode.current = modes[i]
        }
        let styleRow = choice("Style", ["Glass", "Minimal"], Theme.minimal ? 1 : 0) { i in
            UserDefaults.standard.set(i == 1 ? "minimal" : "glass", forKey: "uiStyle")
            Theme.minimal = i == 1
            NotificationCenter.default.post(name: Theme.styleChanged, object: nil)
        }
        let styles = ["divider", "card"]
        let leftRow = choice("Sidebar", ["Divider", "Card"], MainWindow.sidebarCards ? 1 : 0) { i in
            UserDefaults.standard.set(styles[i], forKey: "sidebarStyle")
            NotificationCenter.default.post(name: MainWindow.panelStyleChanged, object: nil)
        }
        let rightRow = choice("Side panel", ["Divider", "Card"], MainWindow.panelCards ? 1 : 0) { i in
            UserDefaults.standard.set(styles[i], forKey: "sidePanelStyle")
            NotificationCenter.default.post(name: MainWindow.panelStyleChanged, object: nil)
        }

        setPage([heading("Appearance", "How Mieru looks."),
                 card([modeRow, selectable(plain("System follows the Mac: light by day, dark at night if you set it so in System Settings.", size: 11.5, color: Theme.inkSoft))]),
                 card([styleRow, selectable(plain("Minimal keeps every button where it is and drops the blur, gradients, shadows and looping animations, for a lighter window.", size: 11.5, color: Theme.inkSoft))]),
                 card([leftRow, rightRow, selectable(plain("The sidebar is the list of folders and sessions on the left; the side panel holds files, the browser and previews on the right. Divider puts a panel flush against the conversation behind one thin line, which leaves the most room. Card floats it as a rounded card with a margin.", size: 11.5, color: Theme.inkSoft))]),
                 card([fontRow, selectable(plain("Lexend is a typeface made for easy reading. Code always stays in a monospaced font.", size: 11.5, color: Theme.inkSoft))])])
    }

    private func permissionsPage() {
        var views: [NSView] = [heading("Permissions", "Two separate choices for new sessions: when the agent stops to ask you, and where it may write. Each session can change its own under the message box.")]
        api?.call("permissionPresets/catalog") { [weak self] r in
            guard let self = self, self.list.selectedRow == Page.permissions.rawValue, case .success(let v) = r, let cat = v as? J else { return }
            let ns = self.namespaces.first { $0.str("ns") == "permission" }
            let value = ns?.obj("value") ?? [:]
            func popup(_ values: [String], _ current: String, title: (String) -> String, symbol sym: (String) -> String, key: String) -> NSPopUpButton {
                let p = NSPopUpButton(frame: .zero, pullsDown: false)
                for v in values {
                    p.addItem(withTitle: title(v))
                    p.lastItem?.image = symbol(sym(v), "", size: 12)
                    p.lastItem?.representedObject = v
                }
                if let i = values.firstIndex(of: current) { p.selectItem(at: i) }
                let t = ClosureTarget { [weak self, weak p] in
                    guard let ns = ns, let v = p?.selectedItem?.representedObject as? String else { return }
                    self?.update(ns, patch: [key: v])
                }
                p.target = t
                p.action = #selector(ClosureTarget.fire)
                objc_setAssociatedObject(p, "target", t, .OBJC_ASSOCIATION_RETAIN)
                return p
            }
            let approvals = Access.all
            let approval = popup(approvals, value.str("defaultApproval") ?? cat.str("defaultApproval") ?? Access.auto,
                                 title: Approval.title, symbol: Approval.symbol, key: "defaultApproval")
            views.append(self.card([hstack([makeLabel("Approval", size: 13, weight: .semibold), NSView(), approval], spacing: 8),
                                    selectable(plain(approvals.map { "\(Approval.title($0)): \(Approval.detail($0))" }.joined(separator: "\n"), size: 11.5, color: Theme.inkSoft))]))
            let sandbox = popup(Sandbox.all, value.str("defaultPreset") ?? cat.str("defaultPreset") ?? Sandbox.workspace,
                                title: Sandbox.title, symbol: Sandbox.symbol, key: "defaultPreset")
            views.append(self.card([hstack([makeLabel("Sandbox", size: 13, weight: .semibold), NSView(), sandbox], spacing: 8),
                                    selectable(plain("Read Only: reads files and runs commands, but nothing can write.\nWorkspace Write: writes inside the session's folder and temporary folders; anything else is refused or asks you.\nFull Access: no sandbox. Commands can change any file on this Mac.", size: 11.5, color: Theme.inkSoft))]))
            self.setPage(views)
        }
        setPage(views)
    }

    // -- agent presets ------------------------------------------------------------------

    private func presetsPage() {
        let def = Presets.defaultId
        var views: [NSView] = [heading("Agent Presets", "Choose the agent’s tools and how it works. Use Standard mode for everyday tasks, or Creator mode to add capabilities to Mieru.")]
        let all = Presets.all()
        func presetCard(_ p: AgentPreset) -> NSView {
            var titleRow: [NSView] = [makeLabel(p.name, size: 13.5, weight: .semibold), makeLabel(p.id, size: 11, color: Theme.inkSoft)]
            if p.id == def {
                let badge = FillView(NSColor.controlAccentColor.withAlphaComponent(0.16), radius: 6)
                pin(makeLabel("New task default", size: 10.5, weight: .semibold, color: .controlAccentColor), in: badge, NSEdgeInsets(top: 2, left: 6, bottom: 2, right: 6))
                titleRow.append(badge)
            }
            titleRow.append(NSView())
            var buttons: [NSView] = []
            if !p.explanation.isEmpty {
                buttons.append(ActionButton("Mode Details", symbol: "doc.text", size: 11.5) { [weak self] in self?.showGuide(p.name, p.explanation) })
            }
            if !p.usage.isEmpty {
                buttons.append(ActionButton("How to Use", symbol: "lightbulb", size: 11.5) { [weak self] in self?.showGuide(p.name + ": How to Use", p.usage) })
            }
            buttons.append(ActionButton("Plugins", symbol: "puzzlepiece.extension", size: 11.5) { [weak self] in
                self?.pluginPreset = p.id
                self?.show(page: Page.plugins.rawValue)
            })
            buttons.append(NSView())
            if p.id != def {
                buttons.append(pushButton("Set as New Task Default") { [weak self] in
                    Presets.defaultId = p.id
                    self?.showPage(Page.presets.rawValue)
                })
            }
            if !p.builtIn {
                buttons.append(pushButton("Remove") { [weak self] in
                    guard let self = self else { return }
                    confirm("Remove \(p.name)?", "Sessions that use it switch to Standard mode the next time they start.", button: "Remove", in: self.window) {
                        Presets.removeCustom(p.id)
                        self.showPage(Page.presets.rawValue)
                    }
                })
            }
            return card([hstack(titleRow, spacing: 8),
                         selectable(plain(p.detail, size: 12, color: Theme.inkSoft)),
                         hstack(buttons, spacing: 10)])
        }
        for p in all where p.builtIn { views.append(presetCard(p)) }

        views.append(makeLabel("Custom", size: 13, weight: .semibold, color: Theme.inkSoft))
        let custom = all.filter { !$0.builtIn }
        for p in custom { views.append(presetCard(p)) }
        let create = pushButton("Let the Agent Help Me Create a Preset", primary: custom.isEmpty) { [weak self] in self?.onCreatePreset?() }
        create.image = symbol("plus", "", size: 11)
        create.imagePosition = .imageLeading
        views.append(card([create, selectable(plain(custom.isEmpty ? "No presets of your own yet. Creator mode can build one with you: pick the plugins and write its instructions, then it shows here." : "Presets you make in Creator mode show here.", size: 11.5, color: Theme.inkSoft))]))

        let plan = NSButton(checkboxWithTitle: "Start new tasks in Plan mode", target: nil, action: nil)
        plan.state = Presets.planByDefault ? .on : .off
        let planTarget = ClosureTarget { Presets.planByDefault = plan.state == .on }
        plan.target = planTarget
        plan.action = #selector(ClosureTarget.fire)
        objc_setAssociatedObject(plan, "target", planTarget, .OBJC_ASSOCIATION_RETAIN)
        let ask = NSButton(checkboxWithTitle: "Ask me to approve a plan before carrying it out", target: nil, action: nil)
        ask.state = Presets.planNeedsApproval ? .on : .off
        let askTarget = ClosureTarget { Presets.planNeedsApproval = ask.state == .on }
        ask.target = askTarget
        ask.action = #selector(ClosureTarget.fire)
        objc_setAssociatedObject(ask, "target", askTarget, .OBJC_ASSOCIATION_RETAIN)
        views.append(card([plan, ask, selectable(plain("Plan mode investigates and writes a plan before it changes anything, then carries it out. Your permission settings still apply to what it does. Turn plan mode on or off for one task with /plan.", size: 11.5, color: Theme.inkSoft))]))

        let open = pushButton("Open Configuration File") {
            if !FileManager.default.fileExists(atPath: Presets.file) { JSONFile.write(Presets.file, ["default": Presets.defaultId, "custom": [] as [J]] as J) }
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: Presets.file)])
        }
        views.append(hstack([open, NSView()], spacing: 8))
        setPage(views)
    }

    /// Mode Details and How to Use: the preset's guide in a sheet.
    private func showGuide(_ title: String, _ markdown: String) {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 520, height: 440), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        panel.title = title
        var parts: [NSView] = [makeLabel(title, size: 16, weight: .semibold)]
        for b in Markdown.blocks(markdown.replacingOccurrences(of: "\n> ", with: "\n").replacingOccurrences(of: "> ", with: "")) {
            if case .text(let t) = b { parts.append(selectable(t)) }
        }
        let stack = vstack(parts, spacing: 10)
        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)
        let scroll = NSScrollView()
        scroll.documentView = doc
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        let done = pushButton("Done", primary: true) { [weak self, weak panel] in if let p = panel { self?.window.endSheet(p) } }
        done.keyEquivalent = "\r"
        let root = NSView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        done.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(scroll)
        root.addSubview(done)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            scroll.bottomAnchor.constraint(equalTo: done.topAnchor, constant: -12),
            done.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            done.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14),
            doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.topAnchor.constraint(equalTo: doc.topAnchor),
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor, constant: -8),
            stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor, constant: -8),
        ])
        for v in parts { v.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor).isActive = true }
        panel.contentView = root
        window.beginSheet(panel)
    }

    // -- built-in plugins -----------------------------------------------------------------

    private func pluginsPage() {
        let all = Presets.all()
        if !all.contains(where: { $0.id == pluginPreset }) { pluginPreset = Presets.defaultId }
        let current = Presets.preset(pluginPreset)
        let pick = NSPopUpButton(frame: .zero, pullsDown: false)
        for p in all { pick.addItem(withTitle: p.name); pick.lastItem?.representedObject = p.id }
        if let i = all.firstIndex(where: { $0.id == current.id }) { pick.selectItem(at: i) }
        let pickTarget = ClosureTarget { [weak self, weak pick] in
            guard let id = pick?.selectedItem?.representedObject as? String else { return }
            self?.pluginPreset = id
            self?.showPage(Page.plugins.rawValue)
        }
        pick.target = pickTarget
        pick.action = #selector(ClosureTarget.fire)
        objc_setAssociatedObject(pick, "target", pickTarget, .OBJC_ASSOCIATION_RETAIN)

        var views: [NSView] = [heading("Built-in Plugins", "What each agent preset can use. Changes apply to a session the next time its engine starts; new tasks get them at once."),
                               hstack([makeLabel("Preset", size: 13), NSView(), pick], spacing: 8)]
        let on = Set(current.plugins)
        var rows: [NSView] = []
        for pl in Presets.plugins {
            // Only plugins the preset can have: its own, or any that are not tied to another preset.
            // Parts of the engine a preset has or lacks as a whole are listed only where it has them.
            if pl.fixed && !on.contains(pl.id) { continue }
            let box = NSButton(checkboxWithTitle: pl.title, target: nil, action: nil)
            box.font = .systemFont(ofSize: 13, weight: .medium)
            box.state = on.contains(pl.id) ? .on : .off
            box.isEnabled = !pl.fixed
            let t = ClosureTarget { [weak box] in
                Presets.setPlugin(pl.id, on: box?.state == .on, in: current.id)
            }
            box.target = t
            box.action = #selector(ClosureTarget.fire)
            objc_setAssociatedObject(box, "target", t, .OBJC_ASSOCIATION_RETAIN)
            var detail = pl.detail
            if pl.fixed { detail += on.contains(pl.id) ? " Part of this preset." : " Not part of this preset." }
            if !pl.tools.isEmpty { detail += " Tools: " + pl.tools.map { $0.replacingOccurrences(of: "mcp__mieru__", with: "") }.joined(separator: ", ") + "." }
            let note = selectable(plain(detail, size: 11.5, color: Theme.inkSoft))
            rows.append(vstack([box, note], spacing: 2))
        }
        views.append(card(rows))
        if current.builtIn {
            views.append(hstack([pushButton("Restore Defaults") { [weak self] in
                Presets.reset(current.id)
                self?.showPage(Page.plugins.rawValue)
            }, NSView()], spacing: 8))
        }
        setPage(views)
    }

    // -- any namespace: a form built from its schema ---------------------------------

    private func namespaceViews(_ ns: J) -> [NSView] {
        let name = ns.str("ns") ?? ""
        let applies = ns.str("applies") == "restart" ? "Changes apply after Mieru Harness restarts." : "Changes apply to each session the next time its engine starts."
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

/// Light, Dark, or the Mac's own setting, for the whole app.
enum AppearanceMode {
    static let system = "system", light = "light", dark = "dark"
    static var current: String {
        get { UserDefaults.standard.string(forKey: "appearanceMode") ?? system }
        set { UserDefaults.standard.set(newValue, forKey: "appearanceMode"); apply() }
    }
    static func apply() {
        switch current {
        case light: NSApp.appearance = NSAppearance(named: .aqua)
        case dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        default: NSApp.appearance = nil
        }
    }
}

func accessTitle(_ v: String) -> String {
    switch v {
    case "read-only": return "Ask First"
    case "workspace-write": return "Auto Mode"
    case "danger-full-access": return "Always Allow"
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
            var views: [NSView] = [self.heading("Bundles", "Skills the engine loads: folders with a SKILL.md. Turn one off to leave it out of every session.")]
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
                        confirm("Remove \(name)?", "The skill's folder moves to the Trash.", button: "Remove", in: self?.window) {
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
            var views: [NSView] = [self.heading("Plugins", "MCP servers the engine starts for each session, and whether each is on.")]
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
                var parts: [NSView] = [toggle, selectable(t)]
                // A remote server: Mieru signs in to it itself (the callback comes back to Mieru).
                if let url = p.str("url") {
                    let signed = p.bool("signedIn")
                    let b = pushButton(signed ? "Sign Out" : "Sign In…") { [weak self] in
                        if signed { McpAuth.signOut(id); self?.plugins(); return }
                        McpAuth.signIn(id, url: url) { r in
                            if case .failure(let f) = r { showAlert("Could not sign in to \(id)", f.message, in: self?.window) }
                            self?.plugins()
                        }
                    }
                    b.controlSize = .small
                    b.toolTip = signed ? "Forget Mieru's sign-in for this server" : "Sign in to this server in your browser"
                    parts += [NSView(), b]
                }
                let row = hstack(parts, spacing: 8)
                row.alignment = .top
                if parts.count > 2 { row.widthAnchor.constraint(greaterThanOrEqualToConstant: 420).isActive = true }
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
        field.placeholderString = "GitHub URL, git URL, tarball, folder, npm package or MCP JSON"
        // One line: Return installs, it never adds a line.
        field.usesSingleLineMode = true
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.lineBreakMode = .byTruncatingTail
        // Only Return installs: leaving the field (the page is rebuilt as the log grows) must not.
        field.cell?.sendsActionOnEndEditing = false
        installField = field
        let preview = NSView()
        preview.translatesAutoresizingMaskIntoConstraints = false
        previewBox = preview
        let go = pushButton("Install", primary: true) { [weak self] in self?.startInstall() }
        field.target = self
        field.action = #selector(installFromField)
        if let o = fieldObserver { NotificationCenter.default.removeObserver(o) }
        fieldObserver = NotificationCenter.default.addObserver(forName: NSControl.textDidChangeNotification, object: field, queue: .main) { [weak self] _ in self?.schedulePreview() }
        var views: [NSView] = [heading("Install a Plugin", "Install skills from GitHub, a git URL, a tarball or a folder, or an MCP server from npm or its JSON. Pasting an install command works too."),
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

    @objc private func installFromField() {
        guard NSApp.currentEvent?.type == .keyDown else { return }
        startInstall()
    }
    /// True from the click on Install until the question is answered: one question at a time.
    private var askingInstall = false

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
            case "mcp": return ("server.rack", "MCP server JSON")
            default: return ("cube.box", "npm package")
            }
        }()
        var rows: [NSView] = []
        if info == nil {
            rows.append(makeLabel("Type or paste what to install. A card about the package shows here.", size: 12, color: Theme.inkSoft))
            rows.append(makeLabel("Examples:  https://github.com/owner/skills   ·   ~/skills/my-skill   ·   @scope/mcp-server", size: 11.5, color: Theme.inkSoft))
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
                    text.append(selectable(plain("This package does not say it is an MCP server. Installing it adds it as one, started with npx; it only works if it is.", size: 11.5, color: .systemOrange)))
                } else if info?["bundle"] as? Bool == true {
                    text.append(makeLabel((info?.str("kind") == "registry" ? "MCP server" : info?.str("kind") == "mcp" ? "MCP server configuration" : "Skill") + " · ready to install", size: 11.5, color: .systemGreen))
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
        if spec.hasPrefix("{") { return "mcp" }
        if spec.hasPrefix("/") || spec.hasPrefix(".") { return "path" }
        if spec.hasPrefix("git+") || spec.hasPrefix("git@") || spec.hasPrefix("github:") || spec.hasSuffix(".git") { return "git" }
        if spec.hasSuffix(".tgz") || spec.hasSuffix(".tar.gz") { return "tarball" }
        return "registry"
    }

    private func startInstall() {
        let spec = PluginsWindow.normalizeSpec(installField?.stringValue ?? "")
        guard !spec.isEmpty, !askingInstall, installing == nil, window.attachedSheet == nil else { NSSound.beep(); return }
        askingInstall = true
        api?.call("pluginManager/inspect", ["spec": spec]) { [weak self] r in
            guard let self = self else { return }
            // Cleared when the question closes, whichever button: Cancel only closes it.
            defer { DispatchQueue.main.async { if self.window.attachedSheet == nil { self.askingInstall = false } } }
            guard case .success(let v) = r, let j = v as? J else { if case .failure(let e) = r { showError(e.description, in: self.window) }; return }
            guard j.str("status") == "accepted" else { showError("Cannot install \(spec): \(humanize(j.str("problem") ?? j.str("reason") ?? "refused")).", in: self.window); return }
            let what = [j.str("name"), j.str("version")].compactMap { $0 }.joined(separator: " ")
            confirm("Install \(what.isEmpty ? spec : what)?", (j.str("description") ?? "") + "\n\nSkills and MCP servers run with your permissions. Install only what you trust.", button: "Install", destructive: false, in: self.window, closed: { self.askingInstall = false }) {
                self.installField?.stringValue = ""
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
            var views: [NSView] = [self.heading("Registry", "Where MCP servers are downloaded from, and the folders skills are read from.")]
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
// Add a provider
// ---------------------------------------------------------------------------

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

    /// Providers DSH offered that Ante's catalog has no entry for: OpenAI-compatible
    /// endpoints, added like "Other" with the address filled in. (name, address, protocol, needs a key)
    static let presets: [(String, String, String, Bool)] = [
        ("Groq", "https://api.groq.com/openai/v1", "openai-completions", true),
        ("Mistral", "https://api.mistral.ai/v1", "openai-completions", true),
        ("Cerebras", "https://api.cerebras.ai/v1", "openai-completions", true),
        ("Moonshot (Kimi)", "https://api.moonshot.ai/v1", "openai-completions", true),
        ("Together AI", "https://api.together.xyz/v1", "openai-completions", true),
        ("Fireworks AI", "https://api.fireworks.ai/inference/v1", "openai-completions", true),
        ("DeepInfra", "https://api.deepinfra.com/v1/openai", "openai-completions", true),
        ("Hugging Face", "https://router.huggingface.co/v1", "openai-completions", true),
        ("NVIDIA NIM", "https://integrate.api.nvidia.com/v1", "openai-completions", true),
        ("Perplexity", "https://api.perplexity.ai", "openai-completions", true),
        ("SiliconFlow", "https://api.siliconflow.com/v1", "openai-completions", true),
        ("Vercel AI Gateway", "https://ai-gateway.vercel.sh/v1", "openai-completions", true),
        ("Ollama (this Mac)", "http://localhost:11434/v1", "openai-completions", false),
        ("LM Studio (this Mac)", "http://localhost:1234/v1", "openai-completions", false),
    ]

    init(catalog: [J], taken: Set<String>, api: DSHAPI?) {
        self.catalog = catalog
        self.taken = taken
        self.api = api
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 460, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        super.init()
        for p in catalog { picker.addItem(withTitle: p.str("displayName") ?? p.str("provider") ?? "") }
        if !catalog.isEmpty { picker.menu?.addItem(.separator()) }
        let known = Set(catalog.compactMap { ($0.str("displayName") ?? "").lowercased() })
        for p in AddProviderSheet.presets where !known.contains(p.0.lowercased()) && !taken.contains(AddProviderSheet.route(p.0)) {
            picker.addItem(withTitle: p.0)
            picker.lastItem?.representedObject = p.0
        }
        picker.menu?.addItem(.separator())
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
    private var preset: (String, String, String, Bool)? {
        guard let n = picker.selectedItem?.representedObject as? String else { return nil }
        return AddProviderSheet.presets.first { $0.0 == n }
    }

    static func route(_ display: String) -> String {
        var r = display.lowercased().replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if let f = r.first, !f.isLetter { r = "p-" + r }
        return r
    }

    @objc private func changed() {
        custom.isHidden = !isCustom
        status.stringValue = ""
        if let p = preset {
            name.stringValue = p.0
            baseURL.stringValue = p.1
            proto.selectItem(at: AddProviderSheet.protocols.firstIndex { $0.0 == p.2 } ?? 0)
            models.stringValue = ""
            key.placeholderString = p.3 ? "API key" : "No key needed"
            status.stringValue = p.3 ? "Paste the key, then Find Models." : "Start \(p.0.components(separatedBy: " (").first ?? p.0) first, then Find Models."
        } else if isCustom {
            key.placeholderString = "API key"
            if AddProviderSheet.presets.contains(where: { $0.0 == name.stringValue }) { name.stringValue = ""; baseURL.stringValue = "" }
        }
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
        let route = AddProviderSheet.route(display)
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

/// The DeepSeek balance over time: a line with a soft fill, the first and last value
/// marked, dates along the bottom.
final class BalanceChart: NSView {
    var points: [(t: Double, v: Double)] = [] { didSet { needsDisplay = true } }
    var currency = ""
    override var isFlipped: Bool { true }

    override func draw(_ dirty: NSRect) {
        let r = bounds.insetBy(dx: 4, dy: 8)
        let plot = NSRect(x: r.minX + 44, y: r.minY, width: r.width - 48, height: r.height - 18)
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: Theme.inkSoft]
        // Grid: three lines.
        Theme.hairline.setStroke()
        for i in 0...2 {
            let y = plot.minY + plot.height * CGFloat(i) / 2
            let p = NSBezierPath(); p.move(to: NSPoint(x: plot.minX, y: y)); p.line(to: NSPoint(x: plot.maxX, y: y)); p.lineWidth = 1; p.stroke()
        }
        guard points.count >= 2 else {
            let s = NSAttributedString(string: points.isEmpty ? "No readings yet" : "One reading so far", attributes: attrs)
            s.draw(at: NSPoint(x: plot.midX - s.size().width / 2, y: plot.midY - 6))
            return
        }
        let t0 = points.first!.t, t1 = max(points.last!.t, t0 + 1)
        var lo = points.map { $0.v }.min()!, hi = points.map { $0.v }.max()!
        if hi - lo < 0.01 { lo -= 1; hi += 1 }
        let pad = (hi - lo) * 0.1; lo = max(0, lo - pad); hi += pad
        func pt(_ p: (t: Double, v: Double)) -> NSPoint {
            NSPoint(x: plot.minX + plot.width * CGFloat((p.t - t0) / (t1 - t0)), y: plot.maxY - plot.height * CGFloat((p.v - lo) / (hi - lo)))
        }
        for (i, v) in [hi, (hi + lo) / 2, lo].enumerated() {
            let s = NSAttributedString(string: String(format: "%.2f", v), attributes: attrs)
            s.draw(at: NSPoint(x: plot.minX - 6 - s.size().width, y: plot.minY + plot.height * CGFloat(i) / 2 - 7))
        }
        let line = NSBezierPath()
        line.move(to: pt(points[0]))
        for p in points.dropFirst() { line.line(to: pt(p)) }
        let fill = line.copy() as! NSBezierPath
        fill.line(to: NSPoint(x: pt(points.last!).x, y: plot.maxY))
        fill.line(to: NSPoint(x: pt(points[0]).x, y: plot.maxY))
        fill.close()
        NSColor.controlAccentColor.withAlphaComponent(0.14).setFill()
        fill.fill()
        NSColor.controlAccentColor.setStroke()
        line.lineWidth = 1.8
        line.lineJoinStyle = .round
        line.stroke()
        let last = pt(points.last!)
        NSColor.controlAccentColor.setFill()
        NSBezierPath(ovalIn: NSRect(x: last.x - 3, y: last.y - 3, width: 6, height: 6)).fill()
        let df = DateFormatter()
        df.dateFormat = t1 - t0 < 2 * 86400 ? "HH:mm" : "d MMM"
        let a = NSAttributedString(string: df.string(from: Date(timeIntervalSince1970: t0)), attributes: attrs)
        let b = NSAttributedString(string: df.string(from: Date(timeIntervalSince1970: t1)), attributes: attrs)
        a.draw(at: NSPoint(x: plot.minX, y: plot.maxY + 4))
        b.draw(at: NSPoint(x: plot.maxX - b.size().width, y: plot.maxY + 4))
    }
}
