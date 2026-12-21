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
    /// In the data folder, or in /tmp when that path is too long for a socket address
    /// (104 bytes); the /tmp name carries a hash of the data folder, so a preview copy with
    /// its own data never answers for the real app.
    static var path: String {
        let p = mieruDataDir() + "/browser.sock"
        if p.utf8.count < 100 { return p }
        var h: UInt64 = 5381
        for b in mieruDataDir().utf8 { h = (h &* 33) ^ UInt64(b) }
        return "/tmp/mieru-\(getuid())-\(String(h, radix: 36)).sock"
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
        let path = self.path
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

    static let tools: [J] = [
        ["name": "browser_open",
         "description": "Open a web page in Mieru's Browser panel, where the user watches. Use it to look things up, check a site or a local dev server, or carry out a procedure on the web for the user. Returns the page's text and its interactive elements, each with a ref number for browser_click and browser_type.",
         "inputSchema": ["type": "object", "required": ["url"], "properties": [
            "url": ["type": "string", "description": "Address, e.g. https://example.com or localhost:3000"]] as J] as J],
        ["name": "browser_read",
         "description": "Read the page shown in the Browser panel (the agent's tab, or the tab the user has open): its title, address, text and interactive elements with ref numbers.",
         "inputSchema": ["type": "object", "properties": [:] as J] as J],
        ["name": "browser_click",
         "description": "Click an element of the page with the agent cursor: give its ref from the last browser_read, or text it shows. Returns the page afterwards. Before anything that buys, pays, sends, posts, deletes or signs in, ask the user first.",
         "inputSchema": ["type": "object", "properties": [
            "ref": ["type": "integer", "description": "Element ref from the last read"],
            "text": ["type": "string", "description": "Or: visible text of the element to click"]] as J] as J],
        ["name": "browser_type",
         "description": "Type into a field of the page (replacing what it holds), optionally pressing Return to submit. Never type passwords, card numbers or other secrets: ask the user to type those.",
         "inputSchema": ["type": "object", "required": ["text"], "properties": [
            "ref": ["type": "integer", "description": "Field ref from the last read"],
            "label": ["type": "string", "description": "Or: the field's label or placeholder"],
            "text": ["type": "string"],
            "submit": ["type": "boolean", "description": "Press Return afterwards"]] as J] as J],
        ["name": "browser_scroll",
         "description": "Scroll the page up or down by about one screen (or to the top or bottom), then read it.",
         "inputSchema": ["type": "object", "required": ["direction"], "properties": [
            "direction": ["type": "string", "enum": ["down", "up", "top", "bottom"]]] as J] as J],
        ["name": "browser_back",
         "description": "Go back to the previous page in the agent's tab.",
         "inputSchema": ["type": "object", "properties": [:] as J] as J],
    ]

    /// MieruMCP's handler for the browser_* tools.
    static func call(_ name: String, _ args: J, session: String) -> (String, Bool) {
        guard let r = ask(["tool": name, "args": args, "session": session]) else {
            return ("Mieru's window is not open, so its browser cannot be used right now.", true)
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
        if Date() < stoppedUntil {
            return done(["error": "The user stopped you from using the browser. Ask them before you use it again."])
        }
        let b = w.right.browser
        let a = req.obj("args") ?? [:]
        let tool = req.str("tool") ?? ""
        if tool == "browser_open" || b.agentWeb() == nil { w.right.show(.browser) }
        b.agentActive()
        let page: (String?) -> Void = { note in
            b.agentSnapshot { snap in
                guard let snap = snap else { return done(["error": "The page could not be read."]) }
                done(["text": (note.map { $0 + "\n\n" } ?? "") + snap])
            }
        }
        switch tool {
        case "browser_open":
            let text = a.str("url") ?? ""
            guard case .success(let u) = BrowserAddress.parse(text) else { return done(["error": "Not a web address: \(text)"]) }
            guard u.scheme == "http" || u.scheme == "https" else { return done(["error": "Only http and https pages can be opened."]) }
            b.agentOpen(u) { page(nil) }
        case "browser_read":
            guard b.agentWeb() != nil else { return done(["error": "No page is open. Use browser_open first."]) }
            page(nil)
        case "browser_click":
            b.agentClick(ref: a.num("ref").map { Int($0) }, text: a.str("text")) { err in
                if let e = err { done(["error": e]) } else { page("Clicked.") }
            }
        case "browser_type":
            b.agentType(ref: a.num("ref").map { Int($0) }, label: a.str("label"), text: a.str("text") ?? "", submit: a["submit"] as? Bool ?? false) { err in
                if let e = err { done(["error": e]) } else { page("Typed.") }
            }
        case "browser_scroll":
            b.agentScroll(a.str("direction") ?? "down") { page(nil) }
        case "browser_back":
            b.agentBack { page(nil) }
        default:
            done(["error": "Unknown browser tool \(tool)."])
        }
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
        banner.state = .active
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
            ctx.duration = reduce ? 0 : 0.45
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
    static let snapshot = """
    (() => {
      const vis = e => { const r = e.getBoundingClientRect(); if (r.width < 1 || r.height < 1) return false;
        const s = getComputedStyle(e); return s.visibility !== 'hidden' && s.display !== 'none' && +s.opacity > 0.05; };
      document.querySelectorAll('[data-mieru-ref]').forEach(e => e.removeAttribute('data-mieru-ref'));
      const sel = 'a[href],button,input:not([type=hidden]),textarea,select,summary,[role=button],[role=link],[role=tab],[role=menuitem],[role=checkbox],[role=radio],[role=option],[role=switch],[contenteditable=""],[contenteditable=true]';
      const els = []; let n = 0;
      for (const e of document.querySelectorAll(sel)) {
        if (els.length >= 160) break;
        if (e.disabled || !vis(e) || e.closest('[aria-hidden="true"]')) continue;
        n++; e.setAttribute('data-mieru-ref', n);
        const tag = e.tagName.toLowerCase(), role = e.getAttribute('role');
        const type = tag === 'input' ? (e.type || 'text') : '';
        let label = e.getAttribute('aria-label') || (e.labels && e.labels[0] && e.labels[0].innerText) || e.innerText ||
                    e.placeholder || e.title || e.alt || e.name || '';
        if (tag === 'input' && type !== 'submit' && type !== 'button') label = (label || '') + (e.value ? ' = "' + String(e.value).slice(0, 60) + '"' : '');
        if (tag === 'input' && (type === 'checkbox' || type === 'radio')) label += e.checked ? ' [checked]' : '';
        if (tag === 'select') label += ' = "' + (e.selectedOptions[0] ? e.selectedOptions[0].text : '') + '"';
        label = String(label).trim().replace(/\\s+/g, ' ').slice(0, 90);
        const href = tag === 'a' ? ' -> ' + (e.getAttribute('href') || '').slice(0, 90) : '';
        els.push('[' + n + '] ' + (role || tag) + (type ? '(' + type + ')' : '') + ' "' + label + '"' + href);
      }
      const text = (document.body ? document.body.innerText : '').replace(/[ \\t]+\\n/g, '\\n').replace(/\\n{3,}/g, '\\n\\n');
      return JSON.stringify({ title: document.title, url: location.href, text: text.slice(0, 7000), more: text.length > 7000,
        els, y: Math.round(scrollY), h: document.documentElement.scrollHeight, v: innerHeight });
    })()
    """

    /// Finds the element (by ref, or by text for a click, by label for a field), scrolls it
    /// into view, keeps it for the next step and returns its centre in page coordinates.
    static func locate(ref: Int?, text: String?, field: Bool) -> String {
        let r = ref.map(String.init) ?? "null"
        let t = text.flatMap { try? String(data: JSONSerialization.data(withJSONObject: [$0]), encoding: .utf8) } ?? "[null]"
        return """
        (() => {
          const ref = \(r), want = \(t)[0], field = \(field ? "true" : "false");
          let e = ref != null ? document.querySelector('[data-mieru-ref="' + ref + '"]') : null;
          if (!e && want) {
            const w = want.toLowerCase().trim();
            const sel = field ? 'input:not([type=hidden]),textarea,select,[contenteditable=""],[contenteditable=true]'
                              : 'a,button,input[type=submit],input[type=button],input[type=checkbox],input[type=radio],summary,label,[role=button],[role=link],[role=tab],[role=menuitem],[role=option]';
            const name = x => ((x.getAttribute('aria-label') || '') + ' ' + ((x.labels && x.labels[0] && x.labels[0].innerText) || '') + ' ' +
                               (x.placeholder || '') + ' ' + (x.innerText || x.value || '') + ' ' + (x.title || '') + ' ' + (x.name || '')).toLowerCase();
            const all = [...document.querySelectorAll(sel)].filter(x => x.getBoundingClientRect().width > 0 && !x.closest('[aria-hidden="true"]'));
            e = all.find(x => name(x).trim() === w) || all.find(x => name(x).includes(w));
          }
          if (!e) return JSON.stringify({ ok: false });
          e.scrollIntoView({ block: 'center', inline: 'nearest', behavior: 'instant' });
          window.__mieruTarget = e;
          return JSON.stringify({ ok: true });
        })()
        """
    }

    /// Where the kept element is now (after any smooth scrolling), in page coordinates.
    static let target = """
    (() => { const e = window.__mieruTarget; if (!e) return null; const b = e.getBoundingClientRect();
      return JSON.stringify({ x: b.left + Math.min(b.width / 2, 24), y: b.top + b.height / 2 }); })()
    """

    static let click = """
    (() => { const e = window.__mieruTarget; if (!e) return 'gone';
      const b = e.getBoundingClientRect(), o = { bubbles: true, cancelable: true, view: window, clientX: b.left + b.width / 2, clientY: b.top + b.height / 2 };
      for (const t of ['pointerover', 'mouseover', 'pointerdown', 'mousedown']) e.dispatchEvent(new MouseEvent(t, o));
      if (e.focus) e.focus();
      for (const t of ['pointerup', 'mouseup']) e.dispatchEvent(new MouseEvent(t, o));
      e.click(); return 'ok'; })()
    """

    static func type(_ text: String, submit: Bool) -> String {
        let t = (try? String(data: JSONSerialization.data(withJSONObject: [text]), encoding: .utf8)) ?? "[\"\"]"
        return """
        (() => { const e = window.__mieruTarget, text = \(t)[0]; if (!e) return 'gone';
          e.focus();
          if (e.isContentEditable) { document.execCommand('selectAll'); document.execCommand('insertText', false, text); }
          else if (e.tagName === 'SELECT') {
            const o = [...e.options].find(o => o.text.trim().toLowerCase() === text.trim().toLowerCase() || o.value === text);
            if (!o) return 'no option'; e.value = o.value; e.dispatchEvent(new Event('change', { bubbles: true }));
          } else {
            const proto = e.tagName === 'TEXTAREA' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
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
        out += "\n\nText:\n" + (s.str("text") ?? "") + ((s["more"] as? Bool) == true ? "\n… (more below)" : "")
        return out
    }
}
