// Ante engine preview.
//
// Ante (github.com/AntigmaLabs/ante) is an agent harness in one Rust binary, with no Node.
// This file runs `ante serve --stdio`, speaks its JSONL protocol (ops in, events out),
// and shows its session with Mieru's own transcript: AnteTranslator rewrites Ante's
// events into the session/follow frames SessionModel already understands.
//
// It is a preview beside the DSH harness, in its own window (Mieru > Try Ante Engine…).
// Not covered yet: attachments, resuming earlier sessions, slash commands, the right panel.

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
// The DeepSeek API key for Ante, in the login keychain (never in a file).
// ---------------------------------------------------------------------------

enum AnteKey {
    private static let service = "Mieru Ante Engine"
    private static let account = "DEEPSEEK_API_KEY"

    static func get() -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecReturnData as String: true]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    static func set(_ key: String) {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account]
        SecItemDelete(q as CFDictionary)
        guard !key.isEmpty else { return }
        var add = q
        add[kSecValueData as String] = Data(key.utf8)
        SecItemAdd(add as CFDictionary, nil)
    }
}

// ---------------------------------------------------------------------------
// The process
// ---------------------------------------------------------------------------

final class AnteEngine {
    private let process = Process()
    private let input = Pipe(), output = Pipe(), errors = Pipe()
    private var buffer = Data()
    /// Every event, with the id of the operation that caused it.
    var onEvent: ((Any, String?) -> Void)?
    var onExit: ((Int32) -> Void)?
    /// The end of Ante's stderr, for errors and bug reports.
    private(set) var log = ""

    /// MIERU_ANTE names a binary to use; otherwise the copy inside the app.
    static func binaryPath() -> String? {
        if let p = ProcessInfo.processInfo.environment["MIERU_ANTE"], exists(p) { return p }
        let p = Bundle.main.resourcePath.map { $0 + "/ante/ante" }
        return p.flatMap { exists($0) ? $0 : nil }
    }

    /// Ante's settings, sessions and memory: its own folder, apart from ~/.ante.
    static func home() -> String {
        ProcessInfo.processInfo.environment["ANTE_HOME"] ?? appSupportDir() + "/ante"
    }

    func start(cwd: String) throws {
        guard let bin = AnteEngine.binaryPath() else {
            throw APIError(code: "ante-missing", message: "This copy of Mieru does not include the Ante engine.")
        }
        try? FileManager.default.createDirectory(atPath: AnteEngine.home(), withIntermediateDirectories: true)
        var env = ProcessInfo.processInfo.environment
        env["ANTE_HOME"] = AnteEngine.home()
        env["ANTE_TELEMETRY"] = "off"        // release builds export logs and metrics by default
        if env["DEEPSEEK_API_KEY"] == nil, let key = AnteKey.get() { env["DEEPSEEK_API_KEY"] = key }
        process.executableURL = URL(fileURLWithPath: bin)
        process.arguments = ["serve", "--stdio"]
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        process.environment = env
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        output.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            DispatchQueue.main.async { self?.received(d) }
        }
        errors.fileHandleForReading.readabilityHandler = { [weak self] h in
            let s = String(decoding: h.availableData, as: UTF8.self)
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
        buffer.append(d)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer.subdata(in: buffer.startIndex..<nl)
            buffer.removeSubrange(buffer.startIndex...nl)
            guard let msg = try? JSONSerialization.jsonObject(with: line, options: [.fragmentsAllowed]) as? J,
                  let event = msg["event"] else { continue }
            onEvent?(event, msg["parent"] as? String)
        }
    }

    /// Sends one operation; returns its id (a turn started by UserInput carries it as turn_id).
    @discardableResult
    func send(_ op: Any) -> String {
        let id = "op_" + ULID.make()
        guard process.isRunning, let d = try? JSONSerialization.data(withJSONObject: ["op": op, "id": id]) else { return id }
        input.fileHandleForWriting.write(d + Data([0x0A]))
        return id
    }

    var isRunning: Bool { process.isRunning }

    /// At quit there is no time for a polite Shutdown.
    func terminate() { if process.isRunning { process.terminate() } }

    func stop() {
        guard process.isRunning else { return }
        send("Shutdown")
        let p = process
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { if p.isRunning { p.terminate() } }
    }
}

