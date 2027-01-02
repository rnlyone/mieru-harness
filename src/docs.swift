// Documents in the side panel: PDF, Word, spreadsheets and slides open as main tabs of their
// own, beside Files and Browser. A PDF is shown by PDFKit (pdf.swift); the others are pages in
// a web view: the sheet grid (viewer.swift), Mieru Slides (deck.swift) and the Word editor
// (assets/doc/doc.html, with mieru-kit reading and writing the .docx).

import AppKit
import PDFKit
import WebKit

/// A comment made on a document: what the user reads and sends, and what only the agent needs to
/// find the place. It waits in the message box, or goes at once from a comment thread.
struct DocComment {
    let file: URL
    var title: String = ""
    /// "Slide 2", "Page 4", "Paragraph 12, under “Results”".
    let place: String
    let quote: String
    let text: String
    var context: String = ""
    /// Sent as soon as it is made.
    var now = false
    /// Its id on a whiteboard or slides: the answer goes into its thread (Creation.answer).
    var thread = ""
    var name: String { title.isEmpty ? file.lastPathComponent : title }

    /// As a part of a message: the transcript draws it as a card, the agent reads it as it is.
    var block: J {
        ["file": file.path, "title": name, "place": place, "quote": quote, "text": text, "how": context, "thread": thread].filter { !$0.value.isEmpty }
            .merging(["type": "comment"]) { $1 }
    }
    /// As plain words, where no card is drawn.
    var quoted: String {
        let at = [place, "“\(name)”"].filter { !$0.isEmpty }.joined(separator: " of ")
        return (at + (quote.isEmpty ? "" : ":\n" + quote)).components(separatedBy: "\n").map { "> " + $0 }.joined(separator: "\n") + "\n\n" + text
    }
}
extension DocComment {
    init(_ b: J) {
        self.init(file: URL(fileURLWithPath: b.str("file") ?? ""), title: b.str("title") ?? "", place: b.str("place") ?? "", quote: b.str("quote") ?? "",
                  text: b.str("text") ?? "", context: b.str("how") ?? "", thread: b.str("thread") ?? "")
    }
}

enum Documents {
    static func isDocument(_ path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        return ext == "pdf" || LocalViewer.markdown.contains(ext) || LocalViewer.word.contains(ext) || LocalViewer.sheets.contains(ext) || LocalViewer.media.contains(ext) || Deck.isDeck(path) || Creation.isBoard(path)
    }
    static let types = ["pdf", "docx", "doc", "rtf", "odt", "pptx", "json", "md"] + LocalViewer.sheets.sorted() + LocalViewer.media.sorted()

