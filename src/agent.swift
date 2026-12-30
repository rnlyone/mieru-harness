import AppKit
import WebKit

// ---------------------------------------------------------------------------
// The browser agent: the session's model drives Mieru's own Browser panel (WebKit) with
// tools (open, read, click, type, scroll, back), and the user watches a cursor of its own
// move over the page.
//
//   model ─ Ante ─ Mieru --mcp-server (MieruMCP) ─ unix socket ─ Mieru window (BrowserAgent)
//
// The MCP server is a separate process Ante starts for each session; it forwards each
// browser_* call over a socket in the data folder to the open window, which runs it on
// the main thread and answers with what the page now shows.
// ---------------------------------------------------------------------------

enum BrowserAgentSocket {
    /// Where this app listens. Each running copy has its own: with one for all, a second copy
    /// took the first one's away and left it without these tools once it quit.
    /// In the data folder, or in /tmp when that path is too long for a socket address
    /// (104 bytes); the /tmp name carries a hash of the data folder.
    static let own: String = {
        let p = mieruDataDir() + "/browser-\(getpid()).sock"
        if p.utf8.count < 100 { return p }
        var h: UInt64 = 5381
        for b in mieruDataDir().utf8 { h = (h &* 33) ^ UInt64(b) }
        return "/tmp/mieru-\(getuid())-\(String(h, radix: 36))-\(getpid()).sock"
    }()
    /// The app that started this MCP server, named in the environment Ante passes on
    /// (up to 1.5.0 Preview 0.8 the app does not say, and listens at browser.sock).
    private static var path: String { ProcessInfo.processInfo.environment["MIERU_SOCK"] ?? mieruDataDir() + "/browser.sock" }

