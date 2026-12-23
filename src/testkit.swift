// `Mieru --backend-test <folder> [prompt]`: drives the backend the way the window does,
// without a window, and checks what comes back. Approvals are allowed automatically.
// Point it at a test Ante home and a fake model with ANTE_HOME, MIERU_DATA, MIERU_SUPPORT,
// DEEPSEEK_BASE_URL and DEEPSEEK_API_KEY.

import AppKit
import PDFKit
import WebKit

func runBackendTest(_ args: [String]) -> Never {
    let folder = args.first ?? FileManager.default.currentDirectoryPath
    let firstPrompt = args.count > 1 ? args[1] : "Make a file called made.txt here."
    // Never the app's own preferences.
    let suite = "mieru-backend-test-" + UUID().uuidString
    mieruDefaults = UserDefaults(suiteName: suite) ?? .standard
    mieruDefaults.set("strict", forKey: "defaultAccess")   // so the first turn asks for approval
    let backend = Backend()
    let api = DSHAPI(backend: backend)
    var failures: [String] = []
    func check(_ ok: Bool, _ what: String) { print(ok ? "  ok   \(what)" : "  FAIL \(what)"); if !ok { failures.append(what) } }
    func finish() -> Never {
        backend.shutdown()
        mieruDefaults.removePersistentDomain(forName: suite)
        mieruDefaults.synchronize()
        try? FileManager.default.removeItem(atPath: NSHomeDirectory() + "/Library/Preferences/\(suite).plist")
        if let home = getpwuid(getuid())?.pointee.pw_dir {
            try? FileManager.default.removeItem(atPath: String(cString: home) + "/Library/Preferences/\(suite).plist")
        }
        print(failures.isEmpty ? "PASS" : "FAILED: " + failures.joined(separator: "; "))
        exit(failures.isEmpty ? 0 : 1)
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 180) { print("timed out"); failures.append("timeout"); finish() }

    // Approvals: allow every one; Full Access for a turn only where a test wants it.
    var asked = 0, fullAsked = 0, grantFull = false
    _ = api.stream("$events") { v in
        guard let f = v as? J, f.str("type") == "waterfall", let eid = f.str("eventId") else { return }
        let full = f.at("request.toolName") as? String == "full_access"
        if full { fullAsked += 1 } else { asked += 1 }
        print("  approval: \(f.at("request.toolName") ?? "")")
        api.call("$events/result", ["clientId": "mieru", "eventId": eid, "outcome": ["kind": "result", "value": full && !grantFull ? "rejected-once" : "allowed-once"] as J])
    }

    var records: [String: [J]] = [:]
    var turnEnds: [String: Int] = [:]
    var waiters: [(String, Int, () -> Void)] = []
    func follow(_ id: String) {
        _ = api.stream("session/follow", ["request": ["address": ["kind": "session", "sessionId": id] as J] as J]) { v in
            guard let f = v as? J else { return }
            switch f.str("type") {
            case "snapshot":
                records[id] = f.objs("records").compactMap { $0.obj("event") }
                turnEnds[id] = records[id]!.filter { $0.str("type") == "turn/end" }.count
            case "event":
                guard let e = f.obj("event") else { return }
                records[id, default: []].append(e)
                print("  [\(id.suffix(6))] \(e.str("type") ?? "")" + (e.str("type") == "notice" ? " " + String(jsonText(e["data"] ?? "", pretty: false).prefix(300)) : ""))
                if e.str("type") == "turn/end" {
                    turnEnds[id, default: 0] += 1
                    let ready = waiters.filter { $0.0 == id && $0.1 <= turnEnds[id]! }
                    waiters.removeAll { $0.0 == id && $0.1 <= turnEnds[id]! }
                    ready.forEach { $0.2() }
                }
            default: break
            }
        }
    }
    func afterTurns(_ id: String, _ n: Int, _ f: @escaping () -> Void) { waiters.append((id, n, f)) }
    func prompt(_ id: String, _ text: String) {
        api.call("session/prompt", ["request": ["sessionId": id, "mode": "queue", "content": [["type": "text", "text": text], ["type": "context", "text": "for the agent"]]] as J]) { r in
            if case .failure(let e) = r { check(false, "prompt: \(e)") }
        }
    }
    func count(_ id: String, _ type: String) -> Int { (records[id] ?? []).filter { $0.str("type") == type }.count }

    print("== workspace and session")
    api.call("workspace/create", ["request": ["path": folder]]) { r in
        guard case .success(let v) = r, let wid = (v as? J)?.str("workspaceId") else { check(false, "workspace/create"); finish() }
        check(true, "workspace/create \(wid)")
        api.call("session/create", ["request": ["workspaceId": wid]]) { r in
            guard case .success(let v) = r, let sid = (v as? J)?.str("sessionId") else {
                if case .failure(let e) = r { print("  \(e)") }
                check(false, "session/create"); finish()
            }
            check(sid.hasPrefix("ses_"), "session/create \(sid)")
            follow(sid)
            // An extension change restarts Ante before the first message, when the session is not
            // saved yet: the message must still go through (it used to wait forever).
            print("== restart before the first message")
            backend.host(sid)?.reloadExtensions(added: [])
            print("== first turn")
            prompt(sid, firstPrompt)
            afterTurns(sid, 1) {
                check(count(sid, "user/message") == 1, "one user message")
                check(count(sid, "tool/result") >= 1, "a tool ran")
                check(asked >= 1, "an approval was asked and answered")
                check(count(sid, "approval/decided") >= 1, "the approval was recorded")
                print("== resume after the process stops")
                backend.host(sid)?.idleStop()
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                    prompt(sid, "And now a second question.")
                    afterTurns(sid, 2) {
                        check(count(sid, "user/message") == 2, "two user messages after resume (no replayed copies): \(count(sid, "user/message"))")
                        print("== list, projections, commands")
                        api.call("session/list", ["_request": [:] as J]) { r in
                            let items = ((try? r.get()) as? J)?.objs("items") ?? []
                            check(items.contains { $0.str("sessionId") == sid }, "session/list has the session")
                            let title = items.first { $0.str("sessionId") == sid }?.at("projections.values.title") as? String
                            print("  title: \(title ?? "-")")
                        }
                        api.call("commands/list", ["agentId": sid]) { r in
                            let names = ((try? r.get()) as? [J] ?? []).compactMap { $0.str("name") }
                            check(names.contains("compact") && names.contains("plan"), "commands/list (\(names.count) commands)")
                        }
                        api.call("session/modelCatalog") { r in
                            let groups = ((try? r.get()) as? J)?.objs("groups") ?? []
                            check(groups.contains { $0.str("id") == "deepseek" }, "model catalog has DeepSeek")
                        }
                        api.call("workspaceFiles/list", ["workspaceFileScopeId": sid, "path": "."]) { r in
                            let names = (((try? r.get()) as? J)?.objs("entries") ?? []).compactMap { $0.str("name") }
                            check(!names.isEmpty, "files panel lists \(names.prefix(5).joined(separator: ", "))")
                        }
                        api.call("schedule/create", ["request": ["sessionId": sid, "title": "Test", "prompt": "Say hi", "kind": "every", "minutes": 30] as J]) { r in
                            check((try? r.get()) != nil, "schedule/create")
                            api.call("schedule/catalog") { r in
                                let list = (try? r.get()) as? [J] ?? []
                                check(list.contains { $0.str("title") == "Test" }, "schedule/catalog has it")
                                if let id = list.first(where: { $0.str("title") == "Test" })?.str("id") { api.call("schedule/delete", ["request": ["id": id]]) }
                            }
                        }
                        print("== fork")
                        let firstSeq = records[sid]?.first { $0.str("type") == "user/message" }?.int("seq")
                        api.call("session/fork", ["request": ["sessionId": sid, "atSeq": firstSeq ?? 1] as J]) { r in
                            guard case .success(let v) = r, let fid = (v as? J)?.str("sessionId") else {
                                if case .failure(let e) = r { print("  \(e)") }
                                check(false, "session/fork"); finish()
                            }
                            check(fid != sid, "session/fork made \(fid)")
                            follow(fid)
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                                check(count(fid, "user/message") == 1, "fork holds the first exchange only: \(count(fid, "user/message"))")
                                print("== terminal")
                                api.call("terminal/create", ["agentId": sid, "request": ["id": "t1", "cols": 80, "rows": 24] as J]) { r in
                                    check((try? r.get()) != nil, "terminal/create")
                                    var out = ""
                                    let t = api.stream("terminal/attach", ["agentId": sid, "id": "t1"]) { v in
                                        if let f = v as? J, f.str("type") == "output" { out += f.str("data") ?? "" }
                                    }
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                                        t.send(["type": "write", "sequence": 1, "data": "echo mieru-$((40+2))\r"] as J)
                                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                            check(out.contains("mieru-42"), "terminal ran a command")
                                            api.call("terminal/close", ["agentId": sid, "id": "t1"])
                                            print("== keys")
                                            api.call("credentials/set", ["ref": "OPENROUTER_API_KEY", "value": "test-or-key"]) { _ in
                                                api.call("credentials/describe", ["refs": ["OPENROUTER_API_KEY"]]) { r in
                                                    let on = (((try? r.get()) as? J)?.at("OPENROUTER_API_KEY.configured") as? Bool) ?? false
                                                    check(on, "a key is stored and described")
                                                    let file = appSupportDir() + "/keys.json"
                                                    let mode = ((try? FileManager.default.attributesOfItem(atPath: file))?[.posixPermissions] as? Int) ?? 0
                                                    check(mode == 0o600, "keys.json is private (mode \(String(mode, radix: 8)))")
                                                    api.call("credentials/unset", ["ref": "OPENROUTER_API_KEY"]) { _ in
                                                        check(Keys.get("OPENROUTER_API_KEY") == nil, "a key is removed")
                                                        let hooks = TestHooks(folder: folder, prompt: { prompt(sid, $0) }, afterTurns: { afterTurns(sid, $0, $1) },
                                                                              turns: { turnEnds[sid] ?? 0 }, asked: { asked }, fullAsked: { fullAsked }, grantFull: { grantFull = $0 }, records: { records[sid] ?? [] })
                                                        runCompatTests(api, session: sid, hooks: hooks, check: check) { finish() }
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    RunLoop.main.run()
    exit(1)
}


/// What the later checks need from the session the test drives.
private struct TestHooks {
    let folder: String
    let prompt: (String) -> Void
    let afterTurns: (Int, @escaping () -> Void) -> Void
    let turns: () -> Int
    let asked: () -> Int
    let fullAsked: () -> Int
    let grantFull: (Bool) -> Void
    let records: () -> [J]
}

/// The 1.4 Settings and Plugins calls, answered from Ante.
private func runCompatTests(_ api: DSHAPI, session sid: String, hooks: TestHooks, check: @escaping (Bool, String) -> Void, done: @escaping () -> Void) {
    let backend = api.backend
    let folder = hooks.folder
    var steps: [(@escaping () -> Void) -> Void] = []
    func step(_ f: @escaping (@escaping () -> Void) -> Void) { steps.append(f) }
    func run() { if steps.isEmpty { done() } else { steps.removeFirst()({ DispatchQueue.main.async { run() } }) } }
    func get(_ r: Result<Any, APIError>) -> Any? { try? r.get() }
    let skillSrc = NSTemporaryDirectory() + "mieru-test-skill-" + UUID().uuidString + "/hello-skill"

    print("== thinking and models")
    step { next in
        api.call("session/modelCatalog") { r in
            let ds = ((get(r) as? J)?.objs("groups") ?? []).first { $0.str("id") == "deepseek" }
            let models = ds?.objs("models") ?? []
            check(models.contains { $0.str("id") == "deepseek-v4-pro" }, "DeepSeek V4 Pro is in the model menu")
            let flash = models.first { $0.str("id") == "deepseek-flash" }
            let names = ((flash?.at("reasoning.efforts") as? [J]) ?? []).compactMap { $0.str("name") }
            check(names == ["Off", "High", "Max"], "Flash thinking levels: \(names.joined(separator: ", "))")
            check(flash?.at("reasoning.defaultEffort") as? String == "high", "thinking defaults to High")
            check(flash?.str("name") == "DeepSeek-V4.1-Flash", "Flash keeps its 1.4 name")
            next()
        }
    }
    step { next in
        api.call("session/selectModel", ["request": ["sessionId": sid, "provider": "deepseek", "model": "deepseek-flash", "reasoningEffort": "min"] as J]) { r in
            if case .failure(let e) = r { check(false, "select Off: \(e)") } else { check(true, "thinking Off can be chosen") }
            next()
        }
    }
    print("== settings")
    step { next in
        api.call("settings/describe") { r in
            let names = Set(((get(r) as? J)?.objs("namespaces") ?? []).compactMap { $0.str("ns") })
            for n in ["agent-default-model", "permission", "llm-deepseek", "llm-pi-ai", "prompt", "permission-rules", "mcp-servers"] {
                check(names.contains(n), "settings section \(n)")
            }
            next()
        }
    }
    step { next in
        api.call("settings/update", ["ns": "permission", "patch": ["defaultPreset": "read-only"] as J]) { _ in
            api.call("permissionPresets/catalog") { r in
                let c = get(r) as? J
                check(c?.str("defaultPreset") == "read-only", "default sandbox saved as Read Only")
                check((c?.objs("options") ?? []).compactMap { $0.str("value") } == Sandbox.all, "sandbox options use the dsh names")
                check(c?.str("defaultApproval") == Access.ask, "default approval is kept apart from the sandbox")
                api.call("settings/update", ["ns": "permission", "patch": ["defaultPreset": "workspace-write"] as J]) { _ in next() }
            }
        }
    }
    step { next in
        api.call("settings/mutate", ["ns": "sessions", "ops": [["op": "set", "path": ["auto_compact"], "value": false] as J]]) { _ in
            check(AnteSettings.read()["auto_compact"] as? Bool == false, "an Advanced setting reaches settings.json")
            api.call("settings/mutate", ["ns": "sessions", "ops": [["op": "unset", "path": ["auto_compact"]] as J]]) { _ in
                check(AnteSettings.read()["auto_compact"] == nil, "and can be unset")
                next()
            }
        }
    }
    print("== providers")
    step { next in
        api.call("llm/listConfigurableProviders") { r in
            let list = get(r) as? [J] ?? []
            check(list.first { $0.str("provider") == "deepseek" }?.str("settingsNs") == "llm-deepseek", "DeepSeek is listed as before")
            check(list.contains { $0.str("provider") == "openrouter" }, "OpenRouter can be added")
            next()
        }
    }
    step { next in
        let profile: J = ["displayName": "Test Gateway", "api": "openai-completions", "baseURL": "http://127.0.0.1:9/v1", "models": [["id": "gw-1"] as J], "apiKeyEnv": "TEST_GATEWAY_API_KEY"]
        api.call("settings/mutate", ["ns": "llm-pi-ai", "ops": [["op": "set", "path": ["providers", "test-gateway"], "value": profile] as J]]) { _ in
            let entry = CatalogFile.read().at("providers.test-gateway") as? J
            check(entry?.str("wire_style") == "OpenAiCompatible" && entry?.str("credential") == "env:TEST_GATEWAY_API_KEY", "a custom provider goes into catalog.json")
            check(AnteCatalog.provider("test-gateway") != nil, "Ante lists the custom provider")
            api.call("settings/mutate", ["ns": "llm-pi-ai", "ops": [["op": "unset", "path": ["providers", "test-gateway"]] as J]]) { _ in
                check(CatalogFile.read().at("providers.test-gateway") == nil, "removing it takes it out of catalog.json")
                next()
            }
        }
    }
    print("== plugins")
    step { next in
        api.call("pluginManager/listPlugins") { r in
            check((get(r) as? [J] ?? []).contains { $0.str("entryId") == "mieru" }, "Mieru's MCP server is listed")
            next()
        }
    }
    step { next in
        let spec = #"{"echo-test": {"command": "/bin/echo", "args": ["hi"]}}"#
        api.call("pluginManager/inspect", ["spec": spec]) { r in
            check((get(r) as? J)?.str("status") == "accepted", "MCP JSON is accepted")
            api.call("pluginManager/installBundle", ["spec": spec, "options": ["requestId": "t1"] as J]) { _ in
                api.call("pluginManager/listPlugins") { r in
                    check((get(r) as? [J] ?? []).contains { $0.str("entryId") == "echo-test" }, "an MCP server installs")
                    api.call("pluginManager/setPluginEnabled", ["id": "echo-test", "enabled": false]) { _ in
                        check(((AnteSettings.read()["disabled_mcp_servers"] as? [String]) ?? []).contains("echo-test"), "an MCP server can be turned off")
                        next()
                    }
                }
            }
        }
    }
    step { next in
        try? FileManager.default.createDirectory(atPath: skillSrc, withIntermediateDirectories: true)
        try? "---\nname: hello-skill\ndescription: Says hello\n---\nSay hello.\n".write(toFile: skillSrc + "/SKILL.md", atomically: true, encoding: .utf8)
        api.call("pluginManager/installBundle", ["spec": skillSrc, "options": ["requestId": "t2"] as J]) { r in
            if case .failure(let e) = r { check(false, "skill install: \(e)") }
            api.call("pluginManager/listBundles") { r in
                let b = (get(r) as? [J] ?? []).first { $0.str("name") == "hello-skill" }
                check(b?.bool("removable") == true, "a skill folder installs as a bundle")
                api.call("pluginManager/setBundleEnabled", ["name": "hello-skill", "enabled": false]) { _ in
                    check(((AnteSettings.read()["exclude_skills"] as? [String]) ?? []).contains("hello-skill"), "a skill can be turned off")
                    // Removing moves to the real Trash, so the test cleans up by itself.
                    try? FileManager.default.removeItem(atPath: AnteEngine.home() + "/skills/hello-skill")
                    try? FileManager.default.removeItem(atPath: (skillSrc as NSString).deletingLastPathComponent)
                    next()
                }
            }
        }
    }
    // The next two delete folders: only ever in a test's own Ante home.
    if ProcessInfo.processInfo.environment["ANTE_HOME"] != nil {
        step { next in
            let fm = FileManager.default, keep = AnteEngine.home() + "/keep-me"
            let bad = NSTemporaryDirectory() + "mieru-badskill-" + UUID().uuidString, own = AnteEngine.home() + "/skills/own-skill"
            try? fm.createDirectory(atPath: bad, withIntermediateDirectories: true)
            try? fm.createDirectory(atPath: own, withIntermediateDirectories: true)
            try? "x".write(toFile: keep, atomically: true, encoding: .utf8)
            try? "---\nname: ..\ndescription: bad\n---\n".write(toFile: bad + "/SKILL.md", atomically: true, encoding: .utf8)
            try? "---\nname: own-skill\n---\n".write(toFile: own + "/SKILL.md", atomically: true, encoding: .utf8)
            api.call("pluginManager/installBundle", ["spec": own, "options": ["requestId": "t3"] as J]) { _ in
                check(fm.fileExists(atPath: own + "/SKILL.md"), "installing a skill from its own folder keeps it")
                api.call("pluginManager/installBundle", ["spec": bad, "options": ["requestId": "t4"] as J]) { _ in
                    check(fm.fileExists(atPath: keep), "a skill named \"..\" removes nothing outside the skills folder")
                    try? fm.removeItem(atPath: own); try? fm.removeItem(atPath: bad)
                    next()
                }
            }
        }
    }
    step { next in
        // A draft has no session yet: its "/" list is asked for by workspace.
        let path = api.backend.cwd(of: sid) ?? NSTemporaryDirectory()
        api.call("workspace/create", ["request": ["path": path]]) { r in
        guard case .success(let v) = r, let wid = (v as? J)?.str("workspaceId") else { check(false, "workspace/create for a draft"); return next() }
        let dir = path + "/.claude/skills/draft-skill"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? "---\nname: draft-skill\n---\n".write(toFile: dir + "/SKILL.md", atomically: true, encoding: .utf8)
        // Skill folders are read again after 3 s.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.2) {
            check(api.backend.commandList(wid).contains { $0.str("name") == "draft-skill" }, "a draft lists its workspace's skills")
            try? FileManager.default.removeItem(atPath: path + "/.claude/skills/draft-skill")
            next()
        }
        }
    }
    print("== stopped turns and terminal output")
    step { next in
        // Stop on a stuck turn and an Ante that quits both end it here; the cleanup must run.
        let t = AnteTranslator()
        var ended: String?
        t.onTurnEnd = { ended = $0.str("kind") }
        t.handle(["TurnStart": ["turn_id": "x"] as J] as J)
        t.abandon("Stopped.", kind: "interrupted")
        check(ended == "interrupted", "a turn ended without Ante still runs its cleanup, so Full Access ends with it")

        let term = TerminalView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        term.fit(to: term.frame.size)
        term.feed("\u{1B}[-1L\u{1B}[-1S\u{1B}[-5;-5Hx\u{1B}[99999999S\u{1B}[9223372036854775807B\u{1B}[999@\u{1B}[999P")
        term.feed("\u{1B}[999;999H\u{1B}7\u{1B}[?1049h")
        term.fit(to: NSSize(width: 200, height: 100))
        term.feed("\u{1B}8x\u{1B}[?1049lx\u{1B}[999L\u{1B}[999M")
        check(true, "hostile terminal output does not crash")
        next()
    }
    print("== modes")
    step { next in
        api.call("agentPresets/list") { r in
            let ids = ((get(r) as? J)?.objs("presets") ?? []).compactMap { $0.str("id") }
            check(["standard", "ptc", "minimal", "cordis"].allSatisfy(ids.contains), "the four DSH presets are listed: \(ids.joined(separator: ", "))")
            api.call("agentPresets/select", ["agentId": sid, "agentPreset": "plan"]) { _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    check((api.backend.projections(sid)["plan"] as? J)?.bool("active") == true, "Plan mode is chosen from the mode menu")
                    backend.host(sid)?.command("/plan off") { _ in next() }
                }
            }
        }
    }
    print("== sandbox and approval")
    step { next in
        let made = (folder as NSString).appendingPathComponent("made.txt")
        // Outside the folder and the temporary folders the sandbox allows (the test's HOME is one of them).
        let outside = "/Users/Shared/mieru-sandbox-test-\(getpid()).txt"
        try? FileManager.default.removeItem(atPath: made)
        try? FileManager.default.removeItem(atPath: outside)
        let before = hooks.asked()
        let n = hooks.turns()
        backend.host(sid)?.command("/permission read-only") { _ in
            check((api.backend.projections(sid)["permissions"] as? J)?.str("currentValue") == Sandbox.readOnly, "the sandbox is now Read Only")
            hooks.prompt("Make a file called made.txt here.")
            hooks.afterTurns(n + 1) {
                check(!FileManager.default.fileExists(atPath: made) && hooks.asked() == before, "Read Only: no file is written and nothing is asked")
                backend.host(sid)?.command("/permission workspace-write") { _ in
                    backend.host(sid)?.command("/approval auto") { _ in
                        check((api.backend.projections(sid)["approval"] as? J)?.str("currentValue") == Access.auto, "approval is Auto Mode")
                        hooks.prompt("Make a file called made.txt here.")
                        hooks.afterTurns(n + 2) {
                            check(FileManager.default.fileExists(atPath: made) && hooks.asked() == before, "Workspace Write: a file in the folder is written without asking")
                            hooks.prompt("Run: touch '\(outside)'")
                            hooks.afterTurns(n + 3) {
                                check(!FileManager.default.fileExists(atPath: outside), "Workspace Write: a command cannot write outside the folder")
                                check(hooks.fullAsked() == 1, "and Full Access is offered once: \(hooks.fullAsked())")
                                try? FileManager.default.removeItem(atPath: outside)
                                let inside = (folder as NSString).appendingPathComponent("inside.txt")
                                hooks.prompt("Run: touch '\(inside)'")
                                hooks.afterTurns(n + 4) {
                                    check(FileManager.default.fileExists(atPath: inside), "Workspace Write: a command can write inside the folder")
                                check(hooks.asked() == before, "Auto Mode: commands in the sandbox run without asking")
                                check(SessionHost.risky("git push origin main") && SessionHost.risky("rm -rf build") && !SessionHost.risky("npm test"), "risky commands still ask")
                                    try? FileManager.default.removeItem(atPath: inside)
                                    // Allowed: the second try of the same turn writes, and the sandbox is back afterwards.
                                    hooks.grantFull(true)
                                    hooks.prompt("Run twice: touch '\(outside)'")
                                    hooks.afterTurns(n + 5) {
                                        hooks.grantFull(false)
                                        check(FileManager.default.fileExists(atPath: outside), "Full Access for the turn holds from the next command on")
                                        try? FileManager.default.removeItem(atPath: outside)
                                        DispatchQueue.main.async {
                                            check((api.backend.projections(sid)["permissions"] as? J)?.str("currentValue") == Sandbox.workspace, "and ends with the turn")
                                            next()
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    print("== settings change and Stop right after sending")
    step { next in
        let n = hooks.turns()
        backend.host(sid)?.prompt([["type": "text", "text": "Slow: do not lose this"]]) { _ in }
        // The moment the message is out, before Ante says that its turn started.
        backend.host(sid)?.reloadExtensions(added: [])
        backend.host(sid)?.cancel()
        var answered = false
        hooks.afterTurns(n + 1) {
            answered = true
            let end = hooks.records().last { $0.str("type") == "turn/end" }
            check((end?.at("data.reason.kind") as? String) == "interrupted", "a message survives a reload, and Stop right after Send stops it: \(end?.at("data.reason.kind") ?? "-")")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { next() }   // the reload that waited
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { if !answered { check(false, "a message sent just before a reload was lost"); next() } }
    }
    print("== stop before the reply, then rewind")
    step { next in
        let n = hooks.turns()
        hooks.prompt("Slow: take your time")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            backend.host(sid)?.cancel()
            hooks.afterTurns(n + 1) {
                let rs = hooks.records()
                let end = rs.last { $0.str("type") == "turn/end" }
                check((end?.at("data.reason.kind") as? String) != "error", "Stop ends the turn as stopped, not as an error: \(end?.at("data.reason.kind") ?? "-")")
                guard let msg = rs.last(where: { $0.str("type") == "user/message" }), let seq = msg.int("seq") else { check(false, "the stopped message is there"); next(); return }
                api.call("session/rewind", ["sessionId": sid, "atSeq": seq]) { r in
                    check((try? r.get()) != nil, "rewind to the stopped message is accepted")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                        let after = hooks.records()
                        for nrec in after where nrec.str("type") == "notice" { print("  notice: \(jsonText(nrec, pretty: false).prefix(400))") }
                        let texts = after.filter { $0.str("type") == "user/message" }.map { jsonText($0, pretty: false) }
                        check(!texts.contains { $0.contains("Slow: take your time") }, "the stopped message is gone after rewind")
                        check(!after.contains { jsonText($0, pretty: false).contains("out of reach") }, "no 'out of reach' error")
                        next()
                    }
                }
            }
        }
    }
    run()
}

// ---------------------------------------------------------------------------
// `Mieru --doc-test <folder>`: opens the documents in a folder of copies the way their tabs do,
// changes them, saves, and reads the files again. It makes its own PDF and CSV.
// ---------------------------------------------------------------------------

func runDocTest(_ folder: String) -> Never {
    _ = NSApplication.shared
    setvbuf(stdout, nil, _IOLBF, 0)
    var failures = 0
    func check(_ ok: Bool, _ what: String) { print(ok ? "  ok   \(what)" : "  FAIL \(what)"); if !ok { failures += 1 } }
    func until(_ s: Double, _ ready: () -> Bool) { let end = Date().addingTimeInterval(s); while !ready(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) } }
    let dir = URL(fileURLWithPath: folder, isDirectory: true)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
    func text(_ f: URL) -> String { (try? Documents.text(f, page: 1).get()) ?? "" }

    print("== chat")
    let m = SessionModel(api: nil, sessionId: "t")
    for (i, e) in [("approval/asked", ["id": "1", "toolName": "Bash"] as J), ("approval/asked", ["id": "1", "toolName": "Bash"]), ("turn/end", ["reason": ["kind": "cancelled", "message": "turn cancelled"] as J])].enumerated() {
        m.feed(["type": "event", "event": ["seq": i + 1, "type": e.0, "time": 1.0, "data": e.1] as J])
    }
    let rows = m.items()
    check(rows.map { $0.id }.count == Set(rows.map { $0.id }).count && rows.first?.status == "cancelled" && rows.last?.text == "Stopped.", "a turn stopped while it asks leaves one closed approval")
    check(UserText.content("Fix it\n" + UserText.hidden("File:\n/a")).first?.str("text") == "Fix it", "notes for the agent stay out of the transcript")

    print("== comments")
    let box = ComposerView()
    var sent: (String, [String]) = ("", [])
    box.onSend = { sent = ($0, $2) }
    box.comment(DocComment(file: dir.appendingPathComponent("a.deck.json"), title: "Talk", place: "Slide 2", quote: "Title", text: "Make it shorter", context: "id `s2`"))
    box.sendOrStop()
    check(sent.0 == "> Slide 2 of “Talk”:\n> Title\n\nMake it shorter", "a comment reads like a message: \(sent.0.debugDescription)")
    check(sent.1.count == 1 && sent.1[0].contains("a.deck.json") && sent.1[0].contains("s2") && !sent.0.contains("s2"), "its ids go to the agent only")

    // Tabs are kept in the preferences: never in the installed app's.
    if Bundle.main.bundleIdentifier != "app.dsh.native" {
        print("== tabs")
        let a = dir.appendingPathComponent("a.csv"), b = dir.appendingPathComponent("b.csv")
        for f in [a, b] { try? "x,y\n1,2".write(to: f, atomically: true, encoding: .utf8) }
        UserDefaults.standard.removeObject(forKey: "sessionPanels")
        let p = RightPanel()
        p.workspaceRoot = { folder }
        func names(_ r: RightPanel) -> [String] { r.tabs.filter { $0.kind == .preview }.map { $0.title } }
        p.bind(api: nil, session: "one", projections: nil)
        p.preview("a.csv"); p.preview("b.csv"); p.preview("a.csv")
        check(names(p) == ["a.csv", "b.csv"] && p.document?.url.lastPathComponent == "a.csv", "each document has one tab: \(names(p))")
        let kept = p.document
        p.bind(api: nil, session: "two", projections: nil)
        check(names(p).isEmpty, "another session does not show them")
        p.show(.browser); p.browser.newTab(URL(string: "http://127.0.0.1:9/two")!); p.opened = false
        p.bind(api: nil, session: "one", projections: nil)
        check(names(p) == ["a.csv", "b.csv"] && p.document === kept && p.browser.pages.isEmpty, "back again: the same tabs, as they were left")
        p.bind(api: nil, session: "two", projections: nil)
        check(p.selected == "browser" && p.browser.pages.count == 1 && !p.opened, "each session has its own tab in front, web pages and open panel")
        p.bind(api: nil, session: "one", projections: nil)
        kept?.dirty = true
        for s in ["two", "three", "four"] { p.bind(api: nil, session: s, projections: nil) }
        check(p.unsaved.count == 1, "unsaved changes are kept through other sessions")
        kept?.dirty = false
        let q = RightPanel()
        q.workspaceRoot = { folder }
        q.bind(api: nil, session: "one", projections: nil)
        let made = q.tabs.filter { $0.kind == .preview }.map { $0.made != nil }
        check(names(q) == ["a.csv", "b.csv"] && made == [true, false], "after a restart the tabs are back, and only the one in front is loaded: \(made)")
        q.bind(api: nil, session: "two", projections: nil)
        check(q.selected == "browser" && q.browser.pages.first?["url"] == "http://127.0.0.1:9/two" && !q.opened, "and all of it is back after a restart")
        q.bind(api: nil, session: "one", projections: nil)
        for t in q.tabs.filter({ $0.kind == .preview }) { q.close(t.id) }
        check(names(q).isEmpty, "they close")
        p.bind(api: nil, session: nil, projections: nil)
        p.show(.browser); _ = p.browser
        p.openDocument(URL(fileURLWithPath: folder + "/a.csv")); let typed = p.document; typed?.dirty = true
        p.bind(api: nil, session: "fresh", projections: nil)
        check(names(p) == ["a.csv"] && p.unsaved.count == 1, "a draft's documents go with its first message: \(names(p)), \(p.unsaved.count) unsaved")
        typed?.dirty = false
        UserDefaults.standard.removeObject(forKey: "sessionPanels")
    }

    print("== files")
    let precious = dir.appendingPathComponent("precious.txt")
    try? "precious".write(to: precious, atomically: true, encoding: .utf8)
    try? DeliverableCard.save(precious.path, as: precious)
    check((try? String(contentsOf: precious, encoding: .utf8)) == "precious", "Save As over the same file keeps it")

    let md = dir.appendingPathComponent("note.md")
    try? "# One\r\n\r\n<img src=x onerror=\"window.pwned = 1\">\r\n".write(to: md, atomically: true, encoding: .utf8)
    if case .success(let (page, access)) = LocalViewer.page(for: md) {
        let c = WKWebViewConfiguration()
        c.userContentController.add(NoteBridge.shared, name: "mieruNote")
        let w = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400), configuration: c)
        window.contentView?.addSubview(w)
        w.loadFileURL(page, allowingReadAccessTo: access)
        func js(_ s: String) -> String { var out: String?; w.evaluateJavaScript("String(\(s))") { r, _ in out = r as? String ?? "" }; until(5) { out != nil }; return out ?? "" }
        func disk() -> String { (try? String(contentsOf: md, encoding: .utf8)) ?? "" }
        func type(_ t: String) { _ = js("(src.value = '\(t)', src.dispatchEvent(new Event('input')), $('#save').disabled = false, 1)") }
        func save() { _ = js("($('#save').click(), 1)") }
        until(10) { !w.isLoading }
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        check(js("!!document.querySelector('#doc h1') && !window.pwned") == "true", "a note renders, and HTML in it runs no script")
        type("mine")
        try? "theirs".write(to: md, atomically: true, encoding: .utf8)
        save()
        until(5) { disk() != "theirs" || js("$('.note').textContent").contains("Changed") }
        check(disk() == "theirs", "saving a note does not write over a newer change on disk")
        save(); until(5) { disk() == "mine" }
        check(disk() == "mine", "saving again does")
        type("mine too"); save(); until(5) { disk() == "mine too" }
        check(disk() == "mine too", "and the next save is a plain one")
        w.removeFromSuperview()
    } else { check(false, "note page") }

    print("== pdf")
    let pdf = dir.appendingPathComponent("made.pdf"), made = PDFDocument()
    for n in 1...3 {
        let i = NSImage(size: NSSize(width: 300, height: 400), flipped: false) { r in NSColor.white.setFill(); r.fill(); ("Page \(n)" as NSString).draw(at: NSPoint(x: 40, y: 300), withAttributes: [.font: NSFont.systemFont(ofSize: 24), .foregroundColor: NSColor.black]); return true }
        if let p = PDFPage(image: i) { made.insert(p, at: made.pageCount) }
    }
    made.write(to: pdf)
    let v = PDFDocView(pdf)
    window.contentView = v
    until(5) { v.doc != nil }
    if let d = v.doc, let a = d.page(at: 0), let b = d.page(at: 1), let c = d.page(at: 2) {
        let red = NSImage(size: NSSize(width: 40, height: 20), flipped: false) { r in NSColor.red.setFill(); r.fill(); return true }
        v.place(.rect, on: a, from: NSPoint(x: 20, y: 20), to: NSPoint(x: 90, y: 70), path: [])
        v.place(.arrow, on: a, from: NSPoint(x: 100, y: 100), to: NSPoint(x: 160, y: 140), path: [])
        v.place(.draw, on: a, from: .zero, to: .zero, path: [NSPoint(x: 10, y: 200), NSPoint(x: 40, y: 220), NSPoint(x: 80, y: 200)])
        v.place(.picture(red), on: a, from: NSPoint(x: 200, y: 300), to: NSPoint(x: 240, y: 320), path: [])
        v.setPages([c, a])
        v.rotate(c, 90)
        check(v.dirty, "a changed PDF has unsaved changes")
        var ok = false
        v.save { ok = $0 }
        check(ok && !v.dirty, "it saves")
        let r = PDFDocument(url: pdf)
        check(r?.pageCount == 2 && r?.page(at: 0)?.rotation == 90, "pages deleted, moved and turned")
        check(r?.page(at: 1)?.annotations.count == 4, "four marks are in the file: \(r?.page(at: 1)?.annotations.map { $0.type ?? "?" } ?? [])")
        let shot = r?.page(at: 1).map { PDFDocView.image($0, width: 300) }.flatMap { $0.png(NSSize(width: 300, height: 400)) }.flatMap { NSBitmapImageRep(data: $0) }
        let k = CGFloat(shot?.pixelsWide ?? 300) / 300, px = shot?.colorAt(x: Int(220 * k), y: Int(90 * k))?.usingColorSpace(.sRGB)
        check((px?.redComponent ?? 0) > 0.8 && (px?.greenComponent ?? 1) < 0.4, "the picture is drawn where it was put")
        v.undoManager?.undo()
        check(d.pageCount == 3 && d.page(at: 1) === b, "undo brings the pages back")
        v.undoManager?.redo()
        check(d.pageCount == 2, "redo")
    } else { check(false, "the PDF opens") }

    func js(_ w: WebDoc, _ s: String) -> Any? { var r: Any?, done = false; w.ask(s) { r = $0; done = true }; until(10) { done }; return r }
    func open(_ f: URL, _ ready: String) -> WebDoc {
        let w = WebDoc(f)
        window.contentView = w
        until(20) { js(w, ready) as? Bool == true }
        return w
    }
    print("== slides")
    let talk = dir.appendingPathComponent("made.deck.json")
    try? "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 16 9'><rect width='16' height='9' fill='#f00'><set attributeName='fill' to='#00f' begin='1.5s' fill='freeze'/></rect></svg>".write(to: dir.appendingPathComponent("move.svg"), atomically: true, encoding: .utf8)
    try? ##"{"schema":1,"title":"T","size":{"w":1600,"h":900},"theme":{"fonts":{},"colors":{"bg":"#FFFFFF","ink":"#000000","accent":"#1F7A5C"}},"slides":[{"id":"s1","elements":[{"id":"p","type":"image","src":"move.svg","x":0,"y":0,"w":1600,"h":900}]},{"id":"s2","elements":[]}]}"##.write(to: talk, atomically: true, encoding: .utf8)
    let slides = open(talk, "typeof deck !== 'undefined' && !!document.querySelector('#stage img')")
    /// What is mostly in the middle of the tab.
    func middle() -> String {
        var i: NSImage?, done = false
        slides.picture { i = $0; done = true }
        until(5) { done }
        guard let r = i?.tiffRepresentation.flatMap({ NSBitmapImageRep(data: $0) }), let c = r.colorAt(x: r.pixelsWide / 2, y: r.pixelsHigh / 2)?.usingColorSpace(.sRGB) else { return "nothing" }
        return c.redComponent > 0.7 && c.blueComponent < 0.4 ? "red" : c.blueComponent > 0.7 && c.redComponent < 0.4 ? "blue" : "\(c)"
    }
    until(4) { false }
    let ended = middle()
    _ = js(slides, "at = 1, refresh(), 1")
    until(0.3) { false }
    _ = js(slides, "at = 0, refresh(), 1")
    until(0.3) { false }
    let again = middle()
    until(2.5) { false }
    let last = middle()
    check(ended == "blue" && again == "red" && last == "blue", "an animated picture starts over when its slide comes back: \(ended), \(again), \(last)")
    print("== sheet")
    let csv = dir.appendingPathComponent("made.csv")
    // As Excel writes it here: semicolons, a decimal comma, Windows line ends.
    try? ("n;name;price\r\n" + (1...1500).map { "\($0);\"row; \($0)\";\($0),5" }.joined(separator: "\r\n") + "\r\n").write(to: csv, atomically: true, encoding: .utf8)
    let sheet = open(csv, "typeof S !== 'undefined' && S.sheets[0].rows.length > 0")
    check(js(sheet, "S.sheets[0].rows.length === 1501 && S.sheets[0].rows[1].c[1].v === 'row; 1' && document.querySelectorAll('*').length < 4000") as? Bool == true, "a CSV is read whole, and only what is on screen is drawn")
    func enter(_ r: Int, _ c: Int, _ t: String) { _ = js(sheet, "change(() => enter(cur, \(r), \(c), '\(t)')), 1") }
    enter(1, 1, "changed")
    until(3) { sheet.dirty }
    check(sheet.dirty, "a changed sheet has unsaved changes")
    var saved: Bool?
    sheet.save { saved = $0 }
    until(10) { saved != nil }
    let lines = ((try? String(contentsOf: csv, encoding: .utf8)) ?? "").components(separatedBy: "\r\n")
    check(saved == true && !sheet.dirty && lines.count == 1502 && lines[1] == "1;changed;1,5" && lines[2] == "2;\"row; 2\";2,5", "it saves, and the rest of the file is as it was: \(lines.prefix(3))")

    // The same as an Excel file, read back by the kit.
    let excel = dir.appendingPathComponent("out.made.xlsx")
    let why = (js(sheet, "JSON.stringify({ book: payload() })") as? String).flatMap { m in (try? Sheet.open(csv).get()).flatMap { Sheet.write(m, $0, to: excel) } }
    let read = (try? Sheet.values(excel).get())?.first?.rows ?? []
    check(why == nil && read.count == 1501 && read.dropFirst().first.map { "\($0)" } == "[1, changed, 1.5]", "a CSV becomes an Excel file: \(why ?? "\(read.prefix(2))")")

    // Closing with changes nobody saved: the question, answered by its buttons.
    func settle(_ button: String) -> Bool? {
        sheet.dirty = true
        let t = Timer(timeInterval: 0.2, repeats: false) { _ in
            func press(_ v: NSView) { if let b = v as? NSButton, b.title == button { b.performClick(nil) } else { v.subviews.forEach(press) } }
            NSApp.modalWindow?.contentView.map(press)
        }
        RunLoop.main.add(t, forMode: .modalPanel)
        var r: Bool?
        Documents.settle([sheet], in: nil) { r = $0 }
        until(10) { r != nil }
        return r
    }
    check(settle("Cancel") == false && sheet.dirty, "Cancel keeps the tab and its changes")
    check(settle("Don't Save") == true, "Don't Save lets it close")
    enter(2, 1, "kept")
    check(settle("Save") == true && text(csv).contains("kept"), "Save writes the file, then lets it close")
    for f in ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []).filter({ $0.pathExtension == "xlsx" && !$0.lastPathComponent.hasPrefix("out") }) {
        print("== \(f.lastPathComponent)")
        func cells() -> String { ((try? Sheet.values(f).get()) ?? []).map { "\($0.name): \($0.rows)" }.joined(separator: "\n") }
        let before = cells(), w = open(f, "typeof S !== 'undefined' && S.sheets.length > 0")
        check(!before.isEmpty && js(w, "S.sheets.length > 0") as? Bool == true && !w.dirty, "it opens, and nothing counts as changed")
        let mark = "zqx" + UUID().uuidString.prefix(6)
        _ = js(w, "change(() => enter(0, 60, 3, '\(mark)')), 1")
        until(3) { w.dirty }
        var ok: Bool?
        w.save { ok = $0 }
        until(20) { ok != nil }
        let after = cells()
        check(ok == true && after.contains(mark), "it saves")
        _ = js(w, "change(() => enter(0, 60, 3, '')), 1")
        until(3) { w.dirty }
        ok = nil
        w.save { ok = $0 }
        until(20) { ok != nil }
        func bare(_ s: String) -> String { s.replacingOccurrences(of: #"(, |^)?(<null>|\[\])"#, with: "", options: .regularExpression) }
        check(ok == true && bare(cells()) == bare(before), "and nothing else changed")
        var pages: Data?, drawn = false
        if case .success(let o) = Sheet.open(f), let m = (js(w, "JSON.stringify({ state: { S: { ...S, ops: [] }, looks, cur }, ...paper() })") as? String).flatMap({ parseJSON($0) as? J }) {
            var keep: DeckRenderer?
            Sheet.pdf(m, o, file: f, keep: { keep = $0 }) { pages = $0; drawn = true }
            until(30) { drawn }
            _ = keep
        }
        let doc = pages.flatMap { PDFDocument(data: $0) }
        try? pages?.write(to: f.deletingPathExtension().appendingPathExtension("out.pdf"))
        check((doc?.pageCount ?? 0) > 0 && (doc?.string ?? "").count > 20, "it prints: \(doc?.pageCount ?? 0) pages")
    }
    let rtf = dir.appendingPathComponent("old.rtf")
    try? "{\\rtf1\\ansi Old {\\b words}\\par}".write(to: rtf, atomically: true, encoding: .utf8)
    let old = open(rtf, "!!document.querySelector('#body p')")
    check(js(old, "fixed && document.querySelector('#body').textContent.includes('Old words')") as? Bool == true, "an .rtf opens for reading")

    for f in ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []).filter({ $0.pathExtension == "docx" }) {
        print("== \(f.lastPathComponent)")
        let mark = "zqx" + UUID().uuidString.prefix(6)
        func words() -> String { Word.lines((parseJSON((try? Word.read(f, media: nil).get().json) ?? "") as? J)?.objs("blocks") ?? []).joined(separator: "\n") }
        let before = words(), w = open(f, "typeof doc !== 'undefined' && !rest.length && !!document.querySelector('#body p')")
        guard js(w, "!!document.querySelector('#body p')") as? Bool == true else { check(false, "it opens in the editor"); continue }
        check(js(w, "all(), dump(body()).every(b => b.same)") as? Bool == true, "nothing counts as changed when it opens")
        _ = js(w, "(() => { const p = [...document.querySelectorAll('#body > p')].find(p => p.textContent.trim() && !p.classList.contains('lock')); before(); p.append('\(mark)'); changed(); return 1; })()")
        until(3) { w.dirty }
        var ok: Bool?
        w.save { ok = $0 }
        until(15) { ok != nil }
        let after = words()
        check(ok == true && !w.dirty && after.contains(mark), "it saves")
        check(after.replacingOccurrences(of: mark, with: "") == before, "and nothing else changed")
        // The editor's own commands, then what a fresh reading of the file says about them.
        var comments: [DocComment] = []
        DocView.onComment = { comments.append($0) }
        _ = js(w, """
        (() => {
          const pick = (n, o, m, e) => { const r = document.createRange(); r.setStart(n, o); r.setEnd(m, e); const g = getSelection(); g.removeAllRanges(); g.addRange(r); };
          const add = t => { const p = para({ s: doc.normal, runs: [{ r: 0, t }] }); body().append(p); return p; }, text = p => { const w = document.createTreeWalker(p, 4); return w.nextNode(); };
          before(); const a = add('BoldHere stays'), b = add('Turned into a heading'), c = add('first item'), d = add('second item'), e = add('oldword here'), f = add('undone'); changed();
          pick(text(a), 0, text(a), 8); flip('b');
          pick(text(b), 0, text(b), 1); style(Object.keys(styles).find(k => styles[k].level === 1));
          pick(text(c), 0, text(d), 3); list('bullet');
          pick(text(e), 0, text(e), 1); newTable(2, 3); getSelection().anchorNode.prepend('cell one'); changed();
          document.body.classList.add('finding'); document.querySelector('#q').value = 'oldword'; search(); document.querySelector('#w').value = 'newword'; [...document.querySelectorAll('#find button')].find(b => /all/i.test(b.textContent + b.title)).click();
          pick(text(f), 0, text(f), 6); change(() => f.remove()); travel(undo, redo);
          const g = [...document.querySelectorAll('#body p')].find(p => p.textContent === 'newword here'); pick(text(g), 0, text(g), 7);
          comment({ target: g, clientX: 0, clientY: 0 }); const t = document.querySelector('textarea'); t.value = 'Say more'; t.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true })); return 1;
        })()
        """)
        until(10) { !comments.isEmpty && !w.dirty }
        check(comments.first?.quote == "newword" && comments.first?.text == "Say more" && comments.first?.place.hasPrefix("Paragraph") == true, "a comment goes to the message box: \(comments.first?.place ?? "-")")
        let now = (parseJSON((try? Word.read(f, media: nil).get().json) ?? "") as? J)?.objs("blocks") ?? [], all = Word.lines(now)
        func has(_ l: String) -> Bool { all.contains(l) }
        check(has("BoldHere stays") && now.contains { b in b.objs("runs").count > 1 && b.objs("runs")[0].str("t") == "BoldHere" }, "bold on part of a paragraph")
        check(has("## Turned into a heading"), "a heading")
        check(has("- first item") && has("- second item"), "a list")
        check(all.contains { $0.hasPrefix("| cell one |") }, "a table")
        check(has("newword here") && !has("oldword here"), "find and replace")
        check(has("undone"), "undo")
        var pages: Data?, end = false
        w.pages { pages = $0; end = true }
        until(30) { end }
        let p = pages.flatMap { PDFDocument(data: $0) }
        try? pages?.write(to: f.deletingPathExtension().appendingPathExtension("out.pdf"))
        check((p?.pageCount ?? 0) > 0 && (p?.string ?? "").filter { !$0.isWhitespace }.contains(mark), "it prints: \(p?.pageCount ?? 0) pages")
    }
    print("== long documents")
    func time(_ f: URL, _ what: String, _ ready: (DocView) -> Bool) {
        let t = Date(), v = Documents.view(f)
        window.contentView = v
        until(20) { ready(v) }
        let s = Date().timeIntervalSince(t)
        check(ready(v) && s < 3, String(format: "%@ is on screen in %.2f s", what, s))
    }
    let long = PDFDocument(), page = made.page(at: 0)
    for _ in 0..<1000 { if let p = page?.copy() as? PDFPage { long.insert(p, at: long.pageCount) } }
    let longPDF = dir.appendingPathComponent("long.pdf")
    long.write(to: longPDF)
    time(longPDF, "a PDF of 1000 pages") { ($0 as? PDFDocView)?.pdf.currentPage != nil }
    let html = "<h1>Long</h1>" + (1...4000).map { "<p>Paragraph \($0) with <b>bold</b> words, and enough of them to fill a line or two of the page it is on.</p>" }.joined()
    let source = dir.appendingPathComponent("long.html"), longWord = dir.appendingPathComponent("long.docx")
    try? html.write(to: source, atomically: true, encoding: .utf8)
    runSync("/usr/bin/textutil", ["-convert", "docx", "-output", longWord.path, source.path])
    var firstCount = 0
    time(longWord, "a Word file of 4000 paragraphs") { v in firstCount = js(v as! WebDoc, "typeof rest !== 'undefined' && document.querySelectorAll('#body p').length") as? Int ?? 0; return firstCount > 0 }
    check(firstCount < 4001, "it opens with its first \(firstCount) paragraphs; the rest follow")
    for f in [longPDF, source, longWord] { try? FileManager.default.removeItem(at: f) }
    print(failures == 0 ? "PASS" : "FAILED: \(failures)")
    exit(failures == 0 ? 0 : 1)
}

// ---------------------------------------------------------------------------
// `Mieru --window-test`: a panel dragged as wide as it goes, beside content that has no room.
// ---------------------------------------------------------------------------

func runWindowTest() -> Never {
    _ = NSApplication.shared
    setvbuf(stdout, nil, _IOLBF, 0)
    // The window keeps its frame in the preferences: never in the installed app's.
    guard Bundle.main.bundleIdentifier != "app.dsh.native" else { print("Not with the installed app's preferences."); exit(2) }
    var failures = 0
    func check(_ ok: Bool, _ what: String) { print(ok ? "  ok   \(what)" : "  FAIL \(what)"); if !ok { failures += 1 } }
    func until(_ s: Double, _ ready: () -> Bool) { let end = Date().addingTimeInterval(s); while !ready(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) } }
    let mw = MainWindow()
    let word = String(repeating: "wide", count: 40)
    let nine = Array(repeating: word, count: 9).joined(separator: " | ")
    let table = "| \(nine) |\n|" + String(repeating: "---|", count: 9) + "\n| \(nine) |"
    let m9 = SessionModel(api: nil, sessionId: "w")
    for (i, t) in ["A question " + word, "# \(word)\n\n\(table)\n\n```swift\nlet a = 1 // \(word)\n```"].enumerated() {
        let body: J = ["content": [["type": "text", "text": t]]], data: J = i == 0 ? body : ["message": body]
        let e: J = ["seq": i + 1, "type": i == 0 ? "user/message" : "assistant/message", "time": 1.0, "data": data]
        m9.feed(["type": "event", "event": e])
    }
    if let e = NSEvent.enterExitEvent(with: .mouseEntered, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: mw.window.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil) {
        mw.rightHandle.mouseEntered(with: e)
        let held = !mw.window.isMovable
        mw.rightHandle.mouseExited(with: e)
        check(held && mw.window.isMovable, "the window holds still while the pointer is on a panel's edge")
    }
    // Two messages with one id once took the app down.
    let twin = m9.items()
    mw.transcript.show(twin + twin.reversed() + twin, hasMore: false, loadEarlier: nil)
    check(true, "a message listed twice is shown once")
    // Pasted pictures wait in the message box: they once pushed the window off the screen.
    mw.composer.isHidden = false
    for i in 0..<7 { mw.composer.attachImage(Data(), name: "Pasted image \(i) with a long name.png", type: "image/png") }
    for size in [NSSize(width: 1100, height: 700), NSSize(width: 1280, height: 800)] {
        mw.window.setFrame(NSRect(origin: NSPoint(x: 100, y: 100), size: size), display: false)
        mw.transcript.show(m9.items(), hasMore: false, loadEarlier: nil)
        until(0.5) { false }
        var worst: CGFloat = 0, out: CGFloat = 0
        for dx in Array(repeating: CGFloat(-60), count: 14) + Array(repeating: 45, count: 14) + Array(repeating: -90, count: 9) {
            mw.resizePanel(side: false, by: dx)
            mw.window.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            worst = max(worst, abs(mw.window.frame.width - size.width))
            out = max(out, mw.rightPanel.convert(mw.rightPanel.bounds, to: nil).maxX - size.width)
        }
        check(worst < 1 && out < 1, "dragging the side panel keeps a \(Int(size.width)) wide window: it grew by \(worst), the panel left it by \(out); panel \(mw.rightPanel.frame.width)")
    }
    // Paging up through a long session once shrank the chat column to 200 points for good.
    let long = SessionModel(api: nil, sessionId: "long")
    for i in 0..<60 {
        let text = i % 2 == 0 ? "Question \(i): how does the parser handle nested input, and what should change?"
            : "## Result\n\nThe parser walks the input **once**. See `parse()`.\n\n- Reads a token\n- Pops on close\n\n```swift\nlet depth = 0\n```\n\n| Case | Before | After |\n|---|---|---|\n| small | 12 ms | 3 ms |"
        let content: [J] = [["type": "text", "text": text]]
        let data: J = i % 2 == 0 ? ["id": "m\(i)", "source": ["kind": "user"], "content": content] : ["message": ["content": content] as J]
        long.feed(["type": "event", "event": ["seq": i + 1, "type": i % 2 == 0 ? "user/message" : "assistant/message", "time": 1.0, "data": data] as J])
    }
    let pages = long.items()
    var narrowed: [String] = []
    for turns in stride(from: 3, through: 30, by: 3) {
        mw.transcript.show(Array(pages.suffix(turns * 2)), hasMore: false, loadEarlier: nil)
        mw.window.layoutIfNeeded()
        until(0.1) { false }
        var rows: [NSView] = [mw.transcript]
        while let v = rows.first, !(v is RowView) { rows.removeFirst(); rows += v.subviews }
        let column = rows.first?.frame.width ?? 0, wanted = min(780, mw.transcript.frame.width - 56)
        if abs(column - wanted) > 1 { narrowed.append("\(turns) turns: \(Int(column)) of \(Int(wanted))") }
    }
    check(narrowed.isEmpty, "the chat column keeps its width as older messages load \(narrowed)")

    // Rows far from the screen keep their height, not their contents.
    let clip = mw.transcript.scroll.contentView, doc = mw.transcript.scroll.documentView!
    var list: [RowView] = [], queue: [NSView] = [doc]
    while !queue.isEmpty { let v = queue.removeFirst(); if let r = v as? RowView { list.append(r) } else { queue += v.subviews } }
    func at(_ r: RowView) -> NSRect { r.convert(r.bounds, to: doc) }
    list.sort { at($0).minY < at($1).minY }
    func go(_ y: CGFloat) { clip.scroll(to: NSPoint(x: 0, y: y)); mw.transcript.scroll.reflectScrolledClipView(clip); until(0.05) { false } }
    func blank() -> Int { list.filter { at($0).intersects(clip.bounds) && $0.subviews.isEmpty }.count }
    mw.transcript.scrollToEnd(); until(0.1) { false }
    let released = list.filter { $0.asleep }.count, tall = doc.frame.height
    check(released > list.count / 2 && blank() == 0, "rows far from the screen are released \(released) of \(list.count)")
    var empties = 0
    for y in [-8, tall / 2, tall / 4, tall - clip.bounds.height] as [CGFloat] { go(y); empties += blank() }
    check(empties == 0 && abs(doc.frame.height - tall) < 1, "a jump anywhere shows full rows, at the same length \(empties) \(Int(doc.frame.height - tall))")
    let frame = mw.window.frame
    mw.window.setFrame(NSRect(x: frame.minX, y: frame.minY, width: frame.width - 300, height: frame.height), display: false)
    mw.window.layoutIfNeeded()
    mw.transcript.scrollToEnd(); until(0.1) { false }
    var jumps = 0, steps = 0
    while clip.bounds.minY > 130, steps < 120, let ref = list.first(where: { !$0.asleep && at($0).minY >= clip.bounds.minY }) {
        let was = at(ref).minY - clip.bounds.minY
        go(clip.bounds.minY - 120)
        if abs(at(ref).minY - clip.bounds.minY - was - 120) > 2 || blank() > 0 { jumps += 1 }
        steps += 1
    }
    check(jumps == 0 && steps > 20, "scrolling up after a resize does not jump or blank \(jumps) of \(steps), column \(Int(list.last?.frame.width ?? 0))")
    mw.window.setFrame(frame, display: false); mw.window.layoutIfNeeded()
    // Pictures: the arrows follow what the session made, not the folder; zoom and fit.
    let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mieru-pictures-\(ProcessInfo.processInfo.processIdentifier)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let shots = ["a", "b", "c"].map { dir.appendingPathComponent($0 + ".png").path }
    for (i, f) in shots.enumerated() {
        let r = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1600 + i, pixelsHigh: 900, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        try? r?.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: f))
    }
    var made = Item(id: "t1", kind: .tool, seq: 1), sent = Item(id: "u1", kind: .user, seq: 2)
    made.args = ["path": "c.png", "out": shots[0]]
    sent.attachments = [["block": "image", "path": shots[1]]]
    let groups = Pictures.of([made, sent]) { $0.hasPrefix("/") ? $0 : dir.appendingPathComponent($0).path }
    check(groups == [[Pictures.plainPath(shots[2]), Pictures.plainPath(shots[0])], [Pictures.plainPath(shots[1])]], "pictures of a session, in its order: \(groups)")
    check(Pictures.around(Pictures.plainPath(shots[1])).count == 3, "one from elsewhere goes with its folder")
    let v = PictureView(path: shots[0])
    mw.window.contentView?.addSubview(v)
    v.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
    until(5) { v.image != nil && v.zoom < 1 }
    v.layoutSubtreeIfNeeded()
    check(v.image?.size.width == 1600 && abs(v.zoom - 0.5) < 0.01, "a large picture fits: \(v.zoom)")
    v.zoom(by: 1.25)
    let near = v.zoom
    v.toggle(nil)
    check(abs(near - 0.625) < 0.01 && abs(v.zoom - 0.5) < 0.01, "it zooms, and fits again")
    v.toggle(nil)
    check(v.zoom == 1, "then its own size")
    v.go(1); v.go(1); v.go(1)
    until(5) { v.image?.size.width == 1602 }
    v.layoutSubtreeIfNeeded()
    check(v.at == 2 && v.image?.size.width == 1602 && v.zoom < 0.51, "the arrows stop at the last one, which fits")
    v.removeFromSuperview()
    try? FileManager.default.removeItem(at: dir)
    print(failures == 0 ? "PASSED" : "FAILED \(failures)")
    exit(failures == 0 ? 0 : 1)
}
