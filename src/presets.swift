// Agent presets, their built-in plugins, and the sandbox: what an agent may use and touch.
//
// The four built-in presets follow DeepSeek Harness's (Standard, PTC, Minimal, Creator),
// rebuilt on Ante: each one is a set of built-in plugins, and each plugin is a group of
// Ante tools or a piece of the system prompt. Plugins can be switched per preset in
// Settings > Built-in Plugins; presets of your own live in presets.json beside Mieru's data.
//
// Approval (Always Ask, Auto Mode, Always Allow) and sandbox (Read Only, Workspace Write,
// Full Access) are separate choices, as in DSH:
//   - Ante runs Bash through macOS sandbox-exec (ANTE_BASH), so commands can write only in
//     the workspace and temporary folders (Workspace Write) or nowhere (Read Only).
//   - Ante asks before every Write and Edit (a Mieru-owned `ask` rule); Mieru answers on its
//     own for files the sandbox allows and asks you, or refuses, for the rest.

import Foundation

/// Read Only, Workspace Write, Full Access: where the agent may write.
enum Sandbox {
    static let readOnly = "read-only", workspace = "workspace-write", full = "danger-full-access"
    static let all = [readOnly, workspace, full]
    static func normalize(_ v: String?) -> String? {
        switch v {
        case "read-only", "readonly": return readOnly
        case "workspace-write", "workspace": return workspace
        case "danger-full-access", "full-access", "full": return full
        default: return nil
        }
    }
    static func title(_ v: String) -> String {
        switch v { case readOnly: return "Read Only"; case full: return "Full Access"; default: return "Workspace Write" }
    }
    static func symbol(_ v: String) -> String {
        switch v { case readOnly: return "eye"; case full: return "exclamationmark.shield"; default: return "folder.badge.gearshape" }
    }

    /// Folders every sandbox lets commands write to: temporary files and tool caches.
    static func scratchDirs() -> [String] {
        let home = NSHomeDirectory()
        var dirs = ["/private/tmp", "/private/var/folders", "/dev", NSTemporaryDirectory()]
        for d in ["Library/Caches", ".cache", ".npm", ".pnpm-store", ".bun/install/cache", ".cargo/registry", ".gradle/caches", "Library/pnpm"] {
            dirs.append(home + "/" + d)
        }
        return dirs
    }

    /// The real path, links resolved, of a file that may not exist yet: its nearest existing
    /// folder is resolved and the rest added back. (NSString's resolvingSymlinksInPath drops
    /// /private only for files that exist, so it cannot compare a new file with its folder.)
    static func canonical(_ p: String) -> String {
        var head = p, tail: [String] = []
        while !head.isEmpty && head != "/" {
            if let r = realpath(head, nil) {
                let base = String(cString: r)
                free(r)
                return tail.reversed().reduce(base) { ($0 as NSString).appendingPathComponent($1) }
            }
            tail.append((head as NSString).lastPathComponent)
            head = (head as NSString).deletingLastPathComponent
        }
        return p
    }

