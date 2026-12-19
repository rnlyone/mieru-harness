// The API the windows talk to. Until 1.4 it was DSH's own web API, served by Node.js;
// since 1.5 the same calls and streams are answered inside the app (backend.swift), with
// Ante running each session:
//   * calls:   method name + args, answered once
//   * streams: open, items down (and terminal input up), cancel
//   * events:  the "$events" stream (approvals, session status…), answered through
//              the "$events/result" call.

import AppKit

typealias J = [String: Any]

extension Dictionary where Key == String, Value == Any {
    func str(_ k: String) -> String? { self[k] as? String }
    func obj(_ k: String) -> J? { self[k] as? J }
    func objs(_ k: String) -> [J] { self[k] as? [J] ?? [] }
    func strs(_ k: String) -> [String] { self[k] as? [String] ?? [] }
    func num(_ k: String) -> Double? { (self[k] as? NSNumber)?.doubleValue }
    func int(_ k: String) -> Int? { (self[k] as? NSNumber)?.intValue }
    func bool(_ k: String) -> Bool { self[k] as? Bool ?? false }
    /// Value at a dotted path, e.g. "a.b.c".
    func at(_ path: String) -> Any? {
        var cur: Any? = self
        for part in path.split(separator: ".") { cur = (cur as? J)?[String(part)] }
        return cur
    }
}

func jsonData(_ v: Any) -> Data { (try? JSONSerialization.data(withJSONObject: v, options: [.fragmentsAllowed])) ?? Data() }
func jsonText(_ v: Any?, pretty: Bool = false) -> String {
    guard let v = v, !(v is NSNull) else { return "null" }
    if let s = v as? String { return pretty ? s : "\"\(s)\"" }
    let opts: JSONSerialization.WritingOptions = pretty ? [.prettyPrinted, .sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes] : [.fragmentsAllowed, .withoutEscapingSlashes]
    return (try? JSONSerialization.data(withJSONObject: v, options: opts)).flatMap { String(data: $0, encoding: .utf8) } ?? "\(v)"
}
func parseJSON(_ s: String) -> Any? { s.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0, options: [.fragmentsAllowed]) } }

struct APIError: Error, CustomStringConvertible {
    let code: String
    let message: String
    var description: String { message.isEmpty ? code : message }
    /// The provider has no key (or account) to answer with.
    var isMissingKey: Bool {
        let m = message.lowercased()
        return code.contains("credentials") || code.contains("sign-in") || m.contains("api key") || m.contains("no credential") || m.contains("401") && m.contains("auth")
    }
}

// ---------------------------------------------------------------------------
// Calls and streams, answered inside the app (backend.swift) instead of by a DSH process
// ---------------------------------------------------------------------------

/// Where the DSH harness kept its data; read only for attachments of older sessions.
func dshHome() -> String { ProcessInfo.processInfo.environment["DSH_HOME"] ?? NSHomeDirectory() + "/.dsh" }

final class RemoteStream {
    let id: String
    let endpoint: String
    let args: J
    var onItem: ((Any) -> Void)?
    /// nil when the stream ended normally.
    var onEnd: ((APIError?) -> Void)?
    var persistent = true
    fileprivate(set) var closed = false
    /// Set by the backend: values the window sends up (terminal input), and the close.
    var onUplink: ((Any) -> Void)?
    var onCancel: (() -> Void)?

    fileprivate init(id: String, endpoint: String, args: J) {
        self.id = id; self.endpoint = endpoint; self.args = args
    }
    /// Uplink item (terminal input).
    func send(_ value: Any) { guard !closed else { return }; onUplink?(value) }
    func cancel() {
        guard !closed else { return }
        closed = true
        let c = onCancel
        onCancel = nil; onUplink = nil
        c?()
    }
    /// Backend side: one item down to the window.
    func push(_ value: Any) {
        guard !closed else { return }
        if Thread.isMainThread { onItem?(value) } else { DispatchQueue.main.async { [weak self] in self?.onItem?(value) } }
    }
    /// Backend side: the stream is over.
    func finish(_ error: APIError? = nil) {
        guard !closed else { return }
        closed = true
        onCancel = nil; onUplink = nil
        onEnd?(error)
    }
}

/// The API the windows use. It once spoke HTTP to DSH; now every call and stream is
/// answered by the Backend, which runs Ante and keeps the rest itself.
final class DSHAPI: NSObject {
    let backend: Backend
    private var nextId = 0
    var closed = false
    /// Always connected: kept for the window's status line.
    var onConnection: ((Bool) -> Void)?

    init(backend: Backend) {
        self.backend = backend
        super.init()
    }