    static func icon(_ path: String) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        if ext == "pdf" { return "doc.richtext" }
        if LocalViewer.sheets.contains(ext) { return "tablecells" }
        if LocalViewer.media.contains(ext) { return LocalViewer.audio.contains(ext) ? "waveform" : "film" }
        if Creation.isBoard(path) { return "rectangle.3.group" }
        if Deck.isDeck(path) { return "play.rectangle" }
        switch kind(path) {
        case "Image": return "photo"
        case "Web page": return "globe"
        case "Archive": return "archivebox"
        case "File": return "doc"
        default: return "doc.text"
        }
    }

    /// What a file is, in the word a person would use for it.
    static func kind(_ path: String) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        if Creation.isBoard(path) { return "Whiteboard" }
        if Deck.isDeck(path) { return "Slides" }
        if ext == "pdf" { return "PDF" }
        if LocalViewer.word.contains(ext) { return "Document" }
        if LocalViewer.sheets.contains(ext) { return "Spreadsheet" }
        if LocalViewer.media.contains(ext) { return LocalViewer.audio.contains(ext) ? "Audio" : "Video" }
        if Creation.pictureTypes.contains(ext) { return "Image" }
        if LocalViewer.markdown.contains(ext) || ext == "txt" { return "Text" }
        if LocalViewer.html.contains(ext) { return "Web page" }
        return ["zip", "tar", "gz", "tgz", "7z", "rar", "dmg"].contains(ext) ? "Archive" : "File"
    }

    static func tint(_ path: String) -> NSColor {
        switch kind(path) {
        case "Whiteboard": return .systemPink
        case "Slides": return .systemOrange
        case "Document", "Text": return .systemBlue
        case "Spreadsheet": return .systemGreen
        case "PDF": return .systemRed
        case "Image", "Video", "Audio", "Web page": return .systemPurple
        default: return .systemGray
        }
    }

    /// The name without the machinery: no ".board.json", and no extension the kind already says.
    static func stem(_ path: String) -> String {
        let name = (path as NSString).lastPathComponent
        if Creation.isBoard(path) { return Creation.name(URL(fileURLWithPath: path)) }
        if Deck.isDeck(path) { return Deck.name(URL(fileURLWithPath: path)) }
        return kind(path) == "File" ? name : (name as NSString).deletingPathExtension
    }

    /// The title a board or a deck gives itself, else `stem`.
    static func title(_ path: String) -> String {
        if Creation.editable(path), let t = Creation.read(URL(fileURLWithPath: path))?.str("title"), !t.isEmpty { return t }
        return stem(path)
    }

    static func view(_ file: URL) -> DocView { file.pathExtension.lowercased() == "pdf" ? PDFDocView(file) : WebDoc(file) }

    static func modified(_ f: URL) -> Date? { (try? FileManager.default.attributesOfItem(atPath: f.path))?[.modificationDate] as? Date }

    /// Writes a file beside `file` first and then puts it in its place, so a failure leaves the old one whole.
    static func replace(_ file: URL, _ write: (URL) throws -> Void) throws {
        let fm = FileManager.default, file = file.resolvingSymlinksInPath()
        let dir = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: file, create: true)
        defer { try? fm.removeItem(at: dir) }
        let tmp = dir.appendingPathComponent(file.lastPathComponent)
        try write(tmp)
        if fm.fileExists(atPath: file.path) { _ = try fm.replaceItemAt(file, withItemAt: tmp) } else { try fm.moveItem(at: tmp, to: file) }
    }

    /// The words of a document for the agent, from PDF page, slide or part `page` on. Reads the disk: call it off the main thread.
    static func text(_ file: URL, page: Int) -> Result<String, BrowserRefusal> {
        let ext = file.pathExtension.lowercased(), name = file.lastPathComponent
        if ext == "pdf" {
            guard let doc = PDFDocument(url: file) else { return .failure("This PDF is damaged or empty and could not be opened.") }
            return PDFText.read(doc, name: name, from: page)
        }
        if Creation.isBoard(file.path) { return Creation.run("read", file).map { "Whiteboard: \(name). Change it with mcp__mieru__creation_edit.\n" + $0 }.mapError { BrowserRefusal(stringLiteral: $0.message) } }
        if Deck.isDeck(file.path) { return Deck.read(file).map { Deck.text($0, name: name, from: page) }.mapError { BrowserRefusal(stringLiteral: $0.message) } }
        if LocalViewer.media.contains(ext) { return .success("\(name) plays in a tab of its own, which the user sees. It holds no text; browser_screenshot shows what is on screen now.") }
        let lines: [String]
        if LocalViewer.sheets.contains(ext) {
            switch Sheet.values(file) {
            case .failure(let f): return .failure(BrowserRefusal(stringLiteral: f.message))
            case .success(let l):
                lines = l.flatMap { s in ["", "--- Sheet \(s.name) ---"] + s.rows.enumerated().map { i, r in "\(i + 1)\t" + r.map { $0 is NSNull ? "" : "\($0)" }.joined(separator: "\t") } }
            }
        } else if LocalViewer.markdown.contains(ext) {
            guard let t = try? String(contentsOf: file, encoding: .utf8) else { return .failure(BrowserRefusal(stringLiteral: "\(name) could not be read as text.")) }
            lines = t.components(separatedBy: .newlines)
        } else {
            switch Word.read(file, media: nil) {
            case .failure(let f): return .failure(BrowserRefusal(stringLiteral: f.message))
            case .success(let r): lines = Word.lines((parseJSON(r.json) as? J)?.objs("blocks") ?? [])
            }
        }
        // Cut into parts the model can take in one go.
        var parts = [""]
        for l in lines {
            let l = String(l.prefix(PDFText.limit))
            if parts[parts.count - 1].count + l.count > PDFText.limit { parts.append("") }
            parts[parts.count - 1] += l + "\n"
        }
        let n = min(max(page, 1), parts.count)
        return .success("Document: \(name)" + (parts.count > 1 ? ", part \(n) of \(parts.count)." : ".") + (n < parts.count ? " Continue with browser_read page=\(n + 1)." : "")
            + " The user sees it in a tab of its own, which reloads when the file changes.\n" + parts[n - 1])
    }

    static func printPDF(_ doc: PDFDocument, in window: NSWindow?) {
        guard let op = doc.printOperation(for: .shared, scalingMode: .pageScaleDownToFit, autoRotate: true) else { return }
        if let w = window { op.runModal(for: w, delegate: nil, didRun: nil, contextInfo: nil) } else { op.run() }
    }

    /// Asks what to do with unsaved changes, and saves them when that is the answer. `then(false)`: stay.
    static func settle(_ docs: [DocView], in window: NSWindow?, _ then: @escaping (Bool) -> Void) {
        let docs = docs.filter { $0.dirty }
        guard !docs.isEmpty else { return then(true) }
        let a = NSAlert()
        a.messageText = docs.count == 1 ? "Save the changes to “\(docs[0].url.lastPathComponent)”?" : "Save the changes to \(docs.count) documents?"
        a.informativeText = docs.count == 1 ? "They are lost if you don't save them." : docs.map { $0.url.lastPathComponent }.joined(separator: ", ") + "\n\nThe changes are lost if you don't save them."
        for t in ["Save", "Cancel", "Don't Save"] { a.addButton(withTitle: t) }
        let end: (NSApplication.ModalResponse) -> Void = { r in
            if r == .alertSecondButtonReturn { return then(false) }
            if r == .alertThirdButtonReturn { return then(true) }
            func next(_ i: Int) { if i == docs.count { return then(true) }; docs[i].save { ok in ok ? next(i + 1) : then(false) } }
            next(0)
        }
        if let w = window { a.beginSheetModal(for: w, completionHandler: end) } else { end(a.runModal()) }
    }
}

/// A document in a tab: it knows whether it has unsaved changes and follows its file on disk.
class DocView: NSView {
    let url: URL
    static var onComment: ((DocComment) -> Void)?
    static var onOpen: ((URL) -> Void)?
    static var onDraft: ((URL) -> Void)?
    var dirty = false { didSet { if dirty != oldValue { onDirty?() } } }
    var onDirty: (() -> Void)?
    /// When the file was last read or written here.
    var seen: Date?
    /// Someone else wrote the file over unsaved changes, and nobody has said what to do yet.
    private var theirs = false
    private var timer: Timer?
    private let banner = FillView(Theme.fillStrong, radius: 8)
    private let holder = NSStackView()

