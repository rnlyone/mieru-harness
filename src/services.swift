// Native services behind the right panel: files, previews, terminals and background jobs.
// Each answers the same calls and streams DSH did, so the panels are unchanged.

import AppKit
import WebKit
import CoreServices
import QuickLookThumbnailing

final class Services {
    weak var backend: Backend?
    private var terminals: [String: Terminal] = [:]       // by terminal id
    private var watchers: [ObjectIdentifier: FileWatch] = [:]
    private var timers: [ObjectIdentifier: Timer] = [:]

    private func root(_ args: J) -> String? {
        backend?.scopePath(args.str("workspaceFileScopeId") ?? args.str("agentId") ?? args.str("sessionId"))
    }

    /// `rel` inside `root`; absolute paths are taken as they are.
    private func resolve(_ root: String, _ rel: String) -> String {
        if rel.hasPrefix("/") { return (rel as NSString).standardizingPath }
        if rel.hasPrefix("~") { return (rel as NSString).expandingTildeInPath }
        if rel.isEmpty || rel == "." { return root }
        return ((root as NSString).appendingPathComponent(rel) as NSString).standardizingPath
    }

    func call(_ method: String, _ args: J, _ done: @escaping (Result<Any, APIError>) -> Void) {
        let ok: (Any) -> Void = { done(.success($0)) }
        let fail: (String) -> Void = { done(.failure(APIError(code: "failed", message: $0))) }
        let req = args.obj("request") ?? args
        switch method {
        case "workspaceFiles/list":
            guard let r = root(args) else { fail("No folder for this session."); return }
            let rel = args.str("path") ?? "."
            let dir = resolve(r, rel)
            let fm = FileManager.default
            guard let names = try? fm.contentsOfDirectory(atPath: dir) else { fail("The folder could not be read."); return }
            let skip: Set<String> = [".DS_Store", ".git"]
            let entries: [J] = names.filter { !skip.contains($0) }.map { n in
                var isDir: ObjCBool = false
                fm.fileExists(atPath: dir + "/" + n, isDirectory: &isDir)
                return ["name": n, "type": isDir.boolValue ? "directory" : "file"]
            }
            ok(["path": rel == "." ? "" : rel, "entries": entries] as J)
        case "workspaceFiles/readBytes":
            guard let r = root(args) else { fail("No folder for this session."); return }
            let p = resolve(r, args.str("path") ?? "")
            DispatchQueue.global().async {
                let d = try? Data(contentsOf: URL(fileURLWithPath: p))
                DispatchQueue.main.async { d.map { ok(["data": $0] as J) } ?? fail("The file could not be read.") }
            }
        case "workspaceFiles/read":
            guard let r = root(args) else { fail("No folder for this session."); return }
            let p = resolve(r, args.str("path") ?? "")
            let offset = max(1, args.obj("range")?.int("offset") ?? 1), limit = args.obj("range")?.int("limit") ?? 4000
            DispatchQueue.global().async {
                guard let d = try? Data(contentsOf: URL(fileURLWithPath: p)) else { DispatchQueue.main.async { fail("The file could not be read.") }; return }
                let text = String(decoding: d.prefix(8_000_000), as: UTF8.self)
                let lines = text.components(separatedBy: "\n")
                let slice = lines.dropFirst(offset - 1).prefix(limit)
                let eof = offset - 1 + slice.count >= lines.count
                DispatchQueue.main.async { ok(["text": slice.joined(separator: "\n"), "eof": eof] as J) }
            }
        case "officeToPdf/render":
            guard let r = root(args) else { fail("No folder for this session."); return }
            let p = resolve(r, args.str("path") ?? "")
            OfficePDF.render(p) { d in d.map { ok(["data": $0] as J) } ?? fail("This document could not be previewed. Open it in its own app instead.") }

        // Terminals
        case "terminal/shells":
            let shells = ["/bin/zsh", "/bin/bash", "/bin/sh", "/opt/homebrew/bin/fish", "/usr/local/bin/fish"].filter { exists($0) }
            ok(shells.map { ["path": $0, "name": ($0 as NSString).lastPathComponent] as J })
        case "terminal/list":
            let sid = args.str("sessionId") ?? args.str("agentId") ?? ""
            ok(terminals.values.filter { $0.session == sid }.sorted { $0.created < $1.created }.map { ["id": $0.id, "title": $0.title] as J })
        case "terminal/create":
            let sid = args.str("agentId") ?? ""
            let id = req.str("id") ?? "t-" + ULID.make().lowercased()
            let shell = req.str("shellPath") ?? ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
            do {
                let t = try Terminal(id: id, session: sid, shell: shell, cwd: root(args) ?? NSHomeDirectory(),
                                     cols: req.int("cols") ?? 80, rows: req.int("rows") ?? 24)
                terminals[id] = t
                ok(["id": id] as J)
            } catch { fail("The terminal could not start: \(error.localizedDescription)") }
        case "terminal/rename":
            terminals[args.str("id") ?? ""]?.title = args.str("title") ?? "Terminal"
            ok([:] as J)
        case "terminal/close":
            if let t = terminals.removeValue(forKey: args.str("id") ?? "") { t.close() }
            ok([:] as J)

        // Jobs
        case "job/kill":
            if let st = JSONFile.read(Jobs.dir + "/" + (req.str("jobId") ?? "") + "/status.json") as? J, let pid = st.int("pid"), pid > 1 {
                kill(-pid_t(pid), SIGTERM)
                kill(pid_t(pid), SIGTERM)
            }
            ok([:] as J)
        default:
            fail("\(method) is not available.")
        }
    }

