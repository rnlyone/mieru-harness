// The Ante engine: since 1.5 it runs every session.
//
// Ante (github.com/AntigmaLabs/ante) is an agent harness in one Rust binary, with no Node.
// Each open session runs `ante serve --stdio` and speaks its JSONL protocol: operations in,
// events out. AnteTranslator rewrites Ante's events into the session records Mieru's
// transcript reads (user/message, assistant/message, tool/result, approval/…, turn/end),
// both for a live session and when it reads a saved session's events.jsonl.

import AppKit
import Security

// ---------------------------------------------------------------------------
// IDs: Ante wants "<prefix>_<ULID>" on every operation.
// ---------------------------------------------------------------------------

enum ULID {
    private static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
    static func make() -> String {
        let ms = UInt64(Date().timeIntervalSince1970 * 1000)
        var s = ""
        for i in (0..<10).reversed() { s.append(alphabet[Int((ms >> (5 * UInt64(i))) & 31)]) }
        for _ in 0..<16 { s.append(alphabet[Int.random(in: 0..<32)]) }
        return s
    }
}

// ---------------------------------------------------------------------------
// Provider keys, in a file only you can read: Application Support/Mieru/keys.json
// (mode 600, its folder 700). Not the keychain: Mieru is ad-hoc signed, so every update
// counts as a new app there and macOS would ask for the keychain password each time.
// Each key is stored under the environment variable Ante reads it from, e.g. DEEPSEEK_API_KEY.
// ---------------------------------------------------------------------------

enum Keys {
    private static var path: String { appSupportDir() + "/keys.json" }
    private static var cache: [String: String]?
    private static let lock = NSLock()

    private static func load() -> [String: String] {
        if let c = cache { return c }
        let c = (JSONFile.read(path) as? [String: String]) ?? [:]
        cache = c
        return c
    }

    static func get(_ name: String) -> String? {
        if let v = ProcessInfo.processInfo.environment[name], !v.isEmpty { return v }
        lock.lock(); defer { lock.unlock() }
        return load()[name]
    }

    static func set(_ name: String, _ value: String?) {
        guard !name.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        cache = nil         // another copy of Mieru may have written since
        var all = load()
        if let v = value?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty { all[name] = v } else { all[name] = nil }
        cache = all
        let fm = FileManager.default
        let dir = (path as NSString).deletingLastPathComponent
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard let d = try? JSONSerialization.data(withJSONObject: all, options: [.prettyPrinted, .sortedKeys]) else { return }
        // Written to a private temporary file first, then moved over the old one.
        let tmp = path + ".tmp"
        fm.createFile(atPath: tmp, contents: d, attributes: [.posixPermissions: 0o600])
        _ = try? fm.replaceItemAt(URL(fileURLWithPath: path), withItemAt: URL(fileURLWithPath: tmp))
        if !fm.fileExists(atPath: path) { try? fm.moveItem(atPath: tmp, toPath: path) }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
    }

    /// Every stored key, by variable name.
    static func all() -> [String: String] {
        var out: [String: String] = [:]
        for name in AnteCatalog.keyNames { if let v = get(name) { out[name] = v } }
        // Tokens of MCP servers Mieru signed in to (McpAuth), filled into their headers by Ante.
        lock.lock(); defer { lock.unlock() }
        for (k, v) in load() where k.hasPrefix("MIERU_MCP_") { out[k] = v }
        return out
    }
}

// ---------------------------------------------------------------------------
// Ante's provider catalog (`ante catalog`), read once.
// ---------------------------------------------------------------------------

enum AnteCatalog {
    private static var cached: [J]?

    static var providers: [J] {
        if let c = cached { return c }
        guard let bin = AnteEngine.binaryPath() else { return [] }
        let r = runSync(bin, ["catalog"], env: AnteEngine.environment())
        let list = (parseJSON(r.stdout) as? J)?.objs("providers") ?? []
        if !list.isEmpty { cached = list }
        return list
    }

    static func provider(_ id: String) -> J? { providers.first { $0.str("id") == id } }

    /// After catalog.json changed.
    static func reload() { cached = nil }

    private static func refs(_ provider: J) -> [String] {
        (provider["credential"] as? [String]) ?? [(provider["credential"] as? String)].compactMap { $0 }
    }

