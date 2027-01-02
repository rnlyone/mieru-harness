// What the window shows, kept current from DSH's streams:
//   WorkspaceStore   workspace/follow     workspaces, their sessions, pins, archive
//   SessionStore     session/list + $events   every session's running state and summary
//   ProjectionStore  session/control      per-session values (title, todos, plan, goal, usage…)
//   SessionModel     session/follow       one session's log and its live assistant stream

import AppKit

final class WorkspaceStore {
    struct Workspace { let id: String; var path: String; var title: String; var sessionIds: [String] }
    private(set) var workspaces: [String: Workspace] = [:]
    private(set) var order: [String] = []
    private(set) var archived = Set<String>()
    private(set) var pinned: [String] = []
    var onChange: (() -> Void)?
    private var stream: RemoteStream?
    /// True once the first full list arrived; before that an empty list means "not known yet".
    private(set) var loaded = false
    private var waiting: [() -> Void] = []

    func whenLoaded(_ f: @escaping () -> Void) { if loaded { f() } else { waiting.append(f) } }

    var ordered: [Workspace] { order.compactMap { workspaces[$0] } + workspaces.values.filter { !order.contains($0.id) } }

    init(api: DSHAPI) {
        stream = api.stream("workspace/follow") { [weak self] v in self?.frame(v as? J ?? [:]) }
    }

    private func upsert(_ w: J) {
        guard let id = w.str("workspaceId") else { return }
        workspaces[id] = Workspace(id: id, path: w.str("path") ?? "", title: w.str("title") ?? "", sessionIds: w.strs("sessionIds"))
    }

    private func frame(_ f: J) {
        switch f.str("type") {
        case "baseline":
            let v = f.obj("value") ?? [:]
            workspaces = [:]
            for w in v.objs("items") { upsert(w) }
            order = v.objs("items").compactMap { $0.str("workspaceId") }
            archived = Set(v.strs("archivedSessionIds"))
            pinned = v.strs("pinnedSessionIds")
        case "upsert": upsert(f.obj("workspace") ?? [:])
        case "remove": if let id = f.str("workspaceId") { workspaces[id] = nil; order.removeAll { $0 == id } }
        case "order": order = f.strs("workspaceIds")
        case "archived": archived = Set(f.strs("archivedSessionIds"))
        case "pinned": pinned = f.strs("pinnedSessionIds")
        default: return
        }
        onChange?()
        if !loaded, f.str("type") == "baseline" {
            loaded = true
            let run = waiting
            waiting = []
            run.forEach { $0() }
        }
    }

    func workspace(of session: String) -> Workspace? { workspaces.values.first { $0.sessionIds.contains(session) } }
}

final class ProjectionStore {
    private(set) var values: [String: J] = [:]
    /// (sessionId, key)
    var onChange: ((String, String) -> Void)?
    private var stream: RemoteStream?

    init(api: DSHAPI) {
        stream = api.stream("session/control") { [weak self] v in self?.frame(v as? J ?? [:]) }
    }
    func get(_ session: String, _ key: String) -> Any? {
        let v = values[session]?[key]
        return v is NSNull ? nil : v
    }
    func seed(_ session: String, _ vals: J) {
        var cur = values[session] ?? [:]
        var added = false
        for (k, v) in vals where cur[k] == nil { cur[k] = v; added = true }
        values[session] = cur
        if added { onChange?(session, "*") }
    }
    private func frame(_ f: J) {
        switch f.str("type") {
        case "baseline":
            for (sid, p) in (f.at("value.projections") as? J ?? [:]) {
                values[sid] = (p as? J)?.obj("values") ?? [:]
                onChange?(sid, "*")
            }
        case "projection":
            guard let sid = f.str("sessionId"), let key = f.str("key") else { return }
            values[sid, default: [:]][key] = f["value"] ?? NSNull()
            onChange?(sid, key)
        default: break
        }
    }
}

final class SessionStore {
    struct Summary { let id: String; var updatedAt: Double; var running: Bool; var blank: Bool; var cwd: String; var parent: String?; var subagent: Bool }
    private(set) var sessions: [String: Summary] = [:]
    var onChange: (() -> Void)?
    var onError: ((String, String) -> Void)?
    /// A turn that was running has ended.
    var onFinished: ((String) -> Void)?
    private weak var api: DSHAPI?
    private let projections: ProjectionStore