    func open(_ s: RemoteStream) {
        let req = s.args.obj("request") ?? s.args
        let key = ObjectIdentifier(s)
        switch s.endpoint {
        case "workspaceFiles/changes":
            guard let r = root(s.args) else { s.finish(); return }
            s.push(["kind": "ready"] as J)
            let w = FileWatch(path: r) { [weak s] in s?.push(["kind": "change"] as J) }
            watchers[key] = w
            s.onCancel = { [weak self] in self?.watchers[key] = nil }
        case "terminal/attach":
            guard let t = terminals[s.args.str("id") ?? ""] else { s.finish(APIError(code: "not-found", message: "That terminal is closed.")); return }
            t.attach(s)
        case "job/list":
            let sid = req.str("sessionId") ?? ""
            let tick = { [weak s] in s?.push(["type": "rows", "jobs": Jobs.list(session: sid)] as J) }
            tick()
            timers[key] = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in tick() }
            s.onCancel = { [weak self] in self?.timers[key]?.invalidate(); self?.timers[key] = nil }
        case "job/follow":
            let dir = Jobs.dir + "/" + (req.str("jobId") ?? "")
            var offsets = ["stdout": UInt64(0), "stderr": UInt64(0)]
            let tick = { [weak s] in
                var chunks: [J] = []
                for ch in ["stdout", "stderr"] {
                    guard let h = FileHandle(forReadingAtPath: dir + "/" + ch + ".txt") else { continue }
                    h.seek(toFileOffset: offsets[ch] ?? 0)
                    let d = h.readDataToEndOfFile()
                    h.closeFile()
                    if !d.isEmpty { offsets[ch, default: 0] += UInt64(d.count); chunks.append(["channel": ch, "text": String(decoding: d, as: UTF8.self)]) }
                }
                if !chunks.isEmpty { s?.push(["type": "output", "chunks": chunks] as J) }
            }
            tick()
            timers[key] = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in tick() }
            s.onCancel = { [weak self] in self?.timers[key]?.invalidate(); self?.timers[key] = nil }
        default:
            s.finish(APIError(code: "unsupported", message: "\(s.endpoint) is not available in this version of Mieru."))
        }
    }

    /// Paths under `root` matching `query`, for @ references: names that start with it first.
    func fileReferences(root: String, query: String) -> [J] {
        let q = query.lowercased()
        var starts: [J] = [], contains: [J] = []
        let skip: Set<String> = [".git", "node_modules", ".build", "build", "DerivedData", ".venv", "__pycache__", "dist", ".next"]
        guard let e = FileManager.default.enumerator(atPath: root) else { return [] }
        var seen = 0
        while let rel = e.nextObject() as? String {
            seen += 1
            if seen > 20_000 || starts.count >= 30 { break }
            let name = (rel as NSString).lastPathComponent
            if skip.contains(name) { e.skipDescendants(); continue }
            if name.hasPrefix(".") && name != ".env" { if (e.fileAttributes?[.type] as? FileAttributeType) == .typeDirectory { e.skipDescendants() }; continue }
            let isDir = (e.fileAttributes?[.type] as? FileAttributeType) == .typeDirectory
            let entry: J = ["path": rel, "kind": isDir ? "directory" : "file"]
            if q.isEmpty || name.lowercased().hasPrefix(q) { starts.append(entry) }
            else if rel.lowercased().contains(q) && contains.count < 30 { contains.append(entry) }
        }
        return Array((starts + contains).prefix(30))
    }

    func shutdown() {
        for t in terminals.values { t.close() }
        terminals = [:]
    }
}

