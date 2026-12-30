// Automation tasks: prompts Mieru sends a session, or one of the Mieru Teammates, later, once or on
// a schedule. A bot's task names the bot, so it goes on in whichever conversation the bot has then.
// They live in mieruDataDir()/schedules.json. The agent makes them through the Mieru MCP
// server (Mieru --mcp-server, started by Ante for each session); the Automation window
// edits, pauses and deletes them; the backend runs them while Mieru is open.

import AppKit

enum ScheduleStore {
    static func path(_ data: String) -> String { data + "/schedules.json" }
    static func historyPath(_ data: String) -> String { data + "/schedule-history.json" }

    /// Reads, changes and writes the list under a file lock (the MCP server writes it too).
    @discardableResult
    static func update(_ data: String, _ change: (inout [J]) -> Void) -> [J] {
        try? FileManager.default.createDirectory(atPath: data, withIntermediateDirectories: true)
        let lock = open(data + "/schedules.lock", O_CREAT | O_RDWR, 0o600)
        if lock >= 0 { flock(lock, LOCK_EX) }
        defer { if lock >= 0 { flock(lock, LOCK_UN); close(lock) } }
        var list = (JSONFile.read(path(data)) as? [J]) ?? []
        change(&list)
        JSONFile.write(path(data), list)
        return list
    }

    /// Every task's last runs, newest first, by the task's id.
    static func history(_ data: String) -> [String: [J]] { JSONFile.read(historyPath(data)) as? [String: [J]] ?? [:] }
    static func read(_ data: String) -> [J] { (JSONFile.read(path(data)) as? [J]) ?? [] }

    private static let iso: ISO8601DateFormatter = { let f = ISO8601DateFormatter(); f.timeZone = .current; f.formatOptions = [.withInternetDateTime]; return f }()
    static func format(_ d: Date) -> String { iso.string(from: d) }
    static func parse(_ s: String?) -> Date? {
        guard let s = s else { return nil }
        if let d = iso.date(from: s) { return d }
        for f in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm"] {
            let df = DateFormatter()
            df.dateFormat = f
            df.timeZone = .current
            if let d = df.date(from: s) { return d }
        }
        return nil
    }

    /// When a task runs next, after `after`.
    static func next(_ e: J, after: Date) -> Date? {
        let cal = Calendar.current
        switch e.str("kind") {
        case "at", "once":
            guard let d = parse(e.str("at")) else { return nil }
            return d > after || e.obj("lastDelivery") == nil ? d : nil
        case "every":
            let secs = max(60, e.num("everySeconds") ?? 3600)
            let base = parse(e.obj("lastDelivery")?.str("deliveredAt")) ?? parse(e.str("createdAt")) ?? after
            var d = base.addingTimeInterval(secs)
            while d <= after { d = d.addingTimeInterval(secs) }
            return d
        case "daily", "weekly":
            let parts = (e.str("time") ?? "09:00").split(separator: ":").compactMap { Int($0) }
            let days = Set((e["weekdays"] as? [Int]) ?? [])
            var d = cal.date(bySettingHour: parts.first ?? 9, minute: parts.count > 1 ? parts[1] : 0, second: 0, of: after) ?? after
            for _ in 0..<15 {
                if d > after, e.str("kind") == "daily" || days.contains(cal.component(.weekday, from: d) - 1) { return d }
                d = cal.date(byAdding: .day, value: 1, to: d) ?? d.addingTimeInterval(86400)
            }
            return nil
        default: return nil
        }
    }

    /// The bot a task is for, or nil when it is for a session.
    static func owner(_ e: J) -> String? { e.str("bot") ?? Team.bot(session: e.str("sessionId") ?? "")?.id }

    /// A new task from the agent's or the window's fields.
    static func make(session: String, bot: String? = nil, title: String, prompt: String, kind: String, at: String?, minutes: Double?, time: String?, weekdays: [Int]?) -> (J?, String?) {
        var e: J = ["id": "sch_" + ULID.make(), "sessionId": session, "title": title.isEmpty ? String(prompt.prefix(60)) : title,
                    "prompt": prompt, "status": "active", "createdAt": format(Date()), "timeZone": TimeZone.current.identifier]
        if let b = bot { e["bot"] = b }
        switch kind {
        case "once", "at":
            guard let d = parse(at) else { return (nil, "Give `at` as a date and time, e.g. 2026-12-20T09:00.") }
            e["kind"] = "at"; e["at"] = format(d)
        case "every":
            guard let m = minutes, m >= 1 else { return (nil, "Give `minutes` of at least 1.") }
            e["kind"] = "every"; e["everySeconds"] = m * 60
        case "daily", "weekly":
            guard let t = time, t.split(separator: ":").count == 2 else { return (nil, "Give `time` as HH:MM.") }
            e["kind"] = kind; e["time"] = t
            if kind == "weekly" {
                guard let w = weekdays, !w.isEmpty, w.allSatisfy((0...6).contains) else { return (nil, "Give `weekdays` as numbers from 0 (Sunday) to 6 (Saturday).") }
                e["weekdays"] = w
            }
        default:
            return (nil, "`kind` is once, every, daily or weekly.")
        }
        e["scheduledAt"] = next(e, after: Date()).map(format) ?? ""
        return (e, nil)
    }
}

