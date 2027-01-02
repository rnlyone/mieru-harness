// The backend: answers every call and stream the windows make (dshapi.swift), inside the app.
//
//   Workspaces, pins, archive, feedback, titles   Mieru's own JSON files (mieruDataDir)
//   Sessions                                       Ante: ANTE_HOME/sessions/<id>/{meta.json,events.jsonl}
//   A session's log                                read from events.jsonl, then live from its Ante process
//   Files, terminals, jobs, office previews        services.swift
//   Automation tasks                               schedules.swift (and the Mieru MCP server Ante calls)

import AppKit

/// Mieru's own data: workspaces, feedback, schedules, uploads.
func mieruDataDir() -> String { ProcessInfo.processInfo.environment["MIERU_DATA"] ?? appSupportDir() + "/data" }

enum JSONFile {
    static func read(_ path: String) -> Any? {
        (try? Data(contentsOf: URL(fileURLWithPath: path))).flatMap { try? JSONSerialization.jsonObject(with: $0, options: [.fragmentsAllowed]) }
    }
    static func write(_ path: String, _ v: Any) {
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        guard let d = try? JSONSerialization.data(withJSONObject: v, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? d.write(to: URL(fileURLWithPath: path), options: .atomic)
    }
}

/// The backend's preferences: the app's own, or a throwaway set in --backend-test.
var mieruDefaults = UserDefaults.standard

func nowMs() -> Double { Date().timeIntervalSince1970 * 1000 }

/// Access values are Ante's permission modes.
enum Access {
    static let ask = "strict", auto = "auto", full = "yolo"
    static let all = [ask, auto, full]
    /// The names dsh 1.4 used, which the window shows: Read Only, Workspace Write, Full Access.
    static let dshValues = ["read-only", "workspace-write", "danger-full-access"]
    static func dsh(_ v: String) -> String {
        switch normalize(v) {
        case ask: return "read-only"
        case full: return "danger-full-access"
        default: return "workspace-write"
        }
    }
    static func normalize(_ v: String?) -> String? {
        switch v {
        case "read-only", "strict": return ask
        case "workspace-write", "auto": return auto
        case "danger-full-access", "yolo", "full": return full
        default: return nil
        }
    }
}

final class Backend {
    let data = mieruDataDir()
    private(set) var hosts: [String: SessionHost] = [:]
    let services: Services
    private(set) var schedules: Schedules!

    private var eventStreams: [RemoteStream] = []
    private var workspaceStreams: [RemoteStream] = []
    private var controlStreams: [RemoteStream] = []
    private var accountStreams: [RemoteStream] = []
    private var waterfalls: [(id: String, frame: J, reply: (Any?) -> Void)] = []

    // Workspaces
    private var workspaces: [J] = []          // {workspaceId, path, title}
    private var archived: [String] = []
    private var pinned: [String] = []
    private var sessionWorkspace: [String: String] = [:]
    private var titles: [String: String] = [:]
    private var chapters: [String: [J]] = [:]
    /// Saved sessions, from their meta.json.
    private var disk: [String: J] = [:]
    private var uploads: [String: (path: String, name: String)] = [:]
    /// Provider sign-ins Ante holds ("antix").
    private(set) var signedIn = Set<String>()
    private var signIn: Process?
    private(set) var signInState = "idle"
    private var signInProvider = "antix"
    lazy var compat = Compat(self)
    private(set) var lastSkills: [J] = []
    private var skillDirCache: [String: (at: Date, list: [J])] = [:]
    private var lastDiskScan: CFTimeInterval = 0
    /// Approval for new sessions: Always Ask (strict), Auto Mode (auto), Always Allow (yolo).
    var defaultAccess: String {
        get { Access.normalize(mieruDefaults.string(forKey: "defaultAccess")) ?? Access.auto }
        set { mieruDefaults.set(newValue, forKey: "defaultAccess") }
    }
    /// Sandbox for new sessions: Read Only, Workspace Write, Full Access. Before 1.5.0 there
    /// was one choice for both; Full Access carries over, the rest start in the workspace.
    var defaultSandbox: String {
        get {
            if let v = Sandbox.normalize(mieruDefaults.string(forKey: "defaultSandbox")) { return v }
            return Access.normalize(mieruDefaults.string(forKey: "defaultAccess")) == Access.full ? Sandbox.full : Sandbox.workspace
        }
        set { mieruDefaults.set(newValue, forKey: "defaultSandbox") }
    }

    /// Each session's approval, sandbox and preset, kept across launches.
    private(set) var options: [String: J] = [:]
    func setOption(_ id: String, _ key: String, _ value: Any?) {
        guard !id.isEmpty else { return }
        var o = options[id] ?? [:]
        o[key] = value
        options[id] = o
        save()
    }
    var defaultModel: (provider: String, model: String, effort: String?) {
        get {
            let d = mieruDefaults
            return (d.string(forKey: "defaultProvider") ?? "deepseek", d.string(forKey: "defaultModel") ?? "deepseek-flash", d.string(forKey: "defaultEffort"))
        }
        set {
            let d = mieruDefaults
            d.set(newValue.provider, forKey: "defaultProvider")
            d.set(newValue.model, forKey: "defaultModel")
            d.set(newValue.effort, forKey: "defaultEffort")
        }
    }