// ---------------------------------------------------------------------------
// Ante events → session/follow frames
// ---------------------------------------------------------------------------

final class AnteTranslator {
    let model: SessionModel
    private var seq = 0
    /// The step being written: its finished blocks, and which tool calls are already shown.
    private var blocks: [J] = []
    private var shown = Set<String>()
    private var attempt: String?
    private var deltas = 0
    private(set) var running = false
    private(set) var sessionInfo: J = [:]
    private(set) var usage: J = [:]

    /// A pause that needs an answer: Approval or Question, with the turn's id.
    var onPause: ((String, J) -> Void)?
    var onResume: (() -> Void)?
    var onChange: (() -> Void)?
    var onNotice: ((String, Bool) -> Void)?

    init(model: SessionModel) {
        self.model = model
        model.feed(["type": "snapshot", "records": [] as [J], "cursor": 0])
    }

    private func record(_ type: String, _ data: J) {
        seq += 1
        model.feed(["type": "event", "event": ["type": type, "seq": seq, "time": Date().timeIntervalSince1970 * 1000, "data": data] as J])
    }

    private func stream(_ type: String, _ extra: J = [:]) {
        guard let a = attempt else { return }
        var f: J = ["type": type, "attemptId": a]
        for (k, v) in extra { f[k] = v }
        model.feed(["type": "assistant-stream", "frame": f])
    }

    /// Ante names tools in CamelCase ("Bash", "WebFetch"); Mieru's transcript knows snake_case.
    static func toolName(_ n: String) -> String {
        switch n {
        case "AskUser", "AskUserQuestion": return "ask_user_question"
        case "Task", "Agent", "Subagent": return "subagent"
        case "MultiEdit": return "edit"
        default:
            var out = ""
            for (i, ch) in n.enumerated() {
                if ch.isUppercase, i > 0 { out += "_" }
                out += ch.lowercased()
            }
            return out
        }
    }

    /// A tool result as text: Bash's stdout and stderr, a file's content, or the JSON.
    static func resultText(_ v: Any?) -> String {
        guard var v = v else { return "" }
        if let s = v as? String { return s }
        if let j = v as? J, j.count == 1, let inner = j["Completed"] ?? j["Failed"] { v = inner }
        if let s = v as? String { return s }
        guard let j = v as? J else { return jsonText(v, pretty: true) }
        if j["stdout"] != nil || j["stderr"] != nil || j["exit_code"] != nil {
            var parts: [String] = []
            if let o = j.str("stdout"), !o.isEmpty { parts.append(o) }
            if let e = j.str("stderr"), !e.isEmpty { parts.append(e) }
            if let c = j.int("exit_code"), c != 0 { parts.append("Exit code \(c)") }
            return parts.joined(separator: "\n").trimmingCharacters(in: .newlines)
        }
        for k in ["content", "output", "text", "message"] { if let s = j.str(k) { return s } }
        return jsonText(j, pretty: true)
    }

    private func beginLive() {
        guard attempt == nil else { return }
        attempt = "a\(seq).\(Int.random(in: 0..<1_000_000))"
        deltas = 0
        stream("start")
    }

    private func endLive() {
        guard attempt != nil else { return }
        stream("end")
        attempt = nil
    }

    private func toolBlock(_ t: J) -> J {
        let args = t["args"] ?? [:] as J
        return ["type": "tool-call", "id": t.str("id") ?? "", "name": AnteTranslator.toolName(t.str("name") ?? "tool"),
                "arguments": jsonText(args)]
    }

    /// Writes the step's finished blocks as one assistant message.
    private func commit() {
        endLive()
        guard !blocks.isEmpty else { return }
        record("assistant/message", ["message": ["id": "m\(seq + 1)", "role": "assistant", "content": blocks] as J])
        blocks = []
    }