    /// The environment variable a provider's key is read from ("env:DEEPSEEK_API_KEY").
    static func keyName(_ provider: J) -> String? {
        refs(provider).first { $0.hasPrefix("env:") }.map { String($0.dropFirst(4)) }
    }

    /// The sign-in a provider uses instead of (or beside) a key ("oauth:antix").
    static func oauthProfile(_ provider: J) -> String? {
        refs(provider).first { $0.hasPrefix("oauth:") }.map { String($0.dropFirst(6)) }
    }

    /// Known key variables, even before the catalog has been read.
    static var keyNames: [String] {
        var names = ["DEEPSEEK_API_KEY", "ANTIX_API_KEY", "ANTHROPIC_API_KEY", "OPENAI_API_KEY", "OPENROUTER_API_KEY",
                     "GEMINI_API_KEY", "XAI_API_KEY", "DASHSCOPE_API_KEY", "ZAI_API_KEY", "MINIMAX_API_KEY",
                     "OPENAI_COMPATIBLE_API_KEY", "VERTEX_GEMINI_API_KEY"]
        for p in cached ?? [] { if let k = keyName(p), !names.contains(k) { names.append(k) } }
        return names
    }
}

// ---------------------------------------------------------------------------
// The process
// ---------------------------------------------------------------------------

final class AnteEngine {
    private let process = Process()
    private let input = Pipe(), output = Pipe(), errors = Pipe()
    private var buffer = Data()
    /// Every event, with the id of the operation that caused it and its time (ms).
    var onEvent: ((Any, String?, Double) -> Void)?
    var onExit: ((Int32) -> Void)?
    /// The end of Ante's stderr, for errors and bug reports.
    private(set) var log = ""

    /// MIERU_ANTE names a binary to use; otherwise the copy inside the app.
    static func binaryPath() -> String? {
        if let p = ProcessInfo.processInfo.environment["MIERU_ANTE"], exists(p) { return p }
        let p = Bundle.main.resourcePath.map { $0 + "/ante/ante" }
        return p.flatMap { exists($0) ? $0 : nil }
    }

    /// Ante's settings, sessions and memory: Mieru's own folder, apart from ~/.ante.
    static func home() -> String {
        ProcessInfo.processInfo.environment["ANTE_HOME"] ?? appSupportDir() + "/ante"
    }
    /// The agent's own files (its memory of a folder, plans, settings), which are not work to show.
    static func owns(_ path: String) -> Bool {
        ((path as NSString).expandingTildeInPath as NSString).standardizingPath.hasPrefix((home() as NSString).standardizingPath + "/")
    }

    /// What every Ante process gets: its home, no telemetry, and the stored provider keys.
    static func environment() -> [String: String] {
        var env: [String: String] = ["ANTE_HOME": home(), "ANTE_TELEMETRY": "off"]
        for (k, v) in Keys.all() { env[k] = v }
        // A home folder that is itself a git repository must not swallow every workspace in it.
        let h = NSHomeDirectory()
        let ceiling = ProcessInfo.processInfo.environment["GIT_CEILING_DIRECTORIES"].map { $0.isEmpty ? h : $0 + ":" + h } ?? h
        env["GIT_CEILING_DIRECTORIES"] = ceiling
        let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
        env["PATH"] = path + ":/usr/local/bin:/opt/homebrew/bin"
        return env
    }