final class Schedules {
    private unowned let backend: Backend
    private var timer: Timer?
    private var entries: [J] = []
    func of(_ bot: String) -> [J] { entries.filter { ScheduleStore.owner($0) == bot } }
    /// A deleted bot's tasks go with it.
    func forget(bot: String) {
        ScheduleStore.update(backend.data) { $0.removeAll { ScheduleStore.owner($0) == bot } }
        reload()
    }

    init(backend: Backend) {
        self.backend = backend
        entries = ScheduleStore.read(backend.data)
        Hooks.serve(backend)
        timer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in self?.tick() }
    }

    func reload() {
        entries = ScheduleStore.read(backend.data)
        backend.emit("schedule/changed", [])
    }

    func tick() {
        Hooks.serve(backend)
        let fresh = ScheduleStore.read(backend.data)
        if jsonText(fresh) != jsonText(entries) { entries = fresh; backend.emit("schedule/changed", []) }
        let now = Date()
        var due: [J] = []
        ScheduleStore.update(backend.data) { list in
            for i in list.indices where list[i].str("status") == "active" {
                guard let at = ScheduleStore.parse(list[i].str("scheduledAt")), at <= now else { continue }
                due.append(list[i])
                list[i]["lastDelivery"] = ["deliveredAt": ScheduleStore.format(now)] as J
                if let n = ScheduleStore.next(list[i], after: now) { list[i]["scheduledAt"] = ScheduleStore.format(n) }
                else { list[i]["status"] = "inactive"; list[i]["scheduledAt"] = "" }
            }
        }
        for e in due { run(e) { _ in } }
    }

    /// Sends a task now and writes down how that went. `done` is told why it did not go, or nil.
    private func run(_ e: J, _ done: @escaping (String?) -> Void) {
        let id = e.str("id") ?? "", at = ScheduleStore.format(Date())
        deliver(e) { [weak self] why in
            guard let self = self else { return }
            var last: J = ["deliveredAt": at]
            if let w = why { last["error"] = w }
            ScheduleStore.update(self.backend.data) { list in
                if let i = list.firstIndex(where: { $0.str("id") == id }) { list[i]["lastDelivery"] = last }
            }
            var history = ScheduleStore.history(self.backend.data)
            last["prompt"] = e.str("prompt") ?? ""
            history[id] = Array(([last] + (history[id] ?? [])).prefix(50))
            JSONFile.write(ScheduleStore.historyPath(self.backend.data), history)
            self.reload()
            done(why)
        }
    }

    private func deliver(_ e: J, _ done: @escaping (String?) -> Void) {
        let text = "[Scheduled task: \(e.str("title") ?? "")]\n" + (e.str("prompt") ?? "")
        // One that waits is enough: a bot held up all night must not come back to a pile of the same.
        let waiting = "The run before it has not been taken up yet."
        func send(_ h: SessionHost) {
            if h.isQueued(text) { return done(waiting) }
            h.prompt([["type": "text", "text": text]], from: ScheduleStore.owner(e).flatMap(Team.bot(id:)).flatMap(Hooks.key)) { _ in done(nil) }
        }
        guard let id = ScheduleStore.owner(e) else {
            guard let h = backend.host(e.str("sessionId") ?? "") else { return done("Its session was deleted.") }
            return send(h)
        }
        guard let b = Team.bot(id: id) else { return done("Its bot was deleted.") }
        if id == Team.secretaryId {
            guard Team.secretary != nil else { return done("\(b.name) is turned off.") }
            if let r = Rooms.room(id), r.messages.contains(where: { m in m.text == text && r.tasks.contains { $0.message == m.id } }) { return done(waiting) }
            return done(backend.post(id, text: text, auto: e.str("prompt") ?? ""))
        }
        Team.sent = 0       // as when the user writes: each run may hand on so many tasks, and no more
        backend.botHost(b) { r in
            switch r {
            case .success(let h): send(h)
            case .failure(let x): done(x.message)
            }
        }
    }

    func call(_ method: String, _ req: J, _ done: @escaping (Result<Any, APIError>) -> Void) {
        let data = backend.data
        switch method {
        case "schedule/catalog":
            entries = ScheduleStore.read(data)
            done(.success(entries))
        case "schedule/history":
            done(.success(["records": Array((ScheduleStore.history(data)[req.str("id") ?? ""] ?? []).prefix(req.int("limit") ?? 20))] as J))
        case "schedule/update":
            ScheduleStore.update(data) { list in
                guard let i = list.firstIndex(where: { $0.str("id") == req.str("id") }) else { return }
                for k in ["title", "prompt", "status", "kind", "at", "time", "weekdays", "everySeconds"] where req[k] != nil { list[i][k] = req[k] }
                list[i]["scheduledAt"] = list[i].str("status") == "active" ? ScheduleStore.next(list[i], after: Date()).map(ScheduleStore.format) ?? "" : ""
            }
            reload()
            done(.success(["updated": true] as J))
        case "schedule/run":
            guard let e = ScheduleStore.read(data).first(where: { $0.str("id") == req.str("id") }) else { return done(.failure(APIError(code: "not-found", message: "This task was deleted."))) }
            run(e) { why in done(why.map { .failure(APIError(code: "schedule", message: $0)) } ?? .success([:] as J)) }
        case "schedule/delete":
            ScheduleStore.update(data) { $0.removeAll { $0.str("id") == req.str("id") } }
            reload()
            done(.success([:] as J))
        case "schedule/create":
            if let b = req.str("bot"), Team.bot(id: b) == nil { return done(.failure(APIError(code: "not-found", message: "This bot was deleted."))) }
            let (e, err) = ScheduleStore.make(session: req.str("sessionId") ?? "", bot: req.str("bot"), title: req.str("title") ?? "", prompt: req.str("prompt") ?? "",
                                              kind: req.str("kind") ?? "", at: req.str("at"), minutes: req.num("minutes"), time: req.str("time"),
                                              weekdays: req["weekdays"] as? [Int])
            guard let entry = e else { done(.failure(APIError(code: "bad-request", message: err ?? "The task is incomplete."))); return }
            ScheduleStore.update(data) { $0.append(entry) }
            reload()
            done(.success(entry))
        default:
            done(.failure(APIError(code: "unsupported", message: "\(method) is not available.")))
        }
    }
}