    init(api: DSHAPI, hub: EventHub, projections: ProjectionStore) {
        self.api = api
        self.projections = projections
        hub.on("api-session/added") { [weak self] a in
            guard let s = (a as? [Any])?.first as? J else { return }
            self?.add(s)
            self?.onChange?()
        }
        hub.on("api-session/removed") { [weak self] a in
            if let id = (a as? [Any])?.first as? String { self?.sessions[id] = nil; self?.onChange?() }
        }
        hub.on("api-session/status") { [weak self] a in
            guard let arr = a as? [Any], let id = arr.first as? String else { return }
            let wasRunning = self?.sessions[id]?.running ?? false
            self?.sessions[id]?.running = arr.count > 1 && (arr[1] as? Bool ?? false)
            self?.sessions[id]?.updatedAt = Date().timeIntervalSince1970 * 1000
            self?.onChange?()
            if wasRunning, self?.sessions[id]?.running == false { self?.onFinished?(id) }
        }
        hub.on("api-session/error") { [weak self] a in
            guard let arr = a as? [Any], let id = arr.first as? String else { return }
            let msg = arr.dropFirst().first.map { ($0 as? J)?.str("message") ?? ($0 as? String) ?? jsonText($0) } ?? "The session failed."
            self?.onError?(id, msg)
        }
        reload()
    }

    private func add(_ s: J) {
        guard let id = s.str("sessionId") else { return }
        sessions[id] = Summary(id: id, updatedAt: s.num("updatedAt") ?? 0, running: s.bool("running"), blank: s.bool("blank"),
                               cwd: s.str("cwd") ?? "", parent: s.str("parentSessionId"), subagent: s.str("origin") == "subagent")
        if let p = s.at("projections.values") as? J { projections.seed(id, p) }
    }

    func reload(cursor: String? = nil) {
        var req: J = [:]
        if let c = cursor { req["cursor"] = c }
        api?.call("session/list", ["_request": req]) { [weak self] r in
            guard let self = self, case .success(let v) = r, let j = v as? J else { return }
            for s in j.objs("items") { self.add(s) }
            self.onChange?()
            if let next = j.str("nextCursor") { self.reload(cursor: next) }
        }
    }

    func title(_ id: String) -> String {
        if let t = projections.get(id, "title") as? String, !t.isEmpty { return plainTitle(t) }
        return "New Session"
    }
}

// ---------------------------------------------------------------------------
// One session's transcript
// ---------------------------------------------------------------------------

struct Item {
    enum Kind { case user, thought, text, tool, approval, notice, error, compaction, divider, group, deliverables }
    let id: String
    let kind: Kind
    var text = ""
    var seq = 0
    var name = ""
    var args: J = [:]
    var argsText = ""
    var output = ""
    var status = ""          // tool: running | done | error | waiting; approval: outcome
    var images = 0
    var files: [String] = []
    /// For `.user`: each attachment record, with "block" set to image or file.
    /// For `.deliverables`: the presented files, `path` and `description`.
    var attachments: [J] = []
    var messageId = ""
    var live = false
    var time: Double = 0
    /// For `.tool`: when its result came.
    var ended: Double = 0
    /// For `.group`: the steps folded into it.
    var children: [Item] = []
    /// For errors: the failure's code (TRANSPORT, TIMEOUT, HTTP_500…), when known.
    var code = ""
    /// In a meeting room: who, and what it answers.
    var line: RoomLine?
}

/// Splits `<think>…</think>` out of model text. Some models put their reasoning there
/// instead of in reasoning blocks; an open tag with no close is still being written.
func splitThinking(_ text: String) -> (thought: String, rest: String) {
    guard let open = text.range(of: "<think>") else { return ("", text) }
    let before = String(text[..<open.lowerBound])
    let after = text[open.upperBound...]
    guard let close = after.range(of: "</think>") else { return (String(after), before) }
    let inner = String(after[..<close.lowerBound])
    let tail = splitThinking(String(after[close.upperBound...]))
    let thought = [inner, tail.thought].filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.joined(separator: "\n\n")
    return (thought, before + tail.rest)
}