    /// Sockets whose app is gone: `<name>-<pid>.sock`.
    private static func sweep() {
        let dir = (own as NSString).deletingLastPathComponent, me = (own as NSString).lastPathComponent
        let head = String(me.dropLast("\(getpid()).sock".count))
        for f in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] where f.hasPrefix(head) && f.hasSuffix(".sock") {
            if let pid = Int32(f.dropFirst(head.count).dropLast(5)), pid > 0, kill(pid, 0) != 0, errno == ESRCH { unlink(dir + "/" + f) }
        }
    }

    private static func address(_ path: String) -> sockaddr_un? {
        var a = sockaddr_un()
        a.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: a.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &a.sun_path) { raw in
            for (i, b) in bytes.enumerated() { raw[i] = b }
            raw[bytes.count] = 0
        }
        return a
    }

    private static func readLine(_ fd: Int32) -> Data? {
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(fd, &buf, buf.count)
            if n <= 0 { return out.isEmpty ? nil : out }
            if let nl = buf[0..<n].firstIndex(of: 0x0A) { out.append(contentsOf: buf[0..<nl]); return out }
            out.append(contentsOf: buf[0..<n])
            if out.count > 8 << 20 { return nil }
        }
    }

    private static func writeAll(_ fd: Int32, _ data: Data) {
        data.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let n = write(fd, raw.baseAddress! + off, raw.count - off)
                if n <= 0 { return }
                off += n
            }
        }
    }

    // -- the window's side ----------------------------------------------------------------

    /// Listens for the MCP server's requests; each is answered by `handle` on the main thread.
    static func serve(_ handle: @escaping (J, @escaping (J) -> Void) -> Void) {
        let path = own
        sweep()
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0, var a = address(path) else { return }
        let ok = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard ok == 0, listen(fd, 8) == 0 else { close(fd); return }
        chmod(path, 0o600)
        Thread.detachNewThread {
            while true {
                let c = accept(fd, nil, nil)
                if c < 0 { if errno == EINTR { continue }; return }
                Thread.detachNewThread {
                    guard let line = readLine(c), let req = parseJSON(String(decoding: line, as: UTF8.self)) as? J else { close(c); return }
                    DispatchQueue.main.async {
                        handle(req) { reply in
                            let d = (try? JSONSerialization.data(withJSONObject: reply)) ?? Data("{}".utf8)
                            DispatchQueue.global().async { writeAll(c, d + Data([0x0A])); close(c) }
                        }
                    }
                }
            }
        }
    }

    // -- the MCP server's side ------------------------------------------------------------

    /// Sends one request to the window and waits for its answer (nil when no window listens).
    static func ask(_ req: J, timeout: Int = 90) -> J? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0, var a = address(path) else { return nil }
        defer { close(fd) }
        let ok = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard ok == 0 else { return nil }
        var tv = timeval(tv_sec: timeout, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        guard let d = try? JSONSerialization.data(withJSONObject: req) else { return nil }
        writeAll(fd, d + Data([0x0A]))
        guard let line = readLine(fd) else { return ["error": "Mieru's window did not answer in time."] }
        return parseJSON(String(decoding: line, as: UTF8.self)) as? J
    }

    private static func tool(_ name: String, _ what: String, _ props: J = [:], required: [String] = []) -> J {
        ["name": name, "description": what, "inputSchema": ["type": "object", "required": required, "properties": props] as J]
    }
    private static let int: J = ["type": "integer"], num: J = ["type": "number"], str: J = ["type": "string"]
    private static func says(_ type: J, _ d: String) -> J { type.merging(["description": d]) { $1 } }
    private static let spot: J = ["ref": says(int, "Element ref from the last read"), "text": says(str, "Or: text the element shows"),
                                  "x": says(num, "Or: a point of the visible page, as in browser_screenshot"), "y": num]

    static let tools: [J] = [
        tool("browser_open", "Open a web page, or a file of this session's folder (HTML, PDF, Word, PowerPoint, Mieru Slides, spreadsheets, Markdown, pictures), in Mieru's side panel, where the user watches. Documents open in a tab of their own and answer with their text; pictures open out of the user's sight, for you to check. Use it to look things up, check a site or a local dev server, or carry out a procedure on the web for the user. Returns the page's text and its interactive elements, each with a ref number for browser_click and browser_type.",
             ["url": says(str, "Address or file path, e.g. https://example.com, localhost:3000 or docs/report.pdf")], required: ["url"]),
        tool("browser_read", "Read the page shown in the Browser panel (your tab, or the tab the user has open): its title, address, text and interactive elements with ref numbers. Long pages come in parts, PDFs by page.",
             ["offset": says(int, "Start the text at this character"), "page": says(int, "For a PDF: start at this page")]),
        tool("browser_click", "Click with the agent cursor: an element by its ref from the last browser_read or by text it shows, or a point x, y (canvas, maps). Returns the page afterwards. Before anything that buys, pays, sends, posts, deletes or signs in, ask the user first.", spot),
        tool("browser_hover", "Move the agent cursor onto an element or point without clicking, for menus and tips that open on hover. Returns the page afterwards.", spot),
        tool("browser_drag", "Press on one element or point, drag to another and let go: sliders, sortable lists, maps, drawing.",
             spot.merging(["to_ref": int, "to_text": str, "to_x": num, "to_y": num]) { $1 }),
        tool("browser_type", "Type into a field of the page (replacing what it holds) or choose an option of a list, optionally pressing Return to submit. Never type passwords, card numbers or other secrets: ask the user to type those.",
             ["ref": says(int, "Field ref from the last read"), "label": says(str, "Or: the field's label or placeholder"), "text": str,
              "submit": says(["type": "boolean"], "Press Return afterwards")], required: ["text"]),
        tool("browser_scroll", "Scroll the page up or down by about one screen (or to the top or bottom), then read it.",
             ["direction": ["type": "string", "enum": ["down", "up", "top", "bottom"]]], required: ["direction"]),
        tool("browser_wait", "Wait until the page shows some text, or for some seconds (60 at most), then read it.",
             ["text": str, "seconds": says(num, "How long, or how long at most; 10 if left out")]),
        tool("browser_screenshot", "Save a picture of the visible page and get its path, to look at with your Read tool. Its pixels are the x, y that browser_click, browser_hover and browser_drag take."),
        tool("browser_tabs", "List the Browser panel's tabs, or make one of them yours.", ["select": says(int, "Number of the tab to use from now on")]),
        tool("browser_back", "Go back to the previous page in your tab."),
        tool("deck_preview", "Draw a deck's slides out of sight, exactly as Mieru shows them, and get a picture of each to look at. Use it to check every deck you make or change.",
             ["path": says(str, "Absolute path of the .deck.json"), "slides": ["type": "array", "items": int, "description": "Slide numbers from 1; the first 20 if left out"] as J], required: ["path"]),
        tool("creation_guide", "How to write a Mieru whiteboard or slide deck. Read it once, before the first you make.",
             ["type": ["type": "string", "enum": ["board", "slides"]]], required: ["type"]),
        tool("creation_read", "A .board.json or .deck.json as a line per element, or the elements with the given ids in full. Much cheaper than reading the file.",
             ["path": str, "ids": ["type": "array", "items": str] as J], required: ["path"]),
        tool("creation_edit", "Change a .board.json or .deck.json by ops (see creation_guide) without writing it again. Answers with what overlaps or does not fit.",
             ["path": str, "ops": ["type": "array", "items": ["type": "object"]] as J], required: ["path", "ops"]),
    ]

    /// MieruMCP's handler for the browser_* tools.
    static func call(_ name: String, _ args: J, session: String) -> (String, Bool) {
        guard let r = ask(["tool": name, "args": args, "session": session]) else {
            return ("Mieru's window did not answer, so this tool cannot be used right now. Do not look for another way (no Chrome, no script that draws the page or the slides): go on without it, and tell the user what you could not check.", true)
        }
        if let e = r.str("error") { return (e, true) }
        return (r.str("text") ?? "", false)
    }
}

// ---------------------------------------------------------------------------
// The window's side: runs each tool on the Browser panel.
// ---------------------------------------------------------------------------

final class BrowserAgent {
    static let shared = BrowserAgent()
    weak var window: MainWindow?
    /// Until then the user has taken the browser back (the Stop button on the banner).
    var stoppedUntil = Date.distantPast

    func start(_ w: MainWindow) {
        window = w
        BrowserAgentSocket.serve { [weak self] req, done in self?.handle(req, done) ?? done(["error": "Mieru is closing."]) }
    }