    init() {
        services = Services()
        try? FileManager.default.createDirectory(atPath: data, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: AnteEngine.home(), withIntermediateDirectories: true)
        let w = JSONFile.read(data + "/workspaces.json") as? J ?? [:]
        workspaces = w.objs("items")
        archived = w.strs("archived")
        pinned = w.strs("pinned")
        sessionWorkspace = w["sessionWorkspace"] as? [String: String] ?? [:]
        titles = w["titles"] as? [String: String] ?? [:]
        chapters = w["chapters"] as? [String: [J]] ?? [:]
        options = w["options"] as? [String: J] ?? [:]
        services.backend = self
        SessionHost.ensureFileRules()
        schedules = Schedules(backend: self)
        scanDisk(force: true)
        writeMCPConfig()
        _ = compat   // catalog.json before anything reads the catalog
        refreshSignIns()
        extensionWatch = ExtensionWatch(backend: self)
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in self?.startBalanceWatch() }
        // MCP tokens that run out soon are renewed; sessions pick the new one up on reload.
        tokenTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            DispatchQueue.global(qos: .utility).async {
                guard McpAuth.refreshDue() else { return }
                DispatchQueue.main.async { self?.hosts.values.forEach { $0.reloadExtensions(added: []) } }
            }
        }
    }
    private var tokenTimer: Timer?

    /// A remote MCP server just added that answers 401: sign in to it in the browser.
    func signInIfNeeded(_ names: [String]) {
        let s = AnteSettings.read()
        var all: J = (JSONFile.read(AnteEngine.home() + "/mcp.json") as? J)?.obj("mcpServers") ?? [:]
        for (k, v) in s.obj("mcp_servers") ?? [:] { all[k] = v }
        for n in names {
            guard let c = all.obj(n), let url = c.str("url"), c.obj("headers")?.str("Authorization") == nil, !McpAuth.isSignedIn(n) else { continue }
            DispatchQueue.global(qos: .utility).async { [weak self] in
                guard McpAuth.needsSignIn(url) else { return }
                DispatchQueue.main.async {
                    self?.hosts.values.forEach { $0.say("\(n) needs a sign-in: Mieru opened it in your browser. Come back here when it says you're signed in.") }
                    McpAuth.signIn(n, url: url) { r in
                        let text: String
                        switch r {
                        case .success: text = "Signed in to \(n). Its tools are ready in this session."
                        case .failure(let f): text = "Could not sign in to \(n): \(f.message) Try again from Session > Plugins."
                        }
                        self?.hosts.values.forEach { $0.say(text) }
                    }
                }
            }
        }
    }

    private var extensionWatch: ExtensionWatch?

    private func save() {
        JSONFile.write(data + "/workspaces.json", ["items": workspaces, "archived": archived, "pinned": pinned,
                                                   "sessionWorkspace": sessionWorkspace, "titles": titles, "chapters": chapters,
                                                   "options": options] as J)
    }

    // -- saved sessions ---------------------------------------------------------------

    var sessionsDir: String { AnteEngine.home() + "/sessions" }

    func scanDisk(force: Bool = false) {
        let now = CFAbsoluteTimeGetCurrent()
        if !force, now - lastDiskScan < 2 { return }
        lastDiskScan = now
        var found: [String: J] = [:]
        for name in (try? FileManager.default.contentsOfDirectory(atPath: sessionsDir)) ?? [] where name.hasPrefix("ses_") {
            if let m = JSONFile.read(sessionsDir + "/" + name + "/meta.json") as? J { found[name] = m }
        }
        disk = found
        // Every saved session belongs to a workspace: its own, or the one for its folder.
        var changed = false
        for (id, m) in disk where sessionWorkspace[id] == nil {
            guard let dir = m.str("dir") else { continue }
            sessionWorkspace[id] = workspaceId(forPath: dir, create: true)
            changed = true
        }
        if changed { save() }
    }

    func cwd(of session: String) -> String? {
        if let h = hosts[session] { return h.cwd }
        if let d = disk[session]?.str("dir") { return d }
        if let w = sessionWorkspace[session], let p = workspaces.first(where: { $0.str("workspaceId") == w })?.str("path") { return p }
        return nil
    }

    /// A session or workspace id, as the file panel names its scope.
    func scopePath(_ scope: String?) -> String? {
        guard let s = scope else { return nil }
        if let c = cwd(of: s) { return c }
        return workspaces.first { $0.str("workspaceId") == s }?.str("path")
    }

    func host(_ id: String) -> SessionHost? {
        if let h = hosts[id] { return h }
        // Mieru's tools are told Ante's id for the session, which is not always ours.
        if let h = hosts.values.first(where: { $0.anteId == id }) { return h }
        guard let m = disk[id] else { return nil }
        let h = SessionHost(backend: self, id: id, cwd: m.str("dir") ?? NSHomeDirectory(), meta: m)
        hosts[id] = h
        return h
    }

    func title(_ id: String) -> String {
        if let t = titles[id], !t.isEmpty { return t }
        if let h = hosts[id], let t = h.title, !t.isEmpty { return t }
        if let t = options[id]?["first"] as? String { return t }
        if let m = disk[id] {
            if let t = m.str("title"), !t.isEmpty { return t }
            if let f = m.str("first_user_message"), !f.isEmpty { return String(f.prefix(80)) }
        }
        // Ante has no first message for a session that began with a skill. (The ids sort by time.)
        if let t = (options[id]?["typed"] as? J)?.min(by: { $0.key < $1.key })?.value as? String { return String((UserText.content(t).first?.str("text") ?? "").prefix(80)) }
        return ""
    }

    private func summary(_ id: String) -> J {
        let h = hosts[id]
        let m = disk[id] ?? [:]
        let updated = h?.updatedAt ?? AnteEngine.time(m.str("last_active_time") ?? m.str("started_time"))
        var s: J = ["sessionId": id, "updatedAt": updated, "running": h?.running ?? false,
                    "blank": h?.blank ?? (disk[id] == nil), "cwd": cwd(of: id) ?? "", "origin": "user"]
        s["projections"] = ["values": projections(id)] as J
        return s
    }

    func projections(_ id: String) -> J {
        var v: J = hosts[id]?.projections ?? [:]
        let m = disk[id] ?? [:]
        let t = title(id)
        if !t.isEmpty { v["title"] = t }
        if v["workingDirectory"] == nil, let c = cwd(of: id) { v["workingDirectory"] = c }
        if v["modelSelection"] == nil, let p = m.str("provider"), let mo = m.str("model") {
            v["modelSelection"] = ["lastUsed": ["provider": p, "model": mo] as J] as J
        }
        if v["tokenUsage"] == nil, let u = m.obj("usage") {
            let input = u.num("input_tokens") ?? 0, read = u.num("cache_read_tokens") ?? 0
            v["tokenUsage"] = ["uncachedInputTokens": max(0, input - read), "cacheReadTokens": read,
                               "cacheWriteTokens": u.num("cache_write_tokens") ?? 0, "outputTokens": u.num("output_tokens") ?? 0] as J
        }
        let o = options[id] ?? [:]
        if v["permissions"] == nil { v["permissions"] = ["currentValue": hosts[id]?.sandbox ?? Sandbox.normalize(o.str("sandbox")) ?? defaultSandbox] as J }
        if v["approval"] == nil { v["approval"] = ["currentValue": hosts[id]?.access ?? Access.normalize(o.str("approval")) ?? defaultAccess] as J }
        if v["agentPreset"] == nil { v["agentPreset"] = hosts[id]?.preset ?? o.str("preset") ?? Presets.defaultId }
        if v["plan"] == nil, hosts[id]?.inPlanMode == true { v["plan"] = ["active": true] as J }
        if let c = chapters[id], !c.isEmpty { v["chapters"] = c }
        return v
    }

    // -- broadcasting -----------------------------------------------------------------

    func emit(_ event: String, _ args: Any) {
        for s in eventStreams { s.push(["type": "emit", "event": event, "args": args] as J) }
    }

    /// A question the window must answer (approval/request); kept until it is answered.
    func ask(_ event: String, agent: String, request: J, reply: @escaping (Any?) -> Void) -> String {
        let id = "ev_" + ULID.make()
        let frame: J = ["type": "waterfall", "eventId": id, "event": event, "agentId": agent, "request": request]
        waterfalls.append((id, frame, reply))
        for s in eventStreams { s.push(frame) }
        return id
    }

    func dropAsks(agent: String) {
        waterfalls.removeAll { $0.frame.str("agentId") == agent }
        emit("approval/withdrawn", [agent])
    }

    func projection(_ session: String, _ key: String, _ value: Any?) {
        for s in controlStreams { s.push(["type": "projection", "sessionId": session, "key": key, "value": value ?? NSNull()] as J) }
    }

    func sessionChanged(_ id: String, running: Bool) {
        emit("api-session/status", [id, running])
        Team.changed()
    }

    private func workspaceFrame() -> J {
        let known = Set(disk.keys).union(hosts.filter { !$0.value.isDraft }.keys)
        let items: [J] = workspaces.map { w in
            var x = w
            let wid = w.str("workspaceId") ?? ""
            x["sessionIds"] = known.filter { sessionWorkspace[$0] == wid }.sorted()
            return x
        }
        return ["type": "baseline", "value": ["items": items, "archivedSessionIds": archived, "pinnedSessionIds": pinned] as J]
    }

    func workspacesChanged() {
        save()
        let f = workspaceFrame()
        for s in workspaceStreams { s.push(f) }
    }

    private func accountFrame() -> J {
        let anyKey = !Keys.all().isEmpty
        var status = signedIn.isEmpty && !anyKey ? "signed-out" : "credential-stored"
        if signInState == "pending" { status = "pending" }
        var f: J = ["status": status, "signedIn": Array(signedIn).sorted(), "keys": Array(Keys.all().keys).sorted(),
                    // The Account page: the Antix sign-in alone.
                    "accountStatus": signedIn.contains("antix") ? "credential-stored" : "signed-out"]
        if signInState == "pending" { f["attempt"] = ["id": signInProvider, "phase": "waiting-browser"] as J }
        if Keys.get("DEEPSEEK_API_KEY") != nil {
            f["links"] = ["usageUrl": "https://platform.deepseek.com/usage", "topUpUrl": "https://platform.deepseek.com/top_up"] as J
        }
        return f
    }

    func accountChanged() {
        let f = accountFrame()
        for s in accountStreams { s.push(f) }
        emit("credentials/record-updated", [])
    }

    // -- workspaces ------------------------------------------------------------------

    @discardableResult
    func workspaceId(forPath path: String, create: Bool) -> String? {
        let std = (path as NSString).standardizingPath
        if let w = workspaces.first(where: { ($0.str("path").map { ($0 as NSString).standardizingPath }) == std }) { return w.str("workspaceId") }
        guard create else { return nil }
        let id = "wsp_" + ULID.make()
        workspaces.append(["workspaceId": id, "path": std, "title": (std as NSString).lastPathComponent])
        return id
    }

    // -- calls ------------------------------------------------------------------------

    func call(_ method: String, _ args: J, _ done: @escaping (Result<Any, APIError>) -> Void) {
        let req = args.obj("request") ?? args
        let ok: (Any) -> Void = { done(.success($0)) }
        let fail: (String, String) -> Void = { done(.failure(APIError(code: $0, message: $1))) }
        func needHost(_ id: String?) -> SessionHost? {
            guard let id = id, let h = host(id) else { fail("session-not-found", "This session no longer exists."); return nil }
            return h
        }

        switch method {
        // Events
        case "$events/result":
            let eid = args.str("eventId") ?? ""
            guard let i = waterfalls.firstIndex(where: { $0.id == eid }) else { ok([:] as J); return }
            let outcome = args.obj("outcome") ?? [:]
            if outcome.str("kind") == "result" {
                let w = waterfalls.remove(at: i)
                w.reply(outcome["value"])
            }
            ok([:] as J)

        // Workspaces
        case "workspace/create":
            guard let path = req.str("path") else { fail("bad-request", "No folder given."); return }
            try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            let id = workspaceId(forPath: path, create: true)
            workspacesChanged()
            ok(["workspaceId": id ?? ""] as J)
        case "workspace/rename":
            if let i = workspaces.firstIndex(where: { $0.str("workspaceId") == req.str("workspaceId") }) { workspaces[i]["title"] = req.str("title") ?? "" }
            workspacesChanged(); ok([:] as J)
        case "workspace/insertBefore":
            guard let i = workspaces.firstIndex(where: { $0.str("workspaceId") == req.str("workspaceId") }) else { ok([:] as J); return }
            let w = workspaces.remove(at: i)
            if let b = req.str("beforeWorkspaceId"), let j = workspaces.firstIndex(where: { $0.str("workspaceId") == b }) { workspaces.insert(w, at: j) } else { workspaces.append(w) }
            workspacesChanged(); ok([:] as J)
        case "workspace/delete":
            let wid = req.str("workspaceId") ?? ""
            workspaces.removeAll { $0.str("workspaceId") == wid }
            for (sid, w) in sessionWorkspace where w == wid { sessionWorkspace[sid] = "-" }
            workspacesChanged(); ok([:] as J)
        case "workspace/pinSession", "workspace/unpinSession":
            let sid = req.str("sessionId") ?? ""
            pinned.removeAll { $0 == sid }
            if method == "workspace/pinSession" { pinned.insert(sid, at: 0) }
            workspacesChanged(); ok([:] as J)
        case "workspace/archiveSession", "workspace/unarchiveSession":
            let sid = req.str("sessionId") ?? ""
            archived.removeAll { $0 == sid }
            if method == "workspace/archiveSession" { archived.append(sid); hosts[sid]?.idleStop() }
            workspacesChanged(); ok([:] as J)

        // Sessions
        case "session/list":
            scanDisk()
            let ids = Set(disk.keys).union(hosts.filter { !$0.value.isDraft }.keys)
            ok(["items": ids.map { summary($0) }] as J)
        case "session/create":
            let wid = req.str("workspaceId") ?? ""
            guard let path = workspaces.first(where: { $0.str("workspaceId") == wid })?.str("path") else { fail("not-found", "The workspace is gone."); return }
            try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            // Preset, plan mode, approval and sandbox are set before Ante starts the session.
            var preset = req.str("agentPreset")
            var plan = req["planMode"] as? Bool ?? Presets.planByDefault
            if preset == "plan" { preset = nil; plan = true }
            let opts = SessionHost.Options(preset: preset.flatMap { p in Presets.all().contains { $0.id == p } ? p : nil } ?? Presets.defaultId,
                                           plan: plan,
                                           approval: Access.normalize(req.str("approval")) ?? defaultAccess,
                                           sandbox: Sandbox.normalize(req.str("sandbox")) ?? defaultSandbox)
            createSession(cwd: path, workspace: wid, options: opts, done)
        case "session/prompt":
            guard let h = needHost(req.str("sessionId")) else { return }
            if Team.bot(session: h.id) != nil { Team.sent = 0 }
            h.prompt(req.objs("content"), skill: req.str("skill"), done)
        case "session/cancel":
            hosts[req.str("sessionId") ?? ""]?.cancel()
            ok([:] as J)
        case "session/selectModel":
            guard let h = needHost(req.str("sessionId")) else { return }
            h.selectModel(provider: req.str("provider") ?? "deepseek", model: req.str("model") ?? "", effort: req.str("reasoningEffort"))
            ok([:] as J)
        case "session/fork":
            guard let h = needHost(req.str("sessionId")) else { return }
            h.fork(atSeq: req.int("atSeq"), done)
        case "session/rename":
            let sid = req.str("sessionId") ?? ""
            titles[sid] = req.str("title") ?? ""
            save()
            hosts[sid]?.rename(titles[sid] ?? "")
            projection(sid, "title", title(sid))
            ok([:] as J)
        case "session/updateQueue":
            guard let h = needHost(req.str("sessionId")) else { return }
            h.updateQueue(req.str("itemId") ?? "", req.obj("action") ?? [:])
            ok([:] as J)
        case "session/page":
            ok(["records": [] as [J], "hasMore": false] as J)
        case "session/rewind":
            guard let h = needHost(req.str("sessionId")) else { return }
            switch h.rewind(toSeq: req.int("atSeq") ?? Int.max) {
            case .success(let m): ok(["content": m.obj("data")?.objs("content") ?? [], "seq": m.int("seq") ?? 0] as J)
            case .failure(let e): done(.failure(e))
            }
        case "session/contextReport":
            hosts[req.str("sessionId") ?? ""]?.reportContext()
            ok([:] as J)
        case "session/modelCatalog":
            ok(modelCatalog())
        case "session/pinChapter":
            let sid = req.str("sessionId") ?? ""
            var list = chapters[sid] ?? []
            if let seq = req.int("seq") {
                if list.contains(where: { $0.int("seq") == seq }) { list.removeAll { $0.int("seq") == seq } }
                else { list.append(["seq": seq, "title": req.str("title") ?? "Chapter"]); list.sort { ($0.int("seq") ?? 0) < ($1.int("seq") ?? 0) } }
            }
            chapters[sid] = list
            save()
            projection(sid, "chapters", list)
            ok(["chapters": list] as J)
        case "agentPresets/list":
            let def = Presets.defaultId
            ok(["presets": Presets.all().map { p in
                ["id": p.id, "name": p.name, "description": p.detail, "order": p.order, "isDefault": p.id == def, "builtIn": p.builtIn,
                 "plugins": p.plugins] as J
            }, "planByDefault": Presets.planByDefault] as J)
        case "agentPresets/select":
            guard let h = needHost(args.str("agentId")) else { return }
            if args.str("agentPreset") == "plan" { h.command("/plan on", done); return }
            h.setPreset(args.str("agentPreset") ?? Presets.defaultId)
            ok([:] as J)
        case "agentPresets/setDefault":
            Presets.defaultId = args.str("agentPreset") ?? "standard"
            ok([:] as J)
        case "permissionPresets/catalog":
            ok(["options": Sandbox.all.map { ["value": $0] as J }, "defaultPreset": defaultSandbox,
                "approvals": Access.all.map { ["value": $0] as J }, "defaultApproval": defaultAccess] as J)

        // Commands, skills, references
        case "commands/list":
            ok(commandList(args.str("agentId")))
        case "commands/execute":
            guard let h = needHost(args.str("agentId")) else { return }
            h.command(args.str("line") ?? "", done)
        case "skills/list":
            ok(["skills": skills(for: req.str("sessionId"))] as J)
        case "fileReferences/list":
            let root = cwd(of: args.str("agentId") ?? "") ?? NSHomeDirectory()
            let query = args.str("query") ?? ""
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self = self else { return }
                let found = self.services.fileReferences(root: root, query: query)
                DispatchQueue.main.async { ok(found) }
            }
        case "sessionReferenceResolver/candidates":
            ok([] as [J])
        case "fileUploads/upload":
            let name = (req.str("name") ?? "file").replacingOccurrences(of: "/", with: "_")
            guard let d = req.str("data").flatMap({ Data(base64Encoded: $0) }) else { fail("bad-request", "The file could not be read."); return }
            let id = "up_" + ULID.make()
            do { uploads[id] = (try keepUpload(d, name, id), name) } catch { fail("write-failed", error.localizedDescription); return }
            ok(["receiptId": id] as J)
        case "userQuestions/answer":
            guard let h = needHost(args.str("agentId")) else { return }
            h.answerQuestion(callId: args.str("callId") ?? "", answers: args.obj("answer")?.objs("answers") ?? [])
            ok([:] as J)
        case "goals/create", "goals/edit", "goals/pause", "goals/resume", "goals/complete", "goals/clear":
            guard let h = needHost(args.str("agentId")) else { return }
            h.goal(String(method.dropFirst(6)), objective: req.str("objective"))
            ok([:] as J)

        // Feedback
        case "messageFeedback/list":
            let all = JSONFile.read(data + "/feedback.json") as? J ?? [:]
            let mine = all.obj(req.str("sessionId") ?? "") ?? [:]
            ok(["items": mine.map { k, v -> J in var x = v as? J ?? [:]; x["messageId"] = k; return x }] as J)
        case "messageFeedback/put", "messageFeedback/delete":
            var all = JSONFile.read(data + "/feedback.json") as? J ?? [:]
            let sid = req.str("sessionId") ?? "", mid = req.str("messageId") ?? ""
            var mine = all.obj(sid) ?? [:]
            var version = 0
            if method.hasSuffix("put") {
                version = ((mine.obj(mid)?.int("version")) ?? 0) + 1
                var f: J = ["rating": req.str("rating") ?? "", "version": version, "time": nowMs()]
                if let n = req.str("note") { f["note"] = n }
                mine[mid] = f
            } else { mine[mid] = nil }
            all[sid] = mine
            JSONFile.write(data + "/feedback.json", all)
            ok(["version": version] as J)

        // Account and keys
        case "credentials/describe":
            var out: J = [:]
            for r in args.strs("refs") {
                let k = Compat.keyAlias(r)
                var d: J = ["configured": Keys.get(k) != nil]
                if Keys.get(k) != nil { d["source"] = ProcessInfo.processInfo.environment[k] != nil ? "environment" : "Mieru" }
                out[r] = d
            }
            ok(out)
        case "credentials/set":
            Keys.set(Compat.keyAlias(args.str("ref") ?? req.str("ref") ?? ""), args.str("value") ?? req.str("value"))
            keysChanged(); ok([:] as J)
        case "credentials/unset":
            Keys.set(Compat.keyAlias(args.str("ref") ?? req.str("ref") ?? ""), nil)
            keysChanged(); ok([:] as J)
        case "account/startSignIn":
            startSignIn(args.str("provider") ?? "antix")
            ok([:] as J)
        case "account/cancelSignIn":
            signIn?.terminate()
            ok([:] as J)
        case "account/signOut":
            signOut(args.str("provider") ?? "antix")
            ok([:] as J)
        case "account/getBalance":
            deepSeekBalance(done)

        // Files, previews, terminals, jobs
        case let m where m.hasPrefix("workspaceFiles/") || m.hasPrefix("officeToPdf/") || m.hasPrefix("terminal/") || m.hasPrefix("job/"):
            services.call(m, args, done)

        // Automation
        case let m where m.hasPrefix("schedule/"):
            schedules.call(m, req, done)

        // Settings or MCP servers changed: idle engines restart with them.
        case "engine/reload":
            engineSettingsChanged()
            ok([:] as J)

        // Session log export
        case let m where m.hasPrefix("$export/"):
            let q = args.obj("query") ?? [:]
            let sid = q.str("sessionId") ?? ""
            let to = args.str("to") ?? ""
            let dir = sessionsDir + "/" + sid
            guard exists(dir) else { fail("not-found", "This session has not been saved yet."); return }
            DispatchQueue.global().async {
                try? FileManager.default.removeItem(atPath: to)
                let r = runSync("/usr/bin/ditto", ["-c", "-k", "--keepParent", dir, to])
                DispatchQueue.main.async { r.status == 0 ? ok([:] as J) : fail("export-failed", r.stderr) }
            }

        default:
            if compat.call(method, args, done) { return }
            fail("unsupported", "\(method) is not available in this version of Mieru.")
        }
    }

    // -- streams ------------------------------------------------------------------------

    func open(_ s: RemoteStream) {
        let req = s.args.obj("request") ?? s.args
        switch s.endpoint {
        case "$events":
            eventStreams.append(s)
            s.onCancel = { [weak self, weak s] in self?.eventStreams.removeAll { $0 === s } }
            s.push(["type": "ready", "clientId": "mieru"] as J)
            for w in waterfalls { s.push(w.frame) }
        case "workspace/follow":
            workspaceStreams.append(s)
            s.onCancel = { [weak self, weak s] in self?.workspaceStreams.removeAll { $0 === s } }
            s.push(workspaceFrame())
        case "session/control":
            controlStreams.append(s)
            s.onCancel = { [weak self, weak s] in self?.controlStreams.removeAll { $0 === s } }
            var all: J = [:]
            for id in Set(disk.keys).union(hosts.keys) { all[id] = ["values": projections(id)] as J }
            s.push(["type": "baseline", "value": ["projections": all] as J] as J)
        case "account/watch":
            accountStreams.append(s)
            s.onCancel = { [weak self, weak s] in self?.accountStreams.removeAll { $0 === s } }
            s.push(accountFrame())
        case "session/follow":
            let sid = req.obj("address")?.str("sessionId") ?? req.str("sessionId") ?? ""
            guard let h = host(sid) else { s.finish(APIError(code: "session-not-found", message: "This session no longer exists.")); return }
            h.follow(s)
        default:
            services.open(s)
        }
    }

    // -- team -----------------------------------------------------------------------------

    /// The Secretary's requests under way, by room task.
    var planners: [String: Process] = [:]
    func folder(of b: Bot) -> String? { workspaces.first { $0.str("workspaceId") == b.workspace }?.str("path") }
    private var botStarts: [String: [(Result<SessionHost, APIError>) -> Void]] = [:]
    /// The bot's conversation, started when it has none. One started for a teammate's task
    /// gets the sender's access, so it can do no more than the sender.
    func botHost(_ b: Bot, for sender: Team.Rights? = nil, _ done: @escaping (Result<SessionHost, APIError>) -> Void) {
        if let s = Team.bot(id: b.id)?.session, let h = host(s) { return done(.success(h)) }
        guard let path = folder(of: b) else {
            return done(.failure(APIError(code: "not-found", message: "\(b.name)'s folder is no longer a workspace.")))
        }
        // Two tasks arriving at once share the one conversation being started.
        if botStarts[b.id] != nil { botStarts[b.id]?.append(done); return }
        botStarts[b.id] = [done]
        let o = SessionHost.Options(preset: Presets.defaultId, plan: false,
                                    approval: sender?.approval ?? defaultAccess, sandbox: sender?.sandbox ?? defaultSandbox)
        createSession(cwd: path, workspace: b.workspace, options: o, bot: b) { [weak self] r in
            let waiting = self?.botStarts.removeValue(forKey: b.id) ?? []
            let result: Result<SessionHost, APIError>
            switch r {
            case .failure(let e): result = .failure(e)
            case .success(let v):
                if let h = self?.hosts[(v as? J)?.str("sessionId") ?? ""] { result = .success(h) }
                else { result = .failure(APIError(code: "not-found", message: "The conversation did not start.")) }
            }
            for f in waiting { f(result) }
        }
    }

    // -- sessions -------------------------------------------------------------------------

    private func createSession(cwd: String, workspace: String, options o: SessionHost.Options? = nil, bot: Bot? = nil, _ done: @escaping (Result<Any, APIError>) -> Void) {
        let h = SessionHost(backend: self, cwd: cwd)
        if let o = o { h.configure(o) }
        if let b = bot {
            h.newBot = b.id
            if b.model != nil || b.effort != nil { h.useModel(model(of: b)) }
        }
        h.startNew { [weak self] r in
            guard let self = self else { return }
            switch r {
            case .failure(let e): done(.failure(e))
            case .success(let id):
                self.hosts[id] = h
                self.sessionWorkspace[id] = workspace
                self.options[id] = ["preset": h.preset, "approval": h.access, "sandbox": h.sandbox]
                self.save()
                if let b = bot { Team.update(b.id) { $0.session = id } }
                self.emit("api-session/added", [self.summary(id)])
                self.workspacesChanged()
                done(.success(["sessionId": id] as J))
            }
        }
    }

    /// A session Ante saved under a new id (a fork): it joins the same workspace.
    func adopt(_ id: String, from parent: String, cwd: String) {
        scanDisk(force: true)
        let h = hosts[id] ?? SessionHost(backend: self, id: id, cwd: cwd, meta: disk[id] ?? [:])
        hosts[id] = h
        if let w = sessionWorkspace[parent] { sessionWorkspace[id] = w }
        let base = title(parent)
        if !base.isEmpty { titles[id] = "Fork of " + base }
        if let t = options[parent]?["typed"] { options[id, default: [:]]["typed"] = t }   // a fork keeps its turns' ids
        save()
        emit("api-session/added", [summary(id)])
        workspacesChanged()
    }

    /// Ante wrote or updated a session on disk (after a turn): read its meta again.
    func refreshMeta(_ id: String) {
        if let m = JSONFile.read(sessionsDir + "/" + id + "/meta.json") as? J {
            let isNew = disk[id] == nil
            disk[id] = m
            if isNew { workspacesChanged() }
        }
    }

    /// Keeps an attached file, in a folder of its own. Returns where.
    func keepUpload(_ d: Data, _ name: String, _ id: String) throws -> String {
        let dir = data + "/uploads/" + id
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try d.write(to: URL(fileURLWithPath: dir + "/" + name))
        return dir + "/" + name
    }
    func upload(_ receipt: String) -> (path: String, name: String)? { uploads[receipt] }

    /// The end of every Ante process's stderr, for bug reports.
    func engineLog() -> String {
        hosts.values.map { $0.log }.filter { !$0.isEmpty }.joined(separator: "\n----\n")
    }

    func shutdown() {
        for h in hosts.values { h.terminate() }
        services.shutdown()
        signIn?.terminate()
    }

    // -- models ---------------------------------------------------------------------------

    func providerConfigured(_ p: J) -> Bool {
        if let k = AnteCatalog.keyName(p), Keys.get(k) != nil { return true }
        if let o = AnteCatalog.oauthProfile(p), signedIn.contains(o) { return true }
        // A provider added without a key (Ollama, LM Studio): it is there to be used.
        if AnteCatalog.keyName(p) == nil, AnteCatalog.oauthProfile(p) == nil, let id = p.str("id"),
           CatalogFile.read().obj("providers")?[id] != nil, p.str("base_url") != nil { return true }
        return false
    }

    func modelCatalog() -> J {
        var groups: [J] = []
        let overrides = AnteSettings.read().obj("model_effort") ?? [:]
        for p in AnteCatalog.providers {
            let id = p.str("id") ?? ""
            guard id == "deepseek" || providerConfigured(p) else { continue }
            let models: [J] = p.objs("preferred_models").map { m in
                let mid = m.str("id") ?? ""
                var x: J = ["id": mid, "name": DeepSeekModels.names[mid] ?? mid, "description": m.str("description") ?? ""]
                // Thinking levels: DeepSeek's as dsh named them; others as the catalog lists them.
                var efforts: [J]
                if id == "deepseek" { efforts = DeepSeekModels.efforts }
                else {
                    let ids = (m["supported_efforts"] as? [String]) ?? (m["effort"] != nil ? DeepSeekModels.generic : [])
                    efforts = ids.map { ["id": $0, "name": DeepSeekModels.effortName($0)] as J }
                }
                if !efforts.isEmpty {
                    var def = overrides.str(mid) ?? m.str("effort") ?? efforts[0].str("id") ?? ""
                    if id == "deepseek" { def = def == "min" || def == "low" ? "min" : def == "max" ? "max" : "high" }
                    x["reasoning"] = ["efforts": efforts, "defaultEffort": def] as J
                }
                return x
            }
            guard !models.isEmpty else { continue }
            groups.append(["id": id, "name": p.str("display_name") ?? id, "models": models])
        }
        let d = defaultModel
        return ["groups": groups, "default": ["provider": d.provider, "model": d.model, "effort": d.effort ?? NSNull()] as J, "failures": [] as [J]]
    }

    // -- commands and skills ----------------------------------------------------------------

    func noteSkills(_ list: [J]) { if !list.isEmpty { lastSkills = list } }

    /// Skills turned off in Plugins.
    static func offSkills() -> Set<String> { Set((AnteSettings.read()["exclude_skills"] as? [String]) ?? []) }

    func skills(for session: String?) -> [J] {
        var list = session.flatMap { hosts[$0]?.skills } ?? []
        if list.isEmpty { list = lastSkills }
        var names = Set(list.compactMap { $0.str("name") })
        // Skills on disk that no session has listed yet.
        for d in Skills.dirs(scopePath(session)) {
            let cached: [J]
            if let c = skillDirCache[d], Date().timeIntervalSince(c.at) < 3 {
                cached = c.list
            } else {
                var found: [J] = []
                for n in (try? FileManager.default.contentsOfDirectory(atPath: d)) ?? [] {
                    guard let text = try? String(contentsOfFile: d + "/" + n + "/SKILL.md", encoding: .utf8) else { continue }
                    found.append(["name": n, "description": Skills.frontMatter(text)["description"] ?? "", "scope": d])
                }
                skillDirCache[d] = (Date(), found)
                cached = found
            }
            for s in cached {
                let n = s.str("name") ?? ""
                guard !names.contains(n) else { continue }
                names.insert(n)
                list.append(s)
            }
        }
        let off = Backend.offSkills()
        return list.filter { !off.contains($0.str("name") ?? "") }
    }

    func commandList(_ session: String?) -> [J] {
        var out: [J] = [
            ["name": "compact", "description": "Compact older conversation history"],
            ["name": "context", "description": "Show what fills the context window"],
            ["name": "goal", "description": "Set a goal to work toward, or clear it", "input": ["hint": "condition | clear"] as J],
            ["name": "plan", "description": "Enter or leave plan mode"],
            ["name": "permission", "description": "Switch the sandbox", "input": ["hint": "read-only | workspace-write | danger-full-access"] as J],
            ["name": "approval", "description": "Switch when the agent asks first", "input": ["hint": "ask | auto | allow"] as J],
            ["name": "rewind", "description": "Remove the last exchange from the conversation"],
            ["name": "export", "description": "Download this session log"],
            ["name": "feedback", "description": "Record feedback about this session"],
        ]
        let builtIn = Set(out.compactMap { $0.str("name") })
        for s in skills(for: session) where !builtIn.contains(s.str("name") ?? "") {
            var c: J = ["name": s.str("name") ?? "", "description": s.str("description") ?? "", "skill": true]
            if let h = s.str("argument_hint") { c["input"] = ["hint": h] as J }
            out.append(c)
        }
        return out
    }

    // -- keys, sign-in, balance --------------------------------------------------------------

    func keysChanged() {
        accountChanged()
        // Running sessions keep the keys they started with; idle ones restart with the new ones.
        for h in hosts.values { h.idleStop() }
    }

    func refreshSignIns() {
        guard let bin = AnteEngine.binaryPath() else { return }
        DispatchQueue.global().async { [weak self] in
            let r = runSync(bin, ["auth", "list", "--json"], env: AnteEngine.environment())
            var found = Set<String>()
            for c in (parseJSON(r.stdout) as? J)?.objs("credentials") ?? [] {
                let text = jsonText(c)
                for p in ["antix", "anthropic", "openai"] where text.contains("oauth:\(p)") || (text.contains("oauth") && text.contains("\"\(p)")) { found.insert(p) }
            }
            DispatchQueue.main.async {
                guard let self = self else { return }
                if found != self.signedIn { self.signedIn = found; self.accountChanged() }
            }
        }
    }

    func startSignIn(_ provider: String) {
        guard signIn == nil, let bin = AnteEngine.binaryPath() else { return }
        signInProvider = provider
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = ["auth", "login", provider]
        var env = ProcessInfo.processInfo.environment
        for (k, v) in AnteEngine.environment() { env[k] = v }
        p.environment = env
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        p.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async {
                self?.signIn = nil
                self?.signInState = "idle"
                self?.refreshSignIns()
                self?.accountChanged()
            }
        }
        do { try p.run(); signIn = p; signInState = "pending"; accountChanged() } catch { signInState = "idle" }
    }

    func signOut(_ provider: String) {
        guard let bin = AnteEngine.binaryPath() else { return }
        DispatchQueue.global().async { [weak self] in
            _ = runSync(bin, ["auth", "logout", provider], env: AnteEngine.environment())
            DispatchQueue.main.async { self?.signedIn.remove(provider); self?.accountChanged(); self?.refreshSignIns() }
        }
    }

    /// DeepSeek's own balance endpoint, with the stored key.
    func deepSeekBalance(_ done: @escaping (Result<Any, APIError>) -> Void) {
        guard let key = Keys.get("DEEPSEEK_API_KEY") else { done(.failure(APIError(code: "credentials-missing", message: "No DeepSeek API key."))); return }
        let base = ProcessInfo.processInfo.environment["DEEPSEEK_BASE_URL"] ?? "https://api.deepseek.com"
        guard let url = URL(string: base.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/user/balance") else { return }
        var r = URLRequest(url: url, timeoutInterval: 15)
        r.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        URLSession.shared.dataTask(with: r) { [weak self] d, resp, err in
            DispatchQueue.main.async {
                guard let d = d, (resp as? HTTPURLResponse)?.statusCode == 200, let j = try? JSONSerialization.jsonObject(with: d) as? J else {
                    done(.failure(APIError(code: "balance-failed", message: err?.localizedDescription ?? "DeepSeek did not return a balance.")))
                    return
                }
                func num(_ v: Any?) -> Double { (v as? Double) ?? Double((v as? String) ?? "") ?? 0 }
                let balances: [J] = j.objs("balance_infos").map { b in
                    ["currency": b.str("currency") ?? "", "total": num(b["total_balance"]),
                     "granted": num(b["granted_balance"]), "toppedUp": num(b["topped_up_balance"])] as J
                }
                let history = self?.recordBalance(balances) ?? []
                done(.success(["available": j["is_available"] as? Bool ?? true, "balances": balances, "history": history] as J))
            }
        }.resume()
    }

    /// Each reading, kept for the balance chart in Settings: one point per currency at most
    /// every ten minutes, the last 90 days.
    private func recordBalance(_ balances: [J]) -> [J] {
        let path = data + "/balance-history.json"
        var all = (JSONFile.read(path) as? [J]) ?? []
        let now = Date().timeIntervalSince1970
        for b in balances {
            let cur = b.str("currency") ?? ""
            let total = b.num("total") ?? 0
            if let i = all.lastIndex(where: { $0.str("c") == cur }), now - (all[i].num("t") ?? 0) < 600 {
                all[i] = ["t": now, "c": cur, "v": total]
            } else {
                all.append(["t": now, "c": cur, "v": total])
            }
        }
        all.removeAll { now - ($0.num("t") ?? 0) > 90 * 86400 }
        JSONFile.write(path, all)
        return all
    }

    /// Reads the balance every hour while Mieru runs, so the chart has points between visits.
    func startBalanceWatch() {
        balanceTimer?.invalidate()
        guard Keys.get("DEEPSEEK_API_KEY") != nil else { return }
        deepSeekBalance { _ in }
        balanceTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            self?.deepSeekBalance { _ in }
        }
    }
    private var balanceTimer: Timer?

    // -- the Mieru MCP server Ante starts for every session --------------------------------------

    /// ANTE_HOME/mcp.json names Mieru itself as an MCP server (present_files, schedules).
    /// Settings, skills or MCP servers changed: idle engines restart with them.
    func engineSettingsChanged() {
        for h in hosts.values { h.idleStop() }
        writeMCPConfig()
    }

    func writeMCPConfig() {
        guard let exe = Bundle.main.executablePath else { return }
        let path = AnteEngine.home() + "/mcp.json"
        var cfg = JSONFile.read(path) as? J ?? [:]
        var servers = cfg.obj("mcpServers") ?? [:]
        servers["mieru"] = ["command": exe, "args": ["--mcp-server", "--session", "${session_id}"],
                            "env": ["MIERU_DATA": data]] as J
        cfg["mcpServers"] = servers
        JSONFile.write(path, cfg)
    }
}