final class SessionModel {
    let id: String
    let address: J
    private weak var api: DSHAPI?
    private var stream: RemoteStream?
    private(set) var header: J = [:]
    private(set) var events: [J] = [] { didSet { settled = nil } }
    /// The items of `events`, kept while only the live reply changes.
    private var settled: (items: [Item], turnStart: Double)?
    private(set) var hasMore = false
    private(set) var cursor = 0
    private(set) var loaded = false
    /// A block still being streamed. A reference type so appending deltas does not copy the
    /// whole accumulated string on every chunk.
    private final class LiveBlock {
        var type = "text"
        var text = ""
        var name = ""
        var args = ""
    }
    /// attemptId → blocks by index.
    private var live: [(id: String, blocks: [Int: LiveBlock])] = []
    var onChange: (() -> Void)?
    var onLive: (() -> Void)?
    var onFailure: ((APIError) -> Void)?
    /// Files the agent presented in a turn that just ended live (not from history).
    var onPresented: (([J]) -> Void)?
    /// A Markdown file the agent started writing (path, content), and its write finishing.
    var onNoteWrite: ((String, String) -> Void)?
    var onNoteDone: ((String) -> Void)?
    private var noteCalls: [String: String] = [:]
    private var turnFiles: [J] = []

    /// `api` is nil for a session fed by another engine (see ante.swift) through `feed`.
    init(api: DSHAPI?, sessionId: String, address: J? = nil) {
        self.api = api
        self.id = sessionId
        self.address = address ?? ["kind": "session", "sessionId": sessionId]
    }

    func start() {
        stream?.cancel()
        let s = api?.stream("session/follow", ["request": ["address": address, "assistantStream": true,
                                                            "turnWindow": ["minMessages": 30, "minTurns": 6], "maxMessages": 120] as J]) { [weak self] v in
            self?.frame(v as? J ?? [:])
        }
        s?.onEnd = { [weak self] e in if let e = e { self?.onFailure?(e) } }
        stream = s
    }
    func stop() { stream?.cancel(); stream = nil }

    /// Takes a frame shaped like session/follow's, from an engine that is not DSH.
    func feed(_ f: J) { frame(f) }

    private func frame(_ f: J) {
        switch f.str("type") {
        case "snapshot":
            header = f.obj("header") ?? [:]
            cursor = f.int("cursor") ?? 0
            hasMore = f.bool("hasMore")
            events = f.objs("records").compactMap { $0.obj("event") }
            live = []
            if let base = f.at("assistantStream.attempts") as? [J] {
                for a in base { if let aid = a.str("attemptId") { live.append((aid, [:])); for c in a.objs("chunks") { chunk(aid, c) } } }
            }
            loaded = true
            onChange?()
        case "event":
            guard let e = f.obj("event") else { return }
            if let seq = e.int("seq"), let last = events.last?.int("seq"), seq <= last { return }
            events.append(e)
            cursor = max(cursor, e.int("seq") ?? cursor)
            switch e.str("type") {
            case "deliverables/presented": turnFiles += e.obj("data")?.objs("files") ?? []
            case "assistant/message":
                for b in e.at("data.message.content") as? [J] ?? [] where b.str("type") == "tool-call" && ["write", "edit"].contains(b.str("name") ?? "") {
                    guard let a = parseJSON(b.str("arguments") ?? "") as? J, let p = a.str("file_path") ?? a.str("path"),
                          LocalViewer.markdown.contains((p as NSString).pathExtension.lowercased()) else { continue }
                    noteCalls[b.str("id") ?? ""] = p
                    onNoteWrite?(p, b.str("name") == "write" ? (a.str("content") ?? "") : "")
                }
            case "tool/result":
                if let id = e.at("data.message.toolCallId") as? String, let p = noteCalls.removeValue(forKey: id) { onNoteDone?(p) }
            case "turn/end":
                let files = turnFiles
                turnFiles = []
                if !files.isEmpty, (e.at("data.reason.kind") as? String ?? "completed") == "completed" { onChange?(); onPresented?(files); return }
            default: break
            }
            onChange?()
        case "assistant-stream":
            guard let fr = f.obj("frame"), let aid = fr.str("attemptId") else { return }
            switch fr.str("type") {
            case "start": live.append((aid, [:])); onLive?()
            case "chunk": chunk(aid, fr.obj("chunk") ?? [:]); onLive?()
            case "end", "abandoned", "reset":
                live.removeAll { $0.id == aid }
                onChange?()
            default: break
            }
        default: break
        }
    }

