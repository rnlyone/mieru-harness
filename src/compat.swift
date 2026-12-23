// The dsh 1.4 settings, provider and plugin calls, answered from Ante, so that the
// Settings and Plugins windows of Mieru 1.4 work unchanged.
//
//   settings/describe, settings/mutate, settings/update
//       Sections built from Ante's settings.json, plus Mieru's own: the default model,
//       the default access, DeepSeek, and the providers added in Settings.
//   llm/listConfigurableProviders, llm/discoverModels
//       Ante's provider catalog; providers added with "Other…" go into ANTE_HOME/catalog.json.
//   pluginManager/*, pluginRegistryProbe/fastest
//       Bundles are skills (SKILL.md folders), plugins are MCP servers.

import AppKit

/// ANTE_HOME/catalog.json, merged by Ante over its built-in catalog.
enum CatalogFile {
    static var path: String { AnteEngine.home() + "/catalog.json" }
    static func read() -> J { JSONFile.read(path) as? J ?? [:] }
    static func update(_ change: (inout J) -> Void) {
        var c = read()
        change(&c)
        JSONFile.write(path, c)
        AnteCatalog.reload()
    }

    /// What dsh 1.4 offered for DeepSeek: V4 Pro beside Flash, High thinking by default.
    static func ensureDefaults() {
        let c = read()
        let models = (c.at("providers.deepseek.preferred_models") as? [J]) ?? []
        guard !models.contains(where: { $0.str("id") == "deepseek-v4-pro" }) else { return }
        update { c in
            var providers = c.obj("providers") ?? [:]
            var ds = providers.obj("deepseek") ?? [:]
            var list = (ds["preferred_models"] as? [J]) ?? []
            if !list.contains(where: { $0.str("id") == "deepseek-flash" }) {
                list.append(["id": "deepseek-flash", "effort": "high"])
            }
            list.append(["id": "deepseek-v4-pro", "description": "DeepSeek V4 Pro: stronger agentic coding, knowledge and difficult reasoning",
                         "effort": "high", "max_tokens": 384000, "context_limit": 1000000, "compact_at": 600000])
            ds["preferred_models"] = list
            providers["deepseek"] = ds
            c["providers"] = providers
        }
    }
}

/// How the model menu names DeepSeek's models and thinking levels (as dsh 1.4 did).
enum DeepSeekModels {
    static let names = ["deepseek-flash": "DeepSeek-V4.1-Flash", "deepseek-v4-pro": "DeepSeek-V4-Pro"]
    /// Ante sends DeepSeek "thinking disabled" for min, and reasoning_effort high or max.
    static let efforts: [J] = [
        ["id": "min", "name": "Off", "description": "Use for simple tasks that do not need reasoning."],
        ["id": "high", "name": "High", "description": "The default balance for most tasks."],
        ["id": "max", "name": "Max", "description": "Reserve for the hardest quality-first tasks."],
    ]
    static let generic = ["low", "medium", "high", "xhigh", "max"]
    static func effortName(_ id: String) -> String {
        switch id {
        case "min": return "Minimal"
        case "xhigh": return "Extra High"
        default: return humanize(id)
        }
    }
}

// ---------------------------------------------------------------------------
// Settings sections, described as dsh described them (a schema and a value)
// ---------------------------------------------------------------------------

private final class Schema {
    var refs: J = [:]
    private var n = 0
    func add(_ node: J) -> Int { n += 1; refs["\(n)"] = node; return n }
    func bool(_ d: Bool) -> Int { add(["type": "boolean", "meta": ["default": d] as J]) }
    func string(_ d: String? = nil) -> Int { add(["type": "string", "meta": (d.map { ["default": $0] } ?? [:]) as J]) }
    func number(_ d: Int? = nil, min: Int? = nil) -> Int {
        var m: J = [:]
        if let d = d { m["default"] = d }
        if let v = min { m["min"] = v }
        return add(["type": "number", "meta": m])
    }
    func choice(_ values: [String], _ d: String? = nil) -> Int {
        let ids = values.map { add(["type": "const", "value": $0]) }
        return add(["type": "union", "list": ids, "meta": (d.map { ["default": $0] } ?? [:]) as J])
    }
    func json() -> Int { add(["type": "unknown"]) }
    func object(_ fields: [(String, Int)]) -> Int {
        var d: J = [:]
        for (k, v) in fields { d[k] = v }
        return add(["type": "object", "dict": d])
    }
}

