import AppKit
import Foundation

// ---------------------------------------------------------------------------
// Mieru — a native macOS app for Mieru Harness.
// Runs the real `@deepseek-ai/dsh` web host under a bundled Node.js and talks to its
// API on 127.0.0.1 (dshapi.swift). Every screen is AppKit (app.swift and friends):
// no browser and no web view. Targets macOS 11.0 so it runs on Monterey.
// ---------------------------------------------------------------------------

/// Info.plist is the single source of the version (also used by create-dmg.sh and release.sh).
let kAppVersion    = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
let kDSHPackage    = "@deepseek-ai/dsh"
let kDSHTag        = "0.2.1-rc.5"      // newest DSH that still runs on Node 22 (Monterey-compatible)
let kAppSupportName = "DeepSeek"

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
             onStart: ((Process) -> Void)? = nil) -> RunResult {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exec)
    p.arguments = args
    var e = ProcessInfo.processInfo.environment
    if let env = env { for (k, v) in env { e[k] = v } }
    p.environment = e
    if let cwd = cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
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
    let fm = FileManager.default
    if let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
        return base.appendingPathComponent(kAppSupportName).path
    }
    return NSString(string: "~/Library/Application Support/\(kAppSupportName)").expandingTildeInPath
}

func dshBinPath() -> String {
    return appSupportDir() + "/runtime/node_modules/@deepseek-ai/dsh/lib/bin.js"
}

// ---------------------------------------------------------------------------
// Node.js discovery
// ---------------------------------------------------------------------------

func findNode() -> String? {
    // 1. The user's interactive shell PATH (handles Homebrew / nvm / asdf).
    let r = runSync("/bin/zsh", ["-lc", "command -v node"])
    if r.status == 0 {
        let p = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if !p.isEmpty && exists(p) { return p }
    }
    // 2. Common absolute locations.
    let candidates = [
        "/opt/homebrew/bin/node",
        "/usr/local/bin/node",
        "/opt/local/bin/node",
        "/usr/bin/node",
    ]
    for c in candidates where exists(c) { return c }
    // 3. nvm-managed versions (highest first).
    let nvmRoot = NSString(string: "~/.nvm/versions/node").expandingTildeInPath
    if let versions = try? FileManager.default.contentsOfDirectory(atPath: nvmRoot) {
        for v in versions.sorted().reversed() {
            let b = (nvmRoot as NSString).appendingPathComponent(v).appending("/bin/node")
            if exists(b) { return b }
        }
    }
    return nil
}

func nodeMajorVersion(_ node: String) -> Int? {
    let r = runSync(node, ["--version"])
    guard r.status == 0 else { return nil }
    let v = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines) // e.g. "v22.19.0"
    let body = v.hasPrefix("v") ? String(v.dropFirst()) : v
    let digits = body.prefix(while: { $0.isNumber })
    return Int(digits)
}

func nodeMajorMinor(_ node: String) -> (major: Int, minor: Int)? {
    let r = runSync(node, ["--version"])
    guard r.status == 0 else { return nil }
    let v = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    let body = v.hasPrefix("v") ? String(v.dropFirst()) : v
    let parts = body.split(separator: ".").compactMap { Int($0) }
    guard parts.count >= 2 else { return nil }
    return (parts[0], parts[1])
}

func isCompatibleNode(_ major: Int, _ minor: Int) -> Bool {
    if major >= 24 { return true }
    if major == 22 { return minor >= 19 }
    return false
}

func npmCli(_ node: String) -> String? {
    let nodeDir = (node as NSString).deletingLastPathComponent
    var candidates = [
        nodeDir + "/npm",                                        // sibling (official / brew / nvm layouts)
        nodeDir + "/../lib/node_modules/npm/bin/npm-cli.js",
    ]
    let r = runSync(node, ["-p", "process.config.variables.node_prefix"])
    if r.status == 0 {
        let prefix = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        candidates.append(prefix + "/lib/node_modules/npm/bin/npm-cli.js")
    }
    for c in candidates where exists(c) { return c }
    return nil
}

func nodeArch() -> String {
    #if arch(arm64)
    return "arm64"
    #else
    return "x64"
    #endif
}

func bundledNode() -> String? {
    guard let res = Bundle.main.resourceURL else { return nil }
    let p = res.appendingPathComponent("node")
                .appendingPathComponent(nodeArch())
                .appendingPathComponent("bin/node").path
    return exists(p) ? p : nil
}

func locateNode() -> String? {
    if let b = bundledNode() { return b }
    return findNode()
}