    func handle(_ event: Any) {
        if let s = event as? String {
            if s == "CompactStart" { onNotice?("Compacting the conversation…", false) }
            return
        }
        guard let e = event as? J, let name = e.keys.first else { return }
        let v = e[name]
        switch name {
        case "SessionStart", "SessionUpdated":
            sessionInfo = v as? J ?? [:]
            onChange?()
        case "UserInput":
            let text = v as? String ?? jsonText(v)
            record("user/message", ["source": ["kind": "user"], "id": "u\(seq + 1)", "content": [["type": "text", "text": text]]])
        case "TurnStart":
            running = true
            onChange?()
        case "ThinkingDelta", "MessageDelta":
            // After a tool call a new step starts: close what came before it.
            if attempt == nil && !blocks.isEmpty && blocks.last?.str("type") == "tool-call" { commit() }
            beginLive()
            let reasoning = name == "ThinkingDelta"
            stream("chunk", ["chunk": ["index": reasoning ? 0 : 1, "type": reasoning ? "reasoning-delta" : "text-delta",
                                       "text": v as? String ?? ""] as J])
            deltas += 1
        case "Thinking":
            if let t = v as? String, !t.isEmpty { blocks.append(["type": "reasoning", "text": t]) }
        case "AgentMessage":
            if let t = v as? String, !t.isEmpty { blocks.append(["type": "text", "text": t]) }
        case "TurnPause":
            let p = v as? J ?? [:]
            let turn = p.str("turn_id") ?? ""
            let reason = p.obj("reason") ?? [:]
            if let a = reason.obj("Approval") {
                for t in a.objs("tools") where !shown.contains(t.str("id") ?? "") {
                    shown.insert(t.str("id") ?? ""); blocks.append(toolBlock(t))
                }
                commit()
                for t in a.objs("tools") {
                    record("approval/asked", ["id": t.str("id") ?? "", "callId": t.str("id") ?? "",
                                              "toolName": AnteTranslator.toolName(t.str("name") ?? "tool"),
                                              "reason": a.str("message") ?? ""])
                }
            } else {
                commit()
            }
            onPause?(turn, reason)
        case "TurnResume":
            onResume?()
        case "ToolStart":
            let t = v as? J ?? [:]
            let id = t.str("id") ?? ""
            if !shown.contains(id) { shown.insert(id); blocks.append(toolBlock(t)); commit() }
        case "ToolEnd":
            let t = v as? J ?? [:]
            let status = t.str("status") ?? "Completed"
            var text = AnteTranslator.resultText(t["result_json"])
            if status == "Denied" && text.isEmpty { text = "Rejected." }
            record("tool/result", ["message": ["toolCallId": t.str("tool_use_id") ?? "", "isError": status != "Completed",
                                               "content": [["type": "text", "text": text]]] as J])
        case "UsageUpdate":
            usage = v as? J ?? [:]
            onChange?()
        case "CompactEnd":
            record("context/compacted", [:])
        case "TurnEnd":
            commit()
            running = false
            let t = v as? J ?? [:]
            var reason: J = ["kind": "completed"]
            if let st = t["status"] as? J {
                if let i = st.obj("Interrupted") { reason = ["kind": "interrupted", "message": i.str("reason") ?? ""] }
                else if let err = st.obj("Error") {
                    let lines = [err.str("headline") ?? "The turn failed."] + err.strs("details")
                    reason = ["kind": "error", "error": ["message": lines.joined(separator: "\n"), "code": (err.str("kind") ?? "").uppercased()] as J]
                }
            }
            record("turn/end", ["reason": reason])
            shown = []
            onChange?()
        case "Error":
            let n = v as? J ?? [:]
            onNotice?(([n.str("headline") ?? "Ante reported an error."] + n.strs("details")).joined(separator: "\n"), true)
        case "Info":
            let n = v as? J ?? [:]
            if let h = n.str("headline") { onNotice?(h, false) }
        default:
            break
        }
    }

    /// Records the answer next to the approval it settles.
    func decided(_ ids: [String], _ outcome: String) {
        for id in ids { record("approval/decided", ["id": id, "outcome": outcome]) }
    }
}

// ---------------------------------------------------------------------------
// The preview window
// ---------------------------------------------------------------------------