    private func chunk(_ aid: String, _ c: J) {
        guard let i = live.firstIndex(where: { $0.id == aid }) else { return }
        let idx = c.int("index") ?? 0
        let b: LiveBlock
        if let existing = live[i].blocks[idx] {
            b = existing
        } else {
            b = LiveBlock()
            live[i].blocks[idx] = b
        }
        switch c.str("type") {
        case "block-start": b.type = c.str("blockType") ?? "text"
        case "text-delta": b.text += c.str("text") ?? ""
        case "reasoning-delta": b.type = "reasoning"; b.text += c.str("text") ?? ""
        case "tool-call-delta":
            b.type = "tool-call"
            if let n = c.str("name") { b.name = n }
            b.args += c.str("argumentsDelta") ?? ""
        case "block-end":
            if let blk = c.obj("block") {
                b.type = blk.str("type") ?? b.type
                b.text = blk.str("text") ?? b.text
                if let n = blk.str("name") { b.name = n }
                if let a = blk.str("arguments") { b.args = a }
            }
        default: return
        }
    }

    var isStreaming: Bool { !live.isEmpty }
    var liveLength: Int { live.reduce(0) { $0 + $1.blocks.values.reduce(0) { $0 + $1.text.utf8.count } } }

    func loadEarlier(_ done: @escaping () -> Void) {
        guard hasMore, let first = events.first?.int("seq") else { done(); return }
        api?.call("session/page", ["request": ["address": address, "throughSeq": cursor, "beforeSeq": first,
                                               "turnWindow": ["minMessages": 30, "minTurns": 6], "maxMessages": 120] as J]) { [weak self] r in
            guard let self = self else { return }
            if case .success(let v) = r, let j = v as? J {
                let older = j.objs("records").compactMap { $0.obj("event") }.filter { ($0.int("seq") ?? 0) < first }
                self.events = older + self.events
                self.hasMore = j.bool("hasMore")
                self.onChange?()
            }
            done()
        }
    }

    // -- building the transcript ------------------------------------------------

    static func content(_ blocks: [J]) -> (text: String, images: Int, files: [String], attachments: [J]) {
        var text: [String] = [], images = 0, files: [String] = [], attachments: [J] = []
        for b in blocks {
            let kind = b.str("type") ?? ""
            switch kind {
            case "text": text.append(b.str("text") ?? "")
            case "image", "file", "file-reference":
                // The record sits under `attachment` (older events put the name on the block).
                var a = b.obj("attachment") ?? b.obj("file") ?? [:]
                if a.str("name") == nil, let n = b.str("name") { a["name"] = n }
                a["block"] = kind == "image" ? "image" : "file"
                attachments.append(a)
                if kind == "image" { images += 1 } else { files.append(a.str("name") ?? "file") }
            case "comment": attachments.append(b.merging(["block": "comment"]) { $1 })
            default: break
            }
        }
        return (text.joined(separator: "\n"), images, files, attachments)
    }

    func items() -> [Item] {
        let base = settled ?? settledItems()
        settled = base
        var out = base.items
        // The reply being written right now.
        for a in live {
            for idx in a.blocks.keys.sorted() {
                let b = a.blocks[idx]!
                switch b.type {
                case "reasoning": var it = Item(id: "L\(a.id).\(idx)", kind: .thought, text: b.text); it.live = true; out.append(it)
                case "tool-call":
                    var it = Item(id: "L\(a.id).\(idx)", kind: .tool)
                    it.name = b.name; it.argsText = b.args; it.args = parseJSON(b.args) as? J ?? [:]; it.status = "writing"; it.live = true
                    out.append(it)
                default:
                    let parts = splitThinking(b.text)
                    if !parts.thought.isEmpty { var it = Item(id: "L\(a.id).\(idx)t", kind: .thought, text: parts.thought); it.live = true; out.append(it) }
                    let t = parts.rest.trimmingCharacters(in: .newlines)
                    if !t.isEmpty { var it = Item(id: "L\(a.id).\(idx)", kind: .text, text: t); it.live = true; out.append(it) }
                }
            }
        }
        for k in out.indices where out[k].live && out[k].time == 0 { out[k].time = base.turnStart }
        return out
    }

