// Mieru Slides: decks are *.deck.json files, plain JSON the agent writes with its ordinary
// file tools. assets/deck/deck.html edits, presents and prints them in a document tab
// (docs.swift); this file reads and saves for it and exports. PowerPoint files open in the
// same page, converted by mieru-kit.

import AppKit
import PDFKit
import WebKit

enum Deck {
    static func isDeck(_ path: String) -> Bool { let p = path.lowercased(); return p.hasSuffix(".deck.json") || p.hasSuffix(".pptx") }

    private static func json(_ file: URL) -> Result<J, Kit.Failure> {
        guard let d = try? Data(contentsOf: file) else { return .failure(Kit.Failure(message: "\(file.lastPathComponent) could not be read.")) }
        do {
            guard let j = try JSONSerialization.jsonObject(with: d) as? J, j["slides"] is [Any] else { return .failure(Kit.Failure(message: "\(file.lastPathComponent) isn't a Mieru deck: it has no list of slides.")) }
            return .success(j)
        } catch { return .failure(Kit.Failure(message: "\(file.lastPathComponent) isn't valid JSON: \((error as NSError).userInfo[NSDebugDescriptionErrorKey] as? String ?? error.localizedDescription)")) }
    }

    static func read(_ file: URL) -> Result<J, Kit.Failure> {
        guard file.pathExtension.lowercased() == "pptx" else { return json(file) }
        let media = LocalViewer.pagesDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
        return Kit.run(["pptx-deck", file.path, media.path], timeout: 60).flatMap { d in
            ((try? JSONSerialization.jsonObject(with: d)) as? J).map { .success($0) } ?? .failure(Kit.Failure(message: "\(file.lastPathComponent) could not be read."))
        }
    }

    /// The words of a deck, slide by slide, for the agent.
    static func text(_ deck: J, name: String, from: Int) -> String {
        let slides = deck.objs("slides"), first = min(max(from, 1), max(slides.count, 1))
        var out = "", last = first - 1
        for (i, s) in slides.enumerated().dropFirst(first - 1) {
            var t = s.objs("elements").compactMap { e -> String? in
                if let rows = e["rows"] as? [[Any]] { return "(\(e.str("chart") ?? "table"))\n" + rows.map { $0.map { "\($0)" }.joined(separator: " | ") }.joined(separator: "\n") }
                if let t = e.str("text"), !t.isEmpty { return t }
                return e.str("type") == "image" ? "(picture: \(e.str("alt").flatMap { $0.isEmpty ? nil : $0 } ?? "no description"))" : e.str("dataRef").map { "(chart of \($0))" }
            }.joined(separator: "\n")
            if let n = s.str("notes"), !n.isEmpty { t += "\nNotes: " + n }
            if i + 1 > first, out.count + t.count > PDFText.limit { break }
            out += "\n\n--- Slide \(i + 1)\(s.bool("skip") ? " (skipped)" : "") ---\n" + (t.isEmpty ? "(empty)" : t)
            last = i + 1
        }
        return "Slides: \(name), \(slides.count) in all, shown from \(first) to \(last)."
            + (last < slides.count ? " Continue with browser_read page=\(last + 1)." : "")
            + (name.hasSuffix(".json") ? " To change them, edit the file: the editor reloads it." : "") + out
    }

    /// The page for `file` in one of its modes: edit, show, print, notes.
    static func page(for file: URL, mode: String = "edit") -> Result<String, Kit.Failure> {
        read(file).flatMap { page($0, file: file, mode: mode) }
    }
    static func page(_ deck: J, file: URL, mode: String, extra: J = [:]) -> Result<String, Kit.Failure> {
        let dev = ProcessInfo.processInfo.environment["MIERU_DECK"]
        guard let p = dev ?? Bundle.main.path(forResource: "deck", ofType: "html", inDirectory: "deck"), let html = try? String(contentsOfFile: p, encoding: .utf8) else {
            return .failure(Kit.Failure(message: "This copy of Mieru does not include the slide editor."))
        }
        var boot: J = ["path": file.path, "dir": file.deletingLastPathComponent().path, "mode": mode, "deck": deck, "fixed": file.pathExtension.lowercased() == "pptx"]
        boot.merge(extra) { $1 }
        return .success(html.replacingOccurrences(of: "/*BOOT*/null", with: script(boot)))
    }
    /// JSON that can stand inside a script tag.
    static func script(_ v: J) -> String { script(json: jsonText(v, pretty: false)) }
    static func script(json: String) -> String { json.replacingOccurrences(of: "</", with: "<\\/").replacingOccurrences(of: "\u{2028}", with: "\\u2028").replacingOccurrences(of: "\u{2029}", with: "\\u2029") }