private enum Kind { case bool(Bool), string, number, choice([String], String), json }

/// A section kept in Ante's settings.json: its keys and how each is edited.
private struct AnteSection {
    let ns: String
    let keys: [(String, Kind)]
}

private let anteSections: [AnteSection] = [
    AnteSection(ns: "prompt", keys: [("system_prompt", .string), ("append_system_prompt", .string),
                                     ("prompt_level", .choice(["full", "short", "min"], "full"))]),
    AnteSection(ns: "tools", keys: [("tools", .json), ("include_tools", .json), ("exclude_tools", .json),
                                    ("max_concurrent_subagents", .number)]),
    AnteSection(ns: "skills", keys: [("skills", .bool(true)), ("include_skills", .json), ("exclude_skills", .json)]),
    AnteSection(ns: "sessions", keys: [("auto_compact", .bool(true)), ("auto_memory", .bool(false)), ("session_save", .bool(true))]),
    AnteSection(ns: "permission-rules", keys: [("permissions", .json)]),
    AnteSection(ns: "mcp-servers", keys: [("mcp_servers", .json), ("disabled_mcp_servers", .json)]),
    AnteSection(ns: "model-effort", keys: [("model_effort", .json)]),
    AnteSection(ns: "hooks", keys: [("hooks", .json)]),
]

/// Applies dsh's {op, path, value} edits to a value.
private func applyOps(_ value: J, _ ops: [J]) -> J {
    func put(_ node: Any?, _ path: ArraySlice<String>, _ v: Any?) -> Any? {
        guard let k = path.first else { return v }
        var d = node as? J ?? [:]
        let child = put(d[k], path.dropFirst(), v)
        if child == nil { d[k] = nil } else { d[k] = child }
        return d
    }
    var out: Any? = value
    for op in ops {
        let path = (op["path"] as? [Any] ?? []).map { "\($0)" }
        let v: Any? = op.str("op") == "unset" ? nil : (op["value"] ?? NSNull())
        out = put(out, path[...], v is NSNull ? nil : v)
    }
    return out as? J ?? [:]
}

// ---------------------------------------------------------------------------

final class Compat {
    unowned let backend: Backend
    private var revision = 1
    private var installs: [String: Process] = [:]

    init(_ backend: Backend) {
        self.backend = backend
        CatalogFile.ensureDefaults()
    }