    func call(_ method: String, _ args: J = [:], _ done: ((Result<Any, APIError>) -> Void)? = nil) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, !self.closed else { return }
            self.backend.call(method, args) { r in
                if Thread.isMainThread { done?(r) } else { DispatchQueue.main.async { done?(r) } }
            }
        }
    }

    /// Calls and reports a failure in an alert on `window`; `ok` runs on success.
    func run(_ method: String, _ args: J = [:], in window: NSWindow? = nil, _ ok: ((Any) -> Void)? = nil) {
        call(method, args) { r in
            switch r {
            case .success(let v): ok?(v)
            case .failure(let e): showError(e.description, in: window)
            }
        }
    }

    @discardableResult
    func stream(_ endpoint: String, _ args: J = [:], persistent: Bool = true, _ onItem: @escaping (Any) -> Void) -> RemoteStream {
        nextId += 1
        let s = RemoteStream(id: "s\(nextId)", endpoint: endpoint, args: args)
        s.onItem = onItem
        s.persistent = persistent
        // Held until the backend has it, so a caller may keep it or not.
        DispatchQueue.main.async { [weak self] in
            guard let self = self, !s.closed, !self.closed else { return }
            self.backend.open(s)
        }
        return s
    }

    func close() { closed = true }

    /// Reads a workspace file's bytes (images, PDFs).
    func readBytes(scope: String, path: String, _ done: @escaping (Data?) -> Void) {
        call("workspaceFiles/readBytes", ["workspaceFileScopeId": scope, "path": path, "options": [:] as J]) { r in
            guard case .success(let v) = r, let j = v as? J else { done(nil); return }
            done(j["data"] as? Data)
        }
    }

    /// Writes a host export (the session log ZIP) to `file`.
    func download(_ path: String, query: [URLQueryItem], to file: URL, _ done: @escaping (APIError?) -> Void) {
        var q: J = [:]
        for i in query { q[i.name] = i.value ?? "" }
        call("$export/" + path, ["query": q, "to": file.path]) { r in
            if case .failure(let e) = r { done(e) } else { done(nil) }
        }
    }
}

// ---------------------------------------------------------------------------
// Forwarded events: approvals, questions, session status, plugin changes…
// ---------------------------------------------------------------------------

final class EventHub {
    private weak var api: DSHAPI?
    private var stream: RemoteStream?
    private var clientId: String?
    private var listeners: [String: [(Any) -> Void]] = [:]
    /// Waterfall events (approval/request…) wait for an answer: call `reply` with the value, or nil to pass.
    var onRequest: ((_ event: String, _ agentId: String, _ request: J, _ reply: @escaping (Any?) -> Void) -> Void)?

    init(api: DSHAPI) {
        self.api = api
        stream = api.stream("$events", [:]) { [weak self] v in self?.item(v) }
    }

    func on(_ event: String, _ f: @escaping (_ args: Any) -> Void) { listeners[event, default: []].append(f) }

    private func item(_ v: Any) {
        guard let f = v as? J else { return }
        switch f.str("type") {
        case "ready": clientId = f.str("clientId")
        case "emit":
            let name = f.str("event") ?? ""
            for l in listeners[name] ?? [] { l(f["args"] ?? NSNull()) }
            for l in listeners["*"] ?? [] { l(["event": name, "args": f["args"] ?? NSNull()] as J) }
        case "waterfall":
            guard let eventId = f.str("eventId") else { return }
            let reply: (Any?) -> Void = { [weak self] value in
                guard let self = self, let client = self.clientId else { return }
                var outcome: J = ["kind": "next"]
                if let value = value { outcome = ["kind": "result", "value": value] }
                self.api?.call("$events/result", ["clientId": client, "eventId": eventId, "outcome": outcome])
            }
            if let h = onRequest { h(f.str("event") ?? "", f.str("agentId") ?? "", f.obj("request") ?? [:], reply) } else { reply(nil) }
        default: break
        }
    }
}

// ---------------------------------------------------------------------------
// Small shared helpers
// ---------------------------------------------------------------------------

func showError(_ text: String, in window: NSWindow?) {
    let a = NSAlert()
    a.messageText = "Mieru"
    a.informativeText = text
    a.alertStyle = .warning
    if let w = window, w.isVisible, w.attachedSheet == nil { a.beginSheetModal(for: w) } else { a.runModal() }
}

/// Short relative time: "now", "5m", "3h", "2d", or a date.
func relativeTime(_ ms: Double) -> String {
    let d = Date().timeIntervalSince1970 - ms / 1000
    if d < 60 { return "now" }
    if d < 3600 { return "\(Int(d / 60))m" }
    if d < 86400 { return "\(Int(d / 3600))h" }
    if d < 86400 * 7 { return "\(Int(d / 86400))d" }
    let f = DateFormatter()
    f.dateFormat = "d MMM"
    return f.string(from: Date(timeIntervalSince1970: ms / 1000))
}

func formatTokens(_ n: Double) -> String {
    if n >= 1_000_000 { return String(format: "%.1fM", n / 1_000_000) }
    if n >= 1000 { return String(format: "%.1fk", n / 1000) }
    return "\(Int(n))"
}

func humanize(_ key: String) -> String {
    var out = ""
    for (i, ch) in key.enumerated() {
        if ch.isUppercase && i > 0 { out += " " }
        out += i == 0 ? ch.uppercased() : (ch == "-" || ch == "_" ? " " : String(ch))
    }
    return out
}
