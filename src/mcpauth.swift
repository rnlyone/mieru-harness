// Sign-in for remote MCP servers, done by Mieru itself.
//
// Ante's own OAuth flow registers as "Ante" and waits on http://localhost:1455/callback,
// which nothing answers while it runs as Mieru's engine: the browser ended on "This site
// can't be reached". Here Mieru registers as "Mieru" (dynamic client registration), waits
// for the browser on a loopback port of its own, exchanges the code (PKCE), brings itself
// to the front, and hands the token to Ante as a header:
//   settings.json  mcp_servers.<name>.headers.Authorization = "Bearer ${MIERU_MCP_<NAME>}"
// Ante fills ${…} from its environment, which Mieru sets from the private key file; the
// token never lands in settings.json. Tokens are refreshed before they run out.

import AppKit
import CryptoKit

enum McpAuth {
    struct Failure: Error { let message: String }

    /// Name of the variable holding a server's token.
    static func envName(_ server: String) -> String {
        "MIERU_MCP_" + server.uppercased().map { $0.isLetter || $0.isNumber ? String($0) : "_" }.joined()
    }

    private static var statePath: String { appSupportDir() + "/mcp-auth.json" }
    private static func states() -> [String: J] { (JSONFile.read(statePath) as? [String: J]) ?? [:] }
    private static let stateLock = NSLock()
    private static func saveState(_ name: String, _ v: J?) {
        stateLock.lock(); defer { stateLock.unlock() }
        var all = states()
        all[name] = v
        JSONFile.write(statePath, all)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: statePath)
    }

    static func isSignedIn(_ server: String) -> Bool { Keys.get(envName(server)) != nil && states()[server] != nil }

    // -- the flow ---------------------------------------------------------------------------

    private static var running: Set<String> = []

    /// Signs in to `server` at `url` in the browser; `done` on the main queue.
    static func signIn(_ server: String, url: String, done: @escaping (Result<Void, Failure>) -> Void) {
        guard !running.contains(server) else { return }
        running.insert(server)
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Result { try flow(server, url) }.mapError { ($0 as? Failure) ?? Failure(message: $0.localizedDescription) }
            DispatchQueue.main.async {
                running.remove(server)
                if case .success = r { NSApp.activate(ignoringOtherApps: true) }
                done(r)
            }
        }
    }

    private static func flow(_ server: String, _ url: String) throws {
        guard let resource = URL(string: url) else { throw Failure(message: "The server address is not valid.") }
        let meta = try discover(resource)
        guard let authorize = meta.str("authorization_endpoint").flatMap(URL.init(string:)),
              let token = meta.str("token_endpoint") else { throw Failure(message: "The server does not say where to sign in.") }

        let loop = try Loopback()
        let redirect = "http://127.0.0.1:\(loop.port)/callback"
        var clientId = meta.str("_client_id") ?? ""
        var clientSecret: String?
        if clientId.isEmpty {
            guard let reg = meta.str("registration_endpoint").flatMap(URL.init(string:)) else {
                throw Failure(message: "The server does not allow apps to register, so Mieru can't sign in to it.")
            }
            let body: J = ["client_name": "Mieru", "client_uri": "https://harness.mieru.or.id", "redirect_uris": [redirect],
                           "grant_types": ["authorization_code", "refresh_token"], "response_types": ["code"],
                           "token_endpoint_auth_method": "none"]
            let r = try http(reg, method: "POST", json: body)
            guard let id = r.str("client_id") else { throw Failure(message: "The server did not register Mieru.") }
            clientId = id
            clientSecret = r.str("client_secret")
        }

        let verifier = randomString(48)
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        let state = randomString(24)
        var q = URLComponents(url: authorize, resolvingAgainstBaseURL: false)!
        var items = q.queryItems ?? []
        items += [URLQueryItem(name: "response_type", value: "code"), URLQueryItem(name: "client_id", value: clientId),
                  URLQueryItem(name: "redirect_uri", value: redirect), URLQueryItem(name: "code_challenge", value: challenge),
                  URLQueryItem(name: "code_challenge_method", value: "S256"), URLQueryItem(name: "state", value: state),
                  URLQueryItem(name: "resource", value: url)]
        if let scopes = meta["scopes_supported"] as? [String], !scopes.isEmpty { items.append(URLQueryItem(name: "scope", value: scopes.joined(separator: " "))) }
        q.queryItems = items
        DispatchQueue.main.async { NSWorkspace.shared.open(q.url!) }

        // The browser comes back here; five minutes to sign in.
        // A stray local request to the same port (another app, or a page probing loopback
        // ports) must not take the one answer meant for the real redirect: only a request
        // whose state matches is accepted; anything else is answered and ignored.
        guard let path = loop.wait(timeout: 300, server: server, state: state) else { throw Failure(message: "The sign-in was not finished in the browser.") }
        let back = URLComponents(string: "http://127.0.0.1" + path)
        let get = { (n: String) in back?.queryItems?.first { $0.name == n }?.value }
        if let e = get("error") { throw Failure(message: "The server refused the sign-in: " + (get("error_description") ?? e)) }
        guard get("state") == state, let code = get("code") else { throw Failure(message: "The sign-in answer did not match.") }

        var form = ["grant_type": "authorization_code", "code": code, "redirect_uri": redirect, "client_id": clientId,
                    "code_verifier": verifier, "resource": url]
        if let s = clientSecret { form["client_secret"] = s }
        let t = try http(URL(string: token)!, method: "POST", form: form)
        try store(server, url: url, tokens: t, clientId: clientId, clientSecret: clientSecret, tokenEndpoint: token)
    }

    private static func store(_ server: String, url: String, tokens t: J, clientId: String, clientSecret: String?, tokenEndpoint: String) throws {
        guard let access = t.str("access_token") else { throw Failure(message: "The server did not send a token.") }
        Keys.set(envName(server), access)
        var st: J = ["url": url, "clientId": clientId, "tokenEndpoint": tokenEndpoint]
        if let s = clientSecret { st["clientSecret"] = s }
        if let r = t.str("refresh_token") ?? states()[server]?.str("refreshToken") { st["refreshToken"] = r }
        if let e = t.num("expires_in") { st["expiresAt"] = Date().timeIntervalSince1970 + e }
        saveState(server, st)
        // The header that hands the token to Ante; a change of settings.json reloads sessions.
        let header = "Bearer ${" + envName(server) + "}"
        AnteSettings.update { s in
            var servers = s.obj("mcp_servers") ?? [:]
            var entry = servers.obj(server) ?? ["url": url]
            var h = entry.obj("headers") ?? [:]
            if h.str("Authorization") != header { h["Authorization"] = header; entry["headers"] = h; servers[server] = entry; s["mcp_servers"] = servers }
        }
    }

    /// Removes Mieru's token for `server` (Sign Out).
    static func signOut(_ server: String) {
        Keys.set(envName(server), nil)
        saveState(server, nil)
        AnteSettings.update { s in
            var servers = s.obj("mcp_servers") ?? [:]
            guard var entry = servers.obj(server), var h = entry.obj("headers") else { return }
            h["Authorization"] = nil
            entry["headers"] = h.isEmpty ? nil : h
            servers[server] = entry
            s["mcp_servers"] = servers
        }
    }

    // -- refresh ----------------------------------------------------------------------------

    /// Refreshes tokens that run out within ten minutes; true when one changed.
    static func refreshDue() -> Bool {
        var changed = false
        for (name, st) in states() {
            guard let exp = st.num("expiresAt"), exp - Date().timeIntervalSince1970 < 600,
                  let refresh = st.str("refreshToken"), let te = st.str("tokenEndpoint"), let url = URL(string: te) else { continue }
            var form = ["grant_type": "refresh_token", "refresh_token": refresh, "client_id": st.str("clientId") ?? ""]
            if let s = st.str("clientSecret") { form["client_secret"] = s }
            if let u = st.str("url") { form["resource"] = u }
            if let t = try? http(url, method: "POST", form: form) {
                try? store(name, url: st.str("url") ?? "", tokens: t, clientId: st.str("clientId") ?? "", clientSecret: st.str("clientSecret"), tokenEndpoint: te)
                changed = true
            }
        }
        return changed
    }

    // -- discovery --------------------------------------------------------------------------

    /// True when the server answers 401 to an unsigned request: it wants a sign-in.
    static func needsSignIn(_ url: String) -> Bool {
        guard let u = URL(string: url) else { return false }
        var req = URLRequest(url: u, timeoutInterval: 10)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        req.httpBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"Mieru","version":"1"}}}"#.utf8)
        return (try? fetch(req))?.0.statusCode == 401
    }

    /// Authorization server metadata, from the resource's protected-resource metadata
    /// (MCP 2025-06) or, for older servers, the server's own origin.
    private static func discover(_ resource: URL) throws -> J {
        var issuers: [URL] = []
        var scopes: [String]?
        var req = URLRequest(url: resource, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        req.httpBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"Mieru","version":"1"}}}"#.utf8)
        var prm: URL?
        if let (r, _) = try? fetch(req), let h = r.value(forHTTPHeaderField: "WWW-Authenticate"),
           let m = h.range(of: "resource_metadata=\"([^\"]+)\"", options: .regularExpression) {
            prm = URL(string: String(h[m]).replacingOccurrences(of: "resource_metadata=", with: "").trimmingCharacters(in: CharacterSet(charactersIn: "\"")))
        }
        let origin = URL(string: "\(resource.scheme ?? "https")://\(resource.host ?? "")\(resource.port.map { ":\($0)" } ?? "")")!
        let candidates = [prm, URL(string: origin.absoluteString + "/.well-known/oauth-protected-resource" + resource.path),
                          URL(string: origin.absoluteString + "/.well-known/oauth-protected-resource")].compactMap { $0 }
        for c in candidates {
            if let j = try? http(c, method: "GET") {
                issuers = (j["authorization_servers"] as? [String] ?? []).compactMap(URL.init(string:))
                scopes = j["scopes_supported"] as? [String]
                if !issuers.isEmpty { break }
            }
        }
        if issuers.isEmpty { issuers = [origin] }
        for iss in issuers {
            let base = "\(iss.scheme ?? "https")://\(iss.host ?? "")\(iss.port.map { ":\($0)" } ?? "")"
            let path = iss.path == "/" ? "" : iss.path
            for w in ["/.well-known/oauth-authorization-server" + path, "/.well-known/openid-configuration" + path, path + "/.well-known/openid-configuration"] {
                if let u = URL(string: base + w), var j = try? http(u, method: "GET"), j["authorization_endpoint"] != nil {
                    if j["scopes_supported"] == nil, let s = scopes { j["scopes_supported"] = s }
                    return j
                }
            }
        }
        // Servers from before metadata: the default paths at the origin.
        return ["authorization_endpoint": origin.absoluteString + "/authorize", "token_endpoint": origin.absoluteString + "/token",
                "registration_endpoint": origin.absoluteString + "/register"]
    }

    // -- HTTP -------------------------------------------------------------------------------

    private static func fetch(_ req: URLRequest) throws -> (HTTPURLResponse, Data) {
        let sem = DispatchSemaphore(value: 0)
        var out: (HTTPURLResponse, Data)?
        var err: Error?
        URLSession(configuration: .ephemeral).dataTask(with: req) { d, r, e in
            if let r = r as? HTTPURLResponse { out = (r, d ?? Data()) } else { err = e }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 30)
        if let o = out { return o }
        throw Failure(message: err?.localizedDescription ?? "The server did not answer.")
    }

    private static func http(_ url: URL, method: String, json: J? = nil, form: [String: String]? = nil) throws -> J {
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let j = json {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: j)
        } else if let f = form {
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            var allowed = CharacterSet.alphanumerics
            allowed.insert(charactersIn: "-._~")
            req.httpBody = Data(f.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }.joined(separator: "&").utf8)
        }
        let (r, d) = try fetch(req)
        let j = (try? JSONSerialization.jsonObject(with: d)) as? J
        guard (200..<300).contains(r.statusCode), let body = j else {
            throw Failure(message: j?.str("error_description") ?? j?.str("error") ?? "The server answered \(r.statusCode).")
        }
        return body
    }

    private static func randomString(_ n: Int) -> String {
        var b = [UInt8](repeating: 0, count: n)
        _ = SecRandomCopyBytes(kSecRandomDefault, n, &b)
        return Data(b).base64URL
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

/// Listens on 127.0.0.1: once for the browser's return, or for webhooks (hooks.swift).
final class Loopback {
    private let fd: Int32
    let port: UInt16

    init(port want: UInt16 = 0) throws {
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { throw McpAuth.Failure(message: "Mieru could not listen for the sign-in.") }
        // A terminal or an engine that outlives Mieru must not keep the port.
        _ = fcntl(sock, F_SETFD, FD_CLOEXEC)
        var yes: Int32 = 1
        if want != 0 { setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size)) }     // right after a restart
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = want.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let size = len
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(sock, $0, size) } }
        guard bound == 0, listen(sock, 4) == 0 else { close(sock); throw McpAuth.Failure(message: "Mieru could not listen for the sign-in.") }
        _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(sock, $0, &len) } }
        fd = sock
        port = UInt16(bigEndian: addr.sin_port)
    }
    deinit { close(fd) }

    /// Hands on every connection, for as long as Mieru runs.
    func each(_ take: (Int32) -> Void) {
        while true {
            let c = accept(fd, nil, nil)
            if c >= 0 { _ = fcntl(c, F_SETFD, FD_CLOEXEC); take(c) } else if errno == EMFILE { sleep(1) } else if errno == EBADF || errno == EINVAL { return }
        }
    }

    /// The path of the first request to /callback, after answering it with a page that
    /// says to go back to Mieru; nil after `timeout` seconds.
    /// The one request whose `state` matches `expected`: a stray local request (another
    /// app, or a page guessing at loopback ports) is answered plainly and does not use up
    /// the single answer this is waiting for.
    func wait(timeout: Double, server: String, state expected: String) -> String? {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&p, 1, 1000) > 0 else { continue }
            let c = accept(fd, nil, nil)
            guard c >= 0 else { continue }
            var buf = [UInt8](repeating: 0, count: 8192)
            let n = read(c, &buf, buf.count)
            let head = n > 0 ? String(decoding: buf[0..<n], as: UTF8.self) : ""
            let line = head.split(separator: "\r\n").first.map(String.init) ?? ""
            let parts = line.split(separator: " ")
            let path = parts.count > 1 ? String(parts[1]) : ""
            let got = path.hasPrefix("/callback") ? URLComponents(string: "http://127.0.0.1" + path)?.queryItems?.first { $0.name == "state" }?.value : nil
            let ok = got == expected
            let html = """
            <!doctype html><meta charset="utf-8"><title>Mieru</title>
            <body style="font:15px -apple-system,system-ui;display:flex;height:90vh;align-items:center;justify-content:center;color:#222">
            <div style="text-align:center"><h2 style="margin:0 0 8px">\(ok ? "Signed in to " + htmlEscape(server) : "Mieru")</h2>
            <p style="color:#666">\(ok ? "You can close this tab and go back to Mieru." : "")</p></div></body>
            """
            let resp = "HTTP/1.1 \(ok ? "200 OK" : "404 Not Found")\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n" + html
            _ = resp.withCString { write(c, $0, strlen($0)) }
            close(c)
            if ok { return path }
        }
        return nil
    }
}