enum Skills {
    /// Where skills are kept: for every session, then the folder's own.
    static func dirs(_ folder: String?) -> [String] {
        [AnteEngine.home() + "/skills", NSHomeDirectory() + "/.claude/skills", NSHomeDirectory() + "/.agents/skills"]
            + (folder.map { c in [".ante", ".claude", ".agents"].map { c + "/" + $0 + "/skills" } } ?? [])
    }
    /// A skill's own file; also of those that come with Ante.
    static func file(_ name: String, in folder: String?) -> String? {
        guard !name.contains("/") else { return nil }
        return (dirs(folder) + [AnteEngine.home() + "/.system/skills"]).map { $0 + "/" + name + "/SKILL.md" }.first { FileManager.default.fileExists(atPath: $0) }
    }

    /// name/description from a SKILL.md front matter.
    static func frontMatter(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        let lines = text.components(separatedBy: "\n")
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else { return out }
        for l in lines.dropFirst() {
            if l.trimmingCharacters(in: .whitespaces) == "---" { break }
            guard let c = l.firstIndex(of: ":") else { continue }
            let k = l[..<c].trimmingCharacters(in: .whitespaces)
            var v = l[l.index(after: c)...].trimmingCharacters(in: .whitespaces)
            if v.hasPrefix("\""), v.hasSuffix("\""), v.count >= 2 { v = String(v.dropFirst().dropLast()) }
            out[k] = v
        }
        return out
    }
}

// ---------------------------------------------------------------------------
// One session: its log, and its Ante process while it is in use.
// ---------------------------------------------------------------------------

final class SessionHost {
    private(set) var id: String
    let cwd: String
    private unowned let backend: Backend
    private(set) var records: [J] = []
    private var seq = 0
    private var historyLoaded = false
    private var engine: AnteEngine?
    private var ready = false
    private var waiting: [() -> Void] = []
    private var skipping = false
    private var skipUntil: String?
    /// The id Ante saves this session under, when it differs from Mieru's: a session that was
    /// never saved is started afresh when it cannot be resumed, and Ante gives it a new id.
    private(set) var anteId: String?
    /// The bot this session is being started for, until it has an id of its own.
    var newBot: String?
    /// The teammate waiting for the answer of the turn that is running.
    private var teamFrom: String?
    var bot: Bot? { id.isEmpty ? newBot.flatMap { Team.bot(id: $0) } : Team.bot(session: id) }
    var waitingForUser: Bool { approvals != nil || question != nil }
    var lastReply: String { translator.lastReply }
    var rights: Team.Rights { Team.Rights(approval: access, sandbox: sandbox, folder: cwd, plan: planMode) }
    /// A bot's model: unlike a choice in the composer, not the default for new sessions.
    func useModel(_ m: (provider: String, model: String, effort: String?)) {
        model = m
        pendingModel = true
        set("modelSelection", ["next": ["provider": m.provider, "model": m.model, "reasoningEffort": m.effort ?? NSNull()] as J] as J)
        if engine != nil && ready && !running { applyModel() }
    }
    /// Files presented since the last turn began.
    var lastFiles: [String] {
        let turn = records.lastIndex { $0.str("type") == "turn/start" } ?? 0
        return records[turn...].filter { $0.str("type") == "deliverables/presented" }.flatMap { $0.obj("data")?.objs("files") ?? [] }.compactMap { $0.str("path") }.map { p in
            let p = (p as NSString).expandingTildeInPath
            return p.hasPrefix("/") ? p : (cwd as NSString).appendingPathComponent(p)
        }
    }