    func start(cwd: String, extra: [String: String] = [:]) throws {
        guard let bin = AnteEngine.binaryPath() else {
            throw APIError(code: "ante-missing", message: "This copy of Mieru does not include the Ante engine.")
        }
        try? FileManager.default.createDirectory(atPath: AnteEngine.home(), withIntermediateDirectories: true)
        var env = ProcessInfo.processInfo.environment
        for (k, v) in AnteEngine.environment() { env[k] = v }
        env["MIERU_SOCK"] = BrowserAgentSocket.own
        for (k, v) in extra { env[k] = v }
        process.executableURL = URL(fileURLWithPath: bin)
        process.arguments = ["serve", "--stdio"]
        process.currentDirectoryURL = URL(fileURLWithPath: exists(cwd) ? cwd : NSHomeDirectory())
        process.environment = env
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        output.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            DispatchQueue.main.async { self?.received(d) }
        }
        errors.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            let s = String(decoding: d, as: UTF8.self)
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.log = String((self.log + s).suffix(20_000))
            }
        }
        process.terminationHandler = { [weak self] p in
            DispatchQueue.main.async { self?.onExit?(p.terminationStatus) }
        }
        try process.run()
    }

    private func received(_ d: Data) {
        // What was here held no line end. Searched again with every piece, one line of 8 MB (a picture the agent
        // looked at) kept the main thread for 1.8 s.
        var from = buffer.count
        buffer.append(d)
        while let nl = buffer[(buffer.startIndex + from)...].firstIndex(of: 0x0A) {
            let line = buffer.subdata(in: buffer.startIndex..<nl)
            buffer.removeSubrange(buffer.startIndex...nl)
            from = 0
            guard let msg = try? JSONSerialization.jsonObject(with: line, options: [.fragmentsAllowed]) as? J,
                  let event = msg["event"] else { continue }
            onEvent?(event, msg["parent"] as? String, AnteEngine.time(msg["timestamp"] as? String))
        }
    }

    private static let isoFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let iso = ISO8601DateFormatter()

    /// "2026-12-19T14:17:50.513365Z" → ms since 1970.
    static func time(_ s: String?) -> Double {
        guard let s = s, let d = isoFrac.date(from: s) ?? iso.date(from: s) else { return Date().timeIntervalSince1970 * 1000 }
        return d.timeIntervalSince1970 * 1000
    }

    /// Sends one operation; returns its id (a turn started by UserInput carries it as turn_id).
    @discardableResult
    func send(_ op: Any, id: String = "op_" + ULID.make()) -> String {
        guard process.isRunning, let d = try? JSONSerialization.data(withJSONObject: ["op": op, "id": id]) else { return id }
        input.fileHandleForWriting.write(d + Data([0x0A]))
        return id
    }

    var isRunning: Bool { process.isRunning }

    /// Ends it now. Killed within some milliseconds of a turn's end it had not saved that turn, and the
    /// model forgot it when the session was resumed: so it is told first, which takes about 5 ms.
    func terminate() {
        guard process.isRunning else { return }
        send("Shutdown")
        let until = Date().addingTimeInterval(0.3)      // one that is stuck does not hold the app
        while process.isRunning, Date() < until { usleep(2000) }
        if process.isRunning { process.terminate() }
    }

    func stop() {
        guard process.isRunning else { return }
        send("Shutdown")
        let p = process
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { if p.isRunning { p.terminate() } }
    }
}

// ---------------------------------------------------------------------------
// Ante events → session records
// ---------------------------------------------------------------------------

final class AnteTranslator {
    /// A record for the session log: type, data, time in ms.
    var record: (String, J, Double) -> Void = { _, _, _ in }
    /// What the user typed for a turn whose input Ante does not log (one that runs a skill).
    var typed: (String) -> String? = { _ in nil }
    private var lastInput: String?
    /// A live assistant-stream frame (start / chunk / end).
    var stream: (J) -> Void = { _ in }

    /// The step being written: its finished blocks, and which tool calls are already shown.
    private var blocks: [J] = []
    private var shown = Set<String>()
    private var tools: [String: J] = [:]
    private var attempt: String?
    private var counter = 0
    private(set) var running = false
    private(set) var turnId: String?
    private(set) var turnStarted: Double = 0
    private(set) var sessionInfo: J = [:]
    private(set) var extensions: J = [:]
    private(set) var context: J = [:]
    /// Usage of the whole session, summed.
    private(set) var usage: [String: Double] = [:]
    /// This turn: whether files were presented, the files written, and the last reply.
    private(set) var presented = false
    private(set) var written: [String] = []
    private(set) var lastReply = ""
    private(set) var toolCalls = 0

    var onPause: ((String, J) -> Void)?
    var onResume: (() -> Void)?
    var onChange: (() -> Void)?
    var onNotice: ((String, Bool) -> Void)?
    var onTodos: (([J]) -> Void)?
    var onToolEnd: ((_ name: String, _ text: String) -> Void)?
    /// Called before turn/end is recorded, so last files can still be presented.
    var beforeTurnEnd: (() -> Void)?
    var onTurnEnd: ((J) -> Void)?
    var onCompacted: (() -> Void)?
    var onContextReport: ((J) -> Void)?