    private func settledItems() -> (items: [Item], turnStart: Double) {
        var out: [Item] = []
        var toolIndex: [String: Int] = [:]
        var approvalIndex: [String: Int] = [:]
        // Files the agent presented this turn: shown together once the turn ends.
        var presented: [J] = [], presentedSeq = 0
        // When the latest turn started: what a live step counts its time from.
        var turnStart: Double = 0
        func flushPresented() {
            guard !presented.isEmpty else { return }
            var it = Item(id: "d\(presentedSeq)", kind: .deliverables, seq: presentedSeq)
            it.attachments = presented
            out.append(it)
            presented = []
        }
        for e in events {
            let type = e.str("type") ?? ""
            let d = e.obj("data") ?? [:]
            let seq = e.int("seq") ?? 0
            let time = e.num("time") ?? 0
            let made = out.count
            defer { for i in made..<out.count where out[i].time == 0 { out[i].time = time } }
            switch type {
            case "turn/start":
                turnStart = time
            case "user/message":
                guard d.at("source.kind") as? String == "user" else { continue }
                let c = SessionModel.content(d.objs("content"))
                var it = Item(id: "u\(seq)", kind: .user, text: c.text, seq: seq)
                it.images = c.images; it.files = c.files; it.attachments = c.attachments; it.messageId = d.str("id") ?? ""; it.time = time
                out.append(it)
            case "assistant/message":
                let m = d.obj("message") ?? [:]
                for (n, b) in m.objs("content").enumerated() {
                    switch b.str("type") {
                    case "reasoning":
                        let t = b.str("text") ?? ""
                        if !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { out.append(Item(id: "r\(seq).\(n)", kind: .thought, text: t, seq: seq)) }
                    case "text":
                        let parts = splitThinking(b.str("text") ?? "")
                        if !parts.thought.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { out.append(Item(id: "r\(seq).\(n)t", kind: .thought, text: parts.thought, seq: seq)) }
                        let t = parts.rest.trimmingCharacters(in: .newlines)
                        if !t.isEmpty { var it = Item(id: "t\(seq).\(n)", kind: .text, text: t, seq: seq); it.messageId = m.str("id") ?? "\(seq)"; out.append(it) }
                    case "tool-call":
                        let cid = b.str("id") ?? "\(seq).\(n)"
                        var it = Item(id: "c" + cid, kind: .tool, seq: seq)
                        it.name = b.str("name") ?? "tool"
                        it.argsText = b.str("arguments") ?? ""
                        it.args = parseJSON(it.argsText) as? J ?? [:]
                        it.status = "running"
                        toolIndex[cid] = out.count
                        out.append(it)
                    default: break
                    }
                }
            case "tool/result":
                let m = d.obj("message") ?? [:]
                let cid = m.str("toolCallId") ?? ""
                let c = SessionModel.content(m.objs("content"))
                let text = c.text
                // A session read back from Ante has no record of the answer, only that the call ended.
                if let i = approvalIndex[cid], out[i].status == "asked" { out[i].status = "allowed" }
                if let i = toolIndex[cid] {
                    out[i].output = text
                    out[i].ended = time
                    // Pictures a step produced (a screenshot, a captured page) show beside its group.
                    out[i].attachments = c.attachments.filter { $0.str("block") == "image" }
                    out[i].status = (m.bool("isError") || d.bool("isError")) ? "error" : "done"
                }
            case "tool/progress":
                // The last few steps of a subagent, until its report takes their place.
                if let i = toolIndex[d.str("toolCallId") ?? ""], out[i].status == "running" {
                    out[i].output = (out[i].output.components(separatedBy: "\n").filter { !$0.isEmpty }.suffix(11) + [d.str("text") ?? ""]).joined(separator: "\n")
                }
            case "job/registered", "job/settled":
                if let cid = d.at("toolCall.callId") as? String, let i = toolIndex[cid], type == "job/registered", out[i].status == "running" {
                    out[i].status = "running"
                }
            case "approval/asked":
                // Ante pauses again for the same call when a waiting turn is stopped: one row.
                if approvalIndex[d.str("id") ?? ""] != nil { continue }
                var it = Item(id: "a" + (d.str("id") ?? "\(seq)"), kind: .approval, text: d.str("reason") ?? "", seq: seq)
                it.name = d.str("toolName") ?? ""
                it.status = "asked"
                approvalIndex[d.str("id") ?? ""] = out.count
                out.append(it)
                if let cid = d.str("callId"), let i = toolIndex[cid] { out[i].status = "waiting" }
            case "approval/decided":
                let id = d.str("id") ?? "", outcome = d.str("outcome") ?? "decided"
                if let i = approvalIndex[id] { out[i].status = outcome }
                if outcome.hasPrefix("allowed"), let i = toolIndex[id], out[i].status == "waiting" { out[i].status = "running" }
            case "deliverables/presented":
                presented += d.objs("files")
                presentedSeq = seq
            case "turn/end":
                flushPresented()
                let kind = d.at("reason.kind") as? String ?? "completed"
                // Nobody can answer what the turn was still asking.
                for i in approvalIndex.values where out[i].status == "asked" { out[i].status = "cancelled" }
                if ["cancelled", "interrupted", "aborted", "stopped"].contains(kind) {
                    let why = d.at("reason.message") as? String ?? ""
                    out.append(Item(id: "e\(seq)", kind: .notice, text: why.isEmpty || why == "turn cancelled" ? "Stopped." : why, seq: seq))
                }
                else if kind != "completed" {
                    let msg = (d.at("reason.error.message") as? String) ?? (d.at("reason.message") as? String) ?? kind
                    var it = Item(id: "e\(seq)", kind: .error, text: msg, seq: seq)
                    it.code = d.at("reason.error.code") as? String ?? ""
                    if let st = d.at("reason.error.status") as? Int { it.code += it.code.isEmpty ? "HTTP \(st)" : " · HTTP \(st)" }
                    appendError(it, to: &out)
                }
                for (_, i) in toolIndex where out[i].status == "running" || out[i].status == "waiting" { out[i].status = kind == "completed" ? "done" : "stopped"; out[i].ended = time }
            case "turn/error", "step/error", "llm/error", "agent/error":
                let msg = (d.at("error.message") as? String) ?? d.str("message") ?? jsonText(d)
                var it = Item(id: "x\(seq)", kind: .error, text: msg, seq: seq)
                it.code = d.at("error.code") as? String ?? ""
                appendError(it, to: &out)
            case "llm/retry":
                // Folded into the turn's steps: "Retrying (2 of 5)…"
                var it = Item(id: "y\(seq)", kind: .notice, seq: seq)
                it.name = "retry"
                let n = d.int("retry") ?? 1, max = d.int("maxRetries")
                it.text = "Retry \(n)\(max.map { " of \($0)" } ?? ""): " + ((d.at("failure.message") as? String) ?? "request failed")
                it.code = d.at("failure.code") as? String ?? ""
                it.status = "retry"
                out.append(it)
            default:
                if type.hasPrefix("compaction/") && type.hasSuffix("applied") || type == "context/compacted" {
                    out.append(Item(id: "k\(seq)", kind: .compaction, text: "Earlier conversation was compacted.", seq: seq))
                }
            }
        }
        flushPresented()
        // The step itself says that it waits or ran, and the card asks: only a refusal is a row.
        return (out.filter { !($0.kind == .approval && ($0.status == "asked" || $0.status.hasPrefix("allowed"))) }, turnStart)
    }

