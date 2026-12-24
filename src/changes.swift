// The Changes tab: what is not committed yet in the session's folder. It only reads.

import AppKit

/// git, run so that a repository cannot make it run anything else. A .git/config can name
/// programs (fsmonitor, filters, external diffs) and the agent can write that file, so git
/// runs under a sandbox that denies writing, the network and starting any other program.
enum Git {
    /// The real binary: /usr/bin/git only offers to install the developer tools when they are missing.
    static let path: String? = {
        let select = Process(), pipe = Pipe()
        select.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        select.arguments = ["-p"]
        select.standardOutput = pipe
        select.standardError = FileHandle.nullDevice
        var tried = ["/opt/homebrew/bin/git", "/usr/local/bin/git"]
        if (try? select.run()) != nil {
            let dir = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            select.waitUntilExit()
            if select.terminationStatus == 0 { tried.insert(dir.trimmingCharacters(in: .newlines) + "/usr/bin/git", at: 0) }
        }
        return tried.first { FileManager.default.isExecutableFile(atPath: $0) }
            .map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
    }()

    static func run(_ args: [String], in dir: String) -> (ok: Bool, out: Data) {
        guard let git = path else { return (false, Data()) }
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        p.arguments = ["-p", #"(version 1)(allow default)(deny network*)(deny file-write*)(allow file-write* (literal "/dev/null"))"#
                             + #"(deny process-exec*)(allow process-exec* (literal (param "GIT")))"#,
                       "-D", "GIT=" + git, git, "--no-optional-locks", "-c", "core.fsmonitor=false",
                       // ponytail: LFS files compare as they are on disk; its filter may not run here.
                       "-c", "filter.lfs.required=false", "-c", "filter.lfs.clean=", "-c", "filter.lfs.process="] + args
        p.currentDirectoryURL = URL(fileURLWithPath: dir)
        var env = ProcessInfo.processInfo.environment
        env["GIT_LITERAL_PATHSPECS"] = "1"
        p.environment = env
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return (false, Data()) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 15) { if p.isRunning { p.terminate() } }
        let out = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus == 0, out)
    }

    struct Change { let path: String; let code: String; var added: Int?; var removed: Int? }
    enum State { case noFolder, noGit, notRepository, failed, changes(root: String, base: String, [Change]) }

    static func state(of dir: String) -> State {
        guard path != nil else { return .noGit }
        let top = run(["rev-parse", "--show-toplevel"], in: dir)
        guard top.ok, let root = String(data: top.out, encoding: .utf8)?.trimmingCharacters(in: .newlines) else { return .notRepository }
        // Before the first commit everything is compared with the empty tree.
        let base = run(["rev-parse", "--verify", "-q", "HEAD"], in: dir).ok ? "HEAD" : "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
        // "." keeps both to this folder, also when the repository is a parent of it.
        let status = run(["status", "--porcelain=v1", "-z", "--no-renames", "--untracked-files=all", "--", "."], in: dir)
        guard status.ok else { return .failed }
        var counts: [String: (Int?, Int?)] = [:]
        for entry in fields(run(["diff", "--numstat", "-z", "--no-renames", "--no-ext-diff", "--no-textconv", base, "--", "."], in: dir).out) {
            let f = entry.split(separator: "\t", maxSplits: 2).map(String.init)
            if f.count == 3 { counts[f[2]] = (Int(f[0]), Int(f[1])) }
        }
        let list: [Change] = fields(status.out).compactMap { entry in
            guard entry.count > 3 else { return nil }
            let file = String(entry.dropFirst(3)), x = entry.prefix(1), y = entry.dropFirst().prefix(1)
            let code = x == "?" ? "U" : String(y == " " ? x : y)
            return Change(path: file, code: code, added: counts[file]?.0, removed: counts[file]?.1)
        }
        return .changes(root: root, base: base, list)
    }

    private static func fields(_ d: Data) -> [String] {
        d.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
    }

    static let longest = 200_000

    static func diff(_ c: Change, root: String, base: String) -> String {
        let text: String
        if c.code == "U" {
            // A new file git does not know yet: all of it is the change.
            let file = root + "/" + c.path
            if let to = try? FileManager.default.destinationOfSymbolicLink(atPath: file) { return "Link to " + to }
            guard let h = FileHandle(forReadingAtPath: file) else { return "This file cannot be read." }
            defer { h.closeFile() }
            let data = h.readData(ofLength: longest)
            if data.contains(0) { return "Binary file." }
            var lines = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
            if lines.last?.isEmpty == true { lines.removeLast() }
            text = lines.map { "+" + $0 }.joined(separator: "\n")
        } else {
            let r = run(["diff", "--no-color", "--no-ext-diff", "--no-textconv", "--no-renames", base, "--", c.path], in: root)
            guard r.ok else { return "git could not show this file." }
            text = String(decoding: r.out.prefix(longest + 1), as: UTF8.self)
        }
        return text.utf8.count < longest ? text : String(text.prefix(longest)) + "\n… The rest is not shown."
    }
}

final class ChangesPanel: NSView, NSTableViewDataSource, NSTableViewDelegate {
    /// The session's workspace folder.
    var root: (() -> String?)?
    private let title = makeLabel("Changes", size: 13, weight: .semibold)
    private let note = makeLabel("", size: 12, color: Theme.inkSoft)
    private let table = NSTableView()
    private let list = NSScrollView()
    private let output: NSTextView
    private let outputScroll: NSScrollView
    private var rows: [Git.Change] = []
    private var repository = (root: "", base: "")
    /// Only the newest answer is shown.
    private var asked = 0, shownDiff = 0
    private var listHeight: NSLayoutConstraint!
    private static let most = 500