// ---------------------------------------------------------------------------
// The Mieru MCP server (Mieru --mcp-server --session <id>): JSON-RPC over stdio.
// ---------------------------------------------------------------------------

enum MieruMCP {
    static let tools: [J] = [
        ["name": "present_files",
         "description": "Show files you created or changed to the user as cards they can open, preview or download. Call it at the end of a turn for deliverables such as documents, PDFs, images, spreadsheets, slides or archives. Use absolute paths.",
         "inputSchema": ["type": "object", "required": ["files"], "properties": [
            "files": ["type": "array", "items": ["type": "object", "required": ["path"], "properties": [
                "path": ["type": "string", "description": "Absolute path of the file"]] as J] as J] as J] as J] as J],
        ["name": "schedule_create",
         "description": "Schedule a prompt that Mieru sends to this session later: once, every N minutes, daily or weekly. It runs while Mieru is open. Times are in the user's local time zone.",
         "inputSchema": ["type": "object", "required": ["prompt", "kind"], "properties": [
            "title": ["type": "string", "description": "A short name for the task"],
            "prompt": ["type": "string", "description": "What to do when it runs, written as an instruction to yourself"],
            "kind": ["type": "string", "enum": ["once", "every", "daily", "weekly"]],
            "at": ["type": "string", "description": "For once: local date and time, e.g. 2026-12-20T09:00"],
            "minutes": ["type": "number", "description": "For every: the interval in minutes"],
            "time": ["type": "string", "description": "For daily and weekly: HH:MM"],
            "weekdays": ["type": "array", "items": ["type": "integer"], "description": "Required for weekly: days, 0 = Sunday … 6 = Saturday"]] as J] as J],
        ["name": "schedule_list", "description": "List the scheduled tasks of this session.",
         "inputSchema": ["type": "object", "properties": [:] as J] as J],
        ["name": "schedule_delete", "description": "Delete a scheduled task by its id.",
         "inputSchema": ["type": "object", "required": ["id"], "properties": ["id": ["type": "string"]] as J] as J],
    ] + BrowserAgentSocket.tools