/// Downloads and extracts the official Node.js 24 runtime into the app support
/// folder when no compatible Node exists on the machine. Runs off the main thread.
func bootstrapNode(_ log: @escaping (String) -> Void) -> String? {
    let ver = "v22.24.0"          // latest Node 22 (runs on macOS 11+, incl. Monterey)
    let arch = nodeArch()
    let destRoot = appSupportDir() + "/node-runtime"
    let nodePath = destRoot + "/bin/node"
    if exists(nodePath) { return nodePath }

    let urlString = "https://nodejs.org/dist/\(ver)/node-\(ver)-darwin-\(arch).tar.gz"
    log("Node.js not found — downloading \(ver) (\(arch))…")
    guard let url = URL(string: urlString) else { return nil }

    try? FileManager.default.createDirectory(atPath: appSupportDir(),
                                             withIntermediateDirectories: true)
    let tmpTgz = appSupportDir() + "/node-download.tar.gz"
    try? FileManager.default.removeItem(atPath: tmpTgz)

    let sem = DispatchSemaphore(value: 0)
    var downloaded = false
    URLSession.shared.downloadTask(with: url) { tmp, _, _ in
        if let tmp = tmp {
            do {
                try FileManager.default.moveItem(at: tmp, to: URL(fileURLWithPath: tmpTgz))
                downloaded = true
            } catch {}
        }
        sem.signal()
    }.resume()
    sem.wait()

    guard downloaded else { log("Node.js download failed."); return nil }

    log("Extracting Node.js…")
    try? FileManager.default.removeItem(atPath: destRoot)
    try? FileManager.default.createDirectory(atPath: destRoot, withIntermediateDirectories: true)
    let r = runSync("/usr/bin/tar", ["-xzf", tmpTgz, "-C", destRoot, "--strip-components=1"])
    try? FileManager.default.removeItem(atPath: tmpTgz)

    if r.status == 0 && exists(nodePath) {
        log("Node.js \(ver) ready.")
        return nodePath
    }
    log("Node.js extraction failed:\n" + r.stderr + r.stdout)
    return nil
}

// ---------------------------------------------------------------------------
// Self test (run from a terminal:  Mieru --self-test)
// ---------------------------------------------------------------------------

func runSelfTest() -> Int32 {
    print("Mieru \(kAppVersion) self-test")
    print("arch       = \(nodeArch())")
    print("bundled    = \(bundledNode() != nil)")
    guard let node = locateNode() else {
        print("ERROR: Node.js not found (not bundled, none on PATH).")
        return 1
    }
    print("node       = \(node)")
    if let mm = nodeMajorMinor(node) {
        print("node major  = \(mm.major).\(mm.minor)")
        if !isCompatibleNode(mm.major, mm.minor) {
            print("ERROR: Mieru Harness requires Node 22.19+ or 24+ (found \(mm.major).\(mm.minor)).")
            return 1
        }
    } else {
        print("ERROR: could not read node version")
        return 1
    }
    if let npm = npmCli(node) {
        print("npm         = \(npm)")
    } else {
        print("WARN: npm CLI not located next to node")
    }
    print("runtime dir = \(appSupportDir())")
    print("dsh bin     = \(dshBinPath())")
    print("dsh installed = \(exists(dshBinPath()))")
    return 0
}

// ---------------------------------------------------------------------------
// DSH install
// ---------------------------------------------------------------------------

/// npm while it installs, so that quitting the app can stop it.
var installProcess: Process?