    private func handle(_ req: J, _ done: @escaping (J) -> Void) {
        guard let w = window else { return done(["error": "Mieru's window is not open."]) }
        // The id the tool server was given may be Ante's own: the window knows the session by ours.
        var req = req
        if let s = req.str("session"), let h = w.api?.backend.host(s) { req["session"] = h.id }
        if req.str("tool")?.hasPrefix("team_") == true {
            guard let backend = w.api?.backend else { return done(["error": "Mieru is not ready."]) }
            return backend.teamCall(req, done)
        }
        if req.str("tool") == "deck_preview" { return preview(req.obj("args") ?? [:], session: req.str("session") ?? "", w, done) }
        if let t = req.str("tool"), t.hasPrefix("creation_") { return creation(t, req.obj("args") ?? [:], session: req.str("session") ?? "", w, done) }
        if Date() < stoppedUntil {
            return done(["error": "The user stopped you from using the browser. Ask them before you use it again."])
        }
        let session = req.str("session") ?? "", b = w.right.browser(of: session)
        let a = req.obj("args") ?? [:]
        let tool = req.str("tool") ?? ""
        if let done = document(tool, a, session: session, w, done) { return done() }
        // A picture is opened to check it, not to show it: the panel stays as the user left it.
        let checks = tool == "browser_open" && BrowserAgent.localFile((a.str("url") ?? "").trimmingCharacters(in: .whitespacesAndNewlines), root: w.folder(of: session)).map { Pictures.isPicture($0.path) } == true
        if !checks, ["browser_open", "browser_back", "browser_tabs"].contains(tool) || b.agentWeb() == nil { w.right.showBrowser(of: session) }
        // A link to a document opens it in a tab of its own: what the agent does next is about that.
        let before = w.right.document?.url
        let answer = done
        let done: (J) -> Void = { [weak self] r in
            guard let self = self, w.shows(session), let f = w.right.document?.url, f != before, r["text"] != nil else { return answer(r) }
            self.reading[session] = f
            answer(["text": "That opened \(f.lastPathComponent) in a document tab. browser_read reads it; browser_back returns to the page."])
        }
        b.agentActive()
        // A page with a dialog open runs no scripts: anything that asks it would wait with it.
        if let d = b.dialog, !["browser_open", "browser_read", "browser_tabs"].contains(tool) {
            return done(["error": "A dialog is open on the page and waits for the user: “\(d)”. Ask them to answer it first."])
        }
        let page: (String?) -> Void = { note in
            b.agentRead(page: a.int("page") ?? 1, offset: a.int("offset") ?? 0) { r in
                switch r {
                case .success(let t): done(["text": (note.map { $0 + "\n\n" } ?? "") + t])
                case .failure(let e): done(["error": e.message])
                }
            }
        }
        // What each action answers: its error, or the page afterwards.
        func then(_ note: String) -> (String?) -> Void { { err in if let e = err { done(["error": e]) } else { page(note) } } }
        switch tool {
        case "browser_open":
            let text = (a.str("url") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let root = w.folder(of: session)
            if let file = BrowserAgent.localFile(text, root: root) {
                guard BrowserAgent.mayShow(file, root: root) else {
                    return done(["error": "That file is outside this session's folder. Ask the user to open it in the Browser panel, then use browser_read."])
                }
                return b.agentOpen(file) { page(nil) }
            }
            // "report.pdf", "docs/x.html": a file that isn't there, not a server of that name.
            if !text.contains(":"), !text.hasPrefix("www."), LocalViewer.inBrowser(text) || Documents.isDocument(text),
               !text.contains("/") || !text.prefix(while: { $0 != "/" }).contains(".") {
                return done(["error": "There is no file \(text) in this session's folder."])
            }
            switch BrowserAddress.parse(text) {
            case .success(let u): b.agentOpen(u) { page(nil) }
            case .failure(let e): done(["error": e.message])
            }
        case "browser_read": page(nil)
        case "browser_click": b.agentClick(.init(a), done: then("Clicked."))
        case "browser_hover": b.agentHover(.init(a), done: then("The cursor is there now."))
        case "browser_drag": b.agentDrag(.init(a), .init(a, "to_"), done: then("Dragged."))
        case "browser_type":
            b.agentType(.init(a, textKey: "label"), text: a.str("text") ?? "", submit: a.bool("submit"), done: then("Typed."))
        case "browser_scroll": b.agentScroll(a.str("direction") ?? "down") { page(nil) }
        case "browser_wait":
            let text = a.str("text")
            b.agentWait(text, seconds: a.num("seconds") ?? 10) { ok in page(ok ? nil : "“\(text ?? "")” did not appear in time.") }
        case "browser_screenshot":
            b.agentScreenshot { path, size in
                done(path.map { ["text": "Saved to \($0) (\(Int(size.width))×\(Int(size.height)))."] } ?? ["error": "No page is open to take a picture of."])
            }
        case "browser_tabs": done(["text": b.agentTabs(pick: a.int("select"))])
        case "browser_back": b.agentBack { page(nil) }
        default: done(["error": "Unknown browser tool \(tool)."])
        }
    }

    /// Reads or changes a board or deck. The app writes outside the shell's sandbox, so it holds
    /// to the sandbox's rules itself: what Write may not touch, this does not either.
    private func creation(_ tool: String, _ a: J, session: String, _ w: MainWindow, _ done: @escaping (J) -> Void) {
        let root = w.folder(of: session)
        guard let f = BrowserAgent.localFile(a.str("path") ?? "", root: root), Creation.editable(f.path) else { return done(["error": "Give the path of a .board.json or .deck.json file that exists."]) }
        let edits = tool == "creation_edit"
        if edits {
            guard let h = w.api?.backend.host(session), Sandbox.allows(h.sandbox, path: f.path, root: h.cwd) else { return done(["error": "The sandbox does not let you change that file."]) }
        } else {
            guard BrowserAgent.mayShow(f, root: root) else { return done(["error": "That file is outside this session's folder."]) }
        }
        let ops = (a["ops"] as? String) ?? jsonText(a["ops"])
        let ids = (a["ids"] as? [Any])?.map { "\($0)" }.joined(separator: ",") ?? ""
        Creation.queue.async {
            let r = edits ? Creation.run("edit", f, [Creation.history], input: ops) : Creation.run("read", f, ids.isEmpty ? [] : [ids])
            DispatchQueue.main.async { switch r { case .success(let t): done(["text": t]); case .failure(let e): done(["error": e.message]) } }
        }
    }

    /// Pictures of a deck's slides, drawn as the exports are: no window, nothing on the user's screen.
    private func preview(_ a: J, session: String, _ w: MainWindow, _ done: @escaping (J) -> Void) {
        let root = w.folder(of: session)
        guard let f = BrowserAgent.localFile(a.str("path") ?? "", root: root), Deck.isDeck(f.path) else { return done(["error": "Give the path of a .deck.json file that exists."]) }
        guard BrowserAgent.mayShow(f, root: root) else { return done(["error": "That file is outside this session's folder."]) }
        DispatchQueue.global(qos: .userInitiated).async {
            let read = Deck.read(f).map { Deck.resolved($0, file: f, inline: false) }
            DispatchQueue.main.async {
                guard case .success(let r) = read else { if case .failure(let e) = read { done(["error": e.message]) }; return }
                let n = r.deck.objs("slides").count, list = BrowserAgent.slides(a["slides"] as? [Int], of: n)
                guard !list.isEmpty, let ren = DeckRenderer(r.deck, r.data, f) else { return done(["error": "The deck has \(n) slides and none of them could be drawn."]) }
                let dir = mieruDataDir() + "/shots", size = NSSize(width: r.deck.obj("size")?.num("w") ?? 1600, height: r.deck.obj("size")?.num("h") ?? 900)
                try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                var out: [String] = []
                func next(_ k: Int) {
                    guard k < list.count else { return done(["text": "\(n) slides in all. Look at each picture:\n" + out.joined(separator: "\n")]) }
                    ren.png(list[k] - 1, nil) { d in
                        let path = dir + "/\(session)-slide-\(list[k]).png"
                        let ok = (try? d.flatMap { NSImage(data: $0)?.png(size) }?.write(to: URL(fileURLWithPath: path))) != nil
                        out.append("Slide \(list[k]): " + (ok ? path : "could not be drawn"))
                        next(k + 1)
                    }
                }
                next(0)
            }
        }
    }
    static func slides(_ asked: [Int]?, of n: Int) -> [Int] { Array((asked ?? Array(1...max(n, 1))).filter { (1...max(n, 1)).contains($0) && n > 0 }.prefix(20)) }

    /// The document each session's agent has open; none once it is on a web page again.
    private var reading: [String: URL] = [:]

    /// Documents have tabs of their own, without a page to click in: opening one shows it to the
    /// user and answers with its text. nil when the call is about a web page.
    private func document(_ tool: String, _ a: J, session: String, _ w: MainWindow, _ done: @escaping (J) -> Void) -> (() -> Void)? {
        let root = w.folder(of: session)
        func read(_ f: URL) {
            DispatchQueue.global(qos: .userInitiated).async {
                let r = Documents.text(f, page: a.int("page") ?? 1)
                DispatchQueue.main.async { switch r { case .success(let t): done(["text": t]); case .failure(let e): done(["error": e.message]) } }
            }
        }
        if tool == "browser_open" {
            reading[session] = nil
            guard let f = BrowserAgent.localFile((a.str("url") ?? "").trimmingCharacters(in: .whitespacesAndNewlines), root: root), Documents.isDocument(f.path) else { return nil }
            guard BrowserAgent.mayShow(f, root: root) else { return { done(["error": "That file is outside this session's folder. Ask the user to open it in Mieru, then use browser_read."]) } }
            reading[session] = f
            // Another session is on screen: its tabs are left alone.
            if w.shows(session) { w.right.openDocument(f) }
            return { read(f) }
        }
        // Without a page or document of its own, the one the user has in front.
        if tool == "browser_read", reading[session] == nil, w.right.browser(of: session).agentWeb() == nil, w.shows(session), let d = w.right.document { reading[session] = d.url }
        guard let f = reading[session] else { return nil }
        switch tool {
        case "browser_read": return { read(f) }
        // Back from a document is the page it was opened from, which has not moved.
        case "browser_back" where w.right.browser(of: session).agentWeb() != nil:
            reading[session] = nil
            w.right.showBrowser(of: session)
            return { self.handle(["tool": "browser_read", "session": session], done) }
        case "browser_tabs", "browser_back": reading[session] = nil; return nil
        case "browser_screenshot":
            guard w.shows(session) else { return { done(["error": "The user is in another session now, so the document is not on screen. Use browser_read."]) } }
            w.right.openDocument(f)
            // A moment for a tab that was just made to draw its pages.
            return { DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                guard let d = w.right.document, d.url == f else { return done(["error": "The document is not on screen."]) }
                d.picture { i in
                    guard let i = i, let p = i.png(i.size) else { return done(["error": "The document could not be pictured."]) }
                    let dir = mieruDataDir() + "/shots", path = dir + "/document-\(Int(Date().timeIntervalSince1970)).png"
                    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                    done((try? p.write(to: URL(fileURLWithPath: path))) == nil ? ["error": "The picture could not be saved."] : ["text": "Saved to \(path) (\(Int(i.size.width))×\(Int(i.size.height)))."])
                }
            } }
        default: return { done(["error": "\(f.lastPathComponent) is open as a document, not a web page: there is nothing to click or type in. To change it, edit the file; the user's tab reloads it."]) }
        }
    }

