// The connection to Mieru Harness: the same API its own web interface uses.
//
// The app starts `dsh --profile <ours> --no-open --port 0` (the web host, which carries
// every DSH feature) and talks to it on 127.0.0.1:
//   * calls:   POST /api/<namespace>/<method>  {type:"client-request", rpcId, method, payload:{args}}
//   * streams: one WebSocket on /api/remote.mux, multiplexing open/item/end/cancel frames
//   * events:  the "$events" stream (approvals, session status, plugin changes…), answered
//              through the "$events/result" call.
// Nothing is served to a browser; the page itself is never loaded.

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
        code.contains("credentials") || code.contains("sign-in") || message.lowercased().contains("api key")
    }
}

// ---------------------------------------------------------------------------
// The DSH process
// ---------------------------------------------------------------------------

let kProfile = "deepseek-native"

func dshHome() -> String { ProcessInfo.processInfo.environment["DSH_HOME"] ?? NSHomeDirectory() + "/.dsh" }

final class DSHServer {
    let process = Process()
    var onURL: ((URL) -> Void)?
    var onExit: ((String) -> Void)?
    private(set) var log = ""
    private var announced = false

    static var pidFile: String { appSupportDir() + "/server.pid" }

    /// A server left behind by a crash of an earlier run of this app.
    static func stopLeftover() {
        guard let s = try? String(contentsOfFile: pidFile, encoding: .utf8), let pid = Int32(s.trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
        try? FileManager.default.removeItem(atPath: pidFile)
        let r = runSync("/bin/ps", ["-o", "command=", "-p", "\(pid)"])
        if r.stdout.contains("--profile \(kProfile)") { kill(pid, SIGTERM) }
    }

    /// Our own profile, made once from DSH's web template, so the official app's profile is never touched.
    static func ensureProfile(node: String, dsh: String, shim: [String]) {
        guard !exists(dshHome() + "/profiles/" + kProfile) else { return }
        _ = runSync(node, shim + [dsh, "--profile", kProfile, "--from-default-profile", "web", "--dump-config"])
    }

    func start(node: String, dsh: String) throws {
        let shim = Bundle.main.path(forResource: "node-internals", ofType: "cjs").map { ["--expose-internals", "--require", $0] } ?? []
        DSHServer.ensureProfile(node: node, dsh: dsh, shim: shim)
        process.executableURL = URL(fileURLWithPath: node)
        process.arguments = shim + [dsh, "--profile", kProfile, "--no-open", "--host", "127.0.0.1", "--port", "0"]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = (env["PATH"] ?? "/usr/bin:/bin") + ":/usr/local/bin:/opt/homebrew/bin"
        env["DSH_NATIVE"] = "1"
        // A home folder that is itself a git repository must not swallow every workspace in
        // it: the harness would then treat the whole home as one project, and its git scans
        // would walk Music, Photos and the like, raising macOS permission prompts for things
        // the task never touched. Git stops looking for a repository at the home folder.
        let home = NSHomeDirectory()
        let ceiling = env["GIT_CEILING_DIRECTORIES"].map { $0.isEmpty ? home : $0 + ":" + home } ?? home
        env["GIT_CEILING_DIRECTORIES"] = ceiling
        process.environment = env
        process.currentDirectoryURL = URL(fileURLWithPath: NSHomeDirectory())
        let out = Pipe(), err = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = out
        process.standardError = err
        for pipe in [out, err] {
            pipe.fileHandleForReading.readabilityHandler = { [weak self] h in
                let d = h.availableData
                if d.isEmpty { h.readabilityHandler = nil; return }
                let s = String(decoding: d, as: UTF8.self)
                DispatchQueue.main.async { self?.received(s) }
            }
        }
        process.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async {
                try? FileManager.default.removeItem(atPath: DSHServer.pidFile)
                guard let self = self else { return }
                self.onExit?(String(self.log.suffix(1500)))
            }
        }
        try process.run()
        try? "\(process.processIdentifier)".write(toFile: DSHServer.pidFile, atomically: true, encoding: .utf8)
    }