final class AnteWindow: NSObject, NSWindowDelegate {
    let window: NSWindow
    private let transcript = TranscriptView()
    private let composer = ComposerView()
    private let titleLabel = makeLabel("Ante (Experimental)", size: 14, weight: .semibold)
    private let subtitle = makeLabel("", size: 11.5, color: Theme.inkSoft)
    private let statusText = makeLabel("", size: 11.5, color: Theme.inkSoft)
    private let access = NSPopUpButton(frame: .zero, pullsDown: false)
    private var engine: AnteEngine?
    private var model: SessionModel?
    private var translator: AnteTranslator?
    private var pending: (turn: String, reason: J)?
    private var queued: [String] = []
    private var sessionReady = false
    private var notices: [Item] = []
    private var renderScheduled = false
    private(set) var cwd: String
    /// Called on every pause and when a turn ends (used by --ante-window snapshots).
    var onSettled: ((String) -> Void)?

    static let modes: [(title: String, value: String)] = [("Ask before changes", "strict"), ("Auto", "auto"), ("Full access", "yolo")]

    init(cwd: String) {
        self.cwd = cwd
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 760),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        super.init()
        window.title = "Ante (Experimental)"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.minSize = NSSize(width: 560, height: 460)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()

        let back = SeaBackdrop()
        window.contentView = back

        let folder = pushButton("Folder…") { [weak self] in self?.chooseFolder() }
        let key = pushButton("API Key…") { [weak self] in self?.askKey() }
        let fresh = pushButton("New Session") { [weak self] in self?.newSession() }
        for m in AnteWindow.modes { access.addItem(withTitle: m.title) }
        access.target = self
        access.action = #selector(modeChanged)
        access.toolTip = "What Ante may do without asking"
        let titles = vstack([titleLabel, subtitle], spacing: 1)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let header = hstack([titles, spacer, access, folder, key, fresh], spacing: 8)
        header.translatesAutoresizingMaskIntoConstraints = false

        transcript.translatesAutoresizingMaskIntoConstraints = false
        composer.access.isHidden = true
        composer.preset.isHidden = true
        composer.model.isHidden = true
        composer.plus.isHidden = true
        composer.onSend = { [weak self] text, att in self?.send(text, att) }
        composer.onStop = { [weak self] in self?.engine?.send("Interrupt") }
        statusText.translatesAutoresizingMaskIntoConstraints = false