    /// The file `text` names: an absolute path, file://, or a path in the session's folder.
    static func localFile(_ text: String, root: String?) -> URL? {
        if let f = LocalViewer.parse(text) { return f }
        guard let r = root, !text.isEmpty, !text.contains("://") else { return nil }
        let p = (r as NSString).appendingPathComponent(text)
        var dir: ObjCBool = false
        return FileManager.default.fileExists(atPath: p, isDirectory: &dir) && !dir.boolValue ? URL(fileURLWithPath: p) : nil
    }

    /// Only the session's folder and Mieru's own files: a page the agent reads must not talk
    /// it into opening the user's other files.
    static func mayShow(_ file: URL, root: String?) -> Bool {
        let p = file.resolvingSymlinksInPath().path
        return [root, mieruDataDir()].compactMap { $0 }.contains { p.hasPrefix(URL(fileURLWithPath: $0).resolvingSymlinksInPath().path + "/") }
    }
}

// ---------------------------------------------------------------------------
// The cursor and banner drawn over the page while the agent works.
// ---------------------------------------------------------------------------

/// Covers the page; lets every click through except on the banner's Stop button.
final class AgentOverlay: NSView {
    /// The agent's colour: its cursor, the clicks and the banner's dot.
    static let tint = Theme.rgb(0x4F6BFF)
    let cursor = AgentCursor(frame: NSRect(x: 0, y: 0, width: 92, height: 40))
    private let banner = NSVisualEffectView()
    private var hideTimer: Timer?
    var onStop: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        banner.material = .hudWindow
        banner.blendingMode = .withinWindow
        banner.state = Theme.minimal ? .inactive : .active   // inactive draws flat
        banner.wantsLayer = true
        banner.layer?.cornerRadius = 13
        banner.translatesAutoresizingMaskIntoConstraints = false
        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.backgroundColor = AgentOverlay.tint.cgColor
        dot.layer?.cornerRadius = 4
        dot.widthAnchor.constraint(equalToConstant: 8).isActive = true
        dot.heightAnchor.constraint(equalToConstant: 8).isActive = true
        let stop = ActionButton("Stop", symbol: "stop.circle", size: 11) { [weak self] in self?.onStop?() }
        stop.toolTip = "Take the browser back from the agent"
        let row = hstack([dot, makeLabel("Mieru is using this page", size: 11.5, weight: .medium), stop], spacing: 8)
        row.translatesAutoresizingMaskIntoConstraints = false
        banner.addSubview(row)
        addSubview(banner)
        addSubview(cursor)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: banner.leadingAnchor, constant: 12),
            row.trailingAnchor.constraint(equalTo: banner.trailingAnchor, constant: -6),
            row.topAnchor.constraint(equalTo: banner.topAnchor, constant: 3),
            row.bottomAnchor.constraint(equalTo: banner.bottomAnchor, constant: -3),
            banner.centerXAnchor.constraint(equalTo: centerXAnchor),
            banner.topAnchor.constraint(equalTo: topAnchor, constant: 10),
        ])
        isHidden = true
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let v = super.hitTest(point)
        return v === self || v === cursor ? nil : v
    }

    /// Shown while the agent works; hidden a few seconds after its last action.
    func touch() {
        if isHidden {
            isHidden = false
            if cursor.frame.origin == .zero { cursor.setFrameOrigin(NSPoint(x: bounds.midX, y: bounds.midY)) }
        }
        hideTimer?.invalidate()
        hideTimer = Timer.scheduledTimer(withTimeInterval: 6, repeats: false) { [weak self] _ in self?.isHidden = true }
    }

    /// Glides the cursor's tip to `p` (in this view's coordinates).
    func move(to p: NSPoint, then: @escaping () -> Void) {
        touch()
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = reduce ? 0 : 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            cursor.animator().setFrameOrigin(p)
        }, completionHandler: then)
    }

    /// A ring that spreads from the cursor's tip: the click.
    func pulse() {
        guard let layer = layer else { return }
        let ring = CAShapeLayer()
        let p = cursor.frame.origin
        ring.path = CGPath(ellipseIn: CGRect(x: -14, y: -14, width: 28, height: 28), transform: nil)
        ring.position = CGPoint(x: p.x, y: bounds.height - p.y)     // layers are not flipped
        if layer.contentsAreFlipped() || isFlipped { ring.position = CGPoint(x: p.x, y: p.y) }
        ring.fillColor = AgentOverlay.tint.withAlphaComponent(0.25).cgColor
        ring.strokeColor = AgentOverlay.tint.cgColor
        ring.lineWidth = 2
        layer.insertSublayer(ring, below: cursor.layer)
        let grow = CABasicAnimation(keyPath: "transform.scale"); grow.fromValue = 0.3; grow.toValue = 1.4
        let fade = CABasicAnimation(keyPath: "opacity"); fade.fromValue = 1; fade.toValue = 0
        let g = CAAnimationGroup(); g.animations = [grow, fade]; g.duration = 0.5
        CATransaction.begin()
        CATransaction.setCompletionBlock { ring.removeFromSuperlayer() }
        ring.add(g, forKey: "pulse")
        ring.opacity = 0
        CATransaction.commit()
    }
}

