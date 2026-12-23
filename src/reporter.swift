// Problem reports: the Report Bug button on failures, crashes of the app, and the
// harness stopping on its own. Reports go to mh-reports.ruzman.my.id as JSON.
//
// What a report holds: the error, the app/macOS/harness versions, the Mac model, the
// last part of the harness log, the session's failure and retry events, and for a
// crash the system's crash report. Never the conversation itself. Before anything is
// sent the home folder, user name, e-mail addresses, API keys and tokens are removed.

import AppKit

struct SendFailure: Error { let why: String }

enum Reporter {
    static var endpoint: URL {
        URL(string: ProcessInfo.processInfo.environment["MIERU_REPORTS_URL"] ?? "https://mh-reports.ruzman.my.id/api/report.php")!
    }
    /// The harness's recent output; set by the app delegate.
    static var harnessLog: () -> String = { "" }

    // -- settings ----------------------------------------------------------------

    enum CrashPolicy: String { case ask, always, never }
    static var crashPolicy: CrashPolicy {
        get { CrashPolicy(rawValue: UserDefaults.standard.string(forKey: "crashReports") ?? "") ?? .ask }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "crashReports") }
    }
    /// A random id, so reports from one Mac can be told apart. Not tied to the person.
    static var installId: String {
        if let s = UserDefaults.standard.string(forKey: "reportInstallId") { return s }
        let s = UUID().uuidString.lowercased()
        UserDefaults.standard.set(s, forKey: "reportInstallId")
        return s
    }

    // -- building a report ----------------------------------------------------------

    static func scrub(_ text: String) -> String {
        var s = text
        let home = NSHomeDirectory()
        if home.count > 1 { s = s.replacingOccurrences(of: home, with: "~") }
        for name in [NSUserName(), NSFullUserName()] where name.count >= 3 {
            s = s.replacingOccurrences(of: name, with: "<user>")
        }
        let rules: [(String, String)] = [
            ("[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}", "<email>"),
            ("sk-[A-Za-z0-9_-]{8,}", "sk-<redacted>"),
            ("([?&](token|key|code|secret)=)[^&\\s\"']+", "$1<redacted>"),
            ("(?i)(authorization:?\\s+(?:bearer\\s+|basic\\s+)?|bearer\\s+|x-api-key:?\\s+)[^\\s\"',]+", "$1<redacted>"),
            ("(?i)(\"(?:api_?key|apiKey|token|accessToken|refreshToken|password|secret)\"\\s*:\\s*)\"[^\"]*\"", "$1\"<redacted>\""),
            ("\"(crashReporterKey|sleepWakeUUID|deviceIdentifierForVendor|ownerUUID|incident(?:_id)?)\"\\s*:\\s*\"[^\"]*\"", "\"$1\":\"-\""),
        ]
        for (pattern, template) in rules {
            s = s.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
        }
        return s
    }

    static func base(kind: String, title: String, message: String) -> J {
        let info = Bundle.main.infoDictionary ?? [:]
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let osBuild = runSync("/usr/bin/sw_vers", ["-buildVersion"]).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        var model = [CChar](repeating: 0, count: 64), size = 64
        sysctlbyname("hw.model", &model, &size, nil, 0)
        return [
            "schema": 1,
            "kind": kind,
            "title": String(scrub(title).prefix(200)),
            "message": String(scrub(message).prefix(8000)),
            "app": ["name": "Mieru", "version": info["CFBundleShortVersionString"] as? String ?? "?",
                    "build": info["CFBundleVersion"] as? String ?? "?", "arch": arch,
                    "bundleId": Bundle.main.bundleIdentifier ?? "?"] as J,
            "system": ["os": "macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion) (\(osBuild))",
                       "model": String(cString: model), "locale": Locale.current.identifier] as J,
            "harness": ["version": kEngineName, "log": String(scrub(harnessLog()).suffix(20000))] as J,
            "installId": installId,
            "time": ISO8601DateFormatter().string(from: Date()),
        ]
    }

    /// The failure-related events of a session, without message content.
    static func events(_ events: [J]) -> [J] {
        let keep: Set<String> = ["llm/retry", "llm/retry-started", "turn/end", "turn/error", "step/error", "llm/error", "agent/error", "step/start", "turn/start"]
        return events.suffix(80).compactMap { e in
            guard let type = e.str("type"), keep.contains(type) else { return nil }
            let d = e.obj("data") ?? [:]
            var data: J = [:]
            for k in ["turn", "step", "retry", "maxRetries", "delayMs", "provider", "mode", "failure", "reason", "error"] where d[k] != nil { data[k] = d[k] }
            return ["seq": e.int("seq") ?? 0, "type": type, "time": e.num("time") ?? 0, "data": parseJSON(scrub(jsonText(data))) ?? [:]]
        }
    }

    // -- sending -----------------------------------------------------------------------

    /// Posts the report; `done` runs on the main thread with the report id or why it failed.
    static func send(_ report: J, done: @escaping (Result<String, SendFailure>) -> Void) {
        guard let body = try? JSONSerialization.data(withJSONObject: report) else { done(.failure(SendFailure(why: "The report could not be encoded."))); return }
        var req = URLRequest(url: endpoint, timeoutInterval: 30)
        req.httpMethod = "POST"
        req.httpBody = body
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        req.setValue("Mieru/\(version)", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { data, response, error in
            let result: Result<String, SendFailure>
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let reply = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? J
            if let error = error { result = .failure(SendFailure(why: error.localizedDescription)) }
            else if status == 200 || status == 201, let id = reply?.str("id") { result = .success(id) }
            else { result = .failure(SendFailure(why: reply?.str("error") ?? "The report server answered \(status).")) }
            DispatchQueue.main.async { done(result) }
        }.resume()
    }

    /// Asks what happened, shows exactly what will be sent, then sends it.
    static func present(_ report: J, prompt: String, in window: NSWindow?, done: @escaping (String?) -> Void) {
        let alert = NSAlert()
        alert.messageText = prompt
        alert.informativeText = "This sends the error, the Mieru, macOS and engine versions, and the last part of the engine log. Your conversation is not included, and your user name, e-mail addresses and keys are removed."
        alert.addButton(withTitle: "Send Report")
        alert.addButton(withTitle: "Cancel")
        let note = NSTextField(frame: NSRect(x: 0, y: 0, width: 460, height: 54))
        note.placeholderString = "What were you doing when it happened? (optional)"
        note.cell?.wraps = true
        note.cell?.isScrollable = false
        note.translatesAutoresizingMaskIntoConstraints = false
        let (scroll, text) = textArea(NSAttributedString(string: jsonText(report, pretty: true), attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 10, weight: .regular), .foregroundColor: NSColor.secondaryLabelColor,
        ]))
        text.isEditable = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let label = makeLabel("Report contents", size: 11, weight: .medium, color: .secondaryLabelColor)
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 460, height: 250))
        for v in [note, label, scroll] { box.addSubview(v) }
        label.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            note.topAnchor.constraint(equalTo: box.topAnchor),
            note.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            note.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            note.heightAnchor.constraint(equalToConstant: 54),
            label.topAnchor.constraint(equalTo: note.bottomAnchor, constant: 10),
            label.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            scroll.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 4),
            scroll.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: box.bottomAnchor),
        ])
        alert.accessoryView = box
        alert.window.initialFirstResponder = note
        let finish: (NSApplication.ModalResponse) -> Void = { r in
            guard r == .alertFirstButtonReturn else { done(nil); return }
            var report = report
            report["note"] = String(scrub(note.stringValue).prefix(4000))
            send(report) { result in
                switch result {
                case .success(let id): done(id)
                case .failure(let failure):
                    let why = failure.why
                    let a = NSAlert()
                    a.messageText = "The report could not be sent"
                    a.informativeText = why + "\n\nYou can copy it and send it another way."
                    a.addButton(withTitle: "Copy Report")
                    a.addButton(withTitle: "Close")
                    if a.runModal() == .alertFirstButtonReturn {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(jsonText(report, pretty: true), forType: .string)
                    }
                    done(nil)
                }
            }
        }
        if let w = window, w.attachedSheet == nil { alert.beginSheetModal(for: w, completionHandler: finish) } else { finish(alert.runModal()) }
    }

    // -- crashes ---------------------------------------------------------------------

    private static var exceptionFile: String { appSupportDir() + "/last-exception.json" }

    /// Records an uncaught Objective-C exception for the next launch. Swift traps and
    /// signals are covered by the system's own crash report instead.
    static func installHandlers() {
        NSSetUncaughtExceptionHandler { e in
            let text = "\(e.name.rawValue): \(e.reason ?? "")\n" + e.callStackSymbols.joined(separator: "\n")
            try? text.write(toFile: appSupportDir() + "/last-exception.json", atomically: true, encoding: .utf8)
        }
    }

    /// The newest crash since the last look: (title, text, file name).
    static func pendingCrash() -> (title: String, text: String, file: String)? {
        let defaults = UserDefaults.standard
        let since = defaults.object(forKey: "crashScanDate") as? Date ?? Date(timeIntervalSinceNow: -86400)
        if let text = try? String(contentsOfFile: exceptionFile, encoding: .utf8) {
            return ("Uncaught exception: " + (text.components(separatedBy: "\n").first ?? ""), text, "last-exception")
        }
        let dir = NSHomeDirectory() + "/Library/Logs/DiagnosticReports"
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: dir)) ?? []
        let crashes = names.filter { n in
            (n.hasPrefix("Mieru") || n.hasPrefix("DeepSeek")) && (n.hasSuffix(".ips") || n.hasSuffix(".crash"))
        }.compactMap { n -> (String, Date)? in
            guard let d = (try? fm.attributesOfItem(atPath: dir + "/" + n))?[.modificationDate] as? Date, d > since else { return nil }
            return (n, d)
        }.sorted { $0.1 > $1.1 }
        // This copy's own crashes only: a test build of Mieru leaves its files in the same folder.
        let mine = NSRegularExpression.escapedPattern(for: Bundle.main.bundleIdentifier ?? "app.dsh.native")
        func text(_ n: String) -> String? {
            (try? String(contentsOfFile: dir + "/" + n, encoding: .utf8)).flatMap { $0.range(of: "(\"bundleID\"\\s*:\\s*\"\(mine)\"|Identifier:\\s+\(mine)\\s)", options: .regularExpression) == nil ? nil : $0 }
        }
        guard let (newest, raw) = crashes.lazy.compactMap({ c in text(c.0).map { (c, $0) } }).first else { return nil }
        // The .ips header names the crash: exception type and the crashed thread's top frame.
        var title = "Mieru quit unexpectedly"
        if let r = raw.range(of: "\"exception\"\\s*:\\s*\\{[^}]*\"type\"\\s*:\\s*\"([^\"]+)\"", options: .regularExpression) {
            let m = String(raw[r])
            if let t = m.range(of: "\"type\"\\s*:\\s*\"[^\"]+\"", options: .regularExpression) {
                title += ": " + m[t].replacingOccurrences(of: "\"type\"", with: "").trimmingCharacters(in: CharacterSet(charactersIn: " :\""))
            }
        } else if let r = raw.range(of: "Exception Type:[^\n]+", options: .regularExpression) {
            title += ": " + raw[r].dropFirst("Exception Type:".count).trimmingCharacters(in: .whitespaces)
        }
                return (title, String(raw.prefix(300_000)), newest.0)
    }

    static func markCrashesSeen() {
        UserDefaults.standard.set(Date(), forKey: "crashScanDate")
        try? FileManager.default.removeItem(atPath: exceptionFile)
    }

    /// At launch: offer to send the last crash, or send it when the person said always.
    static func checkCrashes(in window: NSWindow?) {
        guard let crash = pendingCrash() else { markCrashesSeen(); return }
        var report = base(kind: "crash", title: crash.title, message: crash.title)
        report["crash"] = ["file": crash.file, "text": scrub(crash.text)] as J
        report["harness"] = ["version": kEngineName] as J   // the log of this launch says nothing about the crash
        offer(report, prompt: "Mieru quit unexpectedly last time", in: window)
    }

    /// The harness stopped by itself: report its last output.
    static func harnessStopped(log: String, in window: NSWindow?) {
        let last = log.split(separator: "\n").last { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.map(String.init) ?? "no output"
        var report = base(kind: "harness-exit", title: "The Mieru engine stopped: " + last, message: last)
        report["harness"] = ["version": kEngineName, "log": String(scrub(log).suffix(20000))] as J
        offer(report, prompt: "The Mieru engine stopped unexpectedly", in: window)
    }

    private static func offer(_ report: J, prompt: String, in window: NSWindow?) {
        switch crashPolicy {
        case .never: markCrashesSeen()
        case .always: send(report) { _ in markCrashesSeen() }
        case .ask:
            let alert = NSAlert()
            alert.messageText = prompt
            alert.informativeText = "Send a report so it can be fixed? It holds the technical details only, not your conversations."
            alert.addButton(withTitle: "Send Report")
            alert.addButton(withTitle: "Review…")
            alert.addButton(withTitle: "Don't Send")
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = "Do this automatically from now on"
            let finish: (NSApplication.ModalResponse) -> Void = { r in
                let remember = alert.suppressionButton?.state == .on
                switch r {
                case .alertFirstButtonReturn:
                    if remember { crashPolicy = .always }
                    send(report) { _ in markCrashesSeen() }
                case .alertSecondButtonReturn:
                    DispatchQueue.main.async { present(report, prompt: prompt, in: window) { _ in markCrashesSeen() } }
                default:
                    if remember { crashPolicy = .never }
                    markCrashesSeen()
                }
            }
            if let w = window, w.attachedSheet == nil { alert.beginSheetModal(for: w, completionHandler: finish) } else { finish(alert.runModal()) }
        }
    }
}
