// `Mieru --backend-test <folder> [prompt]`: drives the backend the way the window does,
// without a window, and checks what comes back. Approvals are allowed automatically.
// Point it at a test Ante home and a fake model with ANTE_HOME, MIERU_DATA, MIERU_SUPPORT,
// DEEPSEEK_BASE_URL and DEEPSEEK_API_KEY.

import AppKit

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

    // Approvals: allow every one.
    var asked = 0
    _ = api.stream("$events") { v in
        guard let f = v as? J, f.str("type") == "waterfall", let eid = f.str("eventId") else { return }
        asked += 1
        print("  approval: \(f.at("request.toolName") ?? "")")
        api.call("$events/result", ["clientId": "mieru", "eventId": eid, "outcome": ["kind": "result", "value": "allowed-once"] as J])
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
        api.call("session/prompt", ["request": ["sessionId": id, "mode": "queue", "content": [["type": "text", "text": text]]] as J]) { r in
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
                                                                              turns: { turnEnds[sid] ?? 0 }, asked: { asked }, records: { records[sid] ?? [] })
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
    print("== styled spreadsheet")
    step { next in
        let dir = NSTemporaryDirectory() + "mieru-xlsx-test-" + UUID().uuidString
        let fm = FileManager.default
        func put(_ rel: String, _ text: String) {
            let p = dir + "/" + rel
            try? fm.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try? text.write(toFile: p, atomically: false, encoding: .utf8)
        }
        put("[Content_Types].xml", #"<?xml version="1.0" encoding="UTF-8"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/></Types>"#)
        put("xl/workbook.xml", #"<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Sales" sheetId="1" r:id="rId1"/></sheets></workbook>"#)
        put("xl/_rels/workbook.xml.rels", #"<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/></Relationships>"#)
        put("xl/styles.xml", #"<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><numFmts count="1"><numFmt numFmtId="164" formatCode="&quot;Rp &quot;#,##0"/></numFmts><fonts count="2"><font><sz val="11"/><name val="Calibri"/></font><font><b/><sz val="14"/><color rgb="FFFFFFFF"/><name val="Calibri"/></font></fonts><fills count="3"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill><fill><patternFill patternType="solid"><fgColor theme="4"/></patternFill></fill></fills><borders count="2"><border/><border><bottom style="medium"><color rgb="FF000000"/></bottom></border></borders><cellXfs count="4"><xf/><xf fontId="1" fillId="2" borderId="1" applyFont="1"><alignment horizontal="center"/></xf><xf numFmtId="164" applyNumberFormat="1"/><xf numFmtId="14" applyNumberFormat="1"/></cellXfs></styleSheet>"#)
        put("xl/worksheets/sheet1.xml", #"<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><cols><col min="1" max="1" width="24" customWidth="1"/></cols><sheetData><row r="1" ht="24" customHeight="1"><c r="A1" s="1" t="inlineStr"><is><t>Quarterly sales</t></is></c></row><row r="2"><c r="A2" s="2"><v>1250000</v></c><c r="B2" s="3"><v>46023</v></c></row></sheetData><mergeCells count="1"><mergeCell ref="A1:C1"/></mergeCells></worksheet>"#)
        let file = dir + ".xlsx"
        _ = runSync("/bin/sh", ["-c", "cd '\(dir)' && /usr/bin/zip -qrX '\(file)' '[Content_Types].xml' xl"])
        defer { try? fm.removeItem(atPath: dir); try? fm.removeItem(atPath: file) }
        let book = (try? Kit.sheetRead(file).get()).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? J ?? [:]
        let sheet = book.objs("sheets").first ?? [:]
        let css = (book["css"] as? [String]) ?? []
        check(book.bool("styled"), "a formatted workbook is read with its look")
        check(css.count == 4 && css[1].contains("font-weight:700") && css[1].contains("background:#4472C4") && css[1].contains("border-bottom:2px solid #000000") && css[1].contains("text-align:center"),
              "bold, theme fill, border and centring become CSS: \(css.count > 1 ? css[1] : "-")")
        let text = sheet["text"] as? [[Any]] ?? []
        check(text.count > 1 && (text[1].first as? String) == "Rp 1,250,000", "a number shows in its own format: \(text.count > 1 ? "\(text[1].first ?? "-")" : "-")")
        check(text.count > 1 && text[1].count > 1 && (text[1][1] as? String) == "01/01/2026", "a date shows as a date: \(text.count > 1 && text[1].count > 1 ? "\(text[1][1])" : "-")")
        check((sheet["merges"] as? [[Int]]) == [[0, 0, 0, 2]], "merged cells are kept")
        check(((sheet["cols"] as? [J])?.first?["width"] as? Double) == 24, "column widths are kept")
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
                                try? FileManager.default.removeItem(atPath: outside)
                                let inside = (folder as NSString).appendingPathComponent("inside.txt")
                                hooks.prompt("Run: touch '\(inside)'")
                                hooks.afterTurns(n + 4) {
                                    check(FileManager.default.fileExists(atPath: inside), "Workspace Write: a command can write inside the folder")
                                check(hooks.asked() == before, "Auto Mode: commands in the sandbox run without asking")
                                check(SessionHost.risky("git push origin main") && SessionHost.risky("rm -rf build") && !SessionHost.risky("npm test"), "risky commands still ask")
                                    try? FileManager.default.removeItem(atPath: inside)
                                    next()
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