    private func received(_ s: String) {
        for line in s.split(separator: "\n") { print("[dsh] \(line)") }
        log = String((log + s).suffix(20000))
        guard !announced, let r = log.range(of: "https?://127\\.0\\.0\\.1:[0-9]+/\\?token=[A-Za-z0-9_-]+", options: .regularExpression),
              let url = URL(string: String(log[r])) else { return }
        announced = true
        onURL?(url)
    }

    func stop() {
        guard process.isRunning else { return }
        process.terminate()
    }
}

// ---------------------------------------------------------------------------
// Calls and streams
// ---------------------------------------------------------------------------

final class RemoteStream {
    let id: String
    let endpoint: String
    let args: J
    var onItem: ((Any) -> Void)?
    /// nil when the stream ended normally.
    var onEnd: ((APIError?) -> Void)?
    /// Reopened after the socket reconnects; the server then resends its opening frame.
    var persistent = true
    fileprivate weak var api: DSHAPI?
    fileprivate var closed = false

    fileprivate init(id: String, endpoint: String, args: J) {
        self.id = id; self.endpoint = endpoint; self.args = args
    }
    /// Uplink item (terminal input).
    func send(_ value: Any) { api?.write(["type": "item", "streamId": id, "value": value]) }
    func cancel() {
        guard !closed else { return }
        closed = true
        api?.write(["type": "cancel", "streamId": id])
        api?.streams[id] = nil
    }
}

final class DSHAPI: NSObject, URLSessionTaskDelegate, URLSessionWebSocketDelegate {
    let base: URL
    private let origin: String
    private var session: URLSession!
    private var socket: URLSessionWebSocketTask?
    private var socketOpen = false
    private var pending: [J] = []
    fileprivate var streams: [String: RemoteStream] = [:]
    private var nextId = 0
    private var reconnectDelay = 0.5
    var closed = false
    /// Socket state for the window's status line.
    var onConnection: ((Bool) -> Void)?
    /// The launch URL: its token signs in again after the harness drops our operator.
    private var launch: URL?
    private var signingIn: [(APIError?) -> Void]?

    init(base: URL) {
        self.base = base
        var o = "\(base.scheme ?? "http")://\(base.host ?? "127.0.0.1")"
        if let p = base.port { o += ":\(p)" }
        origin = o
        super.init()
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .always
        config.timeoutIntervalForRequest = 600
        session = URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }

    /// Trades the launch token for a cookie that may answer approvals and questions.
    func connect(launch: URL, _ done: @escaping (APIError?) -> Void) {
        self.launch = launch
        signIn { [weak self] err in
            if err == nil { self?.openSocket() }
            done(err)
        }
    }

    /// The harness forgets our operator when the socket closes, and then answers every call and
    /// every reconnect with 401 "unauthorized". The launch token still works: trade it again.
    /// Concurrent callers share one sign-in.
    private func signIn(_ done: @escaping (APIError?) -> Void) {
        if signingIn != nil { signingIn?.append(done); return }
        guard let launch = launch, var c = URLComponents(url: launch, resolvingAgainstBaseURL: false),
              let token = c.queryItems?.first(where: { $0.name == "token" })?.value else {
            done(APIError(code: "connect", message: "Mieru Harness printed no launch token.")); return
        }
        signingIn = [done]
        let finish: (APIError?) -> Void = { [weak self] e in
            let waiting = self?.signingIn ?? []
            self?.signingIn = nil
            for w in waiting { w(e) }
        }
        c.path = "/connect"
        c.queryItems = [URLQueryItem(name: "token", value: token), URLQueryItem(name: "interactions", value: "answer")]
        var req = URLRequest(url: c.url!)
        req.setValue(origin, forHTTPHeaderField: "Origin")
        session.dataTask(with: req) { _, resp, error in
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if let error = error { finish(APIError(code: "connect", message: error.localizedDescription)); return }
            guard status == 302 || status == 200 else { finish(APIError(code: "connect", message: "Sign-in to Mieru Harness failed (HTTP \(status)).")); return }
            finish(nil)
        }.resume()
    }