    init(_ url: URL) {
        self.url = url
        super.init(frame: .zero)
        let label = makeLabel("This file changed on disk while you were editing it.", size: 12)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let load = ActionButton("Load the New One", size: 12, tint: Theme.ink) { [weak self] in self?.banner.isHidden = true; self?.theirs = false; self?.dirty = false; self?.reload() }
        let keep = ActionButton("Keep Mine", size: 12, tint: Theme.ink) { [weak self] in self?.banner.isHidden = true; self?.theirs = false }
        pin(hstack([label, NSView(), load, keep], spacing: 8), in: banner, NSEdgeInsets(top: 5, left: 10, bottom: 5, right: 6))
        banner.isHidden = true
        holder.orientation = .vertical
        holder.spacing = 6
        holder.addArrangedSubview(banner)
        banner.widthAnchor.constraint(equalTo: holder.widthAnchor).isActive = true
        pin(holder, in: self, NSEdgeInsets(top: 2, left: 8, bottom: 8, right: 8))
        reload()
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    // What each kind does.
    func reload() {}
    func save(_ done: @escaping (Bool) -> Void) { done(true) }
    func picture(_ done: @escaping (NSImage?) -> Void) { done(nil) }
    /// Its tab is going away.
    func closing() {}

    /// Puts views, one above the other, in the tab; the last one takes the room that is left.
    func show(_ views: [NSView]) {
        holder.arrangedSubviews.filter { $0 !== banner }.forEach { $0.removeFromSuperview() }
        for v in views { v.translatesAutoresizingMaskIntoConstraints = false; holder.addArrangedSubview(v); v.widthAnchor.constraint(equalTo: holder.widthAnchor).isActive = true }
        views.last?.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .vertical)
    }
    func fail(_ why: String) {
        let t = selectable(plain(why, size: 12.5, color: Theme.inkSoft))
        t.alignment = .center
        t.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let b = pushButton("Open in Its Own App") { [url] in NSWorkspace.shared.open(url) }
        let room = NSView()
        let s = vstack([t, b], spacing: 10, alignment: .centerX)
        s.translatesAutoresizingMaskIntoConstraints = false
        room.addSubview(s)
        NSLayoutConstraint.activate([s.centerXAnchor.constraint(equalTo: room.centerXAnchor), s.centerYAnchor.constraint(equalTo: room.centerYAnchor),
                                     s.widthAnchor.constraint(lessThanOrEqualTo: room.widthAnchor, constant: -30)])
        show([room])
    }

    // ponytail: looks at the date of the document on screen every 1.5 s; FSEvents if that ever shows up in a profile.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        timer?.invalidate()
        timer = window == nil ? nil : Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in self?.look() }
        if window != nil { look() }
    }
    private func look() {
        // Slides follow their file by themselves (DeckBridge).
        guard !url.path.lowercased().hasSuffix(".deck.json"), let was = seen, let d = Documents.modified(url), d != was else { return }
        seen = d
        if Creation.isBoard(url.path), let board = self as? WebDoc, board.loaded { board.boardReload() }
        else if dirty { theirs = true; banner.isHidden = false }
        else if LocalViewer.markdown.contains(url.pathExtension.lowercased()) { NoteBridge.shared.finish(url.path) }     // in place, and not over the agent's writing
        else { reload() }
    }
    /// Asked before writing over the file: true when someone else wrote it and the person has
    /// not been told. A tab that is not on screen does not look, so this looks itself. Once per
    /// change: saving again writes over it.
    func changedUnder() -> Bool {
        if let was = seen, let d = Documents.modified(url), d != was { seen = d; theirs = true }
        guard theirs else { return false }
        theirs = false
        banner.isHidden = false
        return true
    }
    var changedWhy: String { "“\(url.lastPathComponent)” changed on disk since it was opened, so it was not saved. Save again to write over it." }
    deinit { timer?.invalidate() }
}

/// Hands a page's messages on without keeping the view alive.
private final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var to: WKScriptMessageHandler?
    init(_ t: WKScriptMessageHandler) { to = t }
    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) { to?.userContentController(c, didReceive: m) }
}