// ---------------------------------------------------------------------------
// Watching a folder (FSEvents)
// ---------------------------------------------------------------------------

final class FileWatch {
    private var stream: FSEventStreamRef?
    private let onChange: () -> Void

    init(path: String, onChange: @escaping () -> Void) {
        self.onChange = onChange
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let cb: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info = info else { return }
            let me = Unmanaged<FileWatch>.fromOpaque(info).takeUnretainedValue()
            DispatchQueue.main.async { me.onChange() }
        }
        stream = FSEventStreamCreate(nil, cb, &ctx, [path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.5,
                                     FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer))
        if let s = stream {
            FSEventStreamSetDispatchQueue(s, DispatchQueue.main)
            FSEventStreamStart(s)
        }
    }

    deinit {
        if let s = stream { FSEventStreamStop(s); FSEventStreamInvalidate(s); FSEventStreamRelease(s) }
    }
}

// ---------------------------------------------------------------------------
// Terminals: a shell on a pseudo-terminal
// ---------------------------------------------------------------------------

final class Terminal {
    let id: String
    let session: String
    var title: String
    let created = Date()
    private var master: Int32 = -1
    private var pid: pid_t = 0
    private var source: DispatchSourceRead?
    private var exitSource: DispatchSourceProcess?
    /// Output kept for a window that attaches later.
    private var screen = ""
    private var streams: [RemoteStream] = []
    private(set) var status = "running"

    init(id: String, session: String, shell: String, cwd: String, cols: Int, rows: Int) throws {
        self.id = id
        self.session = session
        title = (shell as NSString).lastPathComponent
        var m: Int32 = 0, s: Int32 = 0
        var ws = winsize(ws_row: UInt16(max(rows, 2)), ws_col: UInt16(max(cols, 10)), ws_xpixel: 0, ws_ypixel: 0)
        guard openpty(&m, &s, nil, nil, &ws) == 0 else { throw APIError(code: "pty", message: "No pseudo-terminal is available.") }
        master = m
        guard let slaveName = ttyname(s).map({ String(cString: $0) }) else { Darwin.close(s); throw APIError(code: "pty", message: "No terminal name.") }
        var fa: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fa)
        posix_spawn_file_actions_addopen(&fa, 0, slaveName, O_RDWR, 0)
        posix_spawn_file_actions_adddup2(&fa, 0, 1)
        posix_spawn_file_actions_adddup2(&fa, 0, 2)
        posix_spawn_file_actions_addclose(&fa, m)
        posix_spawn_file_actions_addclose(&fa, s)
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID))
        var env = ProcessInfo.processInfo.environment
        env["TERM"] = "xterm-256color"
        env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
        env["TERM_PROGRAM"] = "Mieru"
        let envp: [UnsafeMutablePointer<CChar>?] = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        let argv: [UnsafeMutablePointer<CChar>?] = [strdup(shell), strdup("-l"), nil]
        let oldCwd = FileManager.default.currentDirectoryPath
        FileManager.default.changeCurrentDirectoryPath(cwd)
        let rc = posix_spawn(&pid, shell, &fa, &attr, argv, envp)
        FileManager.default.changeCurrentDirectoryPath(oldCwd)
        for p in envp { free(p) }
        for p in argv { free(p) }
        posix_spawn_file_actions_destroy(&fa)
        posix_spawnattr_destroy(&attr)
        Darwin.close(s)
        guard rc == 0 else { Darwin.close(m); throw APIError(code: "spawn", message: String(cString: strerror(rc))) }
        let src = DispatchSource.makeReadSource(fileDescriptor: m, queue: .main)
        src.setEventHandler { [weak self] in self?.readOutput() }
        src.resume()
        source = src
        let ex = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        ex.setEventHandler { [weak self] in self?.exited() }
        ex.resume()
        exitSource = ex
    }

    private func readOutput() {
        var buf = [UInt8](repeating: 0, count: 65536)
        let n = read(master, &buf, buf.count)
        guard n > 0 else { if n == 0 || errno != EAGAIN { source?.cancel(); source = nil }; return }
        let text = String(decoding: buf[0..<n], as: UTF8.self)
        screen += text
        if screen.utf8.count > 400_000 { screen = String(screen.suffix(300_000)) }
        for s in streams { s.push(["type": "output", "data": text] as J) }
    }

    private func exited() {
        var st: Int32 = 0
        waitpid(pid, &st, WNOHANG)
        status = "exited"
        exitSource?.cancel()
        for s in streams { s.push(["type": "state", "writable": false, "info": ["status": "exited"] as J] as J) }
    }

    func attach(_ s: RemoteStream) {
        streams.append(s)
        s.push(["type": "snapshot", "screen": screen, "writable": status == "running"] as J)
        s.onUplink = { [weak self, weak s] v in
            guard let self = self, let f = v as? J else { return }
            switch f.str("type") {
            case "write":
                if let d = f.str("data")?.data(using: .utf8) { _ = d.withUnsafeBytes { write(self.master, $0.baseAddress, d.count) } }
                s?.push(["type": "ack", "sequence": f["sequence"] ?? 0] as J)
            case "resize":
                var ws = winsize(ws_row: UInt16(max(f.int("rows") ?? 24, 2)), ws_col: UInt16(max(f.int("cols") ?? 80, 10)), ws_xpixel: 0, ws_ypixel: 0)
                _ = ioctl(self.master, TIOCSWINSZ, &ws)
            default: break
            }
        }
        s.onCancel = { [weak self, weak s] in self?.streams.removeAll { $0 === s } }
    }

    func close() {
        if status == "running" { kill(pid, SIGHUP) }
        source?.cancel()
        exitSource?.cancel()
        if master >= 0 { Darwin.close(master); master = -1 }
        for s in streams { s.finish() }
        streams = []
    }
}