        for v in [header, transcript, composer, statusText] as [NSView] { back.addSubview(v) }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: back.topAnchor, constant: 10),
            header.leadingAnchor.constraint(equalTo: back.leadingAnchor, constant: 84),
            header.trailingAnchor.constraint(equalTo: back.trailingAnchor, constant: -14),
            transcript.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 10),
            transcript.leadingAnchor.constraint(equalTo: back.leadingAnchor),
            transcript.trailingAnchor.constraint(equalTo: back.trailingAnchor),
            composer.topAnchor.constraint(equalTo: transcript.bottomAnchor, constant: 8),
            composer.leadingAnchor.constraint(equalTo: back.leadingAnchor, constant: 16),
            composer.trailingAnchor.constraint(equalTo: back.trailingAnchor, constant: -16),
            statusText.topAnchor.constraint(equalTo: composer.bottomAnchor, constant: 6),
            statusText.leadingAnchor.constraint(equalTo: composer.leadingAnchor, constant: 6),
            statusText.bottomAnchor.constraint(equalTo: back.bottomAnchor, constant: -10),
        ])
        refreshHeader()
    }

    func show() {
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(composer.text)
        if engine == nil { newSession() }
    }

    func windowWillClose(_ notification: Notification) { engine?.stop(); engine = nil }
    func terminate() { engine?.terminate() }

    // -- engine ---------------------------------------------------------------------

    private var mode: String { AnteWindow.modes[max(0, access.indexOfSelectedItem)].value }

    func newSession() {
        let m = SessionModel(api: nil, sessionId: "ante-" + ULID.make())
        let t = AnteTranslator(model: m)
        model = m
        translator = t
        pending = nil
        notices = []
        sessionReady = false
        transcript.clear()
        m.onChange = { [weak self] in self?.renderSoon() }
        m.onLive = { [weak self] in self?.renderSoon() }
        t.onChange = { [weak self] in self?.refreshHeader(); self?.refreshStatus() }
        t.onNotice = { [weak self] text, error in self?.notice(text, error: error) }
        t.onPause = { [weak self] turn, reason in
            self?.pending = (turn, reason)
            self?.renderCards()
            self?.refreshStatus()
            if !NSApp.isActive { NSApp.requestUserAttention(.criticalRequest) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self?.onSettled?("pause") }
        }
        t.onResume = { [weak self] in self?.pending = nil; self?.renderCards(); self?.refreshStatus() }

        if engine == nil || engine?.isRunning == false {
            let e = AnteEngine()
            e.onEvent = { [weak self] ev, _ in self?.event(ev) }
            e.onExit = { [weak self, weak e] status in
                guard let self = self, self.engine === e else { return }
                self.engine = nil
                self.sessionReady = false
                let tail = e?.log.split(separator: "\n").suffix(4).joined(separator: "\n") ?? ""
                self.notice("Ante stopped (status \(status)).\(tail.isEmpty ? "" : "\n" + tail)", error: status != 0)
                self.refreshStatus()
            }
            do { try e.start(cwd: cwd) } catch {
                notice((error as? APIError)?.message ?? error.localizedDescription, error: true)
                render()
                return
            }
            engine = e
        }
        engine?.send(["StartSession": ["provider": "deepseek", "cwd": cwd, "permission_mode": mode] as J])
        render()
        refreshStatus()
    }

    private func event(_ ev: Any) {
        if let e = ev as? J, e["SessionStart"] != nil {
            sessionReady = true
            let q = queued
            queued = []
            q.forEach { engine?.send(["UserInput": $0]) }
        }
        translator?.handle(ev)
        if let e = ev as? J, e["TurnEnd"] != nil {
            renderCards()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.onSettled?("end") }
        }
    }

    func send(_ text: String, _ attachments: [ComposerView.Attachment]) {
        if !attachments.isEmpty { notice("The Ante preview does not send attachments yet; only the text was sent.", error: false) }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        if engine == nil { newSession() }
        if sessionReady { engine?.send(["UserInput": t]) } else { queued.append(t) }
    }

    @objc private func modeChanged() {
        engine?.send(["UpdateSession": ["permission_mode": mode]])
    }

    private func chooseFolder() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.directoryURL = URL(fileURLWithPath: cwd)
        p.prompt = "Use Folder"
        p.beginSheetModal(for: window) { [weak self] r in
            guard r == .OK, let self = self, let u = p.url else { return }
            self.cwd = u.path
            self.engine?.stop()
            self.engine = nil
            self.newSession()
        }
    }

    private func askKey() {
        let a = NSAlert()
        a.messageText = "DeepSeek API key for Ante"
        a.informativeText = "Ante keeps its own key. It is stored in your login keychain and given to Ante when it starts."
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        field.placeholderString = AnteKey.get() == nil ? "sk-…" : "A key is saved. Type a new one to replace it."
        a.accessoryView = field
        a.addButton(withTitle: "Save")
        a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = field
        a.beginSheetModal(for: window) { [weak self] r in
            guard r == .alertFirstButtonReturn else { return }
            let key = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { return }
            AnteKey.set(key)
            // The key is read when Ante starts.
            self?.engine?.stop()
            self?.engine = nil
            self?.newSession()
        }
    }

    // -- answering pauses -----------------------------------------------------------

    private func answerApproval(_ decision: String) {
        guard let p = pending, let a = p.reason.obj("Approval") else { return }
        let ids = a.objs("tools").compactMap { $0.str("id") }
        engine?.send(["ApprovalResponse": ["turn_id": p.turn, "responses": ids.map { ["tool_use_id": $0, "decision": decision] }] as J])
        translator?.decided(ids, decision == "Deny" ? "rejected" : "allowed")
        pending = nil
        renderCards()
        window.makeFirstResponder(composer.text)
    }

    private func answerQuestion(_ reply: Any) {
        guard let p = pending, let q = p.reason.obj("Question") else { return }
        engine?.send(["QuestionResponse": ["turn_id": p.turn, "tool_use_id": q.str("tool_use_id") ?? "", "reply": reply] as J])
        pending = nil
        renderCards()
    }

    // -- drawing ----------------------------------------------------------------------

    private func cardFrame(_ views: [NSView]) -> NSView {
        let card = FillView(Theme.fillStrong, radius: 14, border: Theme.ink.withAlphaComponent(0.6))
        let st = vstack([], spacing: 10)
        for v in views { addFull(v, to: st) }
        pin(st, in: card, NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14))
        return card
    }

    private func renderCards() {
        var cards: [NSView] = []
        if let p = pending, let a = p.reason.obj("Approval") {
            let tools = a.objs("tools")
            let names = tools.map { humanize(AnteTranslator.toolName($0.str("name") ?? "tool").replacingOccurrences(of: "_", with: " ")) }
            var views: [NSView] = [makeLabel("Allow \(Set(names).sorted().joined(separator: ", "))?", size: 14, weight: .semibold)]
            for t in tools {
                let args = t.obj("args") ?? [:]
                let detail = args.str("command") ?? args.str("file_path") ?? args.str("url") ?? jsonText(args, pretty: true)
                let lang = t.str("name") == "Bash" ? "bash" : Highlighter.language(forPath: args.str("file_path") ?? "")
                views.append(CodeBlockView(String(detail.prefix(4000)), language: lang, header: false))
            }
            let allow = pushButton("Allow Once", primary: true) { [weak self] in self?.answerApproval("Accept") }
            let session = pushButton("Allow for Session") { [weak self] in self?.answerApproval("AcceptForSession") }
            let reject = pushButton("Reject") { [weak self] in self?.answerApproval("Deny") }
            reject.keyEquivalent = "\u{1b}"
            views.append(hstack([allow, session, reject, makeLabel("Return allows, Esc rejects", size: 11, color: Theme.inkSoft)], spacing: 8))
            cards.append(cardFrame(views))
        } else if let p = pending, let q = p.reason.obj("Question") {
            var views: [NSView] = []
            var pickers: [(NSPopUpButton, NSTextField)] = []
            for spec in q.objs("questions") {
                if let h = spec.str("header") { views.append(makeLabel(h.uppercased(), size: 10.5, weight: .semibold, color: Theme.inkSoft)) }
                views.append(selectable(plain(spec.str("question") ?? "", size: 14, weight: .semibold)))
                let pop = NSPopUpButton(frame: .zero, pullsDown: false)
                for o in spec.objs("options") { pop.addItem(withTitle: o.str("label") ?? "") }
                pop.addItem(withTitle: "Other (type below)")
                let note = NSTextField(string: "")
                note.placeholderString = "Add a note, or your own answer"
                views.append(pop)
                views.append(note)
                pickers.append((pop, note))
            }
            let send = pushButton("Answer", primary: true) { [weak self] in
                let answers: [J] = pickers.map { pop, note in
                    let other = pop.indexOfSelectedItem == pop.numberOfItems - 1
                    var a: J = ["selected": other ? [] : [pop.titleOfSelectedItem ?? ""]]
                    let n = note.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !n.isEmpty { a["note"] = n }
                    return a
                }
                self?.answerQuestion(["Answered": answers])
            }
            let skip = pushButton("Skip") { [weak self] in self?.answerQuestion("Dismissed") }
            views.append(hstack([send, skip], spacing: 8))
            cards.append(cardFrame(views))
        }
        transcript.setCards(cards)
    }

    private func notice(_ text: String, error: Bool) {
        let n = (model?.events.last?.int("seq") ?? 0)
        var it = Item(id: "n\(notices.count).\(n)", kind: error ? .error : .notice, text: text, seq: n)
        it.time = Date().timeIntervalSince1970 * 1000
        notices.append(it)
        renderSoon()
    }

    private func renderSoon() {
        guard !renderScheduled else { return }
        renderScheduled = true
        DispatchQueue.main.async { [weak self] in self?.renderScheduled = false; self?.render() }
    }

    private func render() {
        var items = model?.items() ?? []
        // Notices go after the last event they followed.
        for n in notices {
            let at = items.lastIndex(where: { $0.seq <= n.seq && !$0.live }).map { $0 + 1 } ?? items.count
            items.insert(n, at: min(at, items.count))
        }
        transcript.show(items, hasMore: false, loadEarlier: nil)
        refreshStatus()
    }

    private func refreshHeader() {
        let info = translator?.sessionInfo ?? [:]
        let nonEmpty = { (k: String) in (info.at(k) as? String).flatMap { $0.isEmpty ? nil : $0 } }
        let model = nonEmpty("model.display_name") ?? nonEmpty("model.id") ?? (info["model"] as? String)
        let folder = (cwd as NSString).abbreviatingWithTildeInPath
        subtitle.stringValue = [nonEmpty("provider.display_name"), model, folder].compactMap { $0 }.joined(separator: "  ·  ")
        if let t = info.str("title"), !t.isEmpty { titleLabel.stringValue = plainTitle(t) } else { titleLabel.stringValue = "Ante (Experimental)" }
        if let m = info.str("permission_mode"), let i = AnteWindow.modes.firstIndex(where: { $0.value == m }) { access.selectItem(at: i) }
    }

    private func refreshStatus() {
        let running = translator?.running ?? false
        composer.running = running
        var parts: [String] = []
        if engine == nil { parts.append("Ante is not running") }
        else if !sessionReady { parts.append("Starting Ante…") }
        else if pending != nil { parts.append(pending?.reason.obj("Question") != nil ? "Waiting for your answer" : "Waiting for your approval") }
        else if running { parts.append("Working…") }
        if let u = translator?.usage, let used = u.at("context.used_tokens") as? Double, let limit = u.at("context.limit_tokens") as? Double, limit > 0 {
            parts.append("Context \(formatTokens(used)) of \(formatTokens(limit))")
        }
        statusText.stringValue = parts.joined(separator: "  ·  ")
    }

    /// The window's picture, for checking the preview without a screen recording.
    func snapshot(to path: String) {
        guard let view = window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
}

