// Mieru Creation: whiteboards (*.board.json) and slide decks worked on by the person and the agent
// alike, beside documents and spreadsheets. mieru-kit (kit/src/creation.rs) changes boards and
// decks and keeps their earlier versions; the whiteboard's page is assets/board/board.html.

import AppKit
import WebKit

enum Creation {
    static func isBoard(_ path: String) -> Bool { path.lowercased().hasSuffix(".board.json") }
    /// What creation_read and creation_edit work on.
    static func editable(_ path: String) -> Bool { isBoard(path) || path.lowercased().hasSuffix(".deck.json") }
    static func name(_ file: URL) -> String { String(file.lastPathComponent.dropLast(".board.json".count)) }
    static var history: String { mieruDataDir() + "/versions" }
    /// One write at a time: the editor's and the agent's follow one another.
    static let queue = DispatchQueue(label: "mieru.creation", qos: .userInitiated)

    static func run(_ command: String, _ file: URL, _ rest: [String] = [], input: String? = nil) -> Result<String, Kit.Failure> {
        Kit.run(["creation-" + command, file.path] + rest, input: input.map { Data($0.utf8) }).map { String(decoding: $0, as: UTF8.self) }
    }
    static func read(_ file: URL) -> J? { (try? Data(contentsOf: file)).flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? J } }

    static let pictureTypes = ["png", "jpg", "jpeg", "gif", "webp", "svg", "heic"]
    private static func dataURL(_ d: Data, _ ext: String) -> String { "data:image/\(["jpg": "jpeg", "svg": "svg+xml"][ext] ?? ext);base64," + d.base64EncodedString() }

    /// The pictures a board shows, inline: its page reads no file, and a board can name only
    /// pictures that lie in its own folder.
    static func pictures(_ doc: J, beside file: URL, except: Set<String> = []) -> J {
        let folder = file.deletingLastPathComponent(), inside = folder.resolvingSymlinksInPath().path + "/"
        var out: J = [:], total = 0
        for e in doc.objs("elements") where e.str("type") == "image" {
            guard let src = e.str("src"), !src.hasPrefix("data:"), !src.hasPrefix("/"), out[src] == nil, !except.contains(src) else { continue }
            let u = folder.appendingPathComponent(src).resolvingSymlinksInPath(), ext = u.pathExtension.lowercased()
            guard u.path.hasPrefix(inside), pictureTypes.contains(ext), let d = try? Data(contentsOf: u), total + d.count < 40_000_000 else { continue }
            total += d.count
            out[src] = dataURL(d, ext)
        }
        return out
    }

    static func page(for file: URL) -> Result<String, Kit.Failure> {
        guard let p = ProcessInfo.processInfo.environment["MIERU_BOARD"] ?? Bundle.main.path(forResource: "board", ofType: "html", inDirectory: "board"),
              let html = try? String(contentsOfFile: p, encoding: .utf8) else { return .failure(Kit.Failure(message: "This copy of Mieru does not include the whiteboard.")) }
        guard let doc = read(file), doc["elements"] is [Any] else { return .failure(Kit.Failure(message: "\(file.lastPathComponent) isn't a Mieru whiteboard: it has no list of elements.")) }
        let boot: J = ["path": file.path, "doc": doc, "pictures": pictures(doc, beside: file), "me": String(NSFullUserName().prefix(1)).uppercased()]
        return .success(html.replacingOccurrences(of: "/*BOOT*/null", with: Deck.script(boot)))
    }

    /// A new, empty one in `folder`, under a name that is free. kind: board, slides, document or sheet.
    static func new(_ kind: String, in folder: URL) -> Result<URL, Kit.Failure> {
        switch kind {
        case "board", "slides":
            let out = Deck.free(folder, kind == "board" ? "Untitled board" : "Untitled slides", kind == "board" ? "board.json" : "deck.json")
            return run("new", out).map { _ in out }
        case "sheet":
            let out = Deck.free(folder, "Untitled spreadsheet", "xlsx")
            return Kit.run(["sheet-write", "-", out.path], input: Data(#"{"sheets":[{"name":"Sheet1","cells":[]}]}"#.utf8)).map { _ in out }
        default:
            let out = Deck.free(folder, "Untitled document", "docx"), seed = LocalViewer.pagesDir.appendingPathComponent(UUID().uuidString + ".rtf")
            defer { try? FileManager.default.removeItem(at: seed) }
            do {
                try #"{\rtf1\ansi }"#.write(to: seed, atomically: true, encoding: .utf8)
                switch Word.open(seed) {
                case .success(let o): try FileManager.default.copyItem(at: o.base, to: out)
                case .failure(let f): return .failure(f)
                }
            } catch { return .failure(Kit.Failure(message: "The document could not be made: \(error.localizedDescription)")) }
            return .success(out)
        }
    }

    /// The earlier versions of a board or deck, at the button that asked. `restored(nil)`: one is back.
    static func versions(_ file: URL, in web: WKWebView, at point: NSPoint, _ restored: @escaping (String?) -> Void) {
        let list: [J]
        switch run("history", file, [history]) {
        case .success(let t): list = (parseJSON(t) as? [Any])?.compactMap { $0 as? J } ?? []
        case .failure(let f): return restored(f.message)
        }
        let when = DateFormatter()
        when.dateStyle = .medium
        when.timeStyle = .medium
        when.doesRelativeDateFormatting = true
        let menu = NSMenu(), slides = !isBoard(file.path)
        if list.isEmpty { menu.addItem(withTitle: "No earlier versions yet", action: nil, keyEquivalent: "") }
        for v in list {
            let n = v.int("count") ?? 0, title = when.string(from: Date(timeIntervalSince1970: (v.num("at") ?? 0) / 1000)) + " — \(n) \(slides ? "slide" : "item")\(n == 1 ? "" : "s")"
            menu.addItem(ClosureMenuItem(title) {
                let id = v.str("id") ?? ""
                queue.async {
                    let r = run("restore", file, [history, id])
                    DispatchQueue.main.async { if case .failure(let f) = r { restored(f.message) } else { restored(nil) } }
                }
            })
        }
        menu.popUp(positioning: nil, at: point, in: web)
    }
}

// The whiteboard's side of the document tab.
extension WebDoc {
    /// Shows what the file holds now, without loading the page again: zoom, page and selection stay.
    func boardReload() {
        let file = url
        seen = Documents.modified(file)
        // A file caught half written is left: its next change is seen.
        guard let doc = Creation.read(file), doc["elements"] is [Any] else { return }
        let pictures = Creation.pictures(doc, beside: file, except: shown)
        shown.formUnion(pictures.keys)
        run("mieruLoad(\(Deck.script(doc)), \(Deck.script(pictures)))")
    }

    func board(_ m: J, _ web: WKWebView) {
        let file = url, title = Creation.name(file)
        func say(_ t: String) { run("mieruSay(\(jsonString(t)))") }
        func comment(_ place: String, _ text: String, _ context: String) {
            DocView.onComment?(DocComment(file: file, title: title, place: place, quote: m.str("quote") ?? "", text: text, context: context))
        }
        switch m.str("op") {
        case "edit":
            guard let ops = m["ops"] else { return }
            let text = jsonText(ops)
            Creation.queue.async { [weak self] in
                let r = Creation.run("edit", file, [Creation.history, "editor"], input: text)
                DispatchQueue.main.async {
                    if case .failure(let f) = r { say(f.message) }
                    self?.boardReload()
                }
            }
        case "comment":
            comment(m.str("page") ?? "Whiteboard", m.str("text") ?? "", "This is comment id `\(m.str("id") ?? "")` in the whiteboard's `comments`"
                + (m.str("on").map { ", pinned to element `\($0)`" } ?? "") + ". Change the board with mcp__mieru__creation_edit and add the op {\"comment\":\"\(m.str("id") ?? "")\",\"done\":true,\"reply\":\"…\"}. Don't mention ids to the user.")
        case "ask":
            let ids = (m["ids"] as? [Any])?.compactMap { $0 as? String } ?? []
            comment(m.str("page") ?? "Whiteboard", m.str("text") ?? "", "About this Mieru whiteboard" + (ids.isEmpty ? "" : "; the selected element ids are \(ids.prefix(60).joined(separator: ", "))")
                + ". Read it with mcp__mieru__creation_read (with ids for those in full) and change it with mcp__mieru__creation_edit.")
        case "turn":
            let slides = m.str("into") == "slides"
            comment("Whiteboard", slides ? "Turn this whiteboard into a slide deck." : "Write a document from this whiteboard.",
                    "Read it with mcp__mieru__creation_read, then write a " + (slides ? ".deck.json beside it (mcp__mieru__creation_guide says how)." : ".docx beside it."))
        case "asset":
            let clean = ((m.str("name") ?? "picture.png") as NSString).lastPathComponent as NSString
            let ext = clean.pathExtension.isEmpty ? "png" : clean.pathExtension.lowercased()
            guard let id = m.str("id"), let d = Data(base64Encoded: m.str("data") ?? ""), d.count < 20_000_000, Creation.pictureTypes.contains(ext) else { return say("That picture is too large, or of a kind the board does not take.") }
            // A colon in a name would read as a link to the core.
            let folder = title.replacingOccurrences(of: ":", with: "-") + "-media", dir = file.deletingLastPathComponent().appendingPathComponent(folder, isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let u = Deck.free(dir, clean.deletingPathExtension.replacingOccurrences(of: ":", with: "-"), ext)
                try d.write(to: u)
                let src = folder + "/" + u.lastPathComponent
                shown.insert(src)
                run("mieruAsset(\(jsonString(id)), \(jsonString(src)), \(jsonString("data:image/\(["jpg": "jpeg", "svg": "svg+xml"][ext] ?? ext);base64," + d.base64EncodedString())))")
            } catch { say("The picture could not be saved: \(error.localizedDescription)") }
        case "history":
            Creation.versions(file, in: web, at: NSPoint(x: m.num("x") ?? 0, y: (m.num("y") ?? 0) + 4)) { [weak self] failed in
                if let f = failed { say(f) } else { self?.boardReload() }
            }
        case "export":
            let kind = m.str("kind") == "svg" ? "svg" : "png"
            guard let d = Data(base64Encoded: m.str("data") ?? "") else { return say("The picture could not be drawn.") }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = title + "." + kind
            panel.directoryURL = file.deletingLastPathComponent()
            let go: (NSApplication.ModalResponse) -> Void = { r in
                guard r == .OK, let out = panel.url else { return }
                do { try d.write(to: out, options: .atomic); say("Exported \(out.lastPathComponent).") } catch { say("Not saved: \(error.localizedDescription)") }
            }
            if let w = window { panel.beginSheetModal(for: w, completionHandler: go) } else { go(panel.runModal()) }
        case "reveal": NSWorkspace.shared.activateFileViewerSelecting([file])
        case "copy":
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(file.path, forType: .string)
            say("Path copied.")
        default: break
        }
    }
}