// ---------------------------------------------------------------------------
// Background jobs: Bash commands Ante handed off (ANTE_HOME/run/jobs/<id>/)
// ---------------------------------------------------------------------------

enum Jobs {
    static var dir: String { AnteEngine.home() + "/run/jobs" }

    static func list(session: String) -> [J] {
        var out: [J] = []
        for id in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] {
            guard let st = JSONFile.read(dir + "/" + id + "/status.json") as? J else { continue }
            if let s = st.str("session"), !session.isEmpty, s != session { continue }
            let state = st.str("state") ?? ""
            let code = st.int("exit_code")
            let status = state == "running" ? "running" : (code ?? 0) == 0 ? "completed" : "failed"
            let label = st.str("command") ?? (try? String(contentsOfFile: dir + "/" + id + "/command.txt", encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Background command"
            out.append(["id": id, "label": String(label.prefix(120)), "kind": "bash", "status": status,
                        "progress": code.map { "exit \($0)" } ?? "", "startedAt": st.num("started_at_ms") ?? 0])
        }
        return out
    }
}

// ---------------------------------------------------------------------------
// Office documents as PDF, for the preview
// ---------------------------------------------------------------------------

/// A local page as a PDF, cut between paragraphs into sheets of letter height.
@available(macOS 11.0, *)
final class WebPDF: NSObject, WKNavigationDelegate {
    private let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 816, height: 1056))
    private let done: (Data?) -> Void
    private var me: WebPDF?

    static func make(_ page: URL, _ done: @escaping (Data?) -> Void) {
        let w = WebPDF(done)
        w.me = w
        w.web.appearance = NSAppearance(named: .aqua)
        w.web.navigationDelegate = w
        w.web.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
    }
    private init(_ d: @escaping (Data?) -> Void) { done = d }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // Its width, then where each sheet ends.
        web.evaluateJavaScript("""
        (() => { const d = document.documentElement, H = d.scrollHeight, out = [d.scrollWidth];
          const ends = [...document.querySelectorAll('p,tr,li,h1,h2,h3,h4,img')].map(e => Math.ceil(e.getBoundingClientRect().bottom + scrollY) + 4);
          for (let at = 0; at < H && out.length < 500;) { at = at + 1056 >= H ? H : Math.max(0, ...ends.filter(e => e > at + 300 && e <= at + 1056)) || at + 1056; out.push(at); }
          return out; })()
        """) { r, _ in
            let s = (r as? [NSNumber])?.map { CGFloat(truncating: $0) } ?? [816, 1056], c = WKPDFConfiguration()
            c.rect = NSRect(x: 0, y: 0, width: s[0], height: s.last!)
            self.web.setFrameSize(c.rect!.size)
            self.web.createPDF(configuration: c) { r in
                let out = NSMutableData()
                guard let d = try? r.get(), let whole = CGDataProvider(data: d as CFData).flatMap({ CGPDFDocument($0) })?.page(at: 1),
                      let to = CGDataConsumer(data: out as CFMutableData), let ctx = CGContext(consumer: to, mediaBox: nil, nil) else { self.done(nil); self.me = nil; return }
                for i in 1..<s.count {
                    let top = i == 1 ? 0 : s[i - 1]
                    var sheet = CGRect(x: 0, y: 0, width: s[0], height: s[i] - top)
                    ctx.beginPage(mediaBox: &sheet)
                    ctx.translateBy(x: 0, y: s[i] - s.last!)
                    ctx.drawPDFPage(whole)
                    ctx.endPage()
                }
                ctx.closePDF()
                self.done(out as Data)
                self.me = nil
            }
        }
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { done(nil); me = nil }
}