/// An arrow with a small "Mieru" tag, drawn with its tip at the view's top-left corner.
final class AgentCursor: NSView {
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        let arrow = NSBezierPath()
        arrow.move(to: NSPoint(x: 1, y: 1))
        arrow.line(to: NSPoint(x: 1, y: 19))
        arrow.line(to: NSPoint(x: 6, y: 14.5))
        arrow.line(to: NSPoint(x: 9.5, y: 22))
        arrow.line(to: NSPoint(x: 12.5, y: 20.5))
        arrow.line(to: NSPoint(x: 9, y: 13.5))
        arrow.line(to: NSPoint(x: 15.5, y: 13.5))
        arrow.close()
        arrow.lineJoinStyle = .round
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowBlurRadius = 3
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
        shadow.set()
        AgentOverlay.tint.setFill()
        arrow.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSColor.white.setStroke()
        arrow.lineWidth = 1.5
        arrow.stroke()

        let tag = "Mieru" as NSString
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10.5, weight: .semibold), .foregroundColor: NSColor.white]
        let size = tag.size(withAttributes: attrs)
        let pill = NSRect(x: 14, y: 21, width: size.width + 12, height: size.height + 4)
        AgentOverlay.tint.setFill()
        NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2).fill()
        tag.draw(at: NSPoint(x: pill.minX + 6, y: pill.minY + 2), withAttributes: attrs)
    }
}