    /// Ante names tools in CamelCase ("Bash", "WebFetch"); Mieru's transcript knows snake_case.
    static func toolName(_ n: String) -> String {
        switch n {
        case "AskUser", "AskUserQuestion": return "ask_user_question"
        case "Task", "Agent", "Subagent": return "subagent"
        case "MultiEdit": return "edit"
        case "mcp__mieru__present_files": return "present"
        case "mcp__mieru__schedule_create": return "schedule_create"
        default:
            if n.hasPrefix("mcp__") { return n }
            var out = ""
            for (i, ch) in n.enumerated() {
                if ch.isUppercase, i > 0 { out += "_" }
                out += ch.lowercased()
            }
            return out
        }
    }

    /// A tool result as text: Bash's stdout and stderr, a file's content, or the JSON.
    /// Longest text a tool result keeps for the conversation view.
    static let longText = 16_000

    /// A copy of a logged event with every very long string cut short: base64 data becomes a
    /// note of its size, long text keeps its start.
    static func trimmed(_ v: Any) -> Any {
        if let s = v as? String {
            guard s.utf16.count > longText else { return s }
            let head = s.prefix(400)
            if !head.contains(" ") && !head.contains("\n") && head.count >= 400 {
                return "[\(s.utf16.count / 1024) KB of data not shown]"
            }
            return String(s.prefix(longText)) + "\n… (\(s.utf16.count - longText) more characters not shown)"
        }
        if let j = v as? J { return j.mapValues { trimmed($0) } }
        if let a = v as? [Any] { return a.map { trimmed($0) } }
        return v
    }

    static func resultText(_ v: Any?) -> String {
        guard var v = v else { return "" }
        if let s = v as? String { return s }
        if let j = v as? J, j.count == 1, let inner = j["Completed"] ?? j["Failed"] ?? j["Error"] { v = inner }
        if let s = v as? String { return s }
        if let a = v as? [Any] {
            return a.map { x -> String in (x as? J)?.str("text") ?? resultText(x) }.joined(separator: "\n")
        }
        guard let j = v as? J else { return jsonText(v, pretty: true) }
        // A subagent's result: its report, with what it took.
        if let report = j.str("report") {
            var meta: [String] = []
            if let n = j.int("tool_use_count") { meta.append(n == 1 ? "1 tool use" : "\(n) tool uses") }
            if let ms = j.num("total_duration_ms") { meta.append(ms >= 60000 ? String(format: "%.1f min", ms / 60000) : String(format: "%.0f s", ms / 1000)) }
            return (meta.isEmpty ? "" : "_" + meta.joined(separator: " · ") + "_\n\n") + report
        }
        if j["stdout"] != nil || j["stderr"] != nil || j["exit_code"] != nil {
            var parts: [String] = []
            if let o = j.str("stdout"), !o.isEmpty { parts.append(o) }
            if let e = j.str("stderr"), !e.isEmpty { parts.append(e) }
            if let c = j.int("exit_code"), c != 0 { parts.append("Exit code \(c)") }
            return parts.joined(separator: "\n").trimmingCharacters(in: .newlines)
        }
        for k in ["content", "output", "text", "message", "result"] {
            if let s = j.str(k) { return s }
            if let a = j[k] as? [Any] { return resultText(a) }
        }
        return jsonText(j, pretty: true)
    }

    private func beginLive() {
        guard attempt == nil else { return }
        counter += 1
        let a = "a\(counter).\(Int.random(in: 0..<1_000_000))"
        attempt = a
        stream(["type": "start", "attemptId": a])
    }

    private func endLive() {
        guard let a = attempt else { return }
        stream(["type": "end", "attemptId": a])
        attempt = nil
    }

    private func toolBlock(_ t: J) -> J {
        let args = t["args"] ?? [:] as J
        return ["type": "tool-call", "id": t.str("id") ?? "", "name": AnteTranslator.toolName(t.str("name") ?? "tool"),
                "arguments": jsonText(args)]
    }