/// Installs DSH into a side folder and moves it into place only when it is complete.
/// The marker names the installed version: an interrupted install has none, and an app
/// update that asks for another DSH version no longer matches it. Both install again.
func installDSH(node: String, _ log: @escaping (String) -> Void) -> Bool {
    let fm = FileManager.default
    let runtime = appSupportDir() + "/runtime", staging = runtime + ".new", marker = "/.installed"
    let installed = try? String(contentsOfFile: runtime + marker, encoding: .utf8)
    if installed == kDSHTag && exists(dshBinPath()) {
        dedupeZod(runtime: runtime)
        return true
    }
    guard let npm = npmCli(node) else {
        log("npm was not found next to Node.js (\(node)).")
        return false
    }
    log(installed == nil ? "Installing Mieru Harness. The first time takes a few minutes…"
                         : "Updating Mieru Harness to \(kDSHTag)…")
    // Without a marker the old folder is incomplete, and two copies need about 2 GB.
    if installed == nil { try? fm.removeItem(atPath: runtime) }
    try? fm.removeItem(atPath: staging)
    do { try fm.createDirectory(atPath: staging, withIntermediateDirectories: true) } catch {
        log("Cannot create \(staging): \(error.localizedDescription)")
        return false
    }
    let path = (node as NSString).deletingLastPathComponent + ":"
        + (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
    let r = runSync(node, [npm, "install", "--no-audit", "--no-fund", "--prefix", staging, "\(kDSHPackage)@\(kDSHTag)"],
                    env: ["PATH": path], cwd: staging, onStart: { installProcess = $0 })
    installProcess = nil
    guard r.status == 0, exists(staging + "/node_modules/@deepseek-ai/dsh/lib/bin.js") else {
        print("[npm] " + r.stderr + r.stdout)
        try? fm.removeItem(atPath: staging)
        let why = r.stderr.split(separator: "\n").last { $0.contains("npm error") }.map(String.init) ?? "status \(r.status)"
        log("Mieru Harness could not be installed: \(why). Check your connection and free disk space.")
        return false
    }
    do {
        dedupeZod(runtime: staging)
        try kDSHTag.write(toFile: staging + marker, atomically: true, encoding: .utf8)
        try? fm.removeItem(atPath: runtime)
        try fm.moveItem(atPath: staging, toPath: runtime)
        return true
    } catch {
        log("Mieru Harness could not be installed: \(error.localizedDescription)")
        return false
    }
}

// ---------------------------------------------------------------------------
// App delegate
// ---------------------------------------------------------------------------

final class AppDelegate: NSObject, NSApplicationDelegate {
    var main: MainWindow!
    var server: DSHServer?
    var api: DSHAPI?
    var starting = false
    var restarting = false
    let updates = UpdateController()
    var ante: AnteWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if CommandLine.arguments.contains("--ante-window") { startAnteOnly(); return }
        Reporter.installHandlers()
        Reporter.harnessLog = { [weak self] in self?.server?.log ?? "" }
        DSHServer.stopLeftover()
        InterfaceFont.install()
        main = MainWindow()
        main.onRestart = { [weak self] in self?.restartHarness(nil) }
        buildMenu()
        main.window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
        start()
        updates.check(userInitiated: false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in Reporter.checkCrashes(in: self?.main.window) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        installProcess?.terminate()
        ante?.terminate()
        let pid = server.flatMap { $0.process.isRunning ? $0.process.processIdentifier : nil }
        api?.close()
        server?.stop()
        updates.installIfReady(serverPid: pid)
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
            ("About Mieru", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), "", nil),
            ("Check for Updates…", #selector(checkForUpdates(_:)), "", self),
            ("Report a Problem…", #selector(reportProblem(_:)), "", self),
            nil,
            ("Settings…", #selector(MainWindow.openSettings(_:)), ",", main),
            ("Set API Key…", #selector(setAPIKey(_:)), "", self),
            ("Restart Harness", #selector(restartHarness(_:)), "", self),
            ("Try Ante Engine (Experimental)…", #selector(openAnte(_:)), "", self),
            nil,
            ("Hide Mieru", #selector(NSApplication.hide(_:)), "h", nil),
            ("Quit Mieru", #selector(NSApplication.terminate(_:)), "q", nil),
        ])
        _ = menu("File", [
            ("New Session", #selector(MainWindow.newSessionAction(_:)), "n", main),
            ("Add Workspace…", #selector(MainWindow.addWorkspace(_:)), "o", main),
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
        for (i, name) in ["Files", "Terminal", "Jobs", "Info", "Browser"].enumerated() {
            let item = view.addItem(withTitle: name, action: #selector(MainWindow.showPanelTab(_:)), keyEquivalent: "\(i + 1)")
            item.keyEquivalentModifierMask = [.command, .option]
            item.target = main
            item.tag = i
        }
        _ = menu("Session", [
            ("Stop", #selector(MainWindow.stop(_:)), ".", main),
            ("Rename…", #selector(MainWindow.renameCurrent), "", main),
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

    @objc func setAPIKey(_ sender: Any?) {
        guard main.api != nil else { NSSound.beep(); return }
        main.askForKey()
    }

    @objc func restartHarness(_ sender: Any?) {
        guard !starting else { return }
        restarting = true
        main.detach()
        api = nil
        if let s = server, s.process.isRunning {
            s.onExit = { [weak self] _ in self?.restarting = false; self?.start() }
            s.stop()
        } else {
            restarting = false
            start()
        }
    }

    // -- startup ----------------------------------------------------------

    func start() {
        guard !starting else { return }
        starting = true
        server = nil
        main.setStatus("Starting Mieru Harness…", busy: true)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var problem = "Mieru Harness could not be started."
            let log: (String) -> Void = { msg in
                print("[Mieru] \(msg)")
                problem = msg
                DispatchQueue.main.async { self?.main.setStatus(msg, busy: true) }
            }
            let node = self?.prepare(log)
            DispatchQueue.main.async {
                guard let self = self else { return }
                guard let node = node else {
                    self.starting = false
                    self.main.setStatus(problem, busy: false)
                    return
                }
                self.launch(node)
            }
        }
    }

    /// Returns the Node.js to use once DSH is installed, or nil after logging why not.
    private func prepare(_ log: @escaping (String) -> Void) -> String? {
        guard let node = locateNode() ?? bootstrapNode(log) else {
            log("Node.js was not found and could not be downloaded. Check your connection, then choose Mieru > Restart Harness.")
            return nil
        }
        guard let v = nodeMajorMinor(node) else {
            log("The bundled Node.js does not run on this Mac (\(nodeArch())).")
            return nil
        }
        guard isCompatibleNode(v.major, v.minor) else {
            log("Mieru Harness requires Node 22.19+ or 24+ (found \(v.major).\(v.minor)).")
            return nil
        }
        return installDSH(node: node, log) ? node : nil
    }

    private func launch(_ node: String) {
        let s = DSHServer()
        server = s
        s.onExit = { [weak self] log in
            guard let self = self, self.server === s, !self.restarting else { return }
            self.starting = false
            self.main.detach()
            self.api = nil
            self.main.setStatus("Mieru Harness stopped. Choose Mieru > Restart Harness to start it again.\n\n" + log.suffix(400), busy: false)
            Reporter.harnessStopped(log: s.log, in: self.main.window)
        }
        s.onURL = { [weak self] url in
            guard let self = self else { return }
            var base = URLComponents()
            base.scheme = url.scheme
            base.host = url.host
            base.port = url.port
            base.path = "/"
            let api = DSHAPI(base: base.url!)
            self.api = api
            self.main.setStatus("Connecting…", busy: true)
            api.connect(launch: url) { [weak self] err in
                guard let self = self else { return }
                self.starting = false
                if let e = err { self.main.setStatus(e.description, busy: false); return }
                self.main.attach(api: api)
            }
        }
        main.setStatus("Starting Mieru Harness…", busy: true)
        do { try s.start(node: node, dsh: dshBinPath()) } catch {
            starting = false
            main.setStatus("Mieru Harness could not be started: \(error.localizedDescription)", busy: false)
        }
    }

    @objc func reportProblem(_ sender: Any?) { main.reportProblem(nil) }

    @objc func openAnte(_ sender: Any?) {
        if ante == nil {
            let path = MainWindow.defaultWorkspacePath
            try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            ante = AnteWindow(cwd: path)
        }
        ante?.show()
    }

    /// `--ante-window`: only the Ante preview, no DSH. For trying Ante and for tests:
    /// MIERU_ANTE_CWD picks the folder, MIERU_ANTE_PROMPT sends a first message, and
    /// MIERU_ANTE_SNAPSHOT names a folder for a PNG of the window at every pause and turn end.
    func startAnteOnly() {
        InterfaceFont.install()
        let env = ProcessInfo.processInfo.environment
        let a = AnteWindow(cwd: env["MIERU_ANTE_CWD"] ?? MainWindow.defaultWorkspacePath)
        ante = a
        let mainMenu = NSMenu(), holder = NSMenuItem(), m = NSMenu(title: "Mieru")
        m.addItem(withTitle: "Quit Mieru", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        holder.submenu = m
        mainMenu.addItem(holder)
        let edit = NSMenuItem(), em = NSMenu(title: "Edit")
        for (t, sel, k) in [("Copy", #selector(NSText.copy(_:)), "c"), ("Paste", #selector(NSText.paste(_:)), "v"), ("Select All", #selector(NSText.selectAll(_:)), "a")] {
            em.addItem(withTitle: t, action: sel, keyEquivalent: k)
        }
        edit.submenu = em
        mainMenu.addItem(edit)
        NSApp.mainMenu = mainMenu
        if let dir = env["MIERU_ANTE_SNAPSHOT"] {
            var n = 0
            a.onSettled = { [weak a] why in
                n += 1
                a?.snapshot(to: dir + "/ante-\(n)-\(why).png")
            }
        }
        a.show()
        NSApp.activate(ignoringOtherApps: true)
        if let prompt = env["MIERU_ANTE_PROMPT"] { a.send(prompt, []) }
    }

    @objc func checkForUpdates(_ sender: Any?) {
        updates.check(userInitiated: true)
    }
}

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------

if CommandLine.arguments.contains("--self-test") {
    exit(runSelfTest())
}

if let i = CommandLine.arguments.firstIndex(of: "--ante-test") {
    let rest = CommandLine.arguments.dropFirst(i + 1)
    exit(runAnteTest(rest.first ?? "List the files in this folder."))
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