    /// A sandbox-exec profile on disk for this sandbox and workspace, or nil for Full Access.
    /// It lives under the temporary folder, whose path has no spaces (ANTE_BASH is split on them).
    static func profile(_ v: String, root: String) -> String? {
        guard v != full else { return nil }
        func q(_ p: String) -> String { "\"" + p.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
        func real(_ p: String) -> String { canonical(p) }
        var allowed = scratchDirs().map(real)
        if v == workspace { allowed.insert(real(root), at: 0) }
        let rules = allowed.map { "(subpath \(q($0)))" }.joined(separator: " ")
        // Commands may not hand files to other apps (Excel, Preview…): what the agent makes shows in Mieru.
        // The sandbox's own files are in the temporary folder: no command may rewrite them.
        let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("mieru-sandbox")
        let text = "(version 1)\n(allow default)\n(deny file-write*)\n(allow file-write* \(rules) (literal \"/dev/null\"))\n(deny file-write* (subpath \(q(real(dir)))))\n"
            + "(deny process-exec (literal \"/usr/bin/open\") (literal \"/usr/bin/qlmanage\"))\n"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        // A name that stays the same across launches for the same folder (hashValue does not).
        let key = real(root).utf8.reduce(UInt64(5381)) { ($0 &* 33) ^ UInt64($1) }
        let name = v + "-" + String(key, radix: 36) + ".sb"
        let path = (dir as NSString).appendingPathComponent(name)
        if (try? String(contentsOfFile: path, encoding: .utf8)) != text { try? text.write(toFile: path, atomically: true, encoding: .utf8) }
        return path
    }

    /// The value for ANTE_BASH: a one-line script of the session's own, which runs each command as
    /// `sandbox-exec -f profile /bin/bash -c "command"`. It is read again for every command, so
    /// writing it anew changes the sandbox of a running Ante from the next command on.
    @discardableResult
    static func shell(_ v: String, root: String, session: String) -> String? {
        let path = (NSTemporaryDirectory() as NSString).appendingPathComponent("mieru-sandbox/\(session).sh")
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/sandbox-exec"), !path.contains(" "), let p = profile(v == full ? workspace : v, root: root) else { return nil }
        let line = (v == full ? "exec /bin/bash -c \"$1\"" : "exec /usr/bin/sandbox-exec -f '\(p)' /bin/bash -c \"$1\"") + "\n"
        guard (try? line.write(toFile: path, atomically: true, encoding: .utf8)) != nil else { return nil }
        return "/bin/sh \(path)"
    }

    /// Whether the sandbox lets a file tool write `path` (absolute, or relative to the root).
    static func allows(_ v: String, path: String, root: String) -> Bool {
        if v == full { return true }
        if v == readOnly { return false }
        let abs = path.hasPrefix("/") ? path : (root as NSString).appendingPathComponent(path)
        // ".." is folded first, so a path cannot climb out of the folder it names.
        let parts = abs.split(separator: "/").reduce(into: [String]()) { out, c in
            if c == ".." { if !out.isEmpty { out.removeLast() } } else if c != "." { out.append(String(c)) }
        }
        let target = canonical("/" + parts.joined(separator: "/"))
        let inside: (String) -> Bool = { dir in
            let d = canonical(dir)
            return target == d || target.hasPrefix(d.hasSuffix("/") ? d : d + "/")
        }
        return !inside(NSTemporaryDirectory() + "mieru-sandbox") && (inside(root) || scratchDirs().contains(where: inside))
    }
}

/// Always Ask, Auto Mode, Always Allow: when the agent stops to ask.
enum Approval {
    static func title(_ v: String) -> String {
        switch Access.normalize(v) { case Access.ask: return "Always Ask"; case Access.full: return "Always Allow"; default: return "Auto Mode" }
    }
    static func symbol(_ v: String) -> String {
        switch Access.normalize(v) { case Access.ask: return "hand.raised"; case Access.full: return "checkmark.shield"; default: return "wand.and.stars" }
    }
    static func detail(_ v: String) -> String {
        switch Access.normalize(v) {
        case Access.ask: return "Every change and command that is not plainly read-only waits for you."
        case Access.full: return "Nothing waits for you. The sandbox still limits where it writes."
        default: return "Work inside the sandbox goes ahead; anything outside it, and risky commands, ask first."
        }
    }
}

/// One built-in plugin: a group of Ante tools, or guidance added to the system prompt.
struct BuiltinPlugin {
    let id: String
    let title: String
    let detail: String
    /// Ante tools this plugin brings. Ante turns some on only when asked (`optIn`).
    let tools: [String]
    let optIn: [String]
    /// Text added to the system prompt while the plugin is on.
    let prompt: String?
    /// Part of every preset that has it: shown, but not switched off.
    let fixed: Bool