    /// Writes the step's finished blocks as one assistant message.
    private func commit(_ time: Double) {
        endLive()
        guard !blocks.isEmpty else { return }
        counter += 1
        record("assistant/message", ["message": ["id": "m\(Int(time))\(counter)", "role": "assistant", "content": blocks] as J], time)
        blocks = []
    }

    private func showTool(_ t: J) {
        let id = t.str("id") ?? ""
        if tools[id] == nil { toolCalls += 1 }
        tools[id] = t
        guard !shown.contains(id) else { return }
        shown.insert(id)
        blocks.append(toolBlock(t))
    }

    /// One Ante event. `live` is false while a saved log is read: nothing streams or asks then.
    func handle(_ event: Any, parent: String? = nil, time: Double = Date().timeIntervalSince1970 * 1000, live: Bool = true) {
        if let s = event as? String {
            if s == "CompactStart", live { onNotice?("Compacting the conversation…", false) }
            return
        }
        guard let e = event as? J, let name = e.keys.first else { return }
        let v = e[name]
        switch name {
        case "SessionStart", "SessionUpdated":
            sessionInfo = v as? J ?? [:]
            onChange?()
        case "ExtensionRefreshed":
            extensions = v as? J ?? [:]
            onChange?()
        case "UserInput":
            let text = v as? String ?? jsonText(v)
            lastInput = parent
            // A line for the agent alone (the sandbox changed) is no message of the user's.
            if text.hasPrefix(UserText.context), UserText.content(text).first?.str("text") == "" { return }
            counter += 1
            var data: J = ["source": ["kind": "user"], "id": "u\(Int(time))\(counter)", "content": UserText.content(text)]
            if let p = parent { data["turnId"] = p }
            record("user/message", data, time)
        case "TurnStart":
            running = true
            turnId = (v as? J)?.str("turn_id") ?? parent
            if let t = turnId, t != lastInput, let s = typed(t) { handle(["UserInput": s] as J, parent: t, time: time, live: live) }
            turnStarted = time
            record("turn/start", ["turnId": turnId ?? ""] as J, time)
            presented = false
            written = []
            lastReply = ""
            onChange?()
        case "ThinkingDelta", "MessageDelta":
            guard live else { return }
            // After a tool call a new step starts: close what came before it.
            if attempt == nil && !blocks.isEmpty && blocks.last?.str("type") == "tool-call" { commit(time) }
            beginLive()
            let reasoning = name == "ThinkingDelta"
            stream(["type": "chunk", "attemptId": attempt ?? "",
                    "chunk": ["index": reasoning ? 0 : 1, "type": reasoning ? "reasoning-delta" : "text-delta", "text": v as? String ?? ""] as J])
        case "Thinking":
            if !blocks.isEmpty && blocks.last?.str("type") == "tool-call" { commit(time) }
            if let t = v as? String, !t.isEmpty { blocks.append(["type": "reasoning", "text": t]) }
        case "AgentMessage":
            if !blocks.isEmpty && blocks.last?.str("type") == "tool-call" { commit(time) }
            if let t = v as? String, !t.isEmpty { blocks.append(["type": "text", "text": t]); lastReply = t }
        case "TurnPause":
            let p = v as? J ?? [:]
            let turn = p.str("turn_id") ?? ""
            let reason = p.obj("reason") ?? [:]
            if let a = reason.obj("Approval") {
                for t in a.objs("tools") { showTool(t) }
                commit(time)
                for t in a.objs("tools") {
                    record("approval/asked", ["id": t.str("id") ?? "", "callId": t.str("id") ?? "",
                                              "toolName": AnteTranslator.toolName(t.str("name") ?? "tool"),
                                              "reason": a.str("message") ?? ""], time)
                }
            } else {
                commit(time)
            }
            if live { onPause?(turn, reason) }
        case "TurnResume":
            if live { onResume?() }
        case "ToolStart":
            showTool(v as? J ?? [:])
            commit(time)
        case "ToolUpdate":
            // What a subagent is doing. Ante does not log these: they show while it runs.
            let t = v as? J ?? [:], id = t.str("tool_use_id") ?? ""
            guard live, AnteTranslator.toolName(tools[id]?.str("name") ?? "") == "subagent", let s = ToolText.step(t.str("message") ?? "") else { return }
            record("tool/progress", ["toolCallId": id, "text": s], time)
        case "ToolEnd":
            let t = v as? J ?? [:]
            let id = t.str("tool_use_id") ?? ""
            let status = t.str("status") ?? "Completed"
            let raw = t.str("tool_name").flatMap { $0.isEmpty ? nil : $0 } ?? tools[id]?.str("name") ?? ""
            let args = tools[id]?.obj("args") ?? [:]
            var text = AnteTranslator.resultText(t["result_json"].map { AnteTranslator.trimmed($0) })
            if status == "Denied" && text.isEmpty { text = "Rejected." }
            if status == "Cancelled" && text.isEmpty { text = "Cancelled." }
            // A call that ended without a ToolStart (denied before it ran) still shows.
            if !shown.contains(id), !raw.isEmpty { showTool(tools[id] ?? ["id": id, "name": raw, "args": args]); commit(time) }
            record("tool/result", ["message": ["toolCallId": id, "isError": status != "Completed",
                                               "content": [["type": "text", "text": text]]] as J], time)
            let ok = status == "Completed"
            if ok {
                switch raw {
                case "Write", "Edit", "MultiEdit":
                    if let p = args.str("file_path") ?? args.str("path") { written.append(p) }
                case "TodoWrite":
                    onTodos?(args.objs("todos"))
                case "mcp__mieru__present_files":
                    let files = args.objs("files").filter { $0.str("path") != nil }
                    if !files.isEmpty { presented = true; record("deliverables/presented", ["files": files], time) }
                default: break
                }
            }
            // Ante keeps no name for a command it moved to the background: the Jobs tab shows this one.
            if let job = t.obj("result_json")?.obj("Background")?.str("proc_id"), !job.contains("/"), let cmd = args.str("description") ?? args.str("command") {
                try? cmd.write(toFile: Jobs.dir + "/" + job + "/command.txt", atomically: true, encoding: .utf8)
            }
            if live { onToolEnd?(raw, text) }
        case "UsageUpdate":
            let u = (v as? J)?.obj("usage") ?? [:]
            for (k, x) in u { if let n = (x as? NSNumber)?.doubleValue { usage[k, default: 0] += n } }
            if let c = (v as? J)?.obj("context") { context = c }
            onChange?()
        case "CompactEnd":
            record("context/compacted", [:], time)
            if live { onCompacted?() }
        case "ContextReport":
            if live { onContextReport?(v as? J ?? [:]) }
        case "TurnEnd":
            commit(time)
            running = false
            let t = v as? J ?? [:]
            var reason: J = ["kind": "completed"]
            if let st = t["status"] as? J {
                if st["Interrupted"] != nil { reason = ["kind": "interrupted", "message": st.obj("Interrupted")?.str("reason") ?? ""] }
                else if let err = st.obj("Error") {
                    let lines = [err.str("headline") ?? "The turn failed."] + err.strs("details")
                    reason = ["kind": "error", "error": ["message": lines.joined(separator: "\n"), "code": (err.str("kind") ?? "").uppercased()] as J]
                }
            } else if (t["status"] as? String) == "Interrupted" {
                reason = ["kind": "interrupted"]
            }
            if live { beforeTurnEnd?() }
            record("turn/end", ["reason": reason], time)
            shown = []
            tools = [:]
            turnId = nil
            if live { onTurnEnd?(reason) }
            onChange?()
        case "Error":
            let n = v as? J ?? [:]
            if live { onNotice?(([n.str("headline") ?? "Ante reported an error."] + n.strs("details")).joined(separator: "\n"), true) }
        case "Info":
            let n = v as? J ?? [:]
            if live, let h = n.str("headline") ?? (v as? String) { onNotice?(([h] + n.strs("details")).joined(separator: "\n"), false) }
        default:
            break
        }
    }