    /// Room tasks whose turn ended while something is still to come: teammates at work on parts
    /// of it (how many), and the files made for it so far.
    private var owed: [String: (helpers: Int, files: [String])] = [:]
    /// The room task whose plan the user has not approved yet.
    private var planFor: String?
    /// The latest turn was a room's, which says itself when it is answered.
    private(set) var forRoom = false
    /// This turn handed a teammate a part of it. Returns the room task it is for, if it is for one.
    func handedOver() -> String? {
        guard let t = teamFrom, t.hasPrefix(Rooms.tag) else { return nil }
        owed[t, default: (0, [])].helpers += 1
        return t
    }
    /// A teammate is done with its part. False when the room no longer waits for the whole.
    func helped(_ task: String, stopped: Bool) -> Bool {
        guard let o = owed[task] else { return false }
        owed[task]?.helpers -= 1
        // Stopped, so no message comes to carry on from: the task ends here.
        if stopped, o.helpers <= 1, teamFrom != task, !queue.contains(where: { $0.str("from") == task }) {
            owed[task] = nil
            backend.roomReply(self, task, ["kind": "interrupted"])
        }
        return true
    }
    /// A room no longer waits for `task`: what is lined up for it goes, and its turn stops.
    func drop(_ task: String) {
        func isIt(_ f: String?) -> Bool { f == task || f?.hasSuffix(">" + task) == true }
        owed[task] = nil
        if planFor == task { planFor = nil }
        if queue.contains(where: { isIt($0.str("from")) }) { queue.removeAll { isIt($0.str("from")) }; publishQueue() }
        if isIt(teamFrom) { teamFrom = nil; cancel() }
    }
    /// The answer to the turn that ended, unless more is to come first.
    private func answerTeam(_ to: String, _ reason: J) {
        guard to.hasPrefix(Rooms.tag) else { return backend.teamReply(self, to: to, reason) }
        let done = reason.str("kind") == "completed", files = (owed[to]?.files ?? []) + lastFiles
        let plan = done && planMode && !lastReply.isEmpty
        if done, plan || (owed[to]?.helpers ?? 0) > 0 || queue.contains(where: { $0.str("from") == to }) {
            owed[to] = (owed[to]?.helpers ?? 0, files)
            if plan { planFor = to }
            return
        }
        owed[to] = nil
        backend.roomReply(self, to, reason, files: files)
    }
    /// The message could not be run at all.
    private func notStarted(_ why: String) {
        notice(why, error: true)
        if let to = teamFrom { teamFrom = nil; answerTeam(to, ["kind": "error", "message": why]) }
    }
    func stopTeamWork() {
        queue.removeAll { $0["team"] as? Bool == true }
        publishQueue()
        teamFrom = nil
        cancel()
    }
    /// Ante writes a session to disk with its first message; until then it cannot be resumed.
    private var saved: Bool { !id.isEmpty && FileManager.default.fileExists(atPath: backend.sessionsDir + "/" + (anteId ?? id)) }
    private var translator = AnteTranslator()
    private var followers: [RemoteStream] = []
    private var attempt: (id: String, chunks: [J])?
    private var idleTimer: Timer?
    private var isNew = false
    var isDraft: Bool { isNew && id.isEmpty }

    var projections: J = [:]
    private var queue: [J] = []
    var queued: Int { queue.count }
    func isQueued(_ text: String) -> Bool { queue.contains { $0.objs("content").first?.str("text")?.hasSuffix(text) == true } }
    private var approvals: (turn: String, ids: [String], answers: [String: String])?
    private var question: (turn: String, callId: String)?
    /// Approval: strict (Always Ask), auto (Auto Mode) or yolo (Always Allow).
    private(set) var access: String
    /// Where the agent may write: read-only, workspace-write or danger-full-access.
    private(set) var sandbox: String
    /// The sandbox to go back to when this turn ends: Full Access was allowed for the turn only.
    private var afterTurn: String?
    /// Whether this turn already asked for that.
    private var offered = false
    private let shellId = ULID.make()
    /// The agent preset: which built-in plugins it has.
    private(set) var preset: String
    private var model: (provider: String, model: String, effort: String?)?
    private var pendingModel = false
    private var planMode = false
    var inPlanMode: Bool { planMode }
    private var goalText: String?
    private(set) var blank = false
    private(set) var updatedAt: Double
    private(set) var title: String?
    private(set) var skills: [J] = []
    private var turns = 0
    private var outline: [J] = []

    var running: Bool { translator.running }

    /// A new session: its id comes from Ante.
    init(backend: Backend, cwd: String) {
        self.backend = backend
        self.cwd = cwd
        id = ""
        isNew = true
        blank = true
        access = backend.defaultAccess
        sandbox = backend.defaultSandbox
        preset = Presets.defaultId
        planMode = Presets.planByDefault
        updatedAt = nowMs()
        historyLoaded = true
        model = backend.defaultModel
        wire()
    }

    /// A saved session.
    init(backend: Backend, id: String, cwd: String, meta: J) {
        self.backend = backend
        self.id = id
        self.cwd = cwd
        let o = backend.options[id] ?? [:]
        access = Access.normalize(o.str("approval")) ?? backend.defaultAccess
        sandbox = Sandbox.normalize(o.str("sandbox")) ?? backend.defaultSandbox
        preset = o.str("preset") ?? Presets.defaultId
        updatedAt = AnteEngine.time(meta.str("last_active_time") ?? meta.str("started_time"))
        title = meta.str("title")
        if let p = meta.str("provider"), let m = meta.str("model") { model = (p, m, nil) }
        wire()
    }

    // -- the log -------------------------------------------------------------------------

    /// Turns hidden because Ante could not rewind to them (it never kept a turn stopped before
    /// the model answered). Kept with the session's options, so they stay hidden.
    private var hiddenTurns: Set<String> { Set((backend.options[id]?["hiddenTurns"] as? [String]) ?? []) }
    private var hidingTurn = false

    private func append(_ type: String, _ data: J, _ time: Double, broadcast: Bool = true) {
        if type == "user/message" { hidingTurn = data.str("turnId").map { hiddenTurns.contains($0) } ?? false }
        if hidingTurn { return }
        seq += 1
        let rec: J = ["type": type, "seq": seq, "time": time, "data": data]
        records.append(rec)
        if type == "user/message" {
            turns += 1
            let text = (data.objs("content").first { $0.str("type") == "text" }?.str("text") ?? "")
            outline.append(["seq": seq, "prompt": String(text.prefix(200))])
        }
        guard broadcast else { return }
        for f in followers { f.push(["type": "event", "event": rec] as J) }
        if type == "user/message" { set("turnOutline", outline) }
    }

    /// One line of events.jsonl, read and trimmed (off the main thread when it can be).
    private typealias LogEntry = (event: Any, parent: String?, time: Double)