enum OfficePDF {
    static func render(_ path: String, _ done: @escaping (Data?) -> Void) {
        let ext = (path as NSString).pathExtension.lowercased()
        if ext == "pptx" {
            DispatchQueue.global(qos: .userInitiated).async {
                let deck = try? Deck.read(URL(fileURLWithPath: path)).get()
                DispatchQueue.main.async {
                    guard let d = deck, let r = DeckRenderer(d, [:], URL(fileURLWithPath: path)) else { return done(nil) }
                    r.pdf { withExtendedLifetime(r) {}; done($0) }
                }
            }
            return
        }
        // Word: Quick Look's page has the pictures, header and tables AppKit's reader drops.
        if #available(macOS 11.0, *), LocalViewer.word.contains(ext) {
            DispatchQueue.global(qos: .userInitiated).async {
                let page = LocalViewer.wordPage(URL(fileURLWithPath: path))
                DispatchQueue.main.async { page.map { WebPDF.make($0, done) } ?? done(nil) }
            }
            return
        }
        // Rich text, and Word on 10.15: laid out as pages by AppKit's text system.
        if ["doc", "docx", "rtf", "odt", "txt", "html", "htm", "webarchive"].contains(ext) {
            DispatchQueue.main.async {
                guard let s = try? NSAttributedString(url: URL(fileURLWithPath: path), options: [:], documentAttributes: nil) else { thumbnail(path, done); return }
                done(pdf(from: s))
            }
            return
        }
        // Spreadsheets and slides: Quick Look's picture of the document, as one page.
        thumbnail(path, done)
    }

    private static func pdf(from s: NSAttributedString) -> Data {
        let page = NSSize(width: 612, height: 792), margin: CGFloat = 54
        let storage = NSTextStorage(attributedString: s)
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let data = NSMutableData()
        var box = CGRect(origin: .zero, size: page)
        guard let consumer = CGDataConsumer(data: data as CFMutableData), let ctx = CGContext(consumer: consumer, mediaBox: &box, nil) else { return Data() }
        var pages = 0
        while pages < 200 {
            let container = NSTextContainer(size: NSSize(width: page.width - margin * 2, height: page.height - margin * 2))
            layout.addTextContainer(container)
            let range = layout.glyphRange(for: container)
            if range.length == 0 && pages > 0 { break }
            ctx.beginPDFPage(nil)
            let g = NSGraphicsContext(cgContext: ctx, flipped: true)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = g
            ctx.translateBy(x: 0, y: page.height)
            ctx.scaleBy(x: 1, y: -1)
            layout.drawBackground(forGlyphRange: range, at: NSPoint(x: margin, y: margin))
            layout.drawGlyphs(forGlyphRange: range, at: NSPoint(x: margin, y: margin))
            NSGraphicsContext.restoreGraphicsState()
            ctx.endPDFPage()
            pages += 1
            if NSMaxRange(range) >= layout.numberOfGlyphs { break }
        }
        ctx.closePDF()
        return data as Data
    }

    private static func thumbnail(_ path: String, _ done: @escaping (Data?) -> Void) {
        let req = QLThumbnailGenerator.Request(fileAt: URL(fileURLWithPath: path), size: CGSize(width: 1400, height: 1800), scale: 2, representationTypes: .thumbnail)
        QLThumbnailGenerator.shared.generateBestRepresentation(for: req) { rep, _ in
            DispatchQueue.main.async {
                guard let img = rep?.cgImage else { done(nil); return }
                let data = NSMutableData()
                var box = CGRect(x: 0, y: 0, width: CGFloat(img.width) / 2, height: CGFloat(img.height) / 2)
                guard let consumer = CGDataConsumer(data: data as CFMutableData), let ctx = CGContext(consumer: consumer, mediaBox: &box, nil) else { done(nil); return }
                ctx.beginPDFPage(nil)
                ctx.draw(img, in: box)
                ctx.endPDFPage()
                ctx.closePDF()
                done(data as Data)
            }
        }
    }
}
