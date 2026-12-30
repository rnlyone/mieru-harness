import AppKit
import Foundation

// ---------------------------------------------------------------------------
// Mieru — a native macOS app for AI coding sessions.
// Since 1.5 the Ante engine (one Rust binary, bundled) runs every session; the rest is
// Swift: backend.swift answers the calls the windows make, and every screen is AppKit.
// No Node.js, no browser, no web view. Targets macOS 11.0 so it runs on Big Sur and Monterey.
// ---------------------------------------------------------------------------

/// Info.plist is the single source of the version (also used by create-dmg.sh and release.sh).
let kAppVersion    = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
/// The bundled engine, named in bug reports.
let kEngineName    = "Ante 0.4.11"
let kAppSupportName = "Mieru"

// ---------------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------------

struct RunResult {
    let status: Int32
    let stdout: String
    let stderr: String
}

@discardableResult
func runSync(_ exec: String, _ args: [String],
             env: [String: String]? = nil,
             cwd: String? = nil,
             input: FileHandle? = nil,
             onStart: ((Process) -> Void)? = nil) -> RunResult {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exec)
    p.arguments = args
    var e = ProcessInfo.processInfo.environment
    if let env = env { for (k, v) in env { e[k] = v } }
    p.environment = e
    if let cwd = cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
    if let i = input { p.standardInput = i }
    let outPipe = Pipe()
    let errPipe = Pipe()
    p.standardOutput = outPipe
    p.standardError = errPipe
    do {
        try p.run()
    } catch {
        return RunResult(status: -1, stdout: "", stderr: "run failed: \(error)")
    }
    onStart?(p)
    // Read both pipes at once: a child that fills the unread one would hang forever.
    var eData = Data()
    let errDone = DispatchGroup()
    DispatchQueue.global().async(group: errDone) { eData = errPipe.fileHandleForReading.readDataToEndOfFile() }
    let oData = outPipe.fileHandleForReading.readDataToEndOfFile()
    errDone.wait()
    p.waitUntilExit()
    return RunResult(status: p.terminationStatus,
                     stdout: String(data: oData, encoding: .utf8) ?? "",
                     stderr: String(data: eData, encoding: .utf8) ?? "")
}

func exists(_ p: String) -> Bool { FileManager.default.fileExists(atPath: p) }

func appSupportDir() -> String {
    if let s = ProcessInfo.processInfo.environment["MIERU_SUPPORT"], !s.isEmpty { return s }
    let fm = FileManager.default
    if let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
        return base.appendingPathComponent(kAppSupportName).path
    }
    return NSString(string: "~/Library/Application Support/\(kAppSupportName)").expandingTildeInPath
}

func machineArch() -> String {
    #if arch(arm64)
    return "arm64"
    #else
    return "x64"
    #endif
}

// ---------------------------------------------------------------------------
// Self test (run from a terminal:  Mieru --self-test)
// ---------------------------------------------------------------------------

func runSelfTest() -> Int32 {
    print("Mieru \(kAppVersion) self-test")
    print("arch        = \(machineArch())")
    print("data        = \(mieruDataDir())")
    print("ante home   = \(AnteEngine.home())")
    guard let ante = AnteEngine.binaryPath() else {
        print("ERROR: the Ante engine is not bundled with this copy of Mieru.")
        return 1
    }
    let r = runSync(ante, ["--version"])
    print("ante        = \(ante)")
    print("ante version= \(r.stdout.trimmingCharacters(in: .whitespacesAndNewlines))")
    guard r.status == 0 else { print("ERROR: Ante does not run on this Mac: \(r.stderr)"); return 1 }
    print("providers   = \(AnteCatalog.providers.compactMap { $0.str("id") }.joined(separator: ", "))")
    return 0
}

// ---------------------------------------------------------------------------
// App delegate
// ---------------------------------------------------------------------------

final class AppDelegate: NSObject, NSApplicationDelegate {
    var main: MainWindow!
    var backend: Backend?
    var api: DSHAPI?
    let updates = UpdateController()