    /// Handles a dsh call this file knows; false for any other.
    func call(_ method: String, _ args: J, _ done: @escaping (Result<Any, APIError>) -> Void) -> Bool {
        let ok: (Any) -> Void = { done(.success($0)) }
        let fail: (String, String) -> Void = { done(.failure(APIError(code: $0, message: $1))) }
        switch method {
        case "settings/describe":
            ok(["namespaces": namespaces()] as J)
        case "settings/mutate":
            save(args.str("ns") ?? "", ops: args.objs("ops"), done)
        case "settings/update":
            let patch = args.obj("patch") ?? [:]
            save(args.str("ns") ?? "", ops: patch.map { ["op": "set", "path": [$0.key], "value": $0.value] as J }, done)
        case "llm/listConfigurableProviders":
            ok(configurableProviders())
        case "llm/discoverModels":
            discoverModels(args.obj("request") ?? [:], done)
        case "account/getProfile":
            ok(["name": "Antix", "contact": "Signed in through the engine"] as J)
        case "pluginManager/listBundles":
            ok(bundles())
        case "pluginManager/setBundleEnabled":
            let name = args.str("name") ?? ""
            let on = args.bool("enabled")
            AnteSettings.update { s in
                var ex = (s["exclude_skills"] as? [String]) ?? []
                ex.removeAll { $0 == name }
                if !on { ex.append(name) }
                s["exclude_skills"] = ex.isEmpty ? nil : ex
            }
            pluginsChanged(); ok(["application": "immediate"] as J)
        case "pluginManager/removeBundle":
            guard let b = bundles().first(where: { $0.str("name") == args.str("name") }), b.bool("removable"), let path = b.str("path") else {
                fail("read-only", "This skill can't be removed here."); return true
            }
            do { try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil) }
            catch { fail("remove-failed", error.localizedDescription); return true }
            pluginsChanged(); ok(["application": "immediate"] as J)
        case "pluginManager/listPlugins":
            ok(mcpServers())
        case "pluginManager/setPluginEnabled":
            let id = args.str("id") ?? ""
            guard id != "mieru" else { fail("read-only", "Mieru's own server is always on."); return true }
            let on = args.bool("enabled")
            AnteSettings.update { s in
                var off = (s["disabled_mcp_servers"] as? [String]) ?? []
                off.removeAll { $0 == id }
                if !on { off.append(id) }
                s["disabled_mcp_servers"] = off.isEmpty ? nil : off
            }
            pluginsChanged(); ok(["application": "immediate"] as J)
        case "pluginManager/inspect":
            inspect(args.str("spec") ?? "", done)
        case "pluginManager/installBundle":
            install(args.str("spec") ?? "", id: args.obj("options")?.str("requestId") ?? UUID().uuidString, done)
        case "pluginManager/cancelInstall":
            installs[args.str("requestId") ?? ""]?.terminate()
            ok([:] as J)
        case "pluginManager/registries":
            ok(["npm": "https://registry.npmjs.org", "skillFolders": skillDirs().map { $0.path }, "mcpConfig": AnteEngine.home() + "/mcp.json"] as J)
        case "pluginManager/listVersionExemptions":
            ok([] as [Any])
        case "pluginRegistryProbe/fastest":
            fastestRegistry(done)
        default:
            return false
        }
        return true
    }

    // -- settings ------------------------------------------------------------------------

    private var providersFile: String { backend.data + "/providers.json" }
    private func storedProviders() -> J { JSONFile.read(providersFile) as? J ?? [:] }

    /// Providers in use: the ones added in Settings, plus any with a key or a sign-in.
    private func providerProfiles() -> J {
        var out = storedProviders()
        for p in AnteCatalog.providers {
            let id = p.str("id") ?? ""
            guard id != "deepseek", out[id] == nil, backend.providerConfigured(p) else { continue }
            out[id] = [:] as J
        }
        for (id, v) in out {
            guard var prof = v as? J, prof["baseURL"] == nil, let p = AnteCatalog.provider(id), let k = AnteCatalog.keyName(p) else { continue }
            prof["apiKeyEnv"] = k
            out[id] = prof
        }
        return out
    }

    private func namespace(_ ns: String, _ schema: Schema, root: Int, value: J, applies: String = "immediate") -> J {
        ["ns": ns, "revision": revision, "applies": applies, "schema": ["uid": root, "refs": schema.refs] as J,
         "value": value, "user": value, "secrets": [] as [J]]
    }

    private func namespaces() -> [J] {
        var out: [J] = []
        let settings = AnteSettings.read()

        var s = Schema()
        var root = s.object([("provider", s.string()), ("model", s.string())])
        let d = backend.defaultModel
        out.append(namespace("agent-default-model", s, root: root, value: ["provider": d.provider, "model": d.model]))

        s = Schema()
        root = s.object([("defaultPreset", s.choice(Sandbox.all, Sandbox.workspace)), ("defaultApproval", s.choice(Access.all, Access.auto))])
        out.append(namespace("permission", s, root: root, value: ["defaultPreset": backend.defaultSandbox, "defaultApproval": backend.defaultAccess]))

        s = Schema()
        root = s.object([("baseURL", s.string("https://api.deepseek.com")), ("reasoningEffort", s.choice(["off", "high", "max"], "high"))])
        var ds: J = [:]
        if let u = CatalogFile.read().at("providers.deepseek.base_url") as? String { ds["baseURL"] = u }
        if let e = (settings["model_effort"] as? J)?.str("deepseek-flash") { ds["reasoningEffort"] = e == "min" || e == "low" ? "off" : e == "max" ? "max" : "high" }
        out.append(namespace("llm-deepseek", s, root: root, value: ds))

        s = Schema()
        root = s.object([("providers", s.json())])
        out.append(namespace("llm-pi-ai", s, root: root, value: ["providers": providerProfiles()]))

        for sec in anteSections {
            s = Schema()
            var fields: [(String, Int)] = []
            var value: J = [:]
            for (k, kind) in sec.keys {
                switch kind {
                case .bool(let d): fields.append((k, s.bool(d)))
                case .string: fields.append((k, s.string()))
                case .number: fields.append((k, s.number(min: 0)))
                case .choice(let v, let d): fields.append((k, s.choice(v, d)))
                case .json: fields.append((k, s.json()))
                }
                if let v = settings[k] { value[k] = v }
            }
            out.append(namespace(sec.ns, s, root: s.object(fields), value: value))
        }
        return out
    }

    private func save(_ ns: String, ops: [J], _ done: @escaping (Result<Any, APIError>) -> Void) {
        revision += 1
        let current = namespaces().first { $0.str("ns") == ns }?.obj("value") ?? [:]
        let v = applyOps(current, ops)
        switch ns {
        case "agent-default-model":
            backend.defaultModel = (v.str("provider") ?? "deepseek", v.str("model") ?? "deepseek-flash", nil)
        case "permission":
            backend.defaultSandbox = Sandbox.normalize(v.str("defaultPreset")) ?? Sandbox.workspace
            backend.defaultAccess = Access.normalize(v.str("defaultApproval")) ?? Access.auto
        case "llm-deepseek":
            let url = v.str("baseURL")?.trimmingCharacters(in: .whitespaces)
            CatalogFile.update { c in
                var providers = c.obj("providers") ?? [:]
                var p = providers.obj("deepseek") ?? [:]
                p["base_url"] = (url?.isEmpty ?? true) ? nil : url
                providers["deepseek"] = p
                c["providers"] = providers
            }
            let effort: String? = v.str("reasoningEffort").map { $0 == "off" ? "min" : $0 }
            AnteSettings.update { s in
                var m = s.obj("model_effort") ?? [:]
                for id in DeepSeekModels.names.keys { m[id] = effort }
                s["model_effort"] = m.isEmpty ? nil : m
            }
        case "llm-pi-ai":
            saveProviders(v.obj("providers") ?? [:])
        default:
            guard let sec = anteSections.first(where: { $0.ns == ns }) else {
                done(.failure(APIError(code: "unknown-namespace", message: "There is no settings section called \(ns)."))); return
            }
            AnteSettings.update { s in
                for (k, _) in sec.keys { s[k] = v[k] }
            }
        }
        backend.engineSettingsChanged()
        done(.success(["applies": "immediate", "revision": revision] as J))
    }

    /// Settings' provider list, saved: built-in providers are remembered (and lose their key
    /// when removed); ones added with "Other…" become entries in catalog.json.
    private func saveProviders(_ next: J) {
        let before = storedProviders()
        var stored: J = [:]
        for (id, v) in next {
            var prof = v as? J ?? [:]
            if prof["baseURL"] == nil, let p = AnteCatalog.provider(id), let k = AnteCatalog.keyName(p) { prof["apiKeyEnv"] = k }
            stored[id] = prof
        }
        // Built-in providers taken away: their stored key goes too.
        for id in Set(providerProfiles().keys).subtracting(next.keys) {
            if let p = AnteCatalog.provider(id), (before[id] as? J)?["baseURL"] == nil, let k = AnteCatalog.keyName(p) { Keys.set(k, nil) }
        }
        JSONFile.write(providersFile, stored)
        CatalogFile.update { c in
            var providers = c.obj("providers") ?? [:]
            for (id, v) in before where (v as? J)?["baseURL"] != nil && stored[id] == nil { providers[id] = nil }
            for (id, v) in stored {
                guard let prof = v as? J, let url = prof.str("baseURL") else { continue }
                var e: J = ["display_name": prof.str("displayName") ?? id, "base_url": url,
                            "wire_style": Compat.wireStyle(prof.str("api")),
                            "preferred_models": prof.objs("models").map { ["id": $0.str("id") ?? ""] as J }]
                if let k = prof.str("apiKeyEnv") { e["credential"] = "env:" + k } else { e["credential"] = NSNull() }
                providers[id] = e
            }
            c["providers"] = providers
        }
        backend.keysChanged()
    }

    static func wireStyle(_ api: String?) -> String {
        switch api {
        case "anthropic-messages": return "AnthropicMessage"
        case "openai-responses": return "OpenAiResponse"
        case "gemini": return "Gemini"
        default: return "OpenAiCompatible"
        }
    }

    /// A key name from Settings, as Ante reads it: QWEN_API_KEY is DASHSCOPE_API_KEY.
    static func keyAlias(_ ref: String) -> String {
        for p in AnteCatalog.providers {
            if deriveKeyRef(p.str("id") ?? "") == ref, let k = AnteCatalog.keyName(p) { return k }
        }
        return ref
    }

    // -- providers -----------------------------------------------------------------------

    private func configurableProviders() -> [J] {
        var out: [J] = []
        for p in AnteCatalog.providers {
            let id = p.str("id") ?? ""
            if id == "openai-compatible" { continue }   // "Other…" covers it
            var e: J = ["provider": id, "displayName": p.str("display_name") ?? ModelMenu.providerName(id)]
            if id == "deepseek" { e["settingsNs"] = "llm-deepseek"; e["settingsPath"] = [] as [String] }
            else { e["settingsNs"] = "llm-pi-ai"; e["settingsPath"] = ["providers", id] }
            if AnteCatalog.keyName(p) == nil, let o = AnteCatalog.oauthProfile(p) { e["accountOnly"] = true; e["signIn"] = o }
            out.append(e)
        }
        return out
    }

    private func discoverModels(_ req: J, _ done: @escaping (Result<Any, APIError>) -> Void) {
        if let id = req.str("provider"), let p = AnteCatalog.provider(id) {
            let list = p.objs("preferred_models").map { m -> J in
                let mid = m.str("id") ?? ""
                return ["id": mid, "name": DeepSeekModels.names[mid] ?? mid, "description": m.str("description") ?? ""]
            }
            if !list.isEmpty || p.str("base_url") == nil { done(.success(list)); return }
            var r = req
            r["baseURL"] = p.str("base_url")
            if let k = AnteCatalog.keyName(p) { r["apiKey"] = Keys.get(k) }
            listRemote(r, done)
            return
        }
        listRemote(req, done)
    }

    /// GET <baseURL>/models, as OpenAI and Anthropic both serve it.
    private func listRemote(_ req: J, _ done: @escaping (Result<Any, APIError>) -> Void) {
        guard let base = req.str("baseURL"), let url = URL(string: base.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/models") else {
            done(.failure(APIError(code: "bad-url", message: "Enter the provider's address, starting with https://."))); return
        }
        var r = URLRequest(url: url, timeoutInterval: 20)
        if let k = req.str("apiKey"), !k.isEmpty {
            if req.str("api") == "anthropic-messages" {
                r.setValue(k, forHTTPHeaderField: "x-api-key")
                r.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            } else { r.setValue("Bearer " + k, forHTTPHeaderField: "Authorization") }
        }
        URLSession.shared.dataTask(with: r) { d, resp, err in
            DispatchQueue.main.async {
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                guard let d = d, code == 200, let j = try? JSONSerialization.jsonObject(with: d) else {
                    done(.failure(APIError(code: "discover-failed", message: err?.localizedDescription ?? "The provider answered \(code). Check the address and key, or type the model IDs."))); return
                }
                let items = (j as? J)?.objs("data") ?? (j as? J)?.objs("models") ?? (j as? [J]) ?? []
                done(.success(items.compactMap { m -> J? in
                    guard let id = m.str("id") ?? m.str("name") else { return nil }
                    return ["id": id, "name": m.str("display_name") ?? id]
                }))
            }
        }.resume()
    }

    // -- skills (bundles) ----------------------------------------------------------------

    private func skillDirs() -> [(path: String, label: String, removable: Bool, reason: String?)] {
        let home = NSHomeDirectory()
        return [(AnteEngine.home() + "/skills", "Mieru", true, nil),
                (home + "/.agents/skills", "~/.agents", true, nil),
                (home + "/.claude/skills", "~/.claude", false, "shared-with-claude-code")]
    }

    private func bundles() -> [J] {
        let excluded = Set((AnteSettings.read()["exclude_skills"] as? [String]) ?? [])
        var out: [J] = []
        var seen = Set<String>()
        for d in skillDirs() {
            for n in ((try? FileManager.default.contentsOfDirectory(atPath: d.path)) ?? []).sorted() where !seen.contains(n) {
                let dir = d.path + "/" + n
                guard let text = try? String(contentsOfFile: dir + "/SKILL.md", encoding: .utf8) else { continue }
                seen.insert(n)
                let fm = Skills.frontMatter(text)
                var b: J = ["name": n, "version": d.label, "meta": ["title": fm["name"] ?? n, "description": fm["description"] ?? ""] as J,
                            "enabled": !excluded.contains(n), "removable": d.removable, "path": dir, "optional": true]
                if let r = d.reason { b["readOnlyReason"] = r }
                out.append(b)
            }
        }
        // Skills the engine brings itself.
        for s in backend.lastSkills {
            let n = s.str("name") ?? ""
            guard !n.isEmpty, !seen.contains(n) else { continue }
            seen.insert(n)
            out.append(["name": n, "version": "built-in", "meta": ["title": n, "description": s.str("description") ?? ""] as J,
                        "enabled": !excluded.contains(n), "removable": false, "readOnlyReason": "built-in", "optional": true])
        }
        return out
    }

    // -- MCP servers (plugins) -------------------------------------------------------------

    private var mcpFile: String { AnteEngine.home() + "/mcp.json" }

    private func mcpServers() -> [J] {
        let s = AnteSettings.read()
        let off = Set((s["disabled_mcp_servers"] as? [String]) ?? [])
        var all: J = (JSONFile.read(mcpFile) as? J)?.obj("mcpServers") ?? [:]
        for (k, v) in (s.obj("mcp_servers") ?? [:]).merging(s.obj("mcpServers") ?? [:], uniquingKeysWith: { a, _ in a }) { all[k] = v }
        return all.keys.sorted().map { name in
            let c = all.obj(name) ?? [:]
            let what = c.str("url") ?? ([c.str("command") ?? ""] + ((c["args"] as? [String]) ?? [])).joined(separator: " ")
            let on = !off.contains(name)
            var p: J = ["entryId": name, "moduleName": what, "enabled": on, "fiberPhase": on ? "on" : "off",
                        "meta": ["title": name == "mieru" ? "Mieru" : name,
                                 "description": name == "mieru" ? "Shows the files the engine makes as cards, and creates automation tasks." : (c["url"] != nil ? "MCP server over HTTP" : "MCP server")] as J]
            if name == "mieru" { p["readOnlyReason"] = "built-in" }
            if let u = c.str("url") {
                p["url"] = u
                p["signedIn"] = McpAuth.isSignedIn(name)
            }
            return p
        }
    }

    private func pluginsChanged() {
        backend.engineSettingsChanged()
        backend.emit("plugin-manager/changed", [[:] as J])
    }

    // -- install ----------------------------------------------------------------------------

    private static func kind(_ spec: String) -> String {
        if spec.hasPrefix("{") { return "mcp" }
        return PluginsWindow.guessKind(spec)
    }

    private func inspect(_ spec: String, _ done: @escaping (Result<Any, APIError>) -> Void) {
        let kind = Compat.kind(spec)
        var info: J = ["kind": kind, "status": "accepted"]
        switch kind {
        case "mcp":
            guard let servers = Compat.mcpEntries(spec) else { done(.success(["kind": kind, "status": "refused", "problem": "invalid-json", "reason": "Paste MCP server JSON, e.g. {\"name\": {\"command\": \"npx\", \"args\": [\"-y\", \"package\"]}}."] as J)); return }
            info["name"] = servers.keys.sorted().joined(separator: ", ")
            info["description"] = "MCP server configuration"
            info["bundle"] = true
            done(.success(info))
        case "path":
            let found = Compat.findSkills(spec)
            guard !found.isEmpty else { done(.success(["kind": kind, "status": "refused", "problem": "no-skill-found", "reason": "No SKILL.md in this folder."] as J)); return }
            info["name"] = (spec as NSString).lastPathComponent
            info["description"] = found.count == 1 ? (Compat.describeSkill(found[0]) ?? "") : "\(found.count) skills: " + found.map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
            info["bundle"] = true
            done(.success(info))
        case "git", "tarball":
            let url = Compat.gitURL(spec)
            info["host"] = URL(string: url)?.host ?? (spec.hasPrefix("github:") ? "github.com" : nil)
            info["name"] = ((url as NSString).lastPathComponent as NSString).deletingPathExtension
            if let m = url.range(of: "github\\.com[/:]([^/]+)/([^/.]+)", options: .regularExpression) {
                let parts = url[m].split(whereSeparator: { $0 == "/" || $0 == ":" }).map(String.init)
                if parts.count >= 3, let api = URL(string: "https://api.github.com/repos/\(parts[1])/\(parts[2])") {
                    URLSession.shared.dataTask(with: URLRequest(url: api, timeoutInterval: 8)) { d, _, _ in
                        let j = d.flatMap { try? JSONSerialization.jsonObject(with: $0) as? J }
                        DispatchQueue.main.async {
                            if let desc = j?.str("description") { info["description"] = desc }
                            done(.success(info))
                        }
                    }.resume()
                    return
                }
            }
            done(.success(info))
        default:
            let name = spec.hasPrefix("@") ? spec.replacingOccurrences(of: "/", with: "%2f") : spec
            guard let url = URL(string: "https://registry.npmjs.org/\(name)/latest") else { done(.success(["kind": kind, "status": "refused", "problem": "invalid-name"] as J)); return }
            URLSession.shared.dataTask(with: URLRequest(url: url, timeoutInterval: 12)) { d, resp, _ in
                let j = d.flatMap { try? JSONSerialization.jsonObject(with: $0) as? J }
                DispatchQueue.main.async {
                    guard (resp as? HTTPURLResponse)?.statusCode == 200, let j = j else {
                        done(.success(["kind": kind, "status": "refused", "problem": "not-found", "reason": "npm has no package called \(spec)."] as J)); return
                    }
                    info["name"] = j.str("name") ?? spec
                    info["version"] = j.str("version")
                    info["description"] = j.str("description") ?? ""
                    let words = ([j.str("name") ?? "", j.str("description") ?? ""] + ((j["keywords"] as? [String]) ?? [])).joined(separator: " ").lowercased()
                    info["bundle"] = words.contains("mcp") || words.contains("model context protocol")
                    done(.success(info))
                }
            }.resume()
        }
    }

    private static func gitURL(_ spec: String) -> String {
        var s = spec
        if s.hasPrefix("git+") { s.removeFirst(4) }
        if s.hasPrefix("github:") { s = "https://github.com/" + s.dropFirst(7) + ".git" }
        return s
    }

    private static func mcpEntries(_ spec: String) -> J? {
        guard let j = parseJSON(spec) as? J else { return nil }
        let servers = j.obj("mcpServers") ?? j.obj("mcp_servers") ?? j
        guard !servers.isEmpty, servers.values.allSatisfy({ ($0 as? J).map { $0["command"] != nil || $0["url"] != nil } ?? false }) else { return nil }
        return servers
    }

    /// Folders with a SKILL.md: the folder itself, or ones up to three levels down.
    private static func findSkills(_ root: String) -> [String] {
        let fm = FileManager.default
        if fm.fileExists(atPath: root + "/SKILL.md") { return [root] }
        var out: [String] = []
        guard let e = fm.enumerator(atPath: root) else { return [] }
        while let rel = e.nextObject() as? String {
            let parts = rel.split(separator: "/")
            if parts.contains(where: { $0 == ".git" || $0 == "node_modules" }) || parts.count > 4 { e.skipDescendants(); continue }
            if parts.last == "SKILL.md" { out.append(root + "/" + (rel as NSString).deletingLastPathComponent) }
        }
        return out.sorted()
    }

    private static func describeSkill(_ dir: String) -> String? {
        (try? String(contentsOfFile: dir + "/SKILL.md", encoding: .utf8)).flatMap { Skills.frontMatter($0)["description"] }
    }

    private func install(_ spec: String, id: String, _ done: @escaping (Result<Any, APIError>) -> Void) {
        let log = { (s: String) in DispatchQueue.main.async { self.backend.emit("plugin-manager/install-log", [["text": s + "\n"] as J]) } }
        let state = { (s: String) in DispatchQueue.main.async { self.backend.emit("plugin-manager/install-state", [["phase": s] as J]) } }
        let finish = { (r: Result<Any, APIError>) in
            DispatchQueue.main.async {
                self.installs[id] = nil
                if case .success = r { self.pluginsChanged() }
                done(r)
            }
        }
        let failed = { (m: String) in finish(.failure(APIError(code: "install-failed", message: m))) }
        let kind = Compat.kind(spec)
        DispatchQueue.global().async {
            switch kind {
            case "mcp", "registry":
                var add: J
                if kind == "mcp" {
                    guard let s = Compat.mcpEntries(spec) else { failed("This is not MCP server JSON."); return }
                    add = s
                } else {
                    let base = (spec.split(separator: "/").last.map(String.init) ?? spec).replacingOccurrences(of: "@[^@]*$", with: "", options: .regularExpression)
                    add = [base.isEmpty ? spec : base: ["command": "npx", "args": ["-y", spec]] as J]
                    log("Adding \(spec) as an MCP server, started with npx when a session needs it.")
                }
                DispatchQueue.main.sync {
                    var cfg = JSONFile.read(self.mcpFile) as? J ?? [:]
                    var servers = cfg.obj("mcpServers") ?? [:]
                    for (k, v) in add { servers[k] = v; log("MCP server \(k) added.") }
                    cfg["mcpServers"] = servers
                    JSONFile.write(self.mcpFile, cfg)
                }
                finish(.success(["application": "immediate"] as J))
            case "path":
                self.copySkills(from: spec, log: log, finish: finish, failed: failed)
            case "git":
                guard runSync("/usr/bin/xcode-select", ["-p"]).status == 0 else {
                    failed("Installing from git needs the Xcode Command Line Tools. Run xcode-select --install in Terminal, then try again."); return
                }
                let tmp = NSTemporaryDirectory() + "mieru-install-" + UUID().uuidString
                state("fetching")
                log("git clone \(Compat.gitURL(spec))")
                let r = runSync("/usr/bin/git", ["clone", "--depth", "1", Compat.gitURL(spec), tmp], onStart: { p in DispatchQueue.main.async { self.installs[id] = p } })
                log(r.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
                guard r.status == 0 else { failed("git clone failed."); return }
                self.copySkills(from: tmp, log: log, finish: finish, failed: failed)
                try? FileManager.default.removeItem(atPath: tmp)
            case "tarball":
                let tmp = NSTemporaryDirectory() + "mieru-install-" + UUID().uuidString
                try? FileManager.default.createDirectory(atPath: tmp, withIntermediateDirectories: true)
                state("fetching")
                let r = runSync("/usr/bin/curl", ["-fsSL", "-o", tmp + "/pkg.tgz", spec], onStart: { p in DispatchQueue.main.async { self.installs[id] = p } })
                guard r.status == 0 else { failed("Download failed: " + r.stderr); return }
                _ = runSync("/usr/bin/tar", ["-xzf", tmp + "/pkg.tgz", "-C", tmp])
                self.copySkills(from: tmp, log: log, finish: finish, failed: failed)
                try? FileManager.default.removeItem(atPath: tmp)
            default:
                failed("Mieru can't install this.")
            }
        }
    }

    private func copySkills(from root: String, log: (String) -> Void, finish: (Result<Any, APIError>) -> Void, failed: (String) -> Void) {
        let found = Compat.findSkills(root)
        guard !found.isEmpty else { failed("No SKILL.md found. Skills are folders with a SKILL.md file."); return }
        let dest = AnteEngine.home() + "/skills"
        let fm = FileManager.default
        try? fm.createDirectory(atPath: dest, withIntermediateDirectories: true)
        for dir in found {
            var name = (dir as NSString).lastPathComponent
            if dir == root, let n = (try? String(contentsOfFile: dir + "/SKILL.md", encoding: .utf8)).flatMap({ Skills.frontMatter($0)["name"] }), !n.isEmpty { name = n }
            name = name.replacingOccurrences(of: "[^A-Za-z0-9._-]+", with: "-", options: .regularExpression)
            // The name comes from the skill itself: "." or ".." would name the folders above it.
            guard !name.allSatisfy({ $0 == "." }) else { log("Skipped a skill whose name is not a folder name: \(name)"); continue }
            let to = dest + "/" + name, tmp = NSTemporaryDirectory() + "mieru-skill-" + UUID().uuidString
            do {
                // Copied aside before the old one goes: the source may be that very folder.
                try fm.copyItem(atPath: (dir as NSString).resolvingSymlinksInPath, toPath: tmp)
                try? fm.removeItem(atPath: to)
                try fm.moveItem(atPath: tmp, toPath: to)
                try? fm.removeItem(atPath: to + "/.git")
                log("Skill \(name) installed.")
            } catch { log("Could not copy \(name): \(error.localizedDescription)") }
        }
        finish(.success(["application": "immediate"] as J))
    }

    private func fastestRegistry(_ done: @escaping (Result<Any, APIError>) -> Void) {
        let urls = ["https://registry.npmjs.org", "https://registry.npmmirror.com"]
        var times: J = [:]
        let g = DispatchGroup()
        for u in urls {
            guard let url = URL(string: u + "/-/ping") else { continue }
            g.enter()
            let start = Date()
            URLSession.shared.dataTask(with: URLRequest(url: url, timeoutInterval: 8)) { _, resp, _ in
                DispatchQueue.main.async {
                    if resp != nil { times[u] = Int(Date().timeIntervalSince(start) * 1000) }
                    g.leave()
                }
            }.resume()
        }
        g.notify(queue: .main) {
            let best = times.min { ($0.value as? Int ?? .max) < ($1.value as? Int ?? .max) }?.key
            done(.success(["fastest": best ?? "none reachable", "milliseconds": times] as J))
        }
    }
}