// ---------------------------------------------------------------------------
// The page scripts. Elements get a data-mieru-ref number on each read, which the model
// passes back to click or type.
// ---------------------------------------------------------------------------

enum AgentScripts {
    /// Every document and open shadow root the page may look into, and an element's box in the
    /// visible page (frames add their own offset).
    private static let common = """
      const roots = []; const add = r => { roots.push(r); for (const e of r.querySelectorAll('*')) {
        if (e.shadowRoot) add(e.shadowRoot);
        if (e.tagName === 'IFRAME') { try { if (e.contentDocument && e.contentDocument.body) add(e.contentDocument); } catch (x) {} } } };
      add(document);
      const all = s => roots.flatMap(r => [...r.querySelectorAll(s)]);
      const box = e => { const b = e.getBoundingClientRect(); let x = b.left, y = b.top, w = e.ownerDocument.defaultView;
        while (w && w !== window && w.frameElement) { const f = w.frameElement.getBoundingClientRect(); x += f.left; y += f.top; w = w.parent; }
        return { x, y, w: b.width, h: b.height }; };
    """

    static func snapshot(from offset: Int) -> String {
        """
        (() => {
          \(common)
          const vis = e => { const r = e.getBoundingClientRect(); if (r.width < 1 || r.height < 1) return false;
            const s = getComputedStyle(e); return s.visibility !== 'hidden' && s.display !== 'none' && +s.opacity > 0.05; };
          const sel = 'a[href],button,input:not([type=hidden]),textarea,select,summary,canvas,[role=button],[role=link],[role=tab],[role=menuitem],[role=checkbox],[role=radio],[role=option],[role=switch],[role=slider],[aria-haspopup],[draggable=true],[onclick],[contenteditable=""],[contenteditable=true]';
          const refs = window.__mieruRefs = [], els = []; let n = 0;
          for (const e of all(sel)) {
            if (e.disabled || !vis(e) || e.closest('[aria-hidden="true"]')) continue;
            if (++n > 160) continue;
            refs[n] = e;
            const tag = e.tagName.toLowerCase(), role = e.getAttribute('role');
            const type = tag === 'input' ? (e.type || 'text') : '';
            let label = e.getAttribute('aria-label') || (e.labels && e.labels[0] && e.labels[0].innerText) || e.innerText ||
                        e.placeholder || e.title || e.alt || e.name || '';
            if (type === 'password') label += e.value ? ' [filled]' : '';
            else if (type === 'checkbox' || type === 'radio') label += e.checked ? ' [checked]' : '';
            else if (tag === 'input' && type !== 'submit' && type !== 'button') label += e.value ? ' = "' + String(e.value).slice(0, 60) + '"' : '';
            if (tag === 'select') label += ' = "' + (e.selectedOptions[0] ? e.selectedOptions[0].text : '') + '" of ' + [...e.options].slice(0, 12).map(o => o.text.trim()).join(' | ');
            label = String(label).trim().replace(/\\s+/g, ' ').slice(0, tag === 'select' ? 240 : 90);
            const href = tag === 'a' ? ' -> ' + (e.getAttribute('href') || '').slice(0, 90) : '';
            const b = box(e), at = tag === 'canvas' || e.draggable && tag !== 'a' || role === 'slider' || type === 'range'
              ? ' at x ' + Math.round(b.x) + '–' + Math.round(b.x + b.w) + ', y ' + Math.round(b.y) + '–' + Math.round(b.y + b.h) : '';
            els.push('[' + n + '] ' + (role || tag) + (type ? '(' + type + ')' : '') + ' "' + label + '"' + href + at);
          }
          const text = roots.map(r => r.body ? r.body.innerText : [...r.children].map(c => c.innerText || '').join('\\n')).join('\\n')
            .replace(/[ \\t]+\\n/g, '\\n').replace(/\\n{3,}/g, '\\n\\n');
          return JSON.stringify({ title: document.title, url: location.href, text: text.slice(\(max(0, offset)), \(max(0, offset) + 7000)), from: \(max(0, offset)), length: text.length,
            els, found: n, y: Math.round(scrollY), h: document.documentElement.scrollHeight, v: innerHeight });
        })()
        """
    }