    /// Records the answer next to the approval it settles.
    func decided(_ ids: [String], _ outcome: String) {
        for id in ids { record("approval/decided", ["id": id, "outcome": outcome], Date().timeIntervalSince1970 * 1000) }
    }

    /// A turn that never ended (the process quit): close it.
    /// Ends the running turn without Ante: `kind` "interrupted" for Stop (no error, nothing
    /// to report), "error" for a turn cut off by a quit or a failure.
    func abandon(_ message: String, kind: String = "error") {
        guard running else { return }
        let now = Date().timeIntervalSince1970 * 1000
        commit(now)
        running = false
        turnId = nil
        let reason: J = kind == "error" ? ["kind": "error", "error": ["message": message] as J] : ["kind": kind, "message": message]
        record("turn/end", ["reason": reason], now)
        // The same cleanup as a turn Ante ended: Full Access for the turn, approvals, the queue.
        onTurnEnd?(reason)
        onChange?()
    }
}

/// UserInput is plain text; attachments travel in it as tagged lines Mieru writes
/// and reads back, so the transcript can show them as pictures and file chips.
enum UserText {
    static let open = "<mieru-attachment "
    static let close = "</mieru-attachment>"
    static let hint = "(Attached files are on disk at the paths above; read them with your Read tool.)"
    /// The first line of a prompt sent in plan mode; the transcript leaves it out.
    static let planLine = "<mieru-mode plan/> Plan mode is on: investigate only. Do not create, change or delete files and do not run commands that change anything. Finish with a clear, numbered plan for the user to approve."