    /// Chart data from a sheet or CSV beside the deck.
    static func rows(_ ref: String, beside file: URL) -> [[Any]]? {
        let u = file.deletingLastPathComponent().appendingPathComponent(ref)
        guard LocalViewer.sheets.contains(u.pathExtension.lowercased()), case .success(let l) = Sheet.values(u) else { return nil }
        return l.first?.rows
    }

    /// Every chart's data, and pictures as absolute paths (or inlined), for a deck that leaves its folder.
    static func resolved(_ deck: J, file: URL, inline: Bool) -> (deck: J, data: J) {
        var out = deck, data: J = [:]
        out["slides"] = deck.objs("slides").map { s -> J in
            var s = s
            s["elements"] = s.objs("elements").map { e -> J in
                var e = e
                if let r = e.str("dataRef"), data[r] == nil { data[r] = rows(r, beside: file) ?? NSNull() }
                if e.str("type") == "image", let src = e.str("src"), !src.isEmpty, !src.contains(":") {
                    let u = src.hasPrefix("/") ? URL(fileURLWithPath: src) : file.deletingLastPathComponent().appendingPathComponent(src)
                    if inline, let d = try? Data(contentsOf: u) {
                        let ext = u.pathExtension.lowercased(), type = ["jpg": "jpeg", "svg": "svg+xml"][ext] ?? ext
                        e["src"] = "data:image/\(type);base64," + d.base64EncodedString()
                    } else { e["src"] = u.path }
                }
                return e
            }
            return s
        }
        return (out, data)
    }

    /// A free name in the same folder: "Talk copy.deck.json", "Talk copy 2.deck.json"…
    static func free(_ dir: URL, _ name: String, _ ext: String) -> URL {
        var n = 1
        while true {
            let u = dir.appendingPathComponent(name + (n == 1 ? "" : " \(n)") + "." + ext)
            if !FileManager.default.fileExists(atPath: u.path) { return u }
            n += 1
        }
    }
    static func name(_ file: URL) -> String { file.lastPathComponent.replacingOccurrences(of: "\\.(deck\\.json|pptx)$", with: "", options: [.regularExpression, .caseInsensitive]) }
}

final class DeckBridge: NSObject, WKScriptMessageHandler {
    static let shared = DeckBridge()
    private final class Page { weak var web: WKWebView?; let file: URL; var seen: Date?; init(_ w: WKWebView, _ f: URL) { web = w; file = f } }
    private var pages: [Page] = []
    private var timer: Timer?
    private let disk = DispatchQueue(label: "mieru.deck", qos: .userInitiated)
    /// A running presentation: the slides, the notes, the editor it came from, and what to undo at its end.
    private weak var presenting: WKWebView?, speaker: WKWebView?, editor: WKWebView?
    private var closers: [() -> Void] = []
    private var slide = 0