    init(_ id: String, _ title: String, _ detail: String, tools: [String] = [], optIn: [String] = [], prompt: String? = nil, fixed: Bool = false) {
        self.id = id; self.title = title; self.detail = detail; self.tools = tools; self.optIn = optIn; self.prompt = prompt; self.fixed = fixed
    }
}

/// An agent preset: which plugins it has, and how it presents itself.
struct AgentPreset {
    let id: String
    var name: String
    var detail: String
    var order: Int
    var plugins: [String]
    var builtIn: Bool
    /// Help for the preset's Mode Details and How to Use sheets (Markdown).
    var explanation: String
    var usage: String
    /// The preset's own instructions, for presets made in Creator mode.
    var instructions: String?
}

enum Presets {
    static let plugins: [BuiltinPlugin] = [
        BuiltinPlugin("terminal", "Terminal", "Runs shell commands, in the sandbox you choose.", tools: ["Bash"]),
        BuiltinPlugin("files", "Read and edit files", "Reads, writes and edits files.", tools: ["Read", "Write", "Edit"]),
        BuiltinPlugin("search", "File search", "Finds files by name and text inside them.", tools: ["Glob", "Grep"], optIn: ["Glob", "Grep"]),
        BuiltinPlugin("images", "Image reading", "Looks at pictures and screenshots (needs a model with vision).", tools: ["ViewImage"], optIn: ["ViewImage"]),
        BuiltinPlugin("web", "Web search and fetch", "Searches the web and reads pages.", tools: ["WebSearch", "WebFetch"]),
        BuiltinPlugin("ask", "Ask the user", "Asks you a question with choices when a decision is yours.", tools: ["AskUser"]),
        BuiltinPlugin("subagents", "Subagents", "Hands parts of a task to helper agents that work in parallel.", tools: ["Agent"]),
        BuiltinPlugin("todo", "To-do list", "Keeps a checklist of the steps of a longer task.", tools: ["TodoWrite"], optIn: ["TodoWrite"]),
        BuiltinPlugin("present", "Present files", "Opens what it made (documents, sheets, pictures) in the side panel.", tools: ["mcp__mieru__present_files"]),
        BuiltinPlugin("schedule", "Scheduling", "Creates, lists and deletes automated tasks.", tools: ["mcp__mieru__schedule_create", "mcp__mieru__schedule_list", "mcp__mieru__schedule_delete"]),
        BuiltinPlugin("time", "Time awareness", "Tells the model the current date, time and time zone.",
                      prompt: "Time awareness: use the current date and time given with each message; do not assume a date from your training."),
        BuiltinPlugin("planning", "Planning", "Plan mode: investigates and proposes a plan before changing anything (/plan).", fixed: true),
        BuiltinPlugin("goals", "Goals", "Keeps working until a condition you set is met (/goal).", fixed: true),
        BuiltinPlugin("compaction", "Context compaction", "Summarises older history when the context fills up (/compact).", fixed: true),
        BuiltinPlugin("skills", "Skills", "Loads the skills installed for Mieru when they are relevant.", fixed: true),
        BuiltinPlugin("batch", "Programmatic batches", "Handles batch work by writing and running one script that calls tools in a loop and prints only the result.",
                      prompt: """
                      Programmatic tool calling: when a task repeats the same kind of step over many files, rows, pages or requests, \
                      do not make the calls one by one. Write a single script (Python or Node, whichever is available) that does the \
                      calls in a loop, handles failures for each item, filters, deduplicates, counts or summarises, and prints only \
                      what the user needs. Save full results to a file in the workspace when they are long, and report the path.
                      """),
        BuiltinPlugin("creator", "Mieru customization", "Writes skills, MCP servers and presets that extend Mieru.",
                      prompt: """
                      You help the user customize Mieru itself. Extension points: skills are folders with a SKILL.md in \
                      \(AnteEngine.home())/skills (front matter: name, description); MCP servers go in \(AnteEngine.home())/mcp.json \
                      under "mcpServers"; agent presets of the user's own are entries in \(mieruDataDir())/presets.json under "custom" \
                      ({"id", "name", "detail", "base": a built-in preset id, "plugins": {plugin id: true/false}, "instructions"}). \
                      Mieru picks up skills and MCP servers on its own; a new preset shows in Settings > Agent Presets. \
                      Install what you make and check that it works; do not stop at writing source code.
                      """),
    ]

    static func plugin(_ id: String) -> BuiltinPlugin? { plugins.first { $0.id == id } }

    private static let standardPlugins = ["terminal", "files", "search", "images", "web", "ask", "subagents", "todo", "present", "schedule", "time",
                                          "planning", "goals", "compaction", "skills"]