    static func run(session: String) -> Int32 {
        let data = mieruDataDir()
        let out = FileHandle.standardOutput
        let bot = ProcessInfo.processInfo.environment["MIERU_BOT"]
        func mine(_ e: J) -> Bool { e.str("bot").map { $0 == bot } ?? (e.str("sessionId") == session) }
        func reply(_ id: Any, _ result: Any) {
            guard let d = try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "result": result]) else { return }
            out.write(d + Data([0x0A]))
        }
        func text(_ s: String, error: Bool = false) -> J { ["content": [["type": "text", "text": s]], "isError": error] }
        while let line = readLine(strippingNewline: true) {
            guard let msg = parseJSON(line) as? J, let method = msg.str("method") else { continue }
            guard let id = msg["id"] else { continue }       // notifications need no answer
            let p = msg.obj("params") ?? [:]
            switch method {
            case "initialize":
                reply(id, ["protocolVersion": p.str("protocolVersion") ?? "2025-06-18", "capabilities": ["tools": [:] as J] as J,
                           "serverInfo": ["name": "mieru", "version": kAppVersion] as J])
            case "ping": reply(id, [:] as J)
            case "tools/list":
                reply(id, ["tools": tools + (bot == nil ? [] : Team.tools)])
            case "tools/call":
                let a = p.obj("arguments") ?? [:]
                switch p.str("name") {
                case "present_files":
                    let files = a.objs("files")
                    let missing = files.compactMap { $0.str("path") }.filter { !FileManager.default.fileExists(atPath: $0) }
                    if files.isEmpty { reply(id, text("Give at least one file.", error: true)) }
                    else if !missing.isEmpty { reply(id, text("Not found: " + missing.joined(separator: ", ") + ". Use absolute paths.", error: true)) }
                    else { reply(id, text("Shown to the user: \(files.count) file(s).")) }
                case "schedule_create":
                    let (e, err) = ScheduleStore.make(session: session, bot: bot, title: a.str("title") ?? "", prompt: a.str("prompt") ?? "", kind: a.str("kind") ?? "",
                                                      at: a.str("at"), minutes: a.num("minutes"), time: a.str("time"), weekdays: a["weekdays"] as? [Int])
                    if let e = e {
                        ScheduleStore.update(data) { $0.append(e) }
                        reply(id, text("Scheduled \"\(e.str("title") ?? "")\" (id \(e.str("id") ?? "")), next run \(e.str("scheduledAt") ?? ""). It shows in Mieru's Automation Tasks window."))
                    } else { reply(id, text(err ?? "The task is incomplete.", error: true)) }
                case "schedule_list":
                    let list = ScheduleStore.read(data).filter(mine)
                    reply(id, text(list.isEmpty ? "No scheduled tasks." : list.map { "\($0.str("id") ?? "")  \($0.str("title") ?? "")  next: \($0.str("scheduledAt") ?? "—")  \($0.str("status") ?? "")" }.joined(separator: "\n")))
                case "schedule_delete":
                    var found = false
                    ScheduleStore.update(data) { list in
                        let n = list.count
                        list.removeAll { $0.str("id") == a.str("id") && mine($0) }
                        found = list.count < n
                    }
                    reply(id, text(found ? "Deleted." : "No task with that id in this session.", error: !found))
                case "creation_guide":
                    switch Kit.run(["creation-guide", a.str("type") ?? ""]) {
                    case .success(let d): reply(id, text(String(decoding: d, as: UTF8.self)))
                    case .failure(let f): reply(id, text(f.message, error: true))
                    }
                case let n? where n.hasPrefix("browser_") || n == "deck_preview" || n.hasPrefix("creation_") || n.hasPrefix("team_"):
                    let (t, bad) = BrowserAgentSocket.call(n, a, session: session)
                    reply(id, text(t, error: bad))
                default:
                    reply(id, text("Unknown tool.", error: true))
                }
            default:
                guard let d = try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found"]]) else { continue }
                out.write(d + Data([0x0A]))
            }
        }
        return 0
    }
}