    /// A line only the agent reads (where a comment on a document belongs); the transcript leaves it out.
    static let context = "<mieru-context>"
    static func hidden(_ t: String) -> String { context + t.replacingOccurrences(of: "\n", with: " ") + "</mieru-context>" }

    /// A comment on a document, on a line of its own: the agent reads it, the transcript makes a card of it.
    static let commentOpen = "<mieru-comment>", commentClose = "</mieru-comment>"
    static func comment(_ b: J) -> String { commentOpen + jsonText(b.filter { $0.key != "type" }) + commentClose }
    static func comments(_ text: String) -> [J] { text.contains(commentOpen) ? content(text).filter { $0.str("type") == "comment" } : [] }

    /// The text Ante receives: the message, then one line per attachment.
    static func compose(_ text: String, _ files: [(kind: String, path: String, name: String)]) -> String {
        var s = text
        for f in files {
            let name = f.name.replacingOccurrences(of: "\"", with: "'")
            s += (s.isEmpty ? "" : "\n") + open + "kind=\"\(f.kind)\" name=\"\(name)\">\(f.path)" + close
        }
        if !files.isEmpty { s += "\n" + hint }
        return s
    }

    /// Content blocks for the transcript: the text, then each attachment as image, file or comment.
    static func content(_ text: String) -> [J] {
        var text = text
        if text.hasPrefix("<mieru-mode") { text = text.components(separatedBy: "\n").dropFirst().joined(separator: "\n") }
        if text.contains(context) { text = text.components(separatedBy: "\n").filter { !$0.hasPrefix(context) }.joined(separator: "\n") }
        guard text.contains(open) || text.contains(commentOpen) else { return [["type": "text", "text": text]] }
        var blocks: [J] = []
        var lines: [String] = []
        for line in text.components(separatedBy: "\n") {
            if line.hasPrefix(open), let end = line.range(of: close),
               let gt = line.range(of: ">", range: line.index(line.startIndex, offsetBy: open.count)..<end.lowerBound) {
                let attrs = String(line[line.index(line.startIndex, offsetBy: open.count)..<gt.lowerBound])
                let path = String(line[gt.upperBound..<end.lowerBound])
                func attr(_ k: String) -> String? {
                    guard let r = attrs.range(of: k + "=\"") else { return nil }
                    let rest = attrs[r.upperBound...]
                    return rest.firstIndex(of: "\"").map { String(rest[..<$0]) }
                }
                let kind = attr("kind") ?? "file"
                let name = attr("name") ?? (path as NSString).lastPathComponent
                blocks.append(["type": kind == "image" ? "image" : "file", "name": name, "attachment": ["name": name, "path": path] as J])
            } else if line.hasPrefix(commentOpen), line.hasSuffix(commentClose),
                      var c = parseJSON(String(line.dropFirst(commentOpen.count).dropLast(commentClose.count))) as? J {
                c["type"] = "comment"
                blocks.append(c)
            } else if line != hint {
                lines.append(line)
            }
        }
        let t = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return (t.isEmpty ? [] : [["type": "text", "text": t] as J]) + blocks
    }
}