    /// Finds the spot (by ref, by text, or by point), scrolls it into view and keeps it for the next step.
    static func locate(_ s: BrowserPanel.Spot, field: Bool) -> String {
        """
        (() => {
          \(common)
          const ref = \(s.ref.map(String.init) ?? "null"), want = \(s.text.map(jsonString) ?? "null"), field = \(field);
          window.__mieruPoint = null;
          let e = ref != null ? (window.__mieruRefs || [])[ref] : null;
          if (e && !e.isConnected) e = null;
          if (!e && want) {
            const w = want.toLowerCase().trim();
            const sel = field ? 'input:not([type=hidden]),textarea,select,[contenteditable=""],[contenteditable=true]'
                              : 'a,button,input[type=submit],input[type=button],input[type=checkbox],input[type=radio],summary,label,[role=button],[role=link],[role=tab],[role=menuitem],[role=option],[aria-haspopup],[draggable=true],[onclick]';
            const name = x => ((x.getAttribute('aria-label') || '') + ' ' + ((x.labels && x.labels[0] && x.labels[0].innerText) || '') + ' ' +
                               (x.placeholder || '') + ' ' + (x.innerText || x.value || '') + ' ' + (x.title || '') + ' ' + (x.name || '')).toLowerCase();
            const seen = x => x.getBoundingClientRect().width > 0 && !x.closest('[aria-hidden="true"]');
            const found = all(sel).filter(seen);
            e = found.find(x => name(x).trim() === w) || found.find(x => name(x).includes(w));
            // Anything else that shows the text (a list item that opens on hover).
            if (!e && !field) e = all('li,div,span,p,h1,h2,h3,h4,td,th,img').filter(seen).reverse().find(x => (x.innerText || x.alt || '').toLowerCase().trim() === w);
          }
          if (!e && ref == null && !want) {
            const x = \(s.x ?? 0), y = \(s.y ?? 0);
            e = document.elementFromPoint(x, y);
            window.__mieruPoint = { x, y };
          }
          if (!e) return 'none';
          if (!window.__mieruPoint) e.scrollIntoView({ block: 'center', inline: 'nearest', behavior: 'instant' });
          window.__mieruTarget = e;
          return 'ok';
        })()
        """
    }

    /// Where the kept spot is now, whether a click there reaches it, and what kind it is.
    static let target = """
    (() => {
      \(common)
      const e = window.__mieruTarget; if (!e || !e.isConnected) return null;
      const b = box(e), p = window.__mieruPoint || { x: b.x + b.w / 2, y: b.y + b.h / 2 };
      // The middle of a link broken over two lines may lie outside it.
      const r = e.getClientRects(); if (!window.__mieruPoint && r.length > 1) { p.x += r[0].left + r[0].width / 2 - (e.getBoundingClientRect().left + b.w / 2); p.y += r[0].top + r[0].height / 2 - (e.getBoundingClientRect().top + b.h / 2); }
      const t = document.elementFromPoint(p.x, p.y);
      return JSON.stringify({ x: p.x, y: p.y, hit: !!window.__mieruPoint || !!t && (e.contains(t) || !!t.shadowRoot || t.tagName === 'IFRAME'),
        list: e.tagName === 'SELECT' && !e.multiple, draggable: !!e.closest('[draggable=true]') });
    })()
    """

    static let click = """
    (() => { const e = window.__mieruTarget; if (!e) return 'gone';
      const b = e.getBoundingClientRect(), o = { bubbles: true, cancelable: true, view: e.ownerDocument.defaultView, clientX: b.left + b.width / 2, clientY: b.top + b.height / 2 };
      for (const t of ['pointerover', 'mouseover', 'pointerdown', 'mousedown']) e.dispatchEvent(new MouseEvent(t, o));
      if (e.focus) e.focus();
      for (const t of ['pointerup', 'mouseup']) e.dispatchEvent(new MouseEvent(t, o));
      e.click(); return 'ok'; })()
    """