    /// One failure is reported by several events (step, turn); show it once.
    private func appendError(_ it: Item, to out: inout [Item]) {
        if let last = out.last(where: { $0.kind != .tool && $0.kind != .thought && !($0.kind == .notice && $0.name == "retry") }),
           last.kind == .error, last.text == it.text {
            if last.code.isEmpty, !it.code.isEmpty, let i = out.lastIndex(where: { $0.id == last.id }) { out[i].code = it.code }
            return
        }
        out.append(it)
    }

}

// ---------------------------------------------------------------------------
// How a tool call reads in the transcript
// ---------------------------------------------------------------------------

enum ToolText {
    /// A subagent's step as Ante words it, `Bash(command="ls", description="List files")` or
    /// a line of its reply, in the words the transcript uses; nil for the note that it started.
    static func step(_ message: String) -> String? {
        if message.contains(" launched by Agent call ") { return nil }
        var line = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if let r = line.range(of: "^[A-Za-z_]\\w*\\(", options: .regularExpression) {
            var it = Item(id: "", kind: .tool)
            it.name = AnteTranslator.toolName(String(line[r].dropLast()))
            let re = try! NSRegularExpression(pattern: #"[(\s](\w+)="((?:[^"\\]|\\.)*)""#), text = line as NSString
            for m in re.matches(in: line, range: NSRange(location: 0, length: text.length)) where it.args[text.substring(with: m.range(at: 1))] == nil {
                it.args[text.substring(with: m.range(at: 1))] = text.substring(with: m.range(at: 2)).replacingOccurrences(of: "\\n", with: " ").replacingOccurrences(of: "\\\"", with: "\"")
            }
            let t = title(it)
            line = t.detail.isEmpty ? t.verb : t.verb + " " + t.detail
        }
        line = line.components(separatedBy: .newlines).first ?? ""
        return line.isEmpty ? nil : line.count > 70 ? line.prefix(69) + "…" : line
    }

    static func title(_ it: Item) -> (verb: String, detail: String) {
        let a = it.args
        func s(_ k: String) -> String? { a.str(k).flatMap { $0.isEmpty ? nil : $0 } }
        switch it.name {
        case "bash", "pwsh": return ("Bash", s("description") ?? s("command") ?? "")
        case "read", "read_image": return ("Read", short(s("file_path")))
        case "write": return ("Write", short(s("file_path")))
        case "edit": return ("Edit", short(s("file_path")))
        case "glob": return ("Find files", s("pattern") ?? "")
        case "grep": return ("Search", s("pattern") ?? "")
        case "web_search": return ("Web search", (a["queries"] as? [String])?.joined(separator: ", ") ?? "")
        case "web_fetch": return ("Fetch", s("url") ?? "")
        case "todo_write": return ("Update to-dos", "")
        case "ask_user_question": return ("Question", "")
        case "subagent", "subagent_fork":
            let kind = s("subagent_type").flatMap { $0.isEmpty || $0 == "general-purpose" ? nil : humanize($0) }
            let now = it.status == "running" ? it.output.components(separatedBy: "\n").last ?? "" : ""
            return (kind.map { "Subagent · " + $0 } ?? "Subagent", [s("description") ?? "", now].filter { !$0.isEmpty }.joined(separator: " · "))
        case "send_message": return ("Message agent", s("agent_id") ?? "")
        case "present": return ("Present", ((a["files"] as? [Any])?.count).map { "\($0) file(s)" } ?? "")
        case "skill": return ("Skill", s("name") ?? "")
        case "create_goal": return ("Set goal", s("objective") ?? "")
        case "update_goal": return ("Update goal", s("action") ?? "")
        case "exit_plan_mode": return ("Plan ready", "")
        case "schedule_create": return ("Schedule", s("title") ?? s("prompt") ?? "")
        case "mcp__mieru__creation_guide": return ("Read the guide", s("type") == "slides" ? "Slides" : "Whiteboard")
        case "mcp__mieru__creation_read": return ("Look at", s("path").map(Documents.stem) ?? "")
        case "mcp__mieru__creation_edit": return ("Edit", s("path").map(Documents.stem) ?? "")
        case "mcp__mieru__team_list": return ("Check the team", "")
        case "mcp__mieru__team_send": return ("Ask " + (s("to") ?? "a teammate"), s("message") ?? "")
        case "workflow": return ("Workflow", "")
        case "job_output": return ("Job output", s("job_id") ?? "")
        case "job_kill": return ("Stop job", s("job_id") ?? "")
        case "working_directory": return ("Change directory", s("cd") ?? "")
        default: return (humanize(it.name.replacingOccurrences(of: "_", with: " ")), "")
        }
    }
    static func short(_ p: String?) -> String {
        guard let p = p else { return "" }
        return (p as NSString).lastPathComponent
    }
    /// The interesting part of the arguments, for the expanded view.
    static func body(_ it: Item) -> String? {
        let a = it.args
        switch it.name {
        case "bash", "pwsh": return a.str("command")
        case "write": return a.str("content")
        case "web_fetch", "read", "glob", "grep": return nil
        case "todo_write", "ask_user_question", "edit": return nil
        case "subagent", "subagent_fork": return a.str("prompt")
        case "exit_plan_mode": return a.str("plan")
        case "workflow": return a.str("script")
        default: return it.argsText.isEmpty || it.argsText == "{}" ? nil : jsonText(a, pretty: true)
        }
    }
}

/// A title as plain text: Markdown marks and trailing colons removed.
func plainTitle(_ t: String) -> String {
    var s = t.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "__", with: "").replacingOccurrences(of: "`", with: "")
    s = s.replacingOccurrences(of: "^#+\\s*", with: "", options: .regularExpression)
    s = s.components(separatedBy: "\n").first ?? s
    s = s.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ":")))
    return s.isEmpty ? "New Session" : s
}