/// Word, spreadsheets, slides and Markdown notes: a page of Mieru's own in a web view.
final class WebDoc: DocView, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    private var web: WKWebView?
    private var loads = 0
    /// The Word file or workbook as it was opened: every save starts from it, so what the page doesn't know stays as it was.
    private var word: Word.Opened?
    private var waiting: [(Bool) -> Void] = []
    private var scroll = 0.0
    private var renderer: DeckRenderer?
    /// The pictures the whiteboard's page already holds (creation.swift).
    var shown = Set<String>()
    private var isBoard: Bool { Creation.isBoard(url.path) }
    private var isWord: Bool { LocalViewer.word.contains(url.pathExtension.lowercased()) }
    private var isSheet: Bool { LocalViewer.sheets.contains(url.pathExtension.lowercased()) }
    private var isNote: Bool { LocalViewer.markdown.contains(url.pathExtension.lowercased()) }
    /// The sheet, cells and scrolling to go back to after a reload.
    private var place: String?

    override func reload() {
        loads += 1
        loaded = false
        shown = []
        let n = loads, file = url, live = isNote && NoteBridge.shared.writing(url.path)
        seen = Documents.modified(file) ?? .distantPast      // one that is not there yet is read when it is
        if web == nil { show([centered(makeLabel("Opening \(file.lastPathComponent)…", size: 12, color: Theme.inkSoft))]) }
        else if isSheet { ask("mieruPlace()") { [weak self] r in self?.place = r as? String } }
        else { ask("document.querySelector('#desk')?.scrollTop || 0") { [weak self] r in self?.scroll = (r as? NSNumber)?.doubleValue ?? 0 } }
        DispatchQueue.global(qos: .userInitiated).async { [weak self, isWord, isSheet] in
            var opened: Word.Opened?
            var r: Result<(URL, URL), Kit.Failure> = .failure(Kit.Failure(message: ""))
            if isWord, case .success(let o) = Word.open(file), let page = LocalViewer.write(o.html, for: file) { opened = o; r = .success((page, URL(fileURLWithPath: "/"))) }
            else if isSheet {
                r = Sheet.open(file).flatMap { o in
                    opened = o
                    return LocalViewer.write(o.html, for: file).map { .success(($0, URL(fileURLWithPath: "/"))) } ?? .failure(Kit.Failure(message: "There is no room to show \(file.lastPathComponent): the disk may be full."))
                }
            }
            else if live { r = .success((LocalViewer.livePage(for: file), URL(fileURLWithPath: "/"))) }
            else { r = LocalViewer.page(for: file) }
            DispatchQueue.main.async {
                guard let self = self, self.loads == n else { return }
                self.word = opened
                switch r {
                case .success(let (page, access)):
                    if self.web == nil { let w = self.makeWeb(); self.web = w; let card = RoundedClip(); pin(w, in: card); self.show([card]) }
                    self.web?.loadFileURL(page, allowingReadAccessTo: access)
                case .failure(let f): self.web = nil; self.fail(f.message)
                }
            }
        }
    }
    private func centered(_ v: NSView) -> NSView {
        let r = NSView()
        v.translatesAutoresizingMaskIntoConstraints = false
        r.addSubview(v)
        NSLayoutConstraint.activate([v.centerXAnchor.constraint(equalTo: r.centerXAnchor), v.centerYAnchor.constraint(equalTo: r.centerYAnchor), v.widthAnchor.constraint(lessThanOrEqualTo: r.widthAnchor)])
        return r
    }

    private func makeWeb() -> WKWebView {
        let c = WKWebViewConfiguration()
        c.userContentController.add(WeakHandler(self), name: "mieruDoc")
        c.userContentController.add(DeckBridge.shared, name: "mieruDeck")
        c.userContentController.add(NoteBridge.shared, name: "mieruNote")
        // Presenting and reading full screen (public from macOS 12.3 only).
        c.preferences.setValue(true, forKey: "fullScreenEnabled")
        let w = WKWebView(frame: .zero, configuration: c)
        w.navigationDelegate = self
        w.uiDelegate = self
        w.setValue(false, forKey: "drawsBackground")
        return w
    }

    override func save(_ done: @escaping (Bool) -> Void) {
        guard dirty, let w = web else { return done(true) }
        waiting.append(done)
        // A value comes back only when no save message will: without this a tab being closed,
        // or the app being quit, would wait for ever.
        w.evaluateJavaScript("mieruFlush()") { [weak self] r, e in
            guard let self = self, r is Bool || e != nil else { return }
            let ok = r as? Bool ?? false, l = self.waiting
            self.waiting = []
            if !ok, !l.isEmpty { showError("“\(self.url.lastPathComponent)” was not saved. If something is still being typed, finish or cancel it, then save again.", in: self.window) }
            l.forEach { $0(ok) }
        }
    }
    private func saved(_ ok: Bool, _ message: String) {
        seen = Documents.modified(url)
        web?.evaluateJavaScript("mieruSaved(\(ok), \(jsonString(message)))")
        let l = waiting
        waiting = []
        // Told once the page has said whether anything was typed meanwhile.
        if !l.isEmpty { DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { l.forEach { $0(ok) } } }
        if !ok, web?.window == nil || !l.isEmpty { showError(message, in: window) }
    }
    override func picture(_ done: @escaping (NSImage?) -> Void) {
        guard let w = web else { return done(nil) }
        w.takeSnapshot(with: nil) { i, _ in done(i) }
    }
    /// Slides save a moment after a change: that moment is now. The closure keeps the page until it has.
    override func closing() {
        guard Deck.isDeck(url.path) || Creation.isBoard(url.path), let w = web else { return }
        w.evaluateJavaScript("mieruFlush()") { _, _ in DispatchQueue.main.asyncAfter(deadline: .now() + 1) { _ = w } }
    }
    /// Slides, full screen: now, or once the page is there.
    func present() { if loaded { run("present()") } else { presents = true } }
    private var presents = false
    /// A comment's thread, beside its pin: now, or once the page is there.
    func openThread(_ id: String) { if loaded { run("Thread.open(\(jsonString(id)), true)") } else { opens = id } }
    private var opens: String?
    private(set) var loaded = false
    func run(_ js: String) { web?.evaluateJavaScript(js) }
    // For the document test (testkit.swift).
    func ask(_ js: String, _ done: @escaping (Any?) -> Void) { if let w = web { w.evaluateJavaScript(js) { r, _ in done(r) } } else { done(nil) } }
    func pages(_ done: @escaping (Data?) -> Void) {
        ask("JSON.stringify(dump(body()))") { [weak self] r in
            guard let self = self, let o = self.word, let b = (r as? String).flatMap({ parseJSON($0) }) else { return done(nil) }
            Word.pdf(b, o, file: self.url, keep: { self.renderer = $0 }, done)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loaded = true
        if presents { presents = false; present() }
        if let t = opens { opens = nil; openThread(t) }
        if let p = place { place = nil; run("mieruGo(\(Deck.script(json: p)))") }
        if scroll > 0 { run("typeof all === 'function' && all(); (d => d && (d.scrollTop = \(scroll)))(document.querySelector('#desk'))") }
    }
    /// A video or song stops when its tab is left.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil, LocalViewer.media.contains(url.pathExtension.lowercased()) { run("document.querySelectorAll('video,audio').forEach(m => m.pause())") }
    }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let u = action.request.url else { return decisionHandler(.cancel) }
        // Its own page; Quick Look's page for a Word file the editor can't open lies there too.
        if LocalViewer.isViewerPage(u) || u.scheme == "about" { return decisionHandler(.allow) }
        decisionHandler(.cancel)
        if action.navigationType == .linkActivated { follow(u) }
    }
    private func follow(_ u: URL) { if ["http", "https", "mailto"].contains(u.scheme?.lowercased() ?? "") { NSWorkspace.shared.open(u) } }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = parameters.allowsMultipleSelection
        p.message = "Choose a picture"
        let end: (NSApplication.ModalResponse) -> Void = { completionHandler($0 == .OK ? p.urls : nil) }
        if let w = window { p.beginSheetModal(for: w, completionHandler: end) } else { end(p.runModal()) }
    }

    // -- from the page -----------------------------------------------------------------------

    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let text = message.body as? String, let m = parseJSON(text) as? J, LocalViewer.file(message, m.str("path")) == url else { return }
        if isBoard { if let w = message.webView { board(m, w) } } else if isSheet { sheet(m, text) } else if isNote { note(m) } else { word(m) }
    }

    private func say(_ t: String) { run("mieruSay(\(jsonString(t)))") }

    private func note(_ m: J) {
        switch m.str("op") {
        case "dirty": dirty = m.bool("on")
        case "save":
            guard let t = m.str("text") else { return }
            guard !changedUnder() else { return saved(false, changedWhy) }
            do { try Documents.replace(url) { try Data(t.utf8).write(to: $0) }; saved(true, "") } catch { saved(false, "Not saved: \(error.localizedDescription)") }
        default: break
        }
    }

    private func sheet(_ m: J, _ text: String) {
        guard let o = word else { return }
        let file = url
        switch m.str("op") {
        case "dirty": dirty = m.bool("on")
        case "save":
            // Kinds that can only be read are saved as an Excel file beside them.
            let out = o.fresh ? Deck.free(file.deletingLastPathComponent(), file.deletingPathExtension().lastPathComponent, "xlsx") : file
            guard !o.fixed else { return saved(false, "This file is too long to change here.") }
            guard out != file || !changedUnder() else { return saved(false, changedWhy) }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let e = o.csv.map { $0.write(m["rows"] as? [[String]] ?? [], to: out) } ?? Sheet.write(text, o, to: out)
                DispatchQueue.main.async {
                    self?.saved(e == nil, e ?? "")
                    if e == nil, out != file { DocView.onOpen?(out) }
                }
            }
        case "comment":
            DocView.onComment?(DocComment(file: file, place: m.str("place") ?? "", quote: m.str("quote") ?? "", text: m.str("text") ?? "",
                                          context: "Change the workbook itself, keeping its formulas and formats; the user's tab reloads it."))
        case "export":
            let kind = m.str("kind") ?? ""
            let pages: (@escaping (Data?) -> Void) -> Void = { [weak self] done in Sheet.pdf(m, o, file: file, keep: { self?.renderer = $0 }, done) }
            if kind == "print" { printed(pages); return }
            let name = kind == "csv" ? (m.str("name").map { file.deletingPathExtension().lastPathComponent + " " + $0 }) : nil
            save(as: kind, name: name) { out, end in
                switch kind {
                case "xlsx": DispatchQueue.global(qos: .userInitiated).async { let e = Sheet.write(text, o, to: out); DispatchQueue.main.async { end(e) } }
                case "csv": end(Sheet.Csv().write(m["rows"] as? [[String]] ?? [], to: out))
                default: pages { end(WebDoc.put($0, out)) }
                }
            }
        default: break
        }
    }

    private func word(_ m: J) {
        switch m.str("op") {
        case "dirty": dirty = m.bool("on")
        case "save":
            guard let o = word, !o.fixed, let blocks = m["blocks"] else { return saved(false, "This document can't be saved here.") }
            guard !changedUnder() else { return saved(false, changedWhy) }
            let file = url
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let e = Word.write(blocks, o, to: file)
                DispatchQueue.main.async { self?.saved(e == nil, e ?? "") }
            }
        case "comment":
            let n = m.int("n") ?? 0, h = m.str("heading") ?? ""
            DocView.onComment?(DocComment(file: url, place: n > 0 ? "Paragraph \(n)" + (h.isEmpty ? "" : ", under “\(h)”") : "", quote: m.str("quote") ?? "", text: m.str("text") ?? "",
                                          context: "The paragraph number counts paragraphs that hold text, table cells included. Edit the file itself; the user's tab reloads it."))
        case "open": if let u = m.str("url").flatMap({ URL(string: $0) }) { follow(u) }
        case "asset":
            guard let o = word, let id = m.str("id"), let d = Data(base64Encoded: m.str("data") ?? "") else { return }
            // Word takes PNG, JPEG and GIF; anything else becomes a PNG.
            var ext = ((m.str("name") ?? "") as NSString).pathExtension.lowercased(), data = d
            if !["png", "jpg", "jpeg", "gif"].contains(ext) {
                guard let i = NSImage(data: d), let p = i.png(i.size) else { return say("That picture could not be read.") }
                data = p; ext = "png"
            }
            let u = o.dir.appendingPathComponent(UUID().uuidString + "." + ext)
            do { try data.write(to: u); run("mieruAsset(\(jsonString(id)), \(jsonString(u.path)))") } catch { say("The picture could not be kept: \(error.localizedDescription)") }
        case "adopt":
            guard let o = word else { return }
            let out = Deck.free(url.deletingLastPathComponent(), url.deletingPathExtension().lastPathComponent, "docx")
            do { try FileManager.default.copyItem(at: o.base, to: out); DocView.onOpen?(out) } catch { say("Not saved: \(error.localizedDescription)") }
        case "export": export(m)
        default: break
        }
    }

    private func export(_ m: J) {
        guard let o = word, let kind = m.str("kind") else { return }
        let pages: (@escaping (Data?) -> Void) -> Void = { [weak self, url] done in Word.pdf(m["blocks"] ?? [], o, file: url, keep: { self?.renderer = $0 }, done) }
        if kind == "print" { return printed(pages) }
        guard ["pdf", "docx", "html", "md", "txt"].contains(kind) else { return }
        save(as: kind) { [url] out, end in
            switch kind {
            case "pdf": pages { end(WebDoc.put($0, out)) }
            case "docx": end(Word.write(m["blocks"] ?? [], o, to: out))
            case "html": end(WebDoc.put(Data(Word.html(m, title: url.deletingPathExtension().lastPathComponent, in: o.dir).utf8), out))
            default: end(WebDoc.put(Data((m.str("text") ?? "").utf8), out))
            }
        }
    }

    private func printed(_ pages: (@escaping (Data?) -> Void) -> Void) {
        pages { [weak self] d in
            guard let doc = d.flatMap({ PDFDocument(data: $0) }) else { self?.say("The pages could not be drawn."); return }
            self?.say("")
            Documents.printPDF(doc, in: self?.window)
        }
    }
    private static func put(_ d: Data?, _ out: URL) -> String? {
        guard let d = d else { return "The pages could not be drawn." }
        do { try d.write(to: out, options: .atomic); return nil } catch { return "Not saved: \(error.localizedDescription)" }
    }
    /// Asks where to, then writes; `write` answers why it failed, or nil.
    private func save(as kind: String, name: String? = nil, _ write: @escaping (URL, @escaping (String?) -> Void) -> Void) {
        let p = NSSavePanel()
        p.nameFieldStringValue = (name ?? url.deletingPathExtension().lastPathComponent) + (kind == url.pathExtension.lowercased() ? " copy." : ".") + kind
        p.directoryURL = url.deletingLastPathComponent()
        let go: (NSApplication.ModalResponse) -> Void = { [weak self] r in
            guard r == .OK, let out = p.url else { self?.say(""); return }
            write(out) { e in self?.say(e ?? "Exported \(out.lastPathComponent).") }
        }
        if let w = window { p.beginSheetModal(for: w, completionHandler: go) } else { go(p.runModal()) }
    }
}