// ---------------------------------------------------------------------------
// Command line: Mieru --ante-test "prompt"
// Runs one turn headless, allows every tool, prints the transcript items.
// ---------------------------------------------------------------------------

func runAnteTest(_ prompt: String) -> Int32 {
    let cwd = ProcessInfo.processInfo.environment["MIERU_ANTE_CWD"] ?? FileManager.default.currentDirectoryPath
    let model = SessionModel(api: nil, sessionId: "ante-test")
    let t = AnteTranslator(model: model)
    let e = AnteEngine()
    var status: Int32 = 1
    var started = false
    t.onPause = { turn, reason in
        if let a = reason.obj("Approval") {
            let ids = a.objs("tools").compactMap { $0.str("id") }
            print("approval asked for \(ids.count) tool(s): \(a.objs("tools").map { $0.str("name") ?? "" })")
            e.send(["ApprovalResponse": ["turn_id": turn, "responses": ids.map { ["tool_use_id": $0, "decision": "Accept"] }] as J])
            t.decided(ids, "allowed")
        } else if let q = reason.obj("Question") {
            print("question: dismissed")
            e.send(["QuestionResponse": ["turn_id": turn, "tool_use_id": q.str("tool_use_id") ?? "", "reply": "Dismissed"] as J])
        }
    }
    t.onNotice = { text, error in print(error ? "error: \(text)" : "notice: \(text)") }
    e.onEvent = { ev, _ in
        t.handle(ev)
        if let j = ev as? J {
            if j["SessionStart"] != nil, !started {
                started = true
                print("session: \((t.sessionInfo.at("model.id") as? String) ?? "?") in \(t.sessionInfo.str("cwd") ?? "?")")
                e.send(["UserInput": prompt])
            }
            if let end = j["TurnEnd"] as? J {
                for it in model.items() {
                    let body = (it.kind == .tool ? "\(it.name) [\(it.status)] \(it.argsText) -> \(it.output)" : it.text)
                        .replacingOccurrences(of: "\n", with: "⏎")
                    print("  \(it.kind)".padding(toLength: 14, withPad: " ", startingAt: 0) + String(body.prefix(160)))
                }
                status = (end["status"] as? String) == "Completed" ? 0 : 2
                e.stop()
            }
        }
    }
    e.onExit = { _ in exit(status) }
    do { try e.start(cwd: cwd) } catch { print("cannot start Ante: \(error)"); return 1 }
    e.send(["StartSession": ["provider": "deepseek", "cwd": cwd, "permission_mode": "strict", "save_session": false] as J])
    DispatchQueue.main.asyncAfter(deadline: .now() + 120) { print("timed out"); exit(3) }
    dispatchMain()
}