    static let builtIn: [AgentPreset] = [
        AgentPreset(id: "standard", name: "Standard mode",
                    detail: "Work with code, files, and information. Suitable for most tasks, with search, editing, terminal commands, and other tools available as needed.",
                    order: 1, plugins: standardPlugins, builtIn: true,
                    explanation: """
                    ### How it works
                    The agent calls tools directly to read and edit files, search, and run terminal commands. It includes Skills, planning, goals, subagents and context compaction.

                    ### When to choose it
                    Start here for everyday coding, file work, and research. Standard mode can also write scripts and process files in batches.
                    """,
                    usage: """
                    ### Fix a bug
                    > Find out why submitting the search form twice makes the results disappear. Fix it and run the relevant tests. Explain the cause and what changed.

                    Expected output: a code change, the relevant test results, and an explanation of the cause.

                    ### Organize project notes
                    > Read the Markdown notes in this project. Summarize the agreed decisions and open questions, with links to the source files.

                    Expected output: a summary with references you can check against the original notes.
                    """),
        AgentPreset(id: "ptc", name: "PTC mode",
                    detail: "Includes all Standard mode capabilities. Better suited to tasks that call tools in batches and then filter, organize, deduplicate, count, or summarize the results.",
                    order: 2, plugins: standardPlugins + ["batch"], builtIn: true,
                    explanation: """
                    ### How tools are called
                    PTC means Programmatic Tool Calling. The agent writes one program that does a batch of steps in a loop, with conditions and error handling, instead of calling tools one at a time.

                    ### What reaches the model
                    The program filters and combines results first; the model reads only what it prints. Long results go to a file in the workspace.

                    ### Compared with Standard mode
                    Both modes handle coding and batch tasks. Standard calls tools directly; PTC organises the calls in code. Speed and token use depend on the task.
                    """,
                    usage: """
                    ### Check a set of configuration files
                    > Check all JSON files in configs/. List missing required fields and invalid values against schema.json. Save a CSV with one row per issue. Leave the original files unchanged.

                    Expected output: an issue summary and a CSV report.

                    ### Summarize error logs
                    > Analyze the log files in logs/. Group errors by service and type. Show the ten most frequent groups with one example each, and save the full counts to a CSV.

                    Expected output: the top error groups and a complete count table.
                    """),
        AgentPreset(id: "minimal", name: "Minimal mode",
                    detail: "The agent uses a terminal and image reading, with context compaction. Useful for testing and comparing its basic performance.",
                    order: 3, plugins: ["terminal", "images", "compaction"], builtIn: true,
                    explanation: """
                    ### What is included
                    One shell tool, image reading, and context compaction. Image reading needs a model with vision. Skills, planning and the other tools are left out.

                    ### When to choose it
                    Use it as a baseline for experiments and comparisons. It can still read files and run scripts through shell commands, but has fewer ways to manage a long task.
                    """,
                    usage: """
                    ### Compare performance on a small bug fix
                    > Run the tests for this project, find the cause of the failure, and make the smallest fix. Run the relevant tests again and report the result.

                    Run the same task in Standard and Minimal modes from the same starting state, and compare the tool calls and the changes.
                    """),
        AgentPreset(id: "cordis", name: "Creator mode",
                    detail: "Customize Mieru through conversation. Let the agent write skills and MCP servers that add features, or combine tools and prompts to create your own mode.",
                    order: 4, plugins: standardPlugins + ["creator"], builtIn: true,
                    explanation: """
                    ### What you can create
                    Creator mode includes the standard tools and knows where Mieru looks for extensions. The agent can write a skill, connect an MCP server, or define a preset of your own.

                    ### Plugins and modes
                    A skill or MCP server adds a capability. A mode is an agent preset: which built-in plugins it has, and its own instructions.

                    ### How the result takes effect
                    Ask the agent to install and check what it makes. Skills and MCP servers load on their own; a new preset is chosen when you start a new task.
                    """,
                    usage: """
                    ### Add a tool
                    > Make a skill that reads this project's test report and summarizes the failed tests. Install it and try it on a sample report.

                    ### Create my own mode
                    > Create a "Code review" mode based on Standard mode. Have it look for bugs and missing tests, cite file paths and lines, and ask before changing files. Save it as a preset.

                    Expected output: a preset you can choose for new tasks.
                    """),
    ]

    // -- storage ------------------------------------------------------------------------------

    static var file: String { mieruDataDir() + "/presets.json" }
    private static func read() -> J { JSONFile.read(file) as? J ?? [:] }
    private static func write(_ j: J) { JSONFile.write(file, j) }