    // Keep the /connect redirect from being followed: the cookie is what we came for.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    private var cookieHeader: String {
        let cookies = session.configuration.httpCookieStorage?.cookies(for: base) ?? []
        return cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }

    // -- calls ------------------------------------------------------------------

    func call(_ method: String, _ args: J = [:], _ done: ((Result<Any, APIError>) -> Void)? = nil) {
        send(method, args, retried: false, done)
    }

    private func send(_ method: String, _ args: J, retried: Bool, _ done: ((Result<Any, APIError>) -> Void)?) {
        nextId += 1
        let message: J = ["type": "client-request", "rpcId": "r\(nextId)-\(UUID().uuidString.prefix(8))", "method": method, "payload": ["args": args]]
        var req = URLRequest(url: base.appendingPathComponent("api/" + method))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(origin, forHTTPHeaderField: "Origin")
        req.httpBody = jsonData(message)
        session.dataTask(with: req) { [weak self] data, resp, error in
            if let error = error { done?(.failure(APIError(code: "network", message: error.localizedDescription))); return }
            if (resp as? HTTPURLResponse)?.statusCode == 401, !retried, let self = self, self.launch != nil {
                self.signIn { err in
                    if let err = err { done?(.failure(err)); return }
                    self.send(method, args, retried: true, done)
                }
                return
            }
            var body = data
            var parts: [String: Data] = [:]
            if let type = (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type"), type.hasPrefix("multipart/form-data"),
               let b = type.components(separatedBy: "boundary=").last?.trimmingCharacters(in: CharacterSet(charactersIn: "\" ")), let d = data {
                parts = DSHAPI.multipart(d, boundary: b)
                body = parts["metadata"]
            }
            guard let data = body, var j = (try? JSONSerialization.jsonObject(with: data)) as? J, var result = j.obj("result") else {
                let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                done?(.failure(APIError(code: "http-\(status)", message: String(decoding: data ?? Data(), as: UTF8.self).prefix(300).description)))
                return
            }
            // Binary fields arrive as separate parts; put them back where the envelope says.
            for att in j.objs("attachments") {
                guard let part = att.str("part"), let bytes = parts[part], let path = att["path"] as? [Any], let key = path.last as? String, path.count == 1,
                      var value = result.obj("value") else { continue }
                value[key] = bytes
                result["value"] = value
            }
            j["result"] = result
            if result.bool("ok") { done?(.success(result["value"] ?? NSNull())) }
            else {
                let e = result.obj("error") ?? [:]
                done?(.failure(APIError(code: e.str("code") ?? "error", message: e.str("message") ?? "")))
            }
        }.resume()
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

    // -- streams ----------------------------------------------------------------

    @discardableResult
    func stream(_ endpoint: String, _ args: J = [:], persistent: Bool = true, _ onItem: @escaping (Any) -> Void) -> RemoteStream {
        nextId += 1
        let s = RemoteStream(id: "s\(nextId)", endpoint: endpoint, args: args)
        s.api = self
        s.onItem = onItem
        s.persistent = persistent
        streams[s.id] = s
        write(["type": "open", "streamId": s.id, "endpoint": endpoint, "payload": ["args": args]])
        return s
    }

    fileprivate func write(_ frame: J) {
        guard socketOpen, let socket = socket else { pending.append(frame); return }
        let text = String(decoding: jsonData(frame), as: UTF8.self)
        socket.send(.string(text)) { _ in }
    }

    private func openSocket() {
        guard !closed else { return }
        var c = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        c.scheme = base.scheme == "https" ? "wss" : "ws"
        c.path = "/api/remote.mux"
        c.query = nil
        var req = URLRequest(url: c.url!)
        req.setValue(origin, forHTTPHeaderField: "Origin")
        req.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        let task = session.webSocketTask(with: req)
        task.maximumMessageSize = 64 << 20
        socket = task
        task.resume()
        receive(task)
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        guard webSocketTask === socket else { return }
        socketOpen = true
        reconnectDelay = 0.5
        onConnection?(true)
        let queued = pending
        pending = []
        for f in queued { write(f) }
    }

    private func receive(_ task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self, task === self.socket else { return }
                switch result {
                case .failure: self.lost(task)
                case .success(let message):
                    if case .string(let text) = message { self.frame(text) }
                    self.receive(task)
                }
            }
        }
    }

    private func frame(_ text: String) {
        guard let f = parseJSON(text) as? J, let id = f.str("streamId"), let s = streams[id] else { return }
        switch f.str("type") {
        case "item": s.onItem?(f["value"] ?? NSNull())
        case "end":
            streams[id] = nil
            s.closed = true
            s.onEnd?(nil)
        default:
            streams[id] = nil
            s.closed = true
            let e = f.obj("error") ?? [:]
            s.onEnd?(APIError(code: e.str("code") ?? "stream", message: e.str("message") ?? "The stream failed."))
        }
    }

    private func lost(_ task: URLSessionWebSocketTask) {
        socket = nil
        socketOpen = false
        onConnection?(false)
        guard !closed else { return }
        // Reopen the streams that should survive; tell the others they ended.
        let all = streams.values.sorted { $0.id < $1.id }
        pending = []
        for s in all where !s.persistent {
            streams[s.id] = nil
            s.closed = true
            s.onEnd?(APIError(code: "disconnected", message: "The connection to Mieru Harness was lost."))
        }
        for s in all where s.persistent {
            pending.append(["type": "open", "streamId": s.id, "endpoint": s.endpoint, "payload": ["args": s.args]])
        }
        let delay = reconnectDelay
        reconnectDelay = min(reconnectDelay * 2, 8)
        // Our operator went with the socket: sign in again before reopening it.
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.signIn { err in
                guard let self = self, !self.closed else { return }
                if err == nil { self.openSocket() } else { self.retryLater() }
            }
        }
    }

    /// The sign-in failed (the harness is restarting): try again after the next delay.
    private func retryLater() {
        let delay = reconnectDelay
        reconnectDelay = min(reconnectDelay * 2, 8)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.signIn { err in
                guard let self = self, !self.closed else { return }
                if err == nil { self.openSocket() } else { self.retryLater() }
            }
        }
    }

    func close() {
        closed = true
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        session.invalidateAndCancel()
    }

    // -- uploads ----------------------------------------------------------------

    /// Reads a workspace file's bytes (images, PDFs).
    func readBytes(scope: String, path: String, _ done: @escaping (Data?) -> Void) {
        call("workspaceFiles/readBytes", ["workspaceFileScopeId": scope, "path": path, "options": [:] as J]) { r in
            guard case .success(let v) = r, let j = v as? J else { done(nil); return }
            done(j["data"] as? Data ?? j.str("data").flatMap { Data(base64Encoded: $0) })
        }
    }

    /// Downloads a host route (the session-log ZIP) to `file`.
    func download(_ path: String, query: [URLQueryItem], to file: URL, _ done: @escaping (APIError?) -> Void) {
        var c = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        c.queryItems = query
        var req = URLRequest(url: c.url!)
        req.setValue(origin, forHTTPHeaderField: "Origin")
        session.downloadTask(with: req) { tmp, resp, error in
            if let error = error { done(APIError(code: "network", message: error.localizedDescription)); return }
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200, let tmp = tmp else { done(APIError(code: "http-\(status)", message: "Export failed (HTTP \(status)).")); return }
            do {
                try? FileManager.default.removeItem(at: file)
                try FileManager.default.moveItem(at: tmp, to: file)
                done(nil)
            } catch { done(APIError(code: "file", message: error.localizedDescription)) }
        }.resume()
    }

    /// Splits a multipart/form-data body into its named parts.
    static func multipart(_ data: Data, boundary: String) -> [String: Data] {
        var out: [String: Data] = [:]
        let delim = Data(("--" + boundary).utf8), sep = Data("\r\n\r\n".utf8)
        var ranges: [Range<Data.Index>] = []
        var from = data.startIndex
        while let r = data.range(of: delim, in: from..<data.endIndex) { ranges.append(r); from = r.upperBound }
        for (i, r) in ranges.enumerated() where i + 1 < ranges.count {
            let chunk = data[r.upperBound..<ranges[i + 1].lowerBound]
            guard let h = chunk.range(of: sep) else { continue }
            let head = String(decoding: chunk[chunk.startIndex..<h.lowerBound], as: UTF8.self)
            guard let nr = head.range(of: "name=\"[^\"]*\"", options: .regularExpression) else { continue }
            let name = String(head[nr].dropFirst(6).dropLast())
            var body = chunk[h.upperBound..<chunk.endIndex]
            if body.suffix(2) == Data("\r\n".utf8) { body = body.dropLast(2) }
            out[name] = Data(body)
        }
        return out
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
    a.messageText = "Mieru Harness"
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
