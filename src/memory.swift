// The Memory tab: what the agent remembers about the session's folder (MEMORY.md and its notes).

import AppKit

final class MemoryPanel: NSView {
    /// The session's workspace folder.
    var root: (() -> String?)?
    var onOpen: ((String) -> Void)?
    private let stack = vstack([], spacing: 10)

    /// Where Ante keeps the memory of `dir`: projects/<the path, with - for anything but letters
    /// and digits>/memory. A folder inside a git repository may share the repository's.
    static func folder(for dir: String) -> String? {
        let projects = AnteEngine.home() + "/projects", names = (try? FileManager.default.contentsOfDirectory(atPath: projects)) ?? []
        return places(dir).lazy.compactMap { p in names.first { dashed($0) == p } }.map { projects + "/" + $0 + "/memory" }.first(where: exists)
    }
    /// Whether `path` is a note in the memory of `dir`: the agent's to write without asking.
    /// Only there: the rest of Ante's home holds its settings, and other folders their own memory.
    static func holds(_ path: String, for dir: String) -> Bool {
        let base = Sandbox.canonical(AnteEngine.home() + "/projects") + "/", p = Sandbox.canonical(path)
        guard p.hasPrefix(base), p.hasSuffix(".md") else { return false }
        let parts = p.dropFirst(base.count).components(separatedBy: "/")
        return parts.count > 2 && parts[1] == "memory" && !parts.contains("..") && places(dir).contains(dashed(parts[0]))
    }
    private static func dashed(_ s: String) -> String { String(s.unicodeScalars.map { $0.isASCII && CharacterSet.alphanumerics.contains($0) ? Character($0) : "-" }) }
    /// `dir` and the repository it is in, as Ante names their folders.
    private static func places(_ dir: String) -> [String] {
        // Not standardizedFileURL, which turns /private/tmp into /tmp: Ante does not.
        var d = dir, places = [dir]
        while d.count > 1, d != NSHomeDirectory() {
            if exists(d + "/.git") { places.append(d); break }
            d = (d as NSString).deletingLastPathComponent
        }
        return places.map(dashed)
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        let refresh = ActionButton("", symbol: "arrow.clockwise", size: 12) { [weak self] in self?.reload() }
        refresh.toolTip = "Refresh"
        let top = hstack([makeLabel("Memory", size: 13, weight: .semibold), NSView(), refresh], spacing: 6)
        let scroll = NSScrollView(), doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)
        scroll.documentView = doc
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(top)
        addSubview(scroll)
        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: topAnchor),
            top.heightAnchor.constraint(equalToConstant: 26),
            top.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            top.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            scroll.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.topAnchor.constraint(equalTo: doc.topAnchor),
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor, constant: -14),
            stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor, constant: -12),
        ])
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    func reload() {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        func note(_ s: String) { addFull(selectable(plain(s, size: 12.5, color: Theme.inkSoft)), to: stack) }
        guard let dir = root?() else { return note("Memory appears once the session has a folder.") }
        guard let folder = MemoryPanel.folder(for: dir) else {
            return note("Nothing remembered about this folder yet. With auto memory on, the agent keeps notes here for later sessions.")
        }
        let notes = ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).filter { $0.hasSuffix(".md") && $0 != "MEMORY.md" }.sorted()
        // Its links name the notes, which are listed below.
        let index = ((try? String(contentsOfFile: folder + "/MEMORY.md", encoding: .utf8)) ?? "")
            .replacingOccurrences(of: "\\[([^\\]]+)\\]\\([^)]+\\.md\\)", with: "**$1**", options: .regularExpression)
        if index.isEmpty && notes.isEmpty { note("The memory of this folder is empty.") }
        for b in Markdown.blocks(index) {
            switch b {
            case .text(let t): addFull(selectableText(t), to: stack)
            case .code(let c, let lang): addFull(CodeBlockView(c, language: lang, size: 11), to: stack)
            case .table(let rows): addFull(TableBlockView(rows) { selectable($0) }, to: stack)
            }
        }
        for n in notes {
            let b = ActionButton(n, symbol: "doc.text", size: 11.5, tint: Theme.ink) { [weak self] in self?.onOpen?(folder + "/" + n) }
            b.lineBreakMode = .byTruncatingMiddle
            b.alignment = .left
            addFull(b, to: stack)
        }
        stack.addArrangedSubview(ActionButton("Show in Finder", symbol: "folder", size: 11.5) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: folder + "/MEMORY.md")]) })
    }
}