    func applicationDidFinishLaunching(_ notification: Notification) {
        Reporter.installHandlers()
        Reporter.harnessLog = { [weak self] in self?.backend?.engineLog() ?? "" }
        InterfaceFont.install()
        main = MainWindow()
        BrowserAgent.shared.start(main)
        Notify.start { [weak self] in self?.main.open($0) }
        main.onRestart = { [weak self] in self?.restartEngine(nil) }
        buildMenu()
        let env = ProcessInfo.processInfo.environment
        // For checks and screenshots: MIERU_BACKGROUND opens behind the app in front.
        if env["MIERU_BACKGROUND"] == nil {
            main.window.makeKeyAndOrderFront(nil)
            NSApplication.shared.activate(ignoringOtherApps: true)
        } else {
            main.window.orderFrontRegardless()
        }
        start()
        // MIERU_OPEN_SESSION=<id> opens that session once the engine is up (timing checks).
        if let sid = env["MIERU_OPEN_SESSION"], !sid.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.main.open(sid) }
            // MIERU_DEMO_SELECT=1 then selects words in the last reply and quotes others (visual checks).
            // MIERU_DEMO_ANNOTATE=<file in the workspace> previews it and comments on it (visual checks).
            if let f = env["MIERU_DEMO_ANNOTATE"] {
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.main.demoAnnotate(f) }
            }
            if env["MIERU_DEMO_SELECT"] != nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in self?.main.demoSelection() }
            }
        }
        // MIERU_SHOW_SETTINGS=<page number> opens Settings on that page.
        if let page = env["MIERU_SHOW_SETTINGS"].flatMap(Int.init) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                guard let w = self?.main.openSettings() else { return }
                w.show(page: page)
                if env["MIERU_BACKGROUND"] != nil { w.window.orderFrontRegardless() }
            }
        }
        // For screenshots and demos: sends this text in a new session once the engine is up.
        if let demo = ProcessInfo.processInfo.environment["MIERU_DEMO_PROMPT"], !demo.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in self?.main.demoSend(demo) }
        }
        if env["MIERU_BACKGROUND"] == nil { updates.check(userInitiated: false) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in Reporter.checkCrashes(in: self?.main.window) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let r = main?.right, r.hasDocuments else { return .terminateNow }
        Documents.settle(r.unsaved, in: main.window) { ok in
            guard ok else { return sender.reply(toApplicationShouldTerminate: false) }
            // Slides save by themselves; a change made just now needs a moment.
            r.flush()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { sender.reply(toApplicationShouldTerminate: true) }
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        api?.close()
        backend?.shutdown()
        unlink(BrowserAgentSocket.own)
        updates.installIfReady(serverPid: nil)
    }

    func buildMenu() {
        let mainMenu = NSMenu()
        func menu(_ title: String, _ items: [(String, Selector, String, AnyObject?)?]) -> NSMenu {
            let m = NSMenu(title: title)
            for item in items {
                guard let (name, action, key, target) = item else { m.addItem(.separator()); continue }
                m.addItem(withTitle: name, action: action, keyEquivalent: key).target = target
            }
            let holder = NSMenuItem()
            holder.submenu = m
            mainMenu.addItem(holder)
            return m
        }
        _ = menu("Mieru", [
            ("About Mieru", #selector(showAbout(_:)), "", self),
            ("Check for Updates…", #selector(checkForUpdates(_:)), "", self),
            ("Report a Problem…", #selector(reportProblem(_:)), "", self),
            ("Support Mieru (Donate)…", #selector(openDonate(_:)), "", self),
            nil,
            ("Settings…", #selector(MainWindow.openSettings(_:)), ",", main),
            ("Set API Key…", #selector(setAPIKey(_:)), "", self),
            ("Restart Engine", #selector(restartEngine(_:)), "", self),
            nil,
            ("Hide Mieru", #selector(NSApplication.hide(_:)), "h", nil),
            ("Quit Mieru", #selector(NSApplication.terminate(_:)), "q", nil),
        ])
        _ = menu("File", [
            ("New Session", #selector(MainWindow.newSessionAction(_:)), "n", main),
            ("Add Workspace…", #selector(MainWindow.addWorkspace(_:)), "o", main),
            ("Attach Files…", #selector(MainWindow.attachFiles(_:)), "u", main),
            ("Export Session Log…", #selector(MainWindow.exportSession(_:)), "e", main),
            ("New Browser Tab", #selector(MainWindow.newBrowserTab(_:)), "t", main),
            nil,
            ("Close", #selector(NSWindow.performClose(_:)), "w", nil),
        ])
        _ = menu("Edit", [
            ("Undo", Selector(("undo:")), "z", nil),
            ("Redo", Selector(("redo:")), "Z", nil),
            nil,
            ("Cut", #selector(NSText.cut(_:)), "x", nil),
            ("Copy", #selector(NSText.copy(_:)), "c", nil),
            ("Paste", #selector(NSText.paste(_:)), "v", nil),
            ("Select All", #selector(NSText.selectAll(_:)), "a", nil),
            nil,
            ("Find Session…", #selector(MainWindow.findSession(_:)), "f", main),
        ])
        let view = menu("View", [
            ("Chat", #selector(MainWindow.showChat(_:)), "1", main),
            ("Trajectory", #selector(MainWindow.showTrajectory(_:)), "2", main),
            nil,
            ("Show or Hide Side Panel", #selector(MainWindow.toggleRight(_:)), "b", main),
        ])
        let sideItem = view.insertItem(withTitle: "Show or Hide Sidebar", action: #selector(MainWindow.toggleSide(_:)), keyEquivalent: "s", at: 3)
        sideItem.keyEquivalentModifierMask = [.command, .control]
        sideItem.target = main
        for (i, name) in RightPanel.Kind.menuOrder.map({ $0.title }).enumerated() {
            let item = view.addItem(withTitle: name, action: #selector(MainWindow.showPanelTab(_:)), keyEquivalent: "\(i + 1)")
            item.keyEquivalentModifierMask = [.command, .option]
            item.target = main
            item.tag = i
        }
        _ = menu("Session", [
            ("Stop", #selector(MainWindow.stop(_:)), ".", main),
            ("Rename…", #selector(MainWindow.renameCurrent), "", main),
            ("Side Chat", #selector(MainWindow.openSideChat(_:)), "j", main),
            nil,
            ("Plugins…", #selector(MainWindow.openPlugins(_:)), "", main),
            ("Automation Tasks…", #selector(MainWindow.openAutomation(_:)), "", main),
        ])
        NSApplication.shared.windowsMenu = menu("Window", [
            ("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m", nil),
            ("Zoom", #selector(NSWindow.performZoom(_:)), "", nil),
        ])
        NSApplication.shared.mainMenu = mainMenu
    }

    /// The standard About panel, with the source on GitHub and the engine named.
    @objc func showAbout(_ sender: Any?) {
        let c = NSMutableAttributedString()
        let center = NSMutableParagraphStyle()
        center.alignment = .center
        let small: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: center]
        c.append(NSAttributedString(string: "A native Mac app for coding agents, made with Swift.\nSessions run on Ante, an engine written in Rust.\n\n", attributes: small))
        var link = small
        link[.link] = URL(string: "https://github.com/rnlyone/mieru-harness")!
        c.append(NSAttributedString(string: "github.com/rnlyone/mieru-harness", attributes: link))
        c.append(NSAttributedString(string: "   ·   ", attributes: small))
        link[.link] = URL(string: "https://harness.mieru.or.id")!
        c.append(NSAttributedString(string: "harness.mieru.or.id", attributes: link))
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: [.credits: c])
    }

    @objc func setAPIKey(_ sender: Any?) {
        guard main.api != nil else { NSSound.beep(); return }
        main.askForKey()
    }

    /// Stops every Ante process; sessions start again on their next message.
    @objc func restartEngine(_ sender: Any?) {
        main.detach()
        backend?.shutdown()
        backend = nil
        api = nil
        start()
    }

    // -- startup ----------------------------------------------------------

    func start() {
        guard AnteEngine.binaryPath() != nil else {
            main.setStatus("This copy of Mieru is missing its engine (Ante). Download Mieru again from harness.mieru.or.id.", busy: false)
            return
        }
        let b = Backend()
        backend = b
        let a = DSHAPI(backend: b)
        api = a
        main.attach(api: a)
    }

    @objc func reportProblem(_ sender: Any?) { main.reportProblem(nil) }
    /// The donation page (PayPal, Saweria, GitHub Sponsors), in the user's language when it has one.
    @objc func openDonate(_ sender: Any?) {
        let lang = Locale.preferredLanguages.first?.prefix(2) ?? "en"
        let prefix = lang == "id" ? "/id" : lang == "ja" ? "/jp" : ""
        NSWorkspace.shared.open(URL(string: "https://harness.mieru.or.id\(prefix)/donate/")!)
    }

    @objc func checkForUpdates(_ sender: Any?) {
        updates.check(userInitiated: true)
    }
}

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------

if CommandLine.arguments.contains("--mcp-server") {
    let args = CommandLine.arguments
    let session = args.firstIndex(of: "--session").flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil } ?? ""
    exit(MieruMCP.run(session: session))
}

if CommandLine.arguments.contains("--self-test") {
    exit(runSelfTest())
}

if let i = CommandLine.arguments.firstIndex(of: "--backend-test") {
    let rest = Array(CommandLine.arguments.dropFirst(i + 1))
    runBackendTest(rest)
}

if let i = CommandLine.arguments.firstIndex(of: "--doc-test"), CommandLine.arguments.indices.contains(i + 1) { runDocTest(CommandLine.arguments[i + 1]) }
if CommandLine.arguments.contains("--window-test") { runWindowTest() }
if CommandLine.arguments.contains("--ui-bench") { runUIBench() }

// `--deck-export <deck> <out.pdf|png|html|pptx>`: writes a deck in another format, for checks.
if let i = CommandLine.arguments.firstIndex(of: "--deck-export"), CommandLine.arguments.indices.contains(i + 2) {
    let file = URL(fileURLWithPath: CommandLine.arguments[i + 1]), out = URL(fileURLWithPath: CommandLine.arguments[i + 2])
    _ = NSApplication.shared
    guard case .success(let deck) = Deck.read(file) else { print("not a deck"); exit(1) }
    DeckBridge.shared.write(kind: out.pathExtension, deck, file, slide: 0, to: out) { e in print(e ?? "ok"); exit(e == nil ? 0 : 1) }
    RunLoop.main.run()
}
// `--viewer-page <file>`: writes the page the Browser tab would show for a local file
// (a sheet, Markdown, media) and prints its path, for checking the viewer outside the app.
if let i = CommandLine.arguments.firstIndex(of: "--viewer-page"), CommandLine.arguments.indices.contains(i + 1) {
    print((try? LocalViewer.page(for: URL(fileURLWithPath: CommandLine.arguments[i + 1])).get().0.path) ?? "no page")
    exit(0)
}

if CommandLine.arguments.contains("--version") {
    print("Mieru \(kAppVersion)")
    exit(0)
}

if CommandLine.arguments.contains("--check-update") {
    exit(runUpdateCommand(install: false))
}

if CommandLine.arguments.contains("--install-update") {
    exit(runUpdateCommand(install: true))
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