    override init(frame: NSRect) {
        (outputScroll, output) = textArea(NSAttributedString())
        super.init(frame: frame)
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("c"))
        table.addTableColumn(col)
        table.headerView = nil
        table.backgroundColor = .clear
        table.dataSource = self
        table.delegate = self
        table.rowHeight = 24
        table.setAccessibilityLabel("Changed files")
        list.documentView = table
        list.drawsBackground = false
        list.hasVerticalScroller = true
        list.autohidesScrollers = true
        let refresh = ActionButton("", symbol: "arrow.clockwise", size: 12) { [weak self] in self?.reload() }
        refresh.toolTip = "Refresh"
        let top = hstack([title, NSView(), refresh], spacing: 6)
        note.alignment = .center
        note.lineBreakMode = .byWordWrapping
        note.cell?.wraps = true
        note.maximumNumberOfLines = 4
        note.preferredMaxLayoutWidth = 240
        for v in [top, list, outputScroll, note] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        // As tall as its rows, and never more than a third of the panel.
        listHeight = list.heightAnchor.constraint(equalToConstant: 0)
        listHeight.priority = .defaultHigh
        NSLayoutConstraint.activate([
            listHeight,
            top.topAnchor.constraint(equalTo: topAnchor),
            top.heightAnchor.constraint(equalToConstant: 26),
            top.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            top.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            list.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 6),
            list.leadingAnchor.constraint(equalTo: leadingAnchor),
            list.trailingAnchor.constraint(equalTo: trailingAnchor),
            list.heightAnchor.constraint(lessThanOrEqualTo: heightAnchor, multiplier: 0.35),
            outputScroll.topAnchor.constraint(equalTo: list.bottomAnchor, constant: 6),
            outputScroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            outputScroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            outputScroll.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            note.centerXAnchor.constraint(equalTo: centerXAnchor),
            note.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -30),
        ])
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    func reload() {
        asked += 1
        let n = asked
        guard let dir = root?() else { return show(.noFolder) }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let state = Git.state(of: dir)
            DispatchQueue.main.async { if let self = self, self.asked == n { self.show(state) } }
        }
    }

    private func show(_ state: Git.State) {
        let selected = rows.indices.contains(table.selectedRow) ? rows[table.selectedRow].path : nil
        var message = "", all = 0
        rows = []
        switch state {
        case .noFolder: message = "Changes appear once the session has a folder."
        case .noGit: message = "Git is not installed. Run xcode-select --install in Terminal."
        case .notRepository: message = "This folder is not a git repository."
        case .failed: message = "git could not read the changes in this folder."
        case .changes(let root, let base, let changes):
            repository = (root, base)
            all = changes.count
            rows = Array(changes.prefix(ChangesPanel.most))
            if changes.isEmpty { message = "No uncommitted changes." }
        }
        title.stringValue = all == 0 ? "Changes" : all == 1 ? "1 changed file" : "\(all) changed files"
        if all > rows.count { title.stringValue += " (first \(rows.count))" }
        note.stringValue = message
        note.isHidden = message.isEmpty
        list.isHidden = rows.isEmpty
        outputScroll.isHidden = rows.isEmpty
        table.reloadData()
        listHeight.constant = CGFloat(rows.count) * (table.rowHeight + table.intercellSpacing.height) + 12
        guard !rows.isEmpty else { output.string = ""; return }
        let row = rows.firstIndex { $0.path == selected } ?? 0
        table.selectRowIndexes([row], byExtendingSelection: false)
        showDiff()
    }

    private func showDiff() {
        shownDiff += 1
        let n = shownDiff
        guard rows.indices.contains(table.selectedRow) else { return }
        let c = rows[table.selectedRow], repo = repository
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let text = Git.diff(c, root: repo.root, base: repo.base)
            DispatchQueue.main.async {
                guard let self = self, self.shownDiff == n else { return }
                self.output.textStorage?.setAttributedString(Highlighter.highlight(text, language: "diff", size: 11))
                self.output.scroll(.zero)
            }
        }
    }

    func numberOfRows(in t: NSTableView) -> Int { rows.count }
    func tableViewSelectionDidChange(_ n: Notification) { showDiff() }
    func tableView(_ t: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let c = rows[row]
        let code = makeLabel(c.code, size: 11, weight: .semibold, color: c.code == "D" ? .systemRed : c.code == "M" ? .systemOrange : .systemGreen)
        code.toolTip = ["M": "Modified", "A": "Added", "D": "Deleted", "U": "New, not tracked"][c.code]
        code.widthAnchor.constraint(equalToConstant: 14).isActive = true
        let name = makeLabel(c.path, size: 12, color: Theme.ink)
        name.lineBreakMode = .byTruncatingHead
        name.toolTip = c.path
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        var parts: [NSView] = [code, name, NSView()]
        if let a = c.added, a > 0 { parts.append(makeLabel("+\(a)", size: 11, color: .systemGreen)) }
        if let r = c.removed, r > 0 { parts.append(makeLabel("−\(r)", size: 11, color: .systemRed)) }
        let row = hstack(parts, spacing: 6)
        let cell = NSView()
        pin(row, in: cell, NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12))
        return cell
    }
}