extension Documents {
    /// Comments as a review file: the kit places each in the source (slide, paragraph, cell).
    static func draft(_ file: URL, _ notes: [J], _ done: @escaping (URL?) -> Void) {
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-").prefix(19)
        let out = mieruDataDir() + "/annotations/\(file.deletingPathExtension().lastPathComponent) review \(stamp).md"
        DispatchQueue.global(qos: .userInitiated).async {
            var made: String?
            if case .success(let r) = Kit.run(["annotate", file.path], input: Data(jsonText(["out": out, "notes": notes] as J, pretty: false).utf8)) { made = (parseJSON(String(decoding: r, as: UTF8.self)) as? J)?.str("path") }
            // Without the kit, the same draft with pages only.
            if made == nil {
                var md = "# Review notes: \(file.lastPathComponent)\n\nFile: `\(file.path)`\n\nComments made on this file in the preview. Use them to revise it.\n"
                for (i, n) in notes.enumerated() {
                    let quote = (n.str("quote") ?? "").components(separatedBy: "\n").map { "> " + $0 }.joined(separator: "\n"), c = n.str("comment") ?? ""
                    md += "\n## \(i + 1). \(n.str("location").flatMap { $0.isEmpty ? nil : $0 } ?? "Page \(n.int("page") ?? 1)")\n\n\(quote)\n\n\(c.isEmpty ? "(No comment: revisit this part.)" : c)\n"
                }
                try? FileManager.default.createDirectory(atPath: (out as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                if (try? md.write(toFile: out, atomically: true, encoding: .utf8)) != nil { made = out }
            }
            DispatchQueue.main.async { done(made.map { URL(fileURLWithPath: $0) }) }
        }
    }
}

// ---------------------------------------------------------------------------
// Word
// ---------------------------------------------------------------------------

enum Word {
    /// A document as it was opened: its page, the untouched copy saves start from, and a folder for its pictures.
    /// For a sheet also how its CSV was written, or that it can only be saved as a new file.
    struct Opened { let html: String; let base: URL; let dir: URL; let fixed: Bool; var csv: Sheet.Csv?; var fresh = false }

    /// The kit's reading of a file. Older kinds are made into a .docx by textutil first.
    static func read(_ file: URL, media: URL?) -> Result<(json: String, base: URL), Kit.Failure> {
        let dir = media?.deletingLastPathComponent() ?? LocalViewer.pagesDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let base = dir.appendingPathComponent("base.docx")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if file.pathExtension.lowercased() == "docx" { try FileManager.default.copyItem(at: file, to: base) }
        } catch { return .failure(Kit.Failure(message: "\(file.lastPathComponent) could not be read: \(error.localizedDescription)")) }
        if !FileManager.default.fileExists(atPath: base.path) {
            _ = runSync("/usr/bin/textutil", ["-convert", "docx", "-output", base.path, file.path], onStart: { p in DispatchQueue.global().asyncAfter(deadline: .now() + 20) { if p.isRunning { p.terminate() } } })
        }
        return Kit.run(["docx-read", base.path, media?.path ?? "-"], timeout: 60).map { (String(decoding: $0, as: UTF8.self), base) }
    }

    static func open(_ file: URL) -> Result<Opened, Kit.Failure> {
        let dir = LocalViewer.pagesDir.appendingPathComponent(UUID().uuidString, isDirectory: true), fixed = file.pathExtension.lowercased() != "docx"
        return read(file, media: dir.appendingPathComponent("media")).flatMap { r in
            page(r.json, file, mode: "edit", fixed: fixed).map { Opened(html: $0, base: r.base, dir: dir, fixed: fixed) }
        }
    }

    private static func page(_ json: String, _ file: URL, mode: String, fixed: Bool) -> Result<String, Kit.Failure> {
        guard let p = ProcessInfo.processInfo.environment["MIERU_DOC"] ?? Bundle.main.path(forResource: "doc", ofType: "html", inDirectory: "doc"), let html = try? String(contentsOfFile: p, encoding: .utf8) else {
            return .failure(Kit.Failure(message: "This copy of Mieru does not include the document editor."))
        }
        let boot = "{\"path\":\(jsonString(file.path)),\"name\":\(jsonString(file.lastPathComponent)),\"mode\":\"\(mode)\",\"fixed\":\(fixed),\"doc\":\(json)}"
        return .success(html.replacingOccurrences(of: "/*BOOT*/null", with: Deck.script(json: boot)))
    }

    /// Writes the document with the page's blocks; nil when it worked, else why not.
    static func write(_ blocks: Any, _ o: Opened, to out: URL) -> String? {
        var failed: String?
        do {
            try Documents.replace(out) { tmp in
                if case .failure(let f) = Kit.run(["docx-write", o.base.path, tmp.path], input: Data(jsonText(["blocks": blocks] as J, pretty: false).utf8), timeout: 60) { failed = f.message; throw f }
            }
            return nil
        } catch { return failed ?? "Not saved: \(error.localizedDescription)" }
    }

    /// The document as pages: laid out by the same page that edits it.
    static func pdf(_ blocks: Any, _ o: Opened, file: URL, keep: @escaping (DeckRenderer?) -> Void, _ done: @escaping (Data?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let now = o.dir.appendingPathComponent(UUID().uuidString + ".docx")
            var page: URL?, size = NSSize(width: 612, height: 792)
            if write(blocks, o, to: now) == nil, case .success(let d) = Kit.run(["docx-read", now.path, o.dir.appendingPathComponent("print").path], timeout: 60) {
                let json = String(decoding: d, as: UTF8.self)
                if let p = (parseJSON(json) as? J)?.obj("page") { size = NSSize(width: p.num("w") ?? 612, height: p.num("h") ?? 792) }
                page = (try? Word.page(json, file, mode: "print", fixed: true).get()).flatMap { LocalViewer.write($0, for: file) }
            }
            DispatchQueue.main.async {
                guard let p = page else { return done(nil) }
                let r = DeckRenderer(page: p, size: size)
                keep(r)
                r.count { n in r.pdf(Array(0..<n)) { keep(nil); done($0) } }
            }
        }
    }

    /// A web page that stands on its own: pictures inside it.
    static func html(_ m: J, title: String, in dir: URL) -> String {
        var body = m.str("html") ?? ""
        let re = try! NSRegularExpression(pattern: "src=\"file://([^\"]+)\"")
        for x in re.matches(in: body, range: NSRange(location: 0, length: (body as NSString).length)).reversed() {
            let p = ((body as NSString).substring(with: x.range(at: 1))).removingPercentEncoding ?? "", ext = (p as NSString).pathExtension.lowercased()
            guard p.hasPrefix(dir.path), let d = try? Data(contentsOf: URL(fileURLWithPath: p)) else { continue }
            body = (body as NSString).replacingCharacters(in: x.range, with: "src=\"data:image/\(["jpg": "jpeg", "svg": "svg+xml"][ext] ?? ext);base64,\(d.base64EncodedString())\"")
        }
        return "<!doctype html><html><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width\"><title>\(htmlEscape(title))</title><style>:root{--fallback:Arial,sans-serif}body{margin:40px auto;padding:0 20px;max-width:\(Int(m.num("width") ?? 612))pt}.txt p{margin:0;white-space:pre-wrap;min-height:1em}.txt p[data-label]::before{content:attr(data-label);display:inline-block;text-indent:0;min-width:var(--hang,18pt)}.txt table{border-collapse:collapse;max-width:100%}.txt td{vertical-align:top;padding:0 5pt}.txt td.vm{display:none}.txt img{max-width:100%}.brk{display:none}\(m.str("css") ?? "")</style></head><body class=\"txt\">\(body)</body></html>"
    }

    /// The document as lines of text, headings marked, for the agent.
    static func lines(_ blocks: [J]) -> [String] {
        blocks.flatMap { b -> [String] in
            switch b.str("t") {
            case "tbl": return b.objs("rows").map { "| " + $0.objs("cells").map { lines($0.objs("blocks")).joined(separator: " ") }.joined(separator: " | ") + " |" }
            case "raw": return lines(b.objs("blocks"))
            default:
                let t = b.objs("runs").map { $0.str("t") ?? $0.str("text") ?? $0.str("box") ?? ($0.str("img") != nil || $0.str("what") != nil ? "(picture)" : "") }.joined()
                let s = b.str("s") ?? "", level = s.lowercased().hasPrefix("heading") ? Int(s.suffix(1)) ?? 0 : s == "Title" ? 1 : 0
                return t.isEmpty ? [] : [(level > 0 ? String(repeating: "#", count: level) + " " : b["num"] != nil ? "- " : "") + t]
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Spreadsheets
// ---------------------------------------------------------------------------

enum Sheet {
    /// How a CSV file was written: it is saved the same way.
    struct Csv {
        var sep: Character = ",", eol = "\n", bom = false, encoding = String.Encoding.utf8
        /// With semicolons between fields, the comma is the decimal sign.
        var comma: Bool { sep == ";" }

        func write(_ rows: [[String]], to out: URL) -> String? {
            let s = String(sep)
            let body = rows.map { $0.map { f in f.contains(sep) || f.contains("\"") || f.contains(where: { $0.isNewline }) ? "\"" + f.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : f }.joined(separator: s) + eol }.joined()
            do {
                try Documents.replace(out) { try ((bom ? "\u{FEFF}" : "") + body).write(to: $0, atomically: false, encoding: body.canBeConverted(to: encoding) ? encoding : .utf8) }
                return nil
            } catch { return "Not saved: \(error.localizedDescription)" }
        }

        static func read(_ file: URL) -> (rows: [[String]], how: Csv)? {
            guard let d = try? Data(contentsOf: file) else { return nil }
            var how = Csv()
            let utf16 = d.starts(with: [0xFF, 0xFE]) || d.starts(with: [0xFE, 0xFF])
            if utf16 { how.encoding = .utf16 } else if String(data: d, encoding: .utf8) == nil { how.encoding = .windowsCP1252 }
            guard var t = String(data: d, encoding: how.encoding) ?? String(data: d, encoding: .isoLatin1) else { return nil }
            if t.hasPrefix("\u{FEFF}") { t.removeFirst(); how.bom = !utf16 }
            var head = "", quoted = false
            for c in t { if c == "\"" { quoted.toggle() } else if !quoted { if c.isNewline { if c == "\r\n" { how.eol = "\r\n" }; break }; head.append(c) } }
            let n = { (c: Character) in head.filter { $0 == c }.count }
            how.sep = file.pathExtension.lowercased() == "tsv" ? "\t" : [",", ";", "\t"].max { n($0) < n($1) } ?? ","
            if n(how.sep) == 0, file.pathExtension.lowercased() != "tsv" { how.sep = "," }
            return (KitLite.delimited(t, sep: how.sep), how)
        }
    }

    private static func isText(_ f: URL) -> Bool { ["csv", "tsv"].contains(f.pathExtension.lowercased()) }
    /// Longer files are shown, not changed.
    static let most = 50_000

    static func open(_ file: URL) -> Result<Word.Opened, Kit.Failure> {
        let dir = LocalViewer.pagesDir.appendingPathComponent(UUID().uuidString, isDirectory: true), ext = file.pathExtension.lowercased()
        if isText(file) {
            guard let (rows, how) = Csv.read(file) else { return .failure(Kit.Failure(message: "\(file.lastPathComponent) could not be read.")) }
            let cut = rows.count > most
            let json = jsonText(["rows": Array(rows.prefix(most)), "comma": how.comma, "cut": cut] as J, pretty: false)
            return page(file, "\"mode\":\"edit\",\"fixed\":\(cut),\"csv\":\(json)").map { Word.Opened(html: $0, base: file, dir: dir, fixed: cut, csv: how) }
        }
        // Saves start from the file as it is now, whatever happens to it later.
        let base = dir.appendingPathComponent("base." + ext), fresh = !["xlsx", "xlsm"].contains(ext)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: file, to: base)
        } catch { return .failure(Kit.Failure(message: "\(file.lastPathComponent) could not be read: \(error.localizedDescription)")) }
        return Kit.run(["sheet-read", base.path, dir.appendingPathComponent("media").path], timeout: 60).flatMap { d in
            let json = String(decoding: d, as: UTF8.self), cut = json.contains("\"truncated\":true")
            return page(file, "\"mode\":\"edit\",\"fixed\":\(cut),\"loose\":\(fresh),\"book\":\(json)").map { Word.Opened(html: $0, base: base, dir: dir, fixed: cut, fresh: fresh) }
        }
    }

    private static func page(_ file: URL, _ boot: String) -> Result<String, Kit.Failure> {
        guard let p = ProcessInfo.processInfo.environment["MIERU_SHEET"] ?? Bundle.main.path(forResource: "sheet", ofType: "html", inDirectory: "sheet"), let html = try? String(contentsOfFile: p, encoding: .utf8),
              let calc = try? String(contentsOfFile: (p as NSString).deletingLastPathComponent + "/calc.js", encoding: .utf8) else {
            return .failure(Kit.Failure(message: "This copy of Mieru does not include the spreadsheet editor."))
        }
        let l = Locale.current, mdy = DateFormatter.dateFormat(fromTemplate: "dM", options: 0, locale: l)?.hasPrefix("M") == true
        let all = "{\"path\":\(jsonString(file.path)),\"name\":\(jsonString(file.lastPathComponent)),\"dec\":\(jsonString(l.decimalSeparator ?? ".")),\"mdy\":\(mdy),\(boot)}"
        // The data goes in last: nothing in it is taken for a placeholder.
        return .success(html.replacingOccurrences(of: "/*CALC*/", with: calc).replacingOccurrences(of: "/*BOOT*/null", with: Deck.script(json: all)))
    }

    /// Writes the page's message ("book" in it) over a copy of the file it was read from; nil when it worked, else why not.
    static func write(_ message: String, _ o: Word.Opened, to out: URL) -> String? {
        var failed: String?
        do {
            try Documents.replace(out) { tmp in
                if case .failure(let f) = Kit.run(["sheet-write", o.fresh || o.csv != nil ? "-" : o.base.path, tmp.path], input: Data(message.utf8), timeout: 60) { failed = f.message; throw f }
            }
            return nil
        } catch { return failed ?? "Not saved: \(error.localizedDescription)" }
    }

    /// The workbook on paper, drawn by the page that edits it.
    static func pdf(_ m: J, _ o: Word.Opened, file: URL, keep: @escaping (DeckRenderer?) -> Void, _ done: @escaping (Data?) -> Void) {
        let w = m.num("w") ?? 595, h = m.num("h") ?? 842
        guard let state = m["state"], let html = try? page(file, "\"mode\":\"print\",\"w\":\(w),\"h\":\(h),\"state\":\(jsonText(state, pretty: false))").get(), let p = LocalViewer.write(html, for: file) else { return done(nil) }
        let r = DeckRenderer(page: p, size: NSSize(width: w, height: h))
        keep(r)
        r.count { n in r.pdf(Array(0..<n)) { keep(nil); done($0) } }
    }

    /// Every sheet's values as they are, dates as text: for the agent and for charts on slides.
    static func values(_ file: URL) -> Result<[(name: String, rows: [[Any]])], Kit.Failure> {
        if isText(file) {
            guard let (rows, how) = Csv.read(file) else { return .failure(Kit.Failure(message: "\(file.lastPathComponent) could not be read.")) }
            return .success([(file.deletingPathExtension().lastPathComponent, rows.map { $0.map { f in
                let n = KitLite.numberOrText(how.comma ? f.replacingOccurrences(of: ",", with: ".") : f)
                return n is String ? f : n
            } })])
        }
        return Kit.run(["sheet-read", file.path], timeout: 60).map { d in
            let b = (try? JSONSerialization.jsonObject(with: d)) as? J ?? [:]
            let kinds = b.objs("looks").map { dateKind($0.str("nf") ?? "") }, from = b.bool("d1904") ? 24107.0 : 25569.0
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC")
            return b.objs("sheets").map { s in
                let looks = s["s"] as? [[Any]] ?? []
                return (s.str("name") ?? "", (s["rows"] as? [[Any]] ?? []).enumerated().map { r, row in
                    row.enumerated().map { c, v in
                        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), looks.indices.contains(r), looks[r].indices.contains(c), let l = looks[r][c] as? Int, kinds.indices.contains(l), let k = kinds[l] else { return v }
                        f.dateFormat = k
                        return f.string(from: Date(timeIntervalSince1970: ((n.doubleValue - from) * 86400).rounded()))
                    }
                })
            }
        }
    }
    /// For a number format that shows a date or a time, how to write it.
    static func dateKind(_ nf: String) -> String? {
        let t = nf.lowercased().replacingOccurrences(of: #""[^"]*"|\\.|\[[^\]]*\]"#, with: "", options: .regularExpression)
        let day = t.contains("y") || t.contains("d"), time = t.contains("h") || t.contains("s")
        return t.contains("general") ? nil : day && time ? "yyyy-MM-dd HH:mm" : day || (t.contains("m") && !time) ? "yyyy-MM-dd" : time ? "HH:mm:ss" : nil
    }
}