    private func modified(_ f: URL) -> Date? { (try? FileManager.default.attributesOfItem(atPath: f.path))?[.modificationDate] as? Date }

    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let web = message.webView, let m = (message.body as? String).flatMap({ parseJSON($0) as? J }), let file = LocalViewer.file(message, m.str("path")) else { return }
        switch m.str("op") {
        case "hello":
            pages.removeAll { $0.web == nil || $0.web === web }
            let p = Page(web, file)
            p.seen = modified(file)
            pages.append(p)
            watch()
        case "change": save(m.str("json") ?? "", to: file, web)
        case "history": Creation.versions(file, in: web, at: NSPoint(x: m.num("x") ?? 0, y: (m.num("y") ?? 0) + 4)) { [weak self, weak web] failed in if let f = failed { self?.say(web, f) } }
        case "comment":
            save(m.str("json") ?? "", to: file, web)
            guard let k = m.obj("comment") else { return }
            let fixed = file.pathExtension.lowercased() == "pptx", at = "slide id `\(k.str("slide") ?? "")`" + (k.str("element").map { ", element id `\($0)`" } ?? "")
            DocView.onComment?(DocComment(file: file, title: m.str("title") ?? "", place: "Slide \(m.int("n") ?? 1)", quote: m.str("quote") ?? "", text: k.str("text") ?? "", context: fixed
                ? "Make this change in the PowerPoint file (\(at))."
                : "This is comment id `\(k.str("id") ?? "")` in the deck file's `comments` list (\(at)). Make the change in the deck file, then set `done: true` and a one-line `reply` on that comment. Don't mention ids to the user."))
        case "data":
            let ref = m.str("ref") ?? ""
            disk.async {
                let rows = Deck.rows(ref, beside: file)
                DispatchQueue.main.async { web.evaluateJavaScript("mieruData(\(jsonString(ref)), \(rows.map { jsonText($0, pretty: false) } ?? "null"))") }
            }
        case "asset":
            guard let d = Data(base64Encoded: m.str("data") ?? ""), let id = m.str("id") else { return }
            let clean = ((m.str("name") ?? "picture.png") as NSString).lastPathComponent as NSString
            let folder = Deck.name(file) + "-media", dir = file.deletingLastPathComponent().appendingPathComponent(folder, isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let u = Deck.free(dir, clean.deletingPathExtension, clean.pathExtension.isEmpty ? "png" : clean.pathExtension)
                try d.write(to: u)
                web.evaluateJavaScript("mieruAsset(\(jsonString(id)), \(jsonString(folder + "/" + u.lastPathComponent)))")
            } catch { say(web, "The picture could not be saved: \(error.localizedDescription)") }
        case "adopt": adopt(m.obj("deck") ?? [:], from: file, web)
        case "present":
            let deck = m.obj("deck") ?? [:], i = m.int("i") ?? 0, notes = m.bool("notes")
            if m.str("place") != "menu" { present(.full, deck, file, at: i, notes: notes, from: web); return }
            let menu = NSMenu()
            for (title, icon, place, notes) in DeckBridge.places(screens: NSScreen.screens.count) {
                menu.addItem(ClosureMenuItem(title, symbol: icon) { [weak self, weak web] in
                    guard let self = self, let w = web else { return }
                    self.present(place, deck, file, at: i, notes: notes, from: w)
                })
            }
            // Under the button it belongs to, its right edges together: the button is at the window's edge.
            menu.popUp(positioning: nil, at: NSPoint(x: max(0, (m.num("x") ?? 0) - menu.size.width), y: (m.num("y") ?? 0) + 4), in: web)
        case "at": slide = m.int("i") ?? 0; speaker?.evaluateJavaScript("mieruAt(\(slide), \(m.int("step") ?? 0))")
        case "go":
            slide = m.int("i") ?? 0
            let at = "mieruAt(\(slide), \(m.int("step") ?? 0))"
            presenting?.evaluateJavaScript(at)
            web.evaluateJavaScript(at)
        case "ended": endPresenting()
        case "export": export(m.str("kind") ?? "", m.obj("deck") ?? [:], file, slide: m.int("i") ?? 0, web)
        default: break
        }
    }

    private func say(_ web: WKWebView?, _ t: String) { web?.evaluateJavaScript("mieruSay(\(jsonString(t)))") }

    private func save(_ json: String, to file: URL, _ web: WKWebView) {
        guard file.pathExtension.lowercased() == "json", !json.isEmpty else { return }
        disk.async { [weak self] in
            let failed: String?
            // Through mieru-kit, which keeps the earlier version; written directly if it will not,
            // because what the user typed must not be lost for the history's sake.
            if Kit.path != nil, case .success = Creation.run("save", file, [Creation.history], input: json) { failed = nil }
            else { do { try json.write(to: file, atomically: true, encoding: .utf8); failed = nil } catch { failed = error.localizedDescription } }
            let date = self?.modified(file)
            DispatchQueue.main.async {
                self?.pages.first { $0.web === web }?.seen = date
                if let f = failed { self?.say(web, "Not saved: \(f)") }
            }
        }
    }

    // ponytail: looks at each open deck's date once a second; FSEvents if decks ever live on slow volumes.
    private func watch() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] t in
            guard let self = self else { return t.invalidate() }
            self.pages.removeAll { $0.web == nil }
            if self.pages.isEmpty { t.invalidate(); self.timer = nil; return }
            for p in self.pages where p.web?.window != nil && p.file.pathExtension.lowercased() == "json" {
                guard let d = self.modified(p.file), d != p.seen else { continue }
                p.seen = d
                self.disk.async {
                    let r = Deck.read(p.file)
                    DispatchQueue.main.async {
                        switch r {
                        case .success(let j): p.web?.evaluateJavaScript("mieruDeckLoad(\(jsonText(j, pretty: false)))")
                        case .failure(let f): self.say(p.web, f.message)
                        }
                    }
                }
            }
        }
    }

    /// A PowerPoint file made into a deck beside it, with its pictures.
    private func adopt(_ deck: J, from file: URL, _ web: WKWebView) {
        let dir = file.deletingLastPathComponent(), out = Deck.free(dir, Deck.name(file), "deck.json")
        let folder = Deck.name(out) + "-media", fm = FileManager.default
        var deck = deck
        deck["id"] = "deck_" + UUID().uuidString.prefix(8).lowercased()
        deck["slides"] = deck.objs("slides").map { s -> J in
            var s = s
            s["elements"] = s.objs("elements").map { e -> J in
                guard let src = e.str("src"), src.hasPrefix(LocalViewer.pagesDir.path) else { return e }
                var e = e
                let name = (src as NSString).lastPathComponent, to = dir.appendingPathComponent(folder)
                try? fm.createDirectory(at: to, withIntermediateDirectories: true)
                try? fm.copyItem(atPath: src, toPath: to.appendingPathComponent(name).path)
                e["src"] = folder + "/" + name
                return e
            }
            return s
        }
        do { try jsonText(deck).write(to: out, atomically: true, encoding: .utf8); DocView.onOpen?(out) } catch { say(web, "Not saved: \(error.localizedDescription)") }
    }

    // -- presenting --------------------------------------------------------------------------

    enum Place { case here, window, screen, full }
    /// The Present button itself plays in the side panel; these are the places its arrow offers.
    static func places(screens: Int) -> [(String, String, Place, notes: Bool)] {
        var out: [(String, String, Place, notes: Bool)] = [("Present in This Window", "macwindow", .here, false), ("Present in Another Window", "macwindow.on.rectangle", .window, false)]
        if screens > 1 { out.append(("Present on Another Screen", "display.2", .screen, false)) }
        return out + [("Fullscreen", "arrow.up.left.and.arrow.down.right", .full, false), ("Fullscreen with Notes", "note.text", .full, true)]
    }

    /// No title bar and above the menu bar; Esc works even if its page does not answer.
    private final class StageWindow: NSWindow {
        override var canBecomeKey: Bool { true }
        override func cancelOperation(_ sender: Any?) { DeckBridge.shared.endPresenting() }
    }

    /// For checks: no window comes to the front.
    private let quiet = ProcessInfo.processInfo.environment["MIERU_BACKGROUND"] != nil

    private func page(_ mode: String, _ deck: J, _ file: URL, at i: Int) -> WKWebView? {
        let r = Deck.resolved(deck, file: file, inline: false)
        guard case .success(let html) = Deck.page(r.deck, file: file, mode: mode, extra: ["i": i, "data": r.data, "presenting": true]), let page = LocalViewer.write(html, for: file) else { return nil }
        let config = WKWebViewConfiguration()
        config.userContentController.add(self, name: "mieruDeck")
        let w = WKWebView(frame: NSRect(x: 0, y: 0, width: 960, height: 640), configuration: config)
        w.setValue(false, forKey: "drawsBackground")
        w.loadFileURL(page, allowingReadAccessTo: URL(fileURLWithPath: "/"))
        return w
    }

    /// Lays a page over everything in one of Mieru's windows.
    private func cover(_ w: WKWebView, _ window: NSWindow) {
        guard let content = window.contentView else { return }
        w.frame = content.bounds
        w.autoresizingMask = [.width, .height]
        content.addSubview(w)
        window.makeFirstResponder(w)
        closers.append { [weak window] in
            w.removeFromSuperview()
            window?.makeFirstResponder(nil)
        }
    }

    private func open(_ w: WKWebView, title: String, _ frame: NSRect, bare: Bool) -> NSWindow {
        let win = bare ? StageWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
            : NSWindow(contentRect: frame, styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        win.title = title
        win.isReleasedWhenClosed = false
        win.backgroundColor = bare ? .black : .windowBackgroundColor
        w.frame = NSRect(origin: .zero, size: frame.size)
        win.contentView = w
        closers.append { win.orderOut(nil); win.contentView = nil }
        return win
    }

    func present(_ place: Place, _ deck: J, _ file: URL, at i: Int, notes: Bool, from web: WKWebView) {
        endPresenting()
        guard let main = web.window, let here = main.screen ?? NSScreen.main, let slides = page("show", deck, file, at: i) else { return say(web, "The slides could not be shown.") }
        presenting = slides
        editor = web
        slide = i
        let other = NSScreen.screens.first { $0 != here }
        switch place {
        case .here: cover(slides, main)
        case .window:
            let ratio = CGFloat((deck.obj("size")?.num("h") ?? 720) / max(1, deck.obj("size")?.num("w") ?? 1280))
            let v = here.visibleFrame, width = min(960, v.width - 80)
            let win = open(slides, title: Deck.name(file) + " — Slides", NSRect(x: v.midX - width / 2, y: v.midY - width * ratio / 2, width: width, height: width * ratio), bare: false)
            win.collectionBehavior = [.fullScreenPrimary]
            let watch = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: win, queue: .main) { [weak self] _ in self?.endPresenting() }
            closers.append { NotificationCenter.default.removeObserver(watch) }
            if !quiet { win.makeKeyAndOrderFront(nil) }
            win.makeFirstResponder(slides)
        case .screen, .full:
            let screen = place == .screen ? other ?? here : here
            let win = open(slides, title: "Slides", screen.frame, bare: true)
            win.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 1)
            if place == .full {
                // Full screen on the one screen: switching to another app must get past it.
                win.hidesOnDeactivate = true
                if !quiet { win.makeKeyAndOrderFront(nil) }
                win.makeFirstResponder(slides)
                if notes { floatingNotes(deck, file, at: i, away: screen) }
            } else {
                if !quiet { win.orderFront(nil) }
                // The speaker's notes take over Mieru's own window, which also takes the keys.
                if let n = page("notes", deck, file, at: i) { speaker = n; cover(n, main); if !quiet { main.makeKeyAndOrderFront(nil) } }
                // The other screen unplugged: nothing is left to present on.
                let watch = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                    if NSScreen.screens.count < 2 { self?.endPresenting() }
                }
                closers.append { NotificationCenter.default.removeObserver(watch) }
            }
        }
    }

    private func floatingNotes(_ deck: J, _ file: URL, at i: Int, away screen: NSScreen) {
        guard let w = page("notes", deck, file, at: i) else { return }
        speaker = w
        let other = NSScreen.screens.first { $0 != screen } ?? screen
        let v = other.visibleFrame
        let win = open(w, title: "Speaker Notes", NSRect(x: v.midX - 480, y: v.midY - 320, width: 960, height: 640), bare: false)
        // A full-screen space of its own would hide it on a Mac with one screen.
        win.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        // Above the slides.
        win.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 2)
        win.hidesOnDeactivate = true
        if !quiet { win.orderFront(nil) }
    }

    func endPresenting() {
        guard !closers.isEmpty else { return }
        let undo = closers
        closers = []
        presenting = nil
        speaker = nil
        undo.forEach { $0() }
        // The editor shows the slide the talk stopped on.
        editor?.evaluateJavaScript("mieruEnded(\(slide))")
        if let w = editor, !quiet { w.window?.makeKeyAndOrderFront(nil); w.window?.makeFirstResponder(w) }
    }

    // -- exporting ---------------------------------------------------------------------------

    private var renderer: DeckRenderer?

    private func export(_ kind: String, _ deck: J, _ file: URL, slide: Int, _ web: WKWebView) {
        let dir = file.deletingLastPathComponent(), name = Deck.name(file)
        if kind == "copy" {
            let out = Deck.free(dir, name + " copy", "deck.json")
            do { try jsonText(deck).write(to: out, atomically: true, encoding: .utf8); say(web, ""); DocView.onOpen?(out) } catch { say(web, "Not copied: \(error.localizedDescription)") }
            return
        }
        let ext = kind.hasPrefix("pptx") ? "pptx" : kind
        guard ["pdf", "pptx", "html", "png"].contains(ext) else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name + (kind == "png" ? " slide \(slide + 1)" : "") + "." + ext
        panel.directoryURL = dir
        let go: (NSApplication.ModalResponse) -> Void = { [weak self, weak web] r in
            guard r == .OK, let out = panel.url else { self?.say(web, ""); return }
            self?.write(kind: ext, deck, file, slide: slide, to: out) { err in self?.say(web, err ?? "Exported \(out.lastPathComponent).") }
        }
        if let w = web.window { panel.beginSheetModal(for: w, completionHandler: go) } else { go(panel.runModal()) }
    }

    /// Writes one export; nil when it worked, else why not.
    func write(kind: String, _ deck: J, _ file: URL, slide: Int, to out: URL, _ done: @escaping (String?) -> Void) {
        disk.async { [weak self] in
            let r = Deck.resolved(deck, file: file, inline: kind == "html")
            func save(_ d: Data?) -> String? { guard let d = d else { return "The slides could not be drawn." }; do { try d.write(to: out, options: .atomic); return nil } catch { return "Not saved: \(error.localizedDescription)" } }
            if kind == "html" {
                var e: String?
                switch Deck.page(r.deck, file: file, mode: "show", extra: ["data": r.data, "path": "", "dir": "", "fixed": true]) {
                case .success(let h): e = save(Data(h.utf8))
                case .failure(let f): e = f.message
                }
                DispatchQueue.main.async { done(e) }
                return
            }
            DispatchQueue.main.async {
                guard let self = self else { return }
                guard let ren = DeckRenderer(r.deck, r.data, file) else { return done("The slides could not be drawn.") }
                self.renderer = ren
                let end: (String?) -> Void = { e in self.renderer = nil; done(e) }
                switch kind {
                case "png": ren.png(slide, nil) { end(save($0)) }
                case "pdf": ren.pdf { end(save($0)) }
                default:
                    ren.charts { d in
                        self.disk.async {
                            var e: String?
                            if case .failure(let f) = Kit.run(["deck-pptx", out.path], input: Data(jsonText(d, pretty: false).utf8), timeout: 60) { e = f.message }
                            DispatchQueue.main.async { end(e) }
                        }
                    }
                }
            }
        }
    }
}