    /// Reads events.jsonl. Tool results can be megabytes (pictures as base64, whole files);
    /// the conversation shows at most a screenful of them, so they are cut while reading.
    /// Ante keeps the full results; only what Mieru shows is shorter.
    ///
    /// The trimmed copy is kept in Mieru's data folder with how far into the log it reached.
    /// Ante only appends to the log, so the next open reads the copy and just the new lines.
    private static func readLog(_ path: String, cache: String) -> [LogEntry]? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path), let size = (attrs[.size] as? NSNumber)?.uint64Value else { return nil }
        var out: [LogEntry] = []
        var from: UInt64 = 0
        if let cached = FileManager.default.contents(atPath: cache) {
            var first = true
            for line in cached.split(separator: UInt8(ascii: "\n")) {
                guard let j = (try? JSONSerialization.jsonObject(with: line)) as? J else { continue }
                if first {
                    first = false
                    guard j.int("v") == 1, let n = (j["size"] as? NSNumber)?.uint64Value, n <= size else { out = []; break }
                    from = n
                    continue
                }
                if let e = j["e"] { out.append((e, j["p"] as? String, j.num("t") ?? 0)) }
            }
            if from == 0 { out = [] }
        }
        guard let h = FileHandle(forReadingAtPath: path) else { return out.isEmpty ? nil : out }
        defer { h.closeFile() }
        h.seek(toFileOffset: from)
        let data = h.readDataToEndOfFile()
        var added: [LogEntry] = []
        var start = data.startIndex
        var consumed = 0
        let nl = UInt8(ascii: "\n")
        // Whole lines only: Ante may be halfway through writing the last one.
        while start < data.endIndex, let end = data[start...].firstIndex(of: nl) {
            if end > start, let msg = (try? JSONSerialization.jsonObject(with: data[start..<end])) as? J, var ev = msg["event"] {
                if end - start > AnteTranslator.longText { ev = AnteTranslator.trimmed(ev) }
                added.append((ev, msg["parent"] as? String, AnteEngine.time(msg["timestamp"] as? String)))
            }
            start = data.index(after: end)
            consumed = start - data.startIndex
        }
        out += added
        if consumed > 0 { writeLogCache(cache, out, size: from + UInt64(consumed)) }
        return out
    }

    private static func writeLogCache(_ path: String, _ entries: [LogEntry], size: UInt64) {
        var lines: [Data] = []
        guard let head = try? JSONSerialization.data(withJSONObject: ["v": 1, "size": size]) else { return }
        lines.append(head)
        for e in entries {
            var j: J = ["e": e.event, "t": e.time]
            if let p = e.parent { j["p"] = p }
            if let d = try? JSONSerialization.data(withJSONObject: j) { lines.append(d) }
        }
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        var all = Data()
        for l in lines { all.append(l); all.append(UInt8(ascii: "\n")) }
        try? all.write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    private var logPath: String { backend.sessionsDir + "/" + id + "/events.jsonl" }
    private var logCache: String { mieruDataDir() + "/history/" + id + ".jsonl" }

    private func applyHistory(_ entries: [LogEntry]) {
        hidingTurn = false
        let t = AnteTranslator()
        t.typed = { [weak self] in self?.typed($0) }
        t.record = { [weak self] type, data, time in self?.append(type, data, time, broadcast: false) }
        t.onTodos = { [weak self] todos in self?.projections["todos"] = todos }
        for e in entries {
            if let rw = (e.event as? J)?.obj("SessionRewound"), let to = rw.str("to") { rewound(to); continue }
            t.handle(e.event, parent: e.parent, time: e.time, live: false)
        }
        // A turn cut off by a quit has no end in the log.
        t.abandon("Stopped: Mieru closed before this turn finished. Send a message to carry on.", kind: "interrupted")
        hidingTurn = false
        projections["turnOutline"] = outline
        projections["sessionStats"] = ["turns": turns, "toolCalls": t.toolCalls] as J
        if let c = t.sessionInfo.str("title") { title = c }
    }

    private func loadHistory() {
        guard !historyLoaded else { return }
        historyLoaded = true
        guard let entries = SessionHost.readLog(logPath, cache: logCache) else { return }
        applyHistory(entries)
    }

    private var historyWaiters: [() -> Void]?
    /// Runs `then` once the history is in, reading it on a background queue the first time,
    /// so opening a long session never stalls the window.
    private func withHistory(_ then: @escaping () -> Void) {
        if historyLoaded { then(); return }
        if historyWaiters != nil { historyWaiters?.append(then); return }
        historyWaiters = [then]
        let path = logPath, cache = logCache
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let entries = SessionHost.readLog(path, cache: cache)
            DispatchQueue.main.async {
                guard let self = self else { return }
                if !self.historyLoaded {
                    self.historyLoaded = true
                    if let entries = entries { self.applyHistory(entries) }
                }
                let waiters = self.historyWaiters ?? []
                self.historyWaiters = nil
                waiters.forEach { $0() }
            }
        }
    }

    /// Drops the input `to` and everything after it.
    private func rewound(_ to: String) {
        guard let i = records.firstIndex(where: { $0.str("type") == "user/message" && $0.obj("data")?.str("turnId") == to }) else { return }
        records.removeSubrange(i...)
        outline.removeAll { ($0.int("seq") ?? 0) >= (records.last?.int("seq") ?? 0) + 1 }
        turns = records.filter { $0.str("type") == "user/message" }.count
    }

    func follow(_ s: RemoteStream) {
        followers.append(s)
        s.onCancel = { [weak self, weak s] in self?.followers.removeAll { $0 === s } }
        withHistory { [weak self, weak s] in
            guard let self = self, let s = s, self.followers.contains(where: { $0 === s }) else { return }
            self.pushSnapshot(s)
        }
    }

    private func pushSnapshot(_ s: RemoteStream) {
        var attempts: [J] = []
        if let a = attempt { attempts.append(["attemptId": a.id, "chunks": a.chunks]) }
        s.push(["type": "snapshot", "header": ["sessionId": id, "cwd": cwd] as J, "cursor": seq, "hasMore": false,
                "records": records.map { ["event": $0] as J }, "assistantStream": ["attempts": attempts] as J] as J)
    }

    private func set(_ key: String, _ value: Any?) {
        projections[key] = value ?? NSNull()
        guard !id.isEmpty else { return }
        backend.projection(id, key, value)
    }

    // -- the process --------------------------------------------------------------------------

    private func typed(_ turn: String) -> String? { (backend.options[id]?["typed"] as? J)?.str(turn) }

    private func wire() {
        translator.typed = { [weak self] in self?.typed($0) }
        translator.record = { [weak self] type, data, time in self?.append(type, data, time) }
        translator.stream = { [weak self] frame in self?.liveFrame(frame) }
        translator.onChange = { [weak self] in self?.infoChanged() }
        translator.onPause = { [weak self] turn, reason in self?.paused(turn, reason) }
        translator.onResume = { [weak self] in self?.clearQuestion() }
        translator.onNotice = { [weak self] text, error in self?.notice(text, error: error) }
        translator.onCompacted = { [weak self] in self?.tellAgain() }
        translator.onTodos = { [weak self] todos in self?.set("todos", todos) }
        translator.beforeTurnEnd = { [weak self] in self?.presentFallback() }
        translator.onTurnEnd = { [weak self] reason in self?.turnEnded(reason) }
        translator.onToolEnd = { [weak self] name, text in
            if name.hasPrefix("mcp__mieru__schedule") { self?.backend.schedules.reload() }
            if name == "Bash", text.contains("Operation not permitted") || text.contains("EPERM") { self?.offerFullAccess() }
        }
        translator.onContextReport = { [weak self] r in
            guard let self = self else { return }
            var b: J = [:]
            for (k, label) in [("system_prompt_tokens", "systemPrompt"), ("system_tools_tokens", "tools"), ("mcp_tools_tokens", "mcpTools"),
                               ("memory_tokens", "memory"), ("skills_tokens", "skills"), ("messages_tokens", "messages")] {
                if let n = r.num(k) { b[label] = n }
            }
            let used = r.num("used_tokens") ?? 0, limit = r.num("limit_tokens") ?? 0
            // The context popover under the message box reads this; /context also says it.
            var full = b
            full["used"] = used
            full["limit"] = limit
            if let n = r.num("compact_buffer_tokens") { full["compactBuffer"] = n }
            full["skillCount"] = self.translator.extensions.objs("skills").count
            full["mcpServers"] = self.translator.extensions.objs("mcp_servers").map { $0.str("name") ?? "" }
            full["subagents"] = self.translator.extensions.objs("subagents").count
            full["at"] = nowMs()
            self.set("contextBreakdown", full)
            guard self.contextNotice else { return }
            self.contextNotice = false
            self.notice("Context: \(formatTokens(used)) of \(formatTokens(limit)) used. " +
                         b.sorted { $0.key < $1.key }.map { "\(humanize($0.key)) \(formatTokens(($0.value as? NSNumber)?.doubleValue ?? 0))" }.joined(separator: ", "), error: false)
        }
    }

    private func liveFrame(_ f: J) {
        switch f.str("type") {
        case "start": attempt = (f.str("attemptId") ?? "", [])
        case "chunk": if let c = f.obj("chunk") { attempt?.chunks.append(c) }
        default: attempt = nil
        }
        for s in followers { s.push(["type": "assistant-stream", "frame": f] as J) }
    }

    private func infoChanged() {
        let info = translator.sessionInfo
        if let t = info.str("title"), !t.isEmpty, t != title {
            title = t
            set("title", backend.title(id))
        }
        let sk = translator.extensions.objs("skills")
        if !sk.isEmpty { skills = sk; backend.noteSkills(sk) }
        if let m = info.obj("model")?.str("id"), let p = info.obj("provider")?.str("id") {
            set("modelSelection", ["lastUsed": ["provider": p, "model": m, "reasoningEffort": model?.effort ?? NSNull()] as J,
                                   "next": pendingModel ? ["provider": model?.provider ?? p, "model": model?.model ?? m, "reasoningEffort": model?.effort ?? NSNull()] as J : NSNull()] as J)
        }
        let u = translator.usage
        if !u.isEmpty {
            let input = u["input_tokens"] ?? 0, read = u["cache_read_tokens"] ?? 0
            set("tokenUsage", ["uncachedInputTokens": max(0, input - read), "cacheReadTokens": read,
                               "cacheWriteTokens": u["cache_write_tokens"] ?? 0, "outputTokens": u["output_tokens"] ?? 0] as J)
        }
        let c = translator.context
        if let limit = c.num("limit_tokens") { set("contextPressure", ["contextWindow": limit, "pressureTokens": c.num("used_tokens") ?? 0] as J) }
        if !id.isEmpty { backend.sessionChanged(id, running: running) }
    }

    func notice(_ text: String, error: Bool) {
        append(error ? "llm/error" : "notice", error ? ["error": ["message": text] as J] : ["message": text], nowMs())
    }

    private func startEngine() throws -> AnteEngine {
        let e = AnteEngine()
        e.onEvent = { [weak self, weak e] ev, parent, time in
            guard let self = self, self.engine === e else { return }
            self.event(ev, parent, time)
        }
        e.onExit = { [weak self, weak e] code in
            guard let self = self, self.engine === e else { return }
            self.engine = nil
            self.ready = false
            self.lastLog = e?.log ?? ""
            let tail = (e?.log ?? "").split(separator: "\n").suffix(6).joined(separator: "\n")
            if self.translator.running {
                self.translator.abandon("Ante stopped (exit \(code)).\n" + tail)
            }
            if !self.waiting.isEmpty {
                self.waiting = []
                self.inputWaiting = false
                self.notStarted("Ante could not start this session (exit \(code)).\n" + tail)
            }
            if !self.id.isEmpty { self.backend.sessionChanged(self.id, running: false) }
        }
        SessionHost.ensureFileRules()
        var extra: [String: String] = [:]
        // Never start without the wrapper: commands would run with no sandbox at all.
        // Planning changes nothing, and neither may the commands of a subagent it asks.
        guard let w = Sandbox.shell(planMode ? Sandbox.readOnly : sandbox, root: cwd, session: shellId) else {
            throw APIError(code: "sandbox-unavailable", message: "Mieru could not set up the sandbox, so the session was not started.")
        }
        extra["ANTE_BASH"] = w
        // Read by Mieru's tool server, which Ante starts: the team tools are a bot's only.
        if let b = bot { extra["MIERU_BOT"] = b.id }
        asksBash = bot != nil && access == Access.auto && SessionHost.bashRule()
        if asksBash { extra["ANTE_PROFILE"] = SessionHost.botProfile }
        try e.start(cwd: cwd, extra: extra)
        engine = e
        return e
    }

    /// Sends one operation; the first one after a resume marks where its replay ends.
    @discardableResult
    private func send(_ op: Any) -> String? {
        guard let e = engine else { return nil }
        let opId = e.send(op)
        if skipping && skipUntil == nil { skipUntil = opId }
        idleTimer?.invalidate()
        return opId
    }

    private var planTools: [String] { ["Read", "Glob", "Grep", "WebFetch", "WebSearch", "AskUser", "Agent", "TodoWrite"]
        // Planning may look at pages, not act on them.
        + ["open", "read", "scroll", "wait", "screenshot", "tabs", "back"].map { "mcp__mieru__browser_" + $0 } + ["mcp__mieru__deck_preview", "mcp__mieru__creation_guide", "mcp__mieru__creation_read"] }

    /// Ante's permission mode for this approval and sandbox. Ante's yolo skips every ask
    /// rule, so it is used only when nothing is to be checked: Always Allow with Full Access.
    var anteMode: String {
        // A bot just set to Auto keeps the strict engine until that is replaced by one with the rule for commands.
        if access == Access.ask || access == Access.auto && bot != nil && !asksBash { return Access.ask }
        if access == Access.full && sandbox == Sandbox.full { return Access.full }
        return Access.auto
    }

    private var botNote: String { bot.map { Team.note($0, folder: cwd) } ?? "" }

    // Ante keeps the instructions a session began with, also when it is resumed with others. So what
    // changed since (the sandbox; a bot's name, job or skills) goes along, unseen, with the next message.
    private var standing: String { (sandbox == Sandbox.full ? "Sandbox: Full Access. Commands and file tools can write anywhere." : SessionHost.sandboxNote(sandbox, cwd)) + botNote }
    private static func mark(_ s: String) -> String { String(s.utf8.reduce(UInt64(5381)) { $0 &* 33 &+ UInt64($1) }, radix: 36) }
    private func began() { for k in ["standing", "began"] { backend.setOption(id, k, SessionHost.mark(standing)) } }
    /// The message that told of a change may be gone (summed up, or taken back): it is told again.
    private func tellAgain() { if let b = backend.options[id]?["began"] { backend.setOption(id, "standing", b) } }
    private func news() -> String {
        let now = SessionHost.mark(standing), told = backend.options[id]?["standing"] as? String
        if told == now { return "" }
        backend.setOption(id, "standing", now)
        // A session from before this was kept track of: only skills are surely new to it.
        if told == nil && bot?.skills == nil { return "" }
        return UserText.hidden("Changed since this conversation began; it replaces what you were told before: " + standing.trimmingCharacters(in: .whitespacesAndNewlines)) + "\n"
    }

    /// The preset's tools and prompt, as StartSession and ResumeSession take them.
    private func toolOptions() -> J {
        let t = Presets.ante(Presets.preset(preset), sandbox: sandbox)
        var r: J = ["append_system_prompt": SessionHost.mieruPrompt + SessionHost.sandboxNote(sandbox, cwd) + (t.prompt.isEmpty ? "" : "\n\n" + t.prompt) + botNote]
        if !t.include.isEmpty { r["include_tools"] = t.include }
        if !t.exclude.isEmpty { r["exclude_tools"] = t.exclude }
        if planMode { r["tools"] = (planTools + (bot == nil ? [] : ["mcp__mieru__team_list"])).filter { !t.exclude.contains($0) } }
        return r
    }

    static func sandboxNote(_ sandbox: String, _ root: String) -> String {
        switch sandbox {
        case Sandbox.readOnly:
            return "\n\nSandbox: Read Only. You can read files and run commands, but nothing can write files; do not try to work around it. Say what you would change instead."
        case Sandbox.workspace:
            return "\n\nSandbox: Workspace Write. Commands and file tools can write only inside \(root) and temporary folders; writes elsewhere fail or need the user's approval. When a command fails with 'Operation not permitted', Mieru asks the user to allow it: say what you need to write and why, and do not look for a way around the sandbox."
        default: return ""
        }
    }

    private func sessionRequest() -> J {
        var r: J = ["cwd": cwd, "permission_mode": anteMode, "save_session": true]
        for (k, v) in toolOptions() { r[k] = v }
        if let m = model {
            r["provider"] = m.provider
            r["model"] = m.model
            if let e = m.effort { r["effort"] = e }
        }
        return r
    }

    static let mieruPrompt = """
    You are running inside Mieru, a macOS app. When you create or change files the user should look at \
    (documents, PDFs, images, spreadsheets, slides, reports, archives), call mcp__mieru__present_files \
    with their absolute paths at the end of your turn, so they appear as cards the user can open; Mieru shows \
    them in its side panel. Never open files in other apps yourself (no `open`, `xdg-open`, `osascript`, \
    `qlmanage` or launching Excel, Word, Numbers, Preview or a browser): that takes the user out of Mieru \
    while you work. Never run a script that puts a window on the screen either, such as Swift or Python drawing a \
    page to picture it. If you need to check a document you made, read it with a script instead. \
    For a presentation, unless the user asks for PowerPoint, write a Mieru deck (`<title>.deck.json`); for a diagram, \
    map, plan or brainstorm the user will rearrange, a Mieru whiteboard (`<title>.board.json`). Before the first one \
    you make, call mcp__mieru__creation_guide: its format is whole and current, so never study Mieru's app, source or \
    other decks to learn it, even when a memory names such a file. Write the file with your file tools, then \
    present_files it: it opens in Mieru Creation, where the user edits, comments and exports. Change one with \
    mcp__mieru__creation_read and creation_edit, only what changes, never by writing it again or reading it whole. \
    The deck is the whole presentation: never make an HTML page beside it or instead of it, also when a skill, a \
    memory or an older file does so, unless the user asks for HTML in this conversation. A skill about animation or \
    design is advice for the deck. Write it yourself, not through a subagent, which cannot look at it. Look at \
    slides with mcp__mieru__deck_preview and fix what you see; never draw them with a browser or a script of your own, \
    also when it fails: then say that you could not look. If a command of yours must run Chrome for something else, \
    leave HOME as it is and pass --use-mock-keychain and a --user-data-dir in a temporary folder, or macOS asks the \
    user about their keychain. A deck stands still unless the user asks for animation, motion or slides that build \
    up: "transition":"none" on every slide and no "anim", "delay", "click", "until", "by" or "morph" at all; a skill, \
    a memory, an older deck or a wish for a good-looking deck is not such a request. \
    To run something later or on a schedule, use mcp__mieru__schedule_create. \
    Never search the whole home folder, its Library or the whole disk (Glob, Grep, find, grep -r, ls -R): macOS \
    would ask the user for their music, photos and contacts. Mieru refuses such searches itself, which reads as \
    "denied by user". Search a folder you can name, or find a file by name with `mdfind -name`. \
    To use the web as a person would (open a page, read it, click, fill in a form, follow a procedure the \
    user asked for), use the mcp__mieru__browser_* tools: they drive Mieru's Browser panel while the user \
    watches your cursor. Ask the user before anything that buys, pays, sends, posts, deletes or signs in, \
    and let them type passwords and other secrets themselves. \
    A command the user should run themselves goes alone in its own ```bash block, on one line, without a prompt \
    sign or its output: it gets a Run button. \
    The user works in Mieru's window, not in a terminal: never tell them to run `ante` commands, open a \
    terminal, or start a new session to use something. Skills and MCP servers you add are reloaded by \
    Mieru within seconds and work in this same session; say they are ready. Point to Mieru's own controls \
    instead: the / menu for skills and commands, Session > Plugins for plugins and MCP servers (Mieru \
    handles their sign-in), Settings for providers and API keys. When a remote MCP server needs OAuth \
    sign-in, ask the user to add it from Session > Plugins rather than starting a sign-in flow yourself.
    """

    /// A new session: StartSession, then the id Ante gives it.
    func startNew(_ done: @escaping (Result<String, APIError>) -> Void) {
        do { _ = try startEngine() } catch { done(.failure(error as? APIError ?? APIError(code: "ante-start", message: error.localizedDescription))); return }
        var answered = false
        waiting.append { [weak self] in
            guard let self = self, !answered else { return }
            answered = true
            self.began()
            done(.success(self.id))
        }
        send(["StartSession": sessionRequest()])
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
            guard !answered else { return }
            answered = true
            self?.terminate()
            done(.failure(APIError(code: "ante-timeout", message: "Ante did not start a session.")))
        }
    }

    /// Runs `then` once this session's Ante process is ready, resuming it if needed.
    private func ensureEngine(_ then: @escaping () -> Void) {
        if engine != nil && ready { then(); return }
        waiting.append(then)
        guard engine == nil else { return }
        loadHistory()
        do { _ = try startEngine() } catch {
            waiting = []
            inputWaiting = false
            notStarted((error as? APIError)?.message ?? error.localizedDescription)
            return
        }
        skipping = true
        skipUntil = nil
        // A session Ante never saved cannot be resumed: start it afresh (nothing is lost, it has no history).
        if !saved {
            skipping = false
            began()
            send(["StartSession": sessionRequest()])
            return
        }
        var r: J = ["session_id": anteId ?? id, "permission_mode": anteMode]
        for (k, v) in toolOptions() { r[k] = v }
        resumeOp = engine?.send(["ResumeSession": r])
    }
    private var resumeOp: String?

    private func event(_ ev: Any, _ parent: String?, _ time: Double) {
        let name = (ev as? J)?.keys.first ?? (ev as? String ?? "")
        if ProcessInfo.processInfo.environment["MIERU_TRACE"] != nil {
            FileHandle.standardError.write("[ante] \(name) parent=\(parent ?? "-") skipping=\(skipping) \(jsonText(ev, pretty: false).prefix(160))\n".data(using: .utf8)!)
        }
        if name == "SessionStart" {
            let info = (ev as? J)?.obj("SessionStart") ?? [:]
            if let sid = info.str("session_id") { if id.isEmpty { id = sid } else if sid != id { anteId = sid } }
            translator.handle(ev, parent: parent, time: time)
            ready = true
            if pendingModel || (isNew == false && model != nil && info.obj("model")?.str("id") != model?.model) { applyModel() }
            let run = waiting
            waiting = []
            run.forEach { $0() }
            // A rewind sent to the process this one replaced never got its answer: send it again.
            if let r = rewindOp { rewindOp = nil; rewind(to: r.turn) }
            return
        }
        if name == "SessionForked" { forked((ev as? J)?.obj("SessionForked") ?? [:]); return }
        if name == "SessionRewound" { rewindOp = nil; reloadAfterRewind(); return }
        if name == "Error", let r = rewindOp, parent == r.op || parent == nil {
            let text = jsonText(ev, pretty: false)
            if text.contains("out of reach") || text.contains("Cannot rewind") { rewindOp = nil; rewindUnreachable(r.turn); return }
            if parent == r.op { rewindOp = nil }
        }
        // Ante could not reopen the session: say so instead of holding the next messages forever.
        if !ready, name == "Error", let p = parent, p == resumeOp {
            let headline = (ev as? J)?.obj("Error")?.str("headline") ?? "Ante could not reopen this session."
            skipping = false
            waiting = []
            inputWaiting = false
            terminate()
            notice(headline, error: true)
            if !id.isEmpty { backend.sessionChanged(id, running: false) }
            return
        }
        if skipping {
            if let p = parent, p == skipUntil { skipping = false }
            else {
                if ["SessionUpdated", "ExtensionRefreshed"].contains(name) { translator.handle(ev, parent: parent, time: time) }
                return
            }
        }
        translator.handle(ev, parent: parent, time: time)
        if name == "TurnStart" || name == "Error" { sentAt = .distantPast }
        if name == "TurnStart", stopOnStart { stopOnStart = false; cancel() }
    }

    func terminate() { engine?.terminate(); engine = nil; ready = false }

    private var lastLog = ""
    var log: String { engine?.log ?? lastLog }

    /// Lets an idle process go (keys changed, archived, or unused for a while).
    func idleStop() {
        guard !running, !starting, approvals == nil, question == nil, let e = engine else { return }
        e.stop()
        engine = nil
        ready = false
    }

    private func scheduleIdleStop() {
        idleTimer?.invalidate()
        idleTimer = Timer.scheduledTimer(withTimeInterval: 5 * 60, repeats: false) { [weak self] _ in self?.idleStop() }
    }

    // -- prompts and the queue ------------------------------------------------------------------

    private func compose(_ content: [J]) -> String {
        var text: [String] = []
        var files: [(kind: String, path: String, name: String)] = []
        for b in content {
            // An attachment of an earlier message, sent again: its file is still on disk.
            if let a = b.obj("attachment"), let p = a.str("path") {
                files.append((b.str("type") == "image" ? "image" : "file", p, a.str("name") ?? (p as NSString).lastPathComponent))
                continue
            }
            switch b.str("type") {
            case "text": text.append(b.str("text") ?? "")
            case "comment": text.append(UserText.comment(b))
            case "image":
                guard let d = b.str("data").flatMap({ Data(base64Encoded: $0) }) else { continue }
                let name = (b.str("name") ?? "image.png").replacingOccurrences(of: "/", with: "_")
                if let path = try? backend.keepUpload(d, name, "img_" + ULID.make()) { files.append(("image", path, name)) }
            case "file":
                if let u = b.str("receiptId").flatMap({ backend.upload($0) }) {
                    let ext = (u.name as NSString).pathExtension.lowercased()
                    files.append((RowView.imageExtensions.contains(ext) ? "image" : "file", u.path, u.name))
                }
            default: break
            }
        }
        var s = UserText.compose(text.joined(separator: "\n"), files)
        if planMode { s = UserText.planLine + "\n" + s }
        return s
    }

    /// `skill`: the message runs through this one.
    /// `from` is the bot waiting for an answer; `team` marks what a bot, not the user, sent.
    func prompt(_ content: [J], skill: String? = nil, from: String? = nil, team: Bool = false, _ done: @escaping (Result<Any, APIError>) -> Void) {
        let text = compose(content)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { done(.success([:] as J)); return }
        blank = false
        updatedAt = nowMs()
        // While Ante is starting, the first message waits for it; only a second one is queued.
        if running || approvals != nil || question != nil || starting {
            var q: J = ["itemId": "q_" + ULID.make(), "text": text, "content": [["type": "text", "text": text]]]
            if let k = skill { q["skill"] = k }
            if let f = from { q["from"] = f }
            if team { q["team"] = true }
            queue.append(q)
            publishQueue()
            done(.success(["queued": true] as J))
            return
        }
        run(text, skill: skill, from: from)
        done(.success([:] as J))
    }

    private var inputWaiting = false
    /// When the last message went to Ante; cleared once its turn starts.
    private var sentAt = Date.distantPast
    /// A message is on its way but its turn has not started: the process must not be replaced now.
    private var starting: Bool { inputWaiting || Date().timeIntervalSince(sentAt) < 3 }
    private var stopOnStart = false
    /// The comments this turn answers: what it says at its end goes into their threads.
    private var threads: [J] = []
    private func run(_ text: String, skill: String? = nil, from: String? = nil) {
        threads = UserText.comments(text)
        planRefused()       // another message instead of an answer to it
        teamFrom = from
        forRoom = from?.hasPrefix(Rooms.tag) == true && !Hooks.isKey(from)
        inputWaiting = true
        stopOnStart = false
        ensureEngine { [weak self] in
            guard let self = self else { return }
            self.inputWaiting = false
            self.sentAt = Date()
            let plan = text.hasPrefix(UserText.planLine + "\n") ? UserText.planLine + "\n" : "", rest = text.dropFirst(plan.count)
            let head = plan + self.news()
            // Ante names a session by its first message as sent, and a comment is sent as data.
            if rest.hasPrefix(UserText.commentOpen), let c = self.threads.first?.str("text"), self.backend.title(self.id).isEmpty { self.backend.setOption(self.id, "first", String(c.prefix(80))) }
            guard let k = skill else { self.send(["UserInput": head + rest]); return }
            // The skill's own name in front is not one of its arguments.
            let args = head + (rest.hasPrefix("/" + k) ? rest.dropFirst(k.count + 1).drop { $0 == " " } : rest)
            guard let op = self.send(["SlashCommand": ["name": k, "args": args] as J]) else { return }
            // Ante logs the turn, whose id is this operation's, and not what was typed.
            var all = self.backend.options[self.id]?["typed"] as? J ?? [:]
            all[op] = text
            self.backend.setOption(self.id, "typed", all)
        }
    }
    private func run(queued q: J) { run(q.str("text") ?? "", skill: q.str("skill"), from: q.str("from")) }

    private func publishQueue() {
        set("inbox", ["next-turn": queue.map { q -> J in
            ["itemId": q.str("itemId") ?? "", "content": [["type": "text", "text": UserText.content(q.str("text") ?? "").first?.str("text") ?? ""]]]
        }] as J)
    }

    func updateQueue(_ itemId: String, _ action: J) {
        guard let i = queue.firstIndex(where: { $0.str("itemId") == itemId }) else { return }
        switch action.str("kind") {
        case "remove":
            let q = queue.remove(at: i)
            if let to = q.str("from") { backend.teamReply(self, to: to, ["kind": "interrupted"]) }
        case "edit":
            let t = action.objs("content").compactMap { $0.str("text") }.joined(separator: "\n")
            queue[i]["text"] = t
        case "steer":
            let q = queue.remove(at: i)
            if running { threads += UserText.comments(q.str("text") ?? ""); send(["Steer": q.str("text") ?? ""]) } else { run(queued: q) }
        default: break
        }
        publishQueue()
    }

    func cancel() {
        guard let e = engine else { return }
        guard running || approvals != nil || question != nil else { stopOnStart = starting; return }
        send("Interrupt")
        // A step that ignores the interrupt (a command that never returns) is ended with its
        // process: the turn closes as stopped, and the session resumes on the next message.
        // Only that turn: a message sent right after Stop starts a new one, which stays.
        let turn = translator.turnId
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self = self, self.engine === e, self.translator.running, self.translator.turnId == turn else { return }
            self.terminate()
            self.translator.abandon("Stopped.", kind: "interrupted")
            if !self.id.isEmpty { self.backend.sessionChanged(self.id, running: false) }
        }
    }

    private func turnEnded(_ reason: J) {
        approvals = nil
        allowedTasks = []
        remoteAllowed = false
        clearQuestion()
        backend.dropAsks(agent: id)
        updatedAt = nowMs()
        backend.refreshMeta(id)
        set("sessionStats", ["turns": turns, "toolCalls": translator.toolCalls] as J)
        if tooManyPictures(reason) { return }
        let commented = threads
        threads = []
        if reason.str("kind") == "completed", !translator.lastReply.isEmpty {
            let name = Team.bot(session: id)?.name ?? "Mieru"
            commented.forEach { Creation.answer($0, translator.lastReply, by: name) }
        }
        if pendingModel { applyModel() }
        offered = false
        if let back = teamFrom {
            teamFrom = nil
            answerTeam(back, reason)
        }
        if let v = afterTurn { afterTurn = nil; applySandbox(v); notice("The sandbox is back to \(Sandbox.title(v)).", error: false) }
        var next: J?
        if planMode && reason.str("kind") == "completed" && !translator.lastReply.isEmpty {
            if Presets.planNeedsApproval { askPlanApproval(translator.lastReply) }
            // Not from inside the engine's own event: leaving plan mode stops that process.
            else { DispatchQueue.main.async { [weak self] in self?.carryOutPlan() } }
        } else if !queue.isEmpty, reason.str("kind") == "completed" {
            next = queue.removeFirst()
            publishQueue()
        } else if queue.contains(where: { $0["team"] as? Bool == true && $0.str("from") != nil }) {
            // Others wait for these also when this turn failed or was stopped. Not from inside the engine's own event.
            DispatchQueue.main.async { [weak self] in
                guard let self = self, !self.running, !self.starting, !self.waitingForUser,
                      let i = self.queue.firstIndex(where: { $0["team"] as? Bool == true && $0.str("from") != nil }) else { return }
                let q = self.queue.remove(at: i)
                self.publishQueue()
                self.run(queued: q)
            }
        }
        // What waited for the turn's end (a preset, a plugin) is in place before the next message.
        guard reloadPending else { if let q = next { run(queued: q) } else { scheduleIdleStop() }; return }
        DispatchQueue.main.async { [weak self] in
            self?.reloadExtensions(added: [])
            if let q = next { self?.run(queued: q) }
        }
    }

    /// A model takes only so many pictures in one request, and Ante sends every one the conversation
    /// has seen: past that each turn failed, for good. The older ones are taken out and the work goes
    /// on where it stopped, for the same teammate. True when it does.
    private func tooManyPictures(_ reason: J) -> Bool {
        let why = (reason.obj("error")?.str("message") ?? "").lowercased()
        guard why.contains("image"), ["too many images", "too much media", "many-image", "at most"].contains(where: why.contains), !id.isEmpty else { return false }
        terminate()         // it saves the conversation as it ends
        let f = URL(fileURLWithPath: backend.sessionsDir + "/" + (anteId ?? id) + "/dialog.json")
        // Nothing left to take out: the failure stands, so this never goes round in circles.
        guard let d = try? Data(contentsOf: f), let all = try? JSONSerialization.jsonObject(with: d), let less = Self.fewerPictures(all, keep: 10),
              let out = try? JSONSerialization.data(withJSONObject: less), (try? out.write(to: f, options: .atomic)) != nil else { return false }
        // Not from inside the engine's own event.
        DispatchQueue.main.async { [weak self] in
            guard let self = self, !self.running, !self.starting else { return }
            self.notice("This model takes only so many pictures in one conversation: the older ones were left out, and the work goes on.", error: false)
            let commented = self.threads
            self.run("Continue.\n" + UserText.hidden("The last request failed only because the conversation held too many pictures. The older ones were taken out; look at one again if you need it. Go on with my last request where you stopped."), from: self.teamFrom)
            self.threads = commented
        }
        return true
    }
    /// Ante's saved conversation with only its `keep` newest pictures; nil when it has no more than those.
    // ponytail: a fixed 10, for limits of 20 and up; read the limit from the error if a model with a lower one turns up.
    static func fewerPictures(_ o: Any, keep: Int) -> Any? {
        var seen = 0
        func trim(_ o: Any) -> Any {
            if let a = o as? [Any] { return Array(a.reversed().map(trim).reversed()) }      // the newest come last
            guard let j = o as? J else { return o }
            guard j.count == 1, j["Image"] is J else { return j.mapValues(trim) }
            seen += 1
            return seen <= keep ? j : ["Text": "[An older picture was here.]"] as J
        }
        let less = trim(o)
        return seen > keep ? less : nil
    }

    /// Skills or MCP servers changed on disk (Plugins, or the agent itself installed one):
    /// Ante reads them when its process starts, so an idle session's process is restarted
    /// at once and a busy one's after its turn. The conversation goes on in the same session.
    private var reloadPending = false
    func reloadExtensions(added: [String]) {
        guard engine != nil, !id.isEmpty else { return }
        if running || starting || approvals != nil || question != nil || !waiting.isEmpty {
            reloadPending = true
            if !added.isEmpty { pendingAdded += added }
            return
        }
        reloadPending = false
        let names = pendingAdded + added
        pendingAdded = []
        terminate()
        ensureEngine {}
        if !names.isEmpty {
            notice("Ready in this session: " + names.joined(separator: ", ") + ".", error: false)
        }
    }
    private var pendingAdded: [String] = []

    /// A notice in this session's transcript, for live sessions only.
    func say(_ text: String) { if engine != nil, !id.isEmpty { notice(text, error: false) } }

    /// No present_files this turn: files the reply names, made or changed during the turn, become cards.
    private func presentFallback() {
        guard !translator.presented else { return }
        let reply = translator.lastReply
        guard !reply.isEmpty else { return }
        var paths: [String] = []
        let pattern = "(?:/|~/)[^\\s`'\"()<>\\[\\]]+\\.[A-Za-z0-9]{1,6}|[A-Za-z0-9_][A-Za-z0-9_./-]*\\.(?:pdf|docx?|xlsx?|pptx?|csv|png|jpe?g|gif|svg|html?|md|txt|zip|key|pages|numbers|mp4|mov|mp3|wav|json)"
        if let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
            for m in re.matches(in: reply, range: NSRange(reply.startIndex..., in: reply)) {
                guard let r = Range(m.range, in: reply) else { continue }
                var p = String(reply[r]).trimmingCharacters(in: CharacterSet(charactersIn: ".,;:"))
                if p.hasPrefix("~/") { p = (p as NSString).expandingTildeInPath }
                if !p.hasPrefix("/") { p = (cwd as NSString).appendingPathComponent(p) }
                paths.append((p as NSString).standardizingPath)
            }
        }
        let since = translator.turnStarted / 1000 - 2
        var seen = Set<String>()
        var files: [J] = []
        for p in paths where !seen.contains(p) && !AnteEngine.owns(p) {
            seen.insert(p)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: p, isDirectory: &isDir), !isDir.boolValue,
                  let m = (try? FileManager.default.attributesOfItem(atPath: p))?[.modificationDate] as? Date,
                  m.timeIntervalSince1970 >= since else { continue }
            files.append(["path": p, "description": ""])
        }
        if !files.isEmpty { append("deliverables/presented", ["files": Array(files.prefix(8))], nowMs()) }
    }

    // -- approvals and questions ------------------------------------------------------------------

    private func paused(_ turn: String, _ reason: J) {
        if let a = reason.obj("Approval") {
            let tools = a.objs("tools")
            approvals = (turn, tools.compactMap { $0.str("id") }, [:])
            Team.changed()
            // What the approval and sandbox settle by themselves is answered here; the rest waits for you.
            var asked: [(String, J)] = []
            for t in tools {
                let tid = t.str("id") ?? ""
                if SessionHost.fileTools.contains(t.str("name") ?? "") || t.str("name") == "Agent" || t.str("name") == SessionHost.creationEdit { fileCalls.insert(tid) }
                if let d = decide(t.str("name") ?? "", t.obj("args") ?? [:]) { approvals?.answers[tid] = d } else { asked.append((tid, t)) }
            }
            if asked.isEmpty, let last = tools.last?.str("id"), let d = approvals?.answers[last] {
                approvals?.answers[last] = nil
                answerApproval(turn, last, d)
                return
            }
            for (tid, t) in asked {
                let raw = t.str("name") ?? "tool"
                let name = AnteTranslator.toolName(raw)
                var why = a.str("message") ?? ""
                if SessionHost.fileTools.contains(raw), sandbox != Sandbox.full, let path = (t.obj("args") ?? [:]).str("file_path"),
                   !Sandbox.allows(sandbox, path: path, root: cwd) {
                    why = "This writes outside the workspace: \(path)"
                }
                let args = t.obj("args") ?? [:]
                var title: String?, task: String?
                if raw == SessionHost.teamSend {
                    why = "Hands \(args.str("to") ?? "a teammate") a task"
                    if let me = bot, let (to, x) = beyond(args) {
                        title = "Let \(me.name) give \(to.name) a task?"
                        why = x.limit == .folder ? "\(to.name) works in \((x.folder as NSString).abbreviatingWithTildeInPath), where \(me.name) cannot change files."
                            : "\(to.name) may change more files, or ask you less, than \(me.name)."
                        task = SessionHost.taskKey(args.str("to") ?? "", args.str("message") ?? "")
                    }
                }
                let remote = raw == "Bash" && bot != nil && access == Access.auto && !remoteAllowed && SessionHost.remote(args.str("command") ?? "")
                if remote {
                    title = "Let \(bot?.name ?? "this bot") sign in to another computer?"
                    why = "This uses your SSH login. Until this turn ends, \(bot?.name ?? "it") can then run any command there."
                }
                if raw == "Bash", let b = bot, access == Access.auto, !remote {
                    title = "Let \(b.name) run this command?"
                    why = "It can reach past \((cwd as NSString).abbreviatingWithTildeInPath), or do what cannot be undone."
                }
                if raw == SessionHost.creationEdit { why = "Changes \((t.obj("args") ?? [:]).str("path") ?? "a board or deck")" }
                if raw == "Agent", sandbox != Sandbox.full, !bounded(t.obj("args") ?? [:]) {
                    why = "This agent comes from your own files or the project's, and can write anywhere without asking."
                }
                var request: J = ["toolName": name, "reason": why, "callId": tid, "sessionId": id]
                if let t = title { request["title"] = t }
                // What is handed on, whole: the conversation may not be loaded where the card shows.
                if raw == SessionHost.teamSend { request["detail"] = Team.clip(args.str("message") ?? "") }
                if raw == "Bash", bot != nil { request["detail"] = Team.clip(args.str("command") ?? "") }
                if remote { request["turn"] = true }
                _ = backend.ask("approval/request", agent: id, request: request) { [weak self] v in
                    if (v as? String)?.hasPrefix("allowed") == true {
                        if let t = task { self?.allowedTasks.insert(t) }
                        if remote { self?.remoteAllowed = true }
                    }
                    self?.answerApproval(turn, tid, v as? String ?? "rejected")
                }
            }
            backend.sessionChanged(id, running: true)
        } else if let q = reason.obj("Question") {
            let callId = q.str("tool_use_id") ?? ""
            question = (turn, callId)
            Team.changed()
            let qs: [J] = q.objs("questions").enumerated().map { i, x in
                ["id": "q\(i)", "header": x.str("header") ?? "", "question": x.str("question") ?? "", "multiSelect": x.bool("multi_select"),
                 "options": x.objs("options").map { ["label": $0.str("label") ?? "", "description": $0.str("description") ?? ""] as J }]
            }
            set("userQuestions", ["active": [["callId": callId, "state": "pending", "questions": qs] as J]] as J)
        }
    }

    /// The teammate a team_send is for, when that one can do more than this bot.
    private func beyond(_ args: J) -> (Bot, (limit: Team.Limit, folder: String))? {
        guard let to = Team.named(args.str("to") ?? ""), let x = backend.handoff(from: self, to: to), x.limit != .plan else { return nil }
        return (to, x)
    }
    /// Tasks the user let this bot hand on past its own access, each once, in this turn.
    private var allowedTasks: Set<String> = []
    private static func taskKey(_ to: String, _ message: String) -> String { to + "\n" + message }
    func takeAllowed(_ to: String, _ message: String) -> Bool { allowedTasks.remove(SessionHost.taskKey(to, message)) != nil }

    /// The user let this bot use their SSH login, until its turn ends.
    private var remoteAllowed = false

    static let fileTools: Set<String> = ["Write", "Edit"]
    /// Mieru's own tool that changes a board or deck: asked about as the file tools are.
    static let creationEdit = "mcp__mieru__creation_edit"
    static let teamSend = "mcp__mieru__team_send"
    private var fileCalls: Set<String> = []

    /// An answer the settings give without asking: "allowed-once", "rejected", or nil to ask.
    private func decide(_ tool: String, _ args: J) -> String? {
        if SessionHost.fileTools.contains(tool) {
            let path = args.str("file_path") ?? ""
            if sandbox == Sandbox.readOnly { return "rejected" }
            if MemoryPanel.holds(path, for: cwd) { return "allowed-once" }
            if Sandbox.allows(sandbox, path: path, root: cwd) { return access == Access.ask ? nil : "allowed-once" }
            // Outside the workspace: Always Allow never waits, so it is refused; otherwise you decide.
            return access == Access.full ? "rejected" : nil
        }
        if tool == SessionHost.creationEdit {
            // The app refuses what the sandbox does not allow; asking first would promise otherwise.
            if !Sandbox.allows(sandbox, path: args.str("path") ?? "", root: cwd) { return "rejected" }
            return access == Access.ask ? nil : "allowed-once"
        }
        if tool == "Agent", sandbox != Sandbox.full {
            if bounded(args) { return access == Access.ask ? nil : "allowed-once" }
            return sandbox == Sandbox.readOnly || access == Access.full ? "rejected" : nil
        }
        if tool == "Agent" { return access == Access.ask ? nil : "allowed-once" }
        // A teammate that can do no more than this bot is no risk of its own; any other takes the
        // user's word, whatever the approval is set to.
        if tool == "mcp__mieru__team_list" { return "allowed-once" }
        if tool == SessionHost.teamSend { return access == Access.ask || beyond(args) != nil ? nil : "allowed-once" }
        if SessionHost.searchTools.contains(tool) { return SessionHost.searchesHome(tool, args, cwd: cwd) ? "rejected" : "allowed-once" }
        if access == Access.full { return "allowed-once" }
        // Auto Mode in a sandbox: commands can only write where the sandbox lets them, so they
        // go ahead; ones that reach past the folder (push, publish, remote shells) or wipe it still ask.
        if tool == "Bash", access == Access.auto {
            let command = args.str("command") ?? "", risky = SessionHost.risky(command)
            // A bot also asks before it uses the user's SSH login; and in Full Access, before it deletes, as Ante does.
            if bot != nil || asksBash {
                return risky || !remoteAllowed && SessionHost.remote(command) || sandbox == Sandbox.full && SessionHost.deletes(command) ? nil : "allowed-once"
            }
            if sandbox != Sandbox.full, !risky { return "allowed-once" }
        }
        return nil
    }

    /// Ante asks nothing about what a subagent does, and no rule of its own holds one. So the
    /// general one is Mieru's: without Write and Edit it writes through Bash, which the sandbox
    /// holds. One defined anywhere else (a project can have its own "general") may have both.
    private func bounded(_ args: J) -> Bool { SessionHost.bounded(args.str("subagent_type") ?? "", translator.extensions.objs("subagents")) }
    static func bounded(_ type: String, _ known: [J]) -> Bool {
        guard let a = known.first(where: { $0.str("name") == type }) else { return false }
        return type == "explore" && a.str("scope") == "system" || type == "general" && a.str("scope") == "user" && a.str("description") == helperAbout
    }
    static let helperAbout = "Helper for a task of several steps: research, running commands, making and changing files in the working folder."
    static let helper = """
    ---
    name: general
    description: "\(helperAbout)"
    tools: ["Bash", "Read", "WebFetch"]
    ---
    You are a helper agent working on one task for another agent, which sees only your final message.
    You have no Write or Edit tool: make and change files with Bash (a quoted heredoc, or a short python3 script). \
    Commands can write only inside the working folder and temporary folders; when one fails with \
    'Operation not permitted', do not look for a way around it, say so in your report.
    Use ssh or sudo, push or publish anything, or use a login, key or password you come across, only when the task says the user allowed it.
    Never put a window on the user's screen: no `open`, and no script of your own that shows one to take a picture.
    Do the whole task, check the result, and end with a short report: what you did, the absolute paths of the \
    files you made or changed, and anything left undone.

    """
    private static func ensureHelper() {
        let path = AnteEngine.home() + "/agents/general.md", old = try? String(contentsOfFile: path, encoding: .utf8)
        // One the user wrote stays; Mieru then asks before it runs.
        guard old != helper, old == nil ? !exists(path) : old!.contains(helperAbout) else { return }
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try? helper.write(toFile: path, atomically: true, encoding: .utf8)
    }

    static let searchTools: Set<String> = ["Glob", "Grep"]
    /// A search through the whole home folder (or what holds it) walks into Music, Photos and
    /// Contacts, and macOS then asks the user for them in Mieru's name.
    /// ponytail: file tools only; a `find ~` in Bash is held back by the prompt alone.
    static func searchesHome(_ tool: String, _ args: J, cwd: String) -> Bool {
        var path = args.str("path") ?? ""
        if tool == "Glob" {
            let pattern = args.str("pattern") ?? ""
            guard pattern.contains("**") else { return false }
            let fixed = pattern.components(separatedBy: "/").prefix { !$0.contains { "*?[{".contains($0) } }.joined(separator: "/")
            path = pattern.hasPrefix("/") ? "/" + fixed : pattern.hasPrefix("~") ? fixed : path + "/" + fixed
            if (args.str("path") ?? "").isEmpty, !pattern.hasPrefix("/"), !pattern.hasPrefix("~") { path = fixed }
        }
        path = (path as NSString).expandingTildeInPath
        if !path.hasPrefix("/") { path = cwd + "/" + path }
        let dir = Sandbox.canonical((path as NSString).standardizingPath), home = Sandbox.canonical(NSHomeDirectory())
        // The folder the user chose to work in is theirs to search.
        if dir == Sandbox.canonical(cwd) { return false }
        return dir == "/" || dir == home + "/Library" || (home + "/").hasPrefix(dir + "/")
    }

    /// A command that signs in to another computer.
    /// ponytail: by name, so a script that does it itself is not seen; a helper agent's commands never are.
    static func remote(_ command: String) -> Bool {
        let c = bare(command), at = #"(^|[;&|(/`'"\s])"#
        return c.range(of: at + #"(ssh|scp|sftp)\s"#, options: .regularExpression) != nil
            || c.split { ";&|".contains($0) }.contains { s in
                s.range(of: at + #"rsync\s"#, options: .regularExpression).map { s[$0.upperBound...].range(of: #"[\w.-]:"#, options: .regularExpression) != nil } ?? false }
    }
    static func deletes(_ command: String) -> Bool { bare(command).range(of: #"(^|[;&|(/`'"\s])rm\s"#, options: .regularExpression) != nil }
    /// The command without the text it only writes to a file (a quoted heredoc of cat or tee): words
    /// in a document are not commands. All of it when something in the command could run that text.
    static func bare(_ command: String) -> String {
        guard command.contains("<<") else { return command }
        var kept: [Substring] = [], end: String?
        for l in command.split(separator: "\n", omittingEmptySubsequences: false) {
            if let e = end { if l.trimmingCharacters(in: .whitespaces) == e { end = nil }; continue }
            kept.append(l)
            guard !l.contains("|"), l.range(of: #"\b(cat|tee)\b"#, options: .regularExpression) != nil,
                  let r = l.range(of: #"<<-?[ \t]*(['"])\w+\1"#, options: .regularExpression) else { continue }
            end = String(l[r].drop { "<- \t".contains($0) }.dropFirst().dropLast())
        }
        let rest = kept.joined(separator: "\n")
        let runs = #"(^|[;&|(\s/])((ba|z|da)?sh|source|\.|osascript|python[\d.]*|node|perl|ruby|chmod)\s|(^|[;&|(\n])[ \t]*\.{0,2}/"#
        return rest.range(of: runs, options: .regularExpression) == nil ? rest : command
    }
    /// ponytail: by name too: what a script of its own does is not seen.
    static func risky(_ command: String) -> Bool {
        // Names that are also plain words count only where a command stands.
        let pattern = #"(^|[;&|(/`'"\s])(sudo|kubectl|terraform|launchctl|osascript|diskutil)(\s|$)"#
            + #"|(^|[;&|(`{\n]|\s-\w*c\s+['"]|\b(then|do|else|exec|env|nohup|time|xargs|command)\s|-exec\s|(^|\s)\w+=\S*\s)[ \t]*(\S*/)?(su|open|security|shutdown|reboot)(\s|$)"#
            + #"|git(\s+-[Cc]\s+("[^"]*"|'[^']*'|\S+)|\s+--?\S+)*\s+(push|reset\s+--hard|clean\s+-|filter-branch|branch\s+-D)|rm\s+-[a-zA-Z]*[rR]|(npm|pnpm|yarn|cargo|gem|twine)\s+publish"#
            + #"|gh\s+(pr\s+(create|merge)|release|repo\s+(create|delete))|docker\s+push"#
        let c = bare(command)
        return c.range(of: pattern, options: .regularExpression) != nil
            || (c.contains("curl") || c.contains("wget")) && c.range(of: #"\|\s*(\S*/)?(ba|z|da)?sh(\s|$)"#, options: .regularExpression) != nil
    }

    private func answerApproval(_ turn: String, _ tool: String, _ outcome: String) {
        guard var a = approvals, a.turn == turn else { return }
        a.answers[tool] = outcome
        approvals = a
        guard a.answers.count >= a.ids.count else { return }
        approvals = nil
        let responses: [J] = a.ids.map { tid in
            var o = a.answers[tid] ?? "rejected"
            if sandbox != Sandbox.full, fileCalls.contains(tid), o.hasPrefix("allowed") { o = "allowed-once" }
            let d = o == "allowed-once" ? "Accept" : o == "allowed-session" ? "AcceptForSession" : o == "allowed-always" ? "AcceptAlways" : "Deny"
            return ["tool_use_id": tid, "decision": d]
        }
        send(["ApprovalResponse": ["turn_id": turn, "responses": responses] as J])
        for tid in a.ids { translator.decided([tid], a.answers[tid] ?? "rejected") }
    }

    func answerQuestion(callId: String, answers: [J]) {
        guard let q = question, q.callId == callId else { return }
        let list: [J] = answers.map { x in
            var a: J = ["selected": x.strs("selected")]
            if let c = x.str("custom"), !c.isEmpty { a["note"] = c }
            return a
        }
        send(["QuestionResponse": ["turn_id": q.turn, "tool_use_id": q.callId, "reply": ["Answered": list] as J] as J])
        clearQuestion()
    }

    private func clearQuestion() {
        guard question != nil else { return }
        question = nil
        set("userQuestions", ["active": [] as [J]] as J)
    }

    // -- plan mode ------------------------------------------------------------------------------

    private func askPlanApproval(_ plan: String) {
        set("plan", ["active": true, "pending": ["plan": plan] as J] as J)
        _ = backend.ask("approval/request", agent: id, request: ["toolName": "exit_plan_mode", "reason": "Approve this plan to start working on it.",
                                                                "callId": "plan_" + ULID.make(), "sessionId": id]) { [weak self] v in
            guard let self = self else { return }
            if (v as? String) == "allowed-once" {
                self.carryOutPlan()
            } else {
                self.set("plan", ["active": true] as J)
                self.planRefused()
            }
        }
    }

    /// The room gets the plan itself: nothing more comes.
    private func planRefused() {
        guard let to = planFor else { return }
        planFor = nil
        backend.roomReply(self, to, ["kind": "completed"], files: owed.removeValue(forKey: to)?.files ?? [])
    }

    private func carryOutPlan() {
        // Plan mode also answers plain questions: those must not be "carried out".
        // The second line is for the agent only; the transcript shows the first.
        let to = planFor
        planFor = nil
        setPlanMode(false) { self.run("Carry out the plan.\n" + UserText.context + " The plan is approved and plan mode is off: you have Write, Edit, Bash and your other tools again, so do the work yourself. Keep its steps as a TodoWrite list and update it as you go. If your last reply was not a plan, or it asked me something, do nothing and wait.", from: to) }
    }

    /// Plan mode limits Ante to reading tools; switching restarts the process (not mid-turn).
    private func setPlanMode(_ on: Bool, then: (() -> Void)? = nil) {
        planMode = on
        set("plan", ["active": on] as J)
        if engine != nil && !running && !starting { engine?.stop(); engine = nil; ready = false }
        // A process that stays reads its wrapper again for every command.
        if engine != nil { Sandbox.shell(on ? Sandbox.readOnly : sandbox, root: cwd, session: shellId) }
        then?()
    }

    // -- model, access, title -------------------------------------------------------------------

    func selectModel(provider: String, model m: String, effort: String?) {
        // In a bot's chat the choice is the bot's, for its next conversations too, and nobody else's.
        if let b = bot { Team.update(b.id) { ($0.provider, $0.model, $0.effort) = (provider, m, effort) } }
        else { backend.defaultModel = (provider, m, effort) }
        useModel((provider, m, effort))
    }

    private func applyModel() {
        guard let m = model, engine != nil, ready, !running else { return }
        pendingModel = false
        var spec: J = ["id": m.model]
        if let e = m.effort { spec["effort"] = e }
        send(["UpdateSession": ["provider": m.provider, "model": spec] as J])
    }

    struct Options { var preset: String; var plan: Bool; var approval: String; var sandbox: String }

    /// A new session's choices, before Ante starts it.
    func configure(_ o: Options) {
        preset = o.preset
        planMode = o.plan
        access = o.approval
        sandbox = o.sandbox
    }

    func setAccess(_ v: String) {
        access = v
        backend.setOption(id, "approval", v)
        set("approval", ["currentValue": v] as J)
        if engine != nil && ready { send(["UpdateSession": ["permission_mode": anteMode] as J]) }
        if bot != nil, asksBash != (v == Access.auto) { restartBetweenTurns() }
    }

    /// A new sandbox holds from the next command on, also in the middle of a turn; Ante restarts
    /// between turns because Read Only also takes its file tools away.
    func setSandbox(_ v: String) {
        guard v != sandbox || afterTurn != nil else { return }
        afterTurn = nil
        backend.setOption(id, "sandbox", v)
        applySandbox(v)
        restartBetweenTurns()
    }

    private func applySandbox(_ v: String) {
        sandbox = v
        set("permissions", ["currentValue": v] as J)
        guard engine != nil else { return }
        if Sandbox.shell(planMode ? Sandbox.readOnly : v, root: cwd, session: shellId) == nil {
            // The wrapper still holds the old sandbox: end the process rather than run under it.
            terminate()
            notice("Mieru could not change the sandbox, so the session was stopped.", error: true)
            translator.abandon("Stopped.", kind: "interrupted")
            if !id.isEmpty { backend.sessionChanged(id, running: false) }
            return
        }
        if ready { send(["UpdateSession": ["permission_mode": anteMode] as J]) }
        if running { send(["Steer": UserText.hidden("The user changed the sandbox to \(Sandbox.title(v)). It holds from the next command on: try again what it stopped.")]) }
    }

    /// The sandbox stopped a command: offers Full Access until this turn ends, once per turn.
    private func offerFullAccess() {
        guard running, !offered, sandbox == Sandbox.workspace else { return }
        offered = true
        _ = backend.ask("approval/request", agent: id, request: ["toolName": "full_access", "callId": "sandbox_" + ULID.make(), "sessionId": id,
                                                                "reason": "The sandbox stopped a command that writes outside \((cwd as NSString).abbreviatingWithTildeInPath). With Full Access, commands can change any file on this Mac. It ends with this turn."]) { [weak self] v in
            guard let self = self, v as? String == "allowed-once", self.running, self.sandbox == Sandbox.workspace else { return }
            self.afterTurn = self.sandbox
            self.applySandbox(Sandbox.full)
            self.notice("Full Access is on until this turn ends.", error: false)
        }
    }

    func setPreset(_ v: String) {
        guard v != preset else { return }
        preset = v
        backend.setOption(id, "preset", v)
        set("agentPreset", v)
        restartBetweenTurns()
    }

    private func restartBetweenTurns() {
        guard engine != nil else { return }
        // reloadExtensions restarts the process now when idle, else after the turn.
        reloadExtensions(added: [])
    }

    /// Ante asks before every Write and Edit (a rule in Mieru's own ANTE_HOME settings), so
    /// Mieru can hold file changes to the sandbox; it answers by itself where the sandbox allows.
    /// And before a search, to refuse one through the whole home folder, before a subagent, and
    /// before a bot hands a task on, which you allow when the other can do more (beyond).
    static func ensureFileRules() {
        ensureHelper()
        let s = AnteSettings.read()
        let ask = (s.obj("permissions")?["ask"] as? [String]) ?? []
        let ours = fileTools.union(searchTools).union(["Agent", creationEdit, teamSend]).sorted()
        guard !ours.allSatisfy(ask.contains) else { return }
        AnteSettings.update { s in
            var p = s.obj("permissions") ?? [:]
            var a = (p["ask"] as? [String]) ?? []
            for t in ours where !a.contains(t) { a.append(t) }
            p["ask"] = a
            s["permissions"] = p
        }
    }

    /// Left to itself, Ante's auto mode asks about `rm` and nothing else. A bot works unwatched, so
    /// its engine asks about every command, and Mieru answers unless you should (decide). For that it
    /// gets a copy of the user's settings with one rule more, made anew at each start. False when
    /// that failed.
    private static func bashRule() -> Bool {
        let path = AnteEngine.home() + "/\(botProfile).settings.json"
        var s = AnteSettings.read(), p = s.obj("permissions") ?? [:]
        p["ask"] = ((p["ask"] as? [String]) ?? []) + ["Bash"]
        s["permissions"] = p
        JSONFile.write(path, s)
        return ((JSONFile.read(path) as? J)?.obj("permissions")?["ask"] as? [String])?.contains("Bash") == true
    }
    private static let botProfile = "mieru-bot"
    /// The running engine was started with that rule. In Ask it is left out: Ante then asks about
    /// all but commands that only read.
    private var asksBash = false

    func rename(_ t: String) {
        title = t
        if engine != nil && ready && !running { send(["UpdateSession": ["title": t] as J]) }
    }

    // -- fork and rewind --------------------------------------------------------------------------

    private var forkDone: ((Result<Any, APIError>) -> Void)?

    func fork(atSeq: Int?, _ done: @escaping (Result<Any, APIError>) -> Void) {
        guard !running else { done(.failure(APIError(code: "busy", message: "Wait for the turn to finish, then fork."))); return }
        guard !blank || !records.isEmpty else { done(.failure(APIError(code: "empty", message: "There is nothing to fork yet."))); return }
        loadHistory()
        // Fork after the message at `atSeq`: before the next input, or the whole conversation.
        var at: String?
        if let s = atSeq {
            at = records.first { ($0.int("seq") ?? 0) > s && $0.str("type") == "user/message" }?.obj("data")?.str("turnId")
        }
        forkDone = done
        ensureEngine { [weak self] in
            var op: J = [:]
            if let a = at { op["at"] = a }
            self?.send(["ForkSession": op])
        }
    }

    private func forked(_ f: J) {
        guard let nid = f.str("session_id"), let done = forkDone else { return }
        forkDone = nil
        backend.adopt(nid, from: id, cwd: cwd)
        done(.success(["sessionId": nid] as J))
    }

    /// Rewinds to just before the user message at `seq` (or the last one before it, for a
    /// reply's seq): that message and everything after it go. Answers with its text, for
    /// Edit (back into the box), Retry (sent again) and Rewind.
    func rewind(toSeq s: Int) -> Result<J, APIError> {
        guard !running else { return .failure(APIError(code: "busy", message: "Wait for the turn to finish, or stop it.")) }
        loadHistory()
        guard let rec = records.last(where: { ($0.int("seq") ?? 0) <= s && $0.str("type") == "user/message" }),
              let turn = rec.obj("data")?.str("turnId") else {
            return .failure(APIError(code: "not-found", message: "There is no message to go back to."))
        }
        rewind(to: turn)
        return .success(rec)
    }

    private func rewindLast() -> String? {
        guard !running else { return "Wait for the turn to finish." }
        loadHistory()
        guard let last = records.last(where: { $0.str("type") == "user/message" })?.obj("data")?.str("turnId") else { return "Nothing to rewind." }
        rewind(to: last)
        return nil
    }

    private var rewindOp: (op: String, turn: String)?
    private func rewind(to turn: String) {
        ensureEngine { [weak self] in
            guard let self = self, let op = self.send(["RewindSession": ["to": turn] as J]) else { return }
            if ProcessInfo.processInfo.environment["MIERU_TRACE"] != nil { FileHandle.standardError.write("[mieru] RewindSession \(op) to \(turn)\n".data(using: .utf8)!) }
            self.rewindOp = (op, turn)
        }
    }

    /// Ante keeps no input for a turn stopped before the model answered, so it cannot rewind
    /// to one. Going back to just before it is the same as going back to just before the next
    /// message Ante does keep; with none after it, Mieru hides those turns itself.
    private func rewindUnreachable(_ turn: String) {
        let inputs = records.filter { $0.str("type") == "user/message" }.compactMap { $0.obj("data")?.str("turnId") }
        guard let i = inputs.firstIndex(of: turn) else { return }
        if i + 1 < inputs.count { rewind(to: inputs[i + 1]); return }
        backend.setOption(id, "hiddenTurns", Array(hiddenTurns.union(inputs[i...])))
        reloadAfterRewind()
    }

    private func reloadAfterRewind() {
        tellAgain()
        records = []
        seq = 0
        outline = []
        turns = 0
        historyLoaded = false
        loadHistory()
        for f in followers {
            f.push(["type": "snapshot", "header": ["sessionId": id, "cwd": cwd] as J, "cursor": seq, "hasMore": false,
                    "records": records.map { ["event": $0] as J }, "assistantStream": ["attempts": [] as [J]] as J] as J)
        }
        set("turnOutline", outline)
    }

    // -- goal ---------------------------------------------------------------------------------------

    func goal(_ action: String, objective: String?) {
        switch action {
        case "create", "edit", "resume":
            guard let o = objective ?? goalText, !o.isEmpty else { return }
            goalText = o
            set("goal", ["objective": o, "status": "active"] as J)
            ensureEngine { [weak self] in self?.send(["Goal": ["Set": o] as J]) }
        case "pause":
            set("goal", ["objective": goalText ?? "", "status": "paused"] as J)
            if engine != nil { send(["Goal": "Clear"]) }
        default:
            goalText = nil
            set("goal", nil)
            if engine != nil { send(["Goal": "Clear"]) }
        }
    }

    // -- slash commands --------------------------------------------------------------------------------

    /// /context posts its numbers as a notice; the popover asks quietly.
    private var contextNotice = false
    func reportContext() {
        guard !blank || !records.isEmpty || engine != nil else { return }
        ensureEngine { [weak self] in self?.send("ContextReport") }
    }

    func command(_ line: String, _ done: @escaping (Result<Any, APIError>) -> Void) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.dropFirst().split(separator: " ", maxSplits: 1).map(String.init)
        let name = parts.first ?? ""
        let rest = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
        let text: (String) -> Void = { done(.success(["result": ["kind": "text", "text": $0] as J] as J)) }
        let error: (String) -> Void = { done(.success(["result": ["kind": "error", "text": $0] as J] as J)) }
        switch name {
        case "compact":
            ensureEngine { [weak self] in self?.send(["Compact": rest.isEmpty ? [:] as J : ["instructions": rest] as J]) }
            text("")
        case "context":
            contextNotice = true
            ensureEngine { [weak self] in self?.send("ContextReport") }
            text("")
        case "goal":
            if rest.isEmpty { text(goalText.map { "Goal: \($0)" } ?? "No goal is set. Type /goal followed by a condition.") }
            else if rest == "clear" { goal("clear", objective: nil); text("Goal cleared.") }
            else { goal("create", objective: rest); text("") }
        case "plan":
            guard !running else { error("Wait for the turn to finish."); return }
            let on = rest.isEmpty ? !planMode : !(rest == "off" || rest == "exit")
            setPlanMode(on)
            text(on ? "Plan mode is on: Mieru investigates and proposes a plan before changing anything." : "Plan mode is off.")
        case "permission", "sandbox":
            guard let v = Sandbox.normalize(rest) else { error("Use /permission read-only, workspace-write or danger-full-access."); return }
            setSandbox(v)
            text("")
        case "approval":
            let map = ["ask": Access.ask, "always-ask": Access.ask, "allow": Access.full, "always-allow": Access.full]
            guard let v = map[rest] ?? Access.normalize(rest) else { error("Use /approval ask, auto or allow."); return }
            setAccess(v)
            text("")
        case "rewind":
            if let e = rewindLast() { error(e) } else { text("") }
        case "feedback":
            text("Use the thumbs under a reply to rate it.")
        case "":
            error("Type a command after the slash.")
        default:
            guard !Backend.offSkills().contains(name), skills.isEmpty || skills.contains(where: { $0.str("name") == name }) || backend.skills(for: id).contains(where: { $0.str("name") == name }) else {
                error("Unknown command /\(name)."); return
            }
            prompt([["type": "text", "text": trimmed]], skill: name, done)
        }
    }
}

/// Polls the places Ante reads skills and MCP servers from, every two seconds; a change
/// reloads the live sessions. Polling a few small folders is cheaper than it sounds, and
/// works for folders that do not exist yet.
final class ExtensionWatch {
    private weak var backend: Backend?
    private var timer: Timer?
    private var last: [String: Double] = [:]
    private var lastNames: Set<String> = []
    private var lastPlaces: Set<String> = []

    init(backend: Backend) {
        self.backend = backend
        (last, lastNames) = scan()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.tick() }
        timer?.tolerance = 0.5
    }

    private func places() -> [String] {
        let home = NSHomeDirectory(), ante = AnteEngine.home()
        var p = [ante + "/settings.json", ante + "/mcp.json", ante + "/skills", home + "/.agents/skills", home + "/.claude/skills"]
        for c in Set(backend?.hosts.values.map { $0.cwd } ?? []) {
            p += [c + "/.ante/settings.json", c + "/.ante/mcp.json", c + "/.ante/skills", c + "/.claude/skills", c + "/.agents/skills", c + "/.mcp.json"]
        }
        return p
    }

    /// Modification times of the files and of each skill folder's SKILL.md; and the names
    /// found (skill folders, MCP server keys), to say what is new.
    private func scan() -> ([String: Double], Set<String>) {
        let fm = FileManager.default
        var stamps: [String: Double] = [:]
        var names: Set<String> = []
        func mtime(_ p: String) -> Double? { (try? fm.attributesOfItem(atPath: p)[.modificationDate] as? Date)?.timeIntervalSince1970 }
        for p in places() {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: p, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                stamps[p] = mtime(p)
                for n in (try? fm.contentsOfDirectory(atPath: p)) ?? [] where !n.hasPrefix(".") {
                    let md = p + "/" + n + "/SKILL.md"
                    if let t = mtime(md) { stamps[md] = t; names.insert("skill /" + n) }
                }
            } else {
                stamps[p] = mtime(p)
                if let j = JSONFile.read(p) as? J {
                    for key in ["mcp_servers", "mcpServers"] { for k in (j.obj(key) ?? [:]).keys where k != "mieru" { names.insert("MCP server " + k) } }
                }
            }
        }
        return (stamps, names)
    }

    private func tick() {
        let watched = Set(places())
        let (now, names) = scan()
        // A session opened in another folder adds places to watch: a new baseline, not a change.
        if watched != lastPlaces {
            lastPlaces = watched
            last = now
            lastNames = names
            return
        }
        guard now != last else { return }
        let added = names.subtracting(lastNames).sorted()
        last = now
        lastNames = names
        let servers = added.filter { $0.hasPrefix("MCP server ") }.map { String($0.dropFirst(11)) }
        if !servers.isEmpty { backend?.signInIfNeeded(servers) }
        for h in backend?.hosts.values ?? [:].values { h.reloadExtensions(added: added) }
    }
}