    /// HTML drag and drop from the first kept element to the second.
    /// Hover without a pointer: the page's :hover rules copied onto a class the element and its parents get.
    static let hover = #"""
    (() => {
      const k = '__mieru_hover', e = window.__mieruTarget; if (!e) return 0;
      const d = e.ownerDocument, V = d.defaultView, copy = l => { for (const r of [...l]) { if (r.selectorText && r.selectorText.includes(':hover')) out.push(r.cssText.replace(r.selectorText, r.selectorText.replace(/:hover/g, '.' + k)));
        else if (r.media) { const n = out.length; copy(r.cssRules); if (out.length > n) out.push('@media ' + r.media.mediaText + '{' + out.splice(n).join('') + '}'); } } }, out = [];
      if (!d.getElementById(k)) { for (const s of d.styleSheets) { try { copy(s.cssRules); } catch (x) {} } const t = d.createElement('style'); t.id = k; t.textContent = out.join('\n'); d.head.append(t); }
      d.querySelectorAll('.' + k).forEach(x => x.classList.remove(k));
      const ev = (n, t, b) => t.dispatchEvent(new (n[0] === 'p' ? V.PointerEvent : V.MouseEvent)(n, { bubbles: b, cancelable: true, view: V }));
      ev('pointerover', e, true); ev('mouseover', e, true);
      for (let x = e; x && x.classList; x = x.parentElement) { x.classList.add(k); ev('pointerenter', x, false); ev('mouseenter', x, false); }
      ev('mousemove', e, true); return 1;
    })()
    """#

    static let drop = """
    (() => { const a = window.__mieruFrom.closest('[draggable=true]'), b = window.__mieruTarget, d = new DataTransfer();
      const r = b.getBoundingClientRect();
      const go = (e, t) => e.dispatchEvent(new DragEvent(t, { bubbles: true, cancelable: true, dataTransfer: d, clientX: r.left + r.width / 2, clientY: r.top + r.height / 2 }));
      go(a, 'dragstart'); go(b, 'dragenter'); go(b, 'dragover'); go(b, 'drop'); go(a, 'dragend'); return 'ok'; })()
    """

    static func type(_ text: String, submit: Bool) -> String {
        """
        (() => { const e = window.__mieruTarget, text = \(jsonString(text)); if (!e) return 'gone';
          e.focus();
          if (e.isContentEditable) { document.execCommand('selectAll'); document.execCommand('insertText', false, text); }
          else if (e.tagName === 'SELECT') {
            const o = [...e.options].find(o => o.text.trim().toLowerCase() === text.trim().toLowerCase() || o.value === text);
            if (!o) return 'no option'; e.value = o.value; e.dispatchEvent(new Event('change', { bubbles: true }));
          } else {
            const v = e.ownerDocument.defaultView, proto = e.tagName === 'TEXTAREA' ? v.HTMLTextAreaElement.prototype : v.HTMLInputElement.prototype;
            Object.getOwnPropertyDescriptor(proto, 'value').set.call(e, text);
            e.dispatchEvent(new Event('input', { bubbles: true })); e.dispatchEvent(new Event('change', { bubbles: true }));
          }
          if (\(submit ? "true" : "false")) {
            const o = { key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true, cancelable: true };
            const go = e.dispatchEvent(new KeyboardEvent('keydown', o));
            e.dispatchEvent(new KeyboardEvent('keypress', o)); e.dispatchEvent(new KeyboardEvent('keyup', o));
            if (go && e.form) { if (e.form.requestSubmit) e.form.requestSubmit(); else e.form.submit(); }
          }
          return 'ok'; })()
        """
    }

    static func scroll(_ direction: String) -> String {
        switch direction {
        case "top": return "scrollTo({ top: 0, behavior: 'smooth' })"
        case "bottom": return "scrollTo({ top: document.documentElement.scrollHeight, behavior: 'smooth' })"
        case "up": return "scrollBy({ top: -innerHeight * 0.85, behavior: 'smooth' })"
        default: return "scrollBy({ top: innerHeight * 0.85, behavior: 'smooth' })"
        }
    }

    /// The snapshot JSON as the text the model reads.
    static func describe(_ json: String) -> String? {
        guard let s = parseJSON(json) as? J else { return nil }
        let els = (s["els"] as? [String]) ?? []
        let y = Int(s.num("y") ?? 0), h = Int(s.num("h") ?? 0), v = Int(s.num("v") ?? 0)
        var out = "Page: \(s.str("title") ?? "")\nAddress: \(s.str("url") ?? "")\n"
        out += h > v ? "Scrolled to \(y) of \(max(h - v, 0)) px (browser_scroll for more).\n" : "The whole page fits on screen.\n"
        out += "\nInteractive elements (pass the number as ref):\n" + (els.isEmpty ? "(none)" : els.joined(separator: "\n"))
        if let n = s.int("found"), n > els.count { out += "\n… \(n - els.count) more; reach them by their text." }
        let text = s.str("text") ?? "", end = (s.int("from") ?? 0) + (text as NSString).length, all = s.int("length") ?? 0
        out += "\n\nText:\n" + text + (end < all ? "\n… (characters \(s.int("from") ?? 0)–\(end) of \(all); continue with browser_read offset=\(end))" : "")
        return out
    }
}