/// Draws a deck's slides, or a Word document's pages, out of sight at full size, for the exports.
final class DeckRenderer: NSObject, WKNavigationDelegate {
    private let web: WKWebView
    private let deck: J
    private let size: NSSize
    private var ready: [() -> Void]? = []

    init(page: URL, size: NSSize, deck: J = [:]) {
        self.size = size
        self.deck = deck
        web = WKWebView(frame: NSRect(origin: .zero, size: size))
        super.init()
        web.navigationDelegate = self
        web.appearance = NSAppearance(named: .aqua)
        web.loadFileURL(page, allowingReadAccessTo: URL(fileURLWithPath: "/"))
    }
    convenience init?(_ deck: J, _ data: J, _ file: URL) {
        guard case .success(let html) = Deck.page(deck, file: file, mode: "print", extra: ["data": data]), let page = LocalViewer.write(html, for: file) else { return nil }
        self.init(page: page, size: NSSize(width: deck.obj("size")?.num("w") ?? 1600, height: deck.obj("size")?.num("h") ?? 900), deck: deck)
    }

    /// How many pages a document makes.
    func count(_ done: @escaping (Int) -> Void) {
        if ready != nil { ready?.append { self.count(done) }; return }
        web.evaluateJavaScript("mieruPages()") { r, _ in done((r as? NSNumber)?.intValue ?? 0) }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { let l = ready; ready = nil; l?.forEach { $0() } }

    /// Puts slide `i` on the page and calls back once its pictures are there (3 s at most).
    private func show(_ i: Int, _ then: @escaping () -> Void) {
        if ready != nil { ready?.append { self.show(i, then) }; return }
        web.evaluateJavaScript("mieruPrint(\(i)); 1") { _, _ in
            var tries = 0
            func poll() {
                self.web.evaluateJavaScript("mieruReady()") { r, _ in
                    tries += 1
                    if r as? Bool == true || tries > 150 { then() } else { DispatchQueue.main.asyncAfter(deadline: .now() + 0.02, execute: poll) }
                }
            }
            poll()
        }
    }

    func png(_ i: Int, _ rect: NSRect?, _ done: @escaping (Data?) -> Void) {
        show(i) {
            let c = WKSnapshotConfiguration()
            c.rect = rect ?? NSRect(origin: .zero, size: self.size)
            self.web.takeSnapshot(with: c) { img, _ in done(img?.png(NSSize(width: c.rect.width * 2, height: c.rect.height * 2))) }
        }
    }

    func pdf(_ pages: [Int]? = nil, _ done: @escaping (Data?) -> Void) {
        let out = PDFDocument(), list = pages ?? deck.objs("slides").indices.filter { !deck.objs("slides")[$0].bool("skip") }
        func next(_ k: Int) {
            guard k < list.count else { return done(out.pageCount > 0 ? out.dataRepresentation() : nil) }
            let add: (PDFPage?) -> Void = { p in if let p = p { out.insert(p, at: out.pageCount) }; next(k + 1) }
            if #available(macOS 11.0, *) {
                show(list[k]) {
                    let c = WKPDFConfiguration()
                    c.rect = NSRect(origin: .zero, size: self.size)
                    self.web.createPDF(configuration: c) { r in add((try? r.get()).flatMap { PDFDocument(data: $0)?.page(at: 0) }) }
                }
            } else {
                // 10.15 cannot print a page to PDF off screen: each slide as a picture.
                png(list[k], nil) { d in add(d.flatMap { NSImage(data: $0) }.flatMap { i in i.size = self.size; return PDFPage(image: i) }) }
            }
        }
        next(0)
    }

    /// The deck with each chart replaced by a picture of it.
    func charts(_ done: @escaping (J) -> Void) {
        var slides = deck.objs("slides")
        let jobs = slides.enumerated().flatMap { i, s in s.objs("elements").enumerated().filter { $0.1.str("type") == "chart" }.map { (i, $0.0) } }
        func next(_ k: Int) {
            guard k < jobs.count else { var d = deck; d["slides"] = slides; return done(d) }
            let (i, j) = jobs[k]
            var els = slides[i].objs("elements"), e = els[j]
            png(i, NSRect(x: e.num("x") ?? 0, y: e.num("y") ?? 0, width: e.num("w") ?? 1, height: e.num("h") ?? 1)) { d in
                let u = LocalViewer.pagesDir.appendingPathComponent(UUID().uuidString + ".png")
                if let d = d, (try? d.write(to: u)) != nil { e["type"] = "image"; e["src"] = u.path; e["alt"] = "Chart"; els[j] = e; slides[i]["elements"] = els }
                next(k + 1)
            }
        }
        next(0)
    }
}