    /// Every preset: the built-in ones with your plugin switches applied, then your own.
    static func all() -> [AgentPreset] {
        let j = read()
        let overrides = j.obj("overrides") ?? [:]
        var out = builtIn.map { p -> AgentPreset in
            var p = p
            p.plugins = applied(p.plugins, overrides.obj(p.id) ?? [:])
            return p
        }
        for (i, c) in j.objs("custom").enumerated() {
            guard let id = c.str("id"), !id.isEmpty, !out.contains(where: { $0.id == id }) else { continue }
            let base = builtIn.first { $0.id == c.str("base") } ?? builtIn[0]
            out.append(AgentPreset(id: id, name: c.str("name") ?? id, detail: c.str("detail") ?? "", order: 100 + i,
                                   plugins: applied(base.plugins, c.obj("plugins") ?? [:]), builtIn: false,
                                   explanation: c.str("explanation") ?? "", usage: c.str("usage") ?? "", instructions: c.str("instructions")))
        }
        return out
    }

    private static func applied(_ base: [String], _ switches: J) -> [String] {
        var set = base
        for (k, v) in switches {
            guard let on = v as? Bool, plugin(k)?.fixed != true else { continue }
            if on, !set.contains(k) { set.append(k) }
            if !on { set.removeAll { $0 == k } }
        }
        return set
    }

    static func preset(_ id: String?) -> AgentPreset {
        let list = all()
        return list.first { $0.id == id } ?? list.first { $0.id == defaultId } ?? builtIn[0]
    }

    /// The preset new tasks start with.
    static var defaultId: String {
        get { let v = read().str("default") ?? "standard"; return all().contains { $0.id == v } ? v : "standard" }
        set { var j = read(); j["default"] = newValue; write(j) }
    }

    /// New tasks start in plan mode.
    static var planByDefault: Bool {
        get { read().bool("planByDefault") }
        set { var j = read(); j["planByDefault"] = newValue; write(j) }
    }

    /// A finished plan waits for "Approve Plan". Off unless chosen: the plan is carried out at once.
    static var planNeedsApproval: Bool {
        get { read().bool("planNeedsApproval") }
        set { var j = read(); j["planNeedsApproval"] = newValue; write(j) }
    }

    /// Switches one plugin of a preset on or off.
    static func setPlugin(_ pluginId: String, on: Bool, in presetId: String) {
        var j = read()
        if builtIn.contains(where: { $0.id == presetId }) {
            var o = j.obj("overrides") ?? [:]
            var p = o.obj(presetId) ?? [:]
            let base = builtIn.first { $0.id == presetId }!.plugins.contains(pluginId)
            p[pluginId] = on == base ? nil : on
            o[presetId] = p
            j["overrides"] = o
        } else {
            var custom = j.objs("custom")
            guard let i = custom.firstIndex(where: { $0.str("id") == presetId }) else { return }
            var p = custom[i].obj("plugins") ?? [:]
            p[pluginId] = on
            custom[i]["plugins"] = p
            j["custom"] = custom
        }
        write(j)
    }

    /// Puts a built-in preset's plugins back as they shipped.
    static func reset(_ presetId: String) {
        var j = read()
        var o = j.obj("overrides") ?? [:]
        o[presetId] = nil
        j["overrides"] = o
        write(j)
    }

    static func removeCustom(_ id: String) {
        var j = read()
        j["custom"] = j.objs("custom").filter { $0.str("id") != id }
        if j.str("default") == id { j["default"] = nil }
        write(j)
    }

    // -- what Ante gets ---------------------------------------------------------------------

    /// Tools to add and to leave out, and the text for the system prompt, for one preset.
    static func ante(_ p: AgentPreset, sandbox: String) -> (include: [String], exclude: [String], prompt: String) {
        let on = Set(p.plugins)
        var include: [String] = [], exclude: [String] = []
        var prompt: [String] = []
        for pl in plugins {
            if on.contains(pl.id) {
                include += pl.optIn
                if let t = pl.prompt { prompt.append(t) }
            } else {
                exclude += pl.tools
            }
        }
        // Read Only takes the file tools away; Bash cannot write either (sandbox-exec).
        if sandbox == Sandbox.readOnly { exclude += ["Write", "Edit", SessionHost.creationEdit] }
        if let i = p.instructions, !i.isEmpty { prompt.append(i) }
        return (Array(Set(include)).sorted(), Array(Set(exclude)).sorted(), prompt.joined(separator: "\n\n"))
    }
}
