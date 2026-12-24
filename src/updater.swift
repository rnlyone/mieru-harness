import AppKit
import CryptoKit
import Foundation

// ---------------------------------------------------------------------------
// Self updater.
//
//   update.json -> download DMG -> check SHA-256 -> copy the app out of the DMG
//   -> check bundle id / version / code seal -> quit -> swap bundles -> relaunch
//
// The swap runs in a small detached shell script, because the app has to be
// gone before its bundle is replaced. If the swap fails, the old app is put back.
// Feed: {"latest": {version, notes, minMacOS, and downloads, sha256, size by "macos-arm64" / "macos-x64"}}
// ---------------------------------------------------------------------------

/// The environment override is for testing against a local server. The feed moved to
/// update.harness.mieru.or.id in 1.5.0 Preview 0.4; the old address is still published and is
/// asked when the new one cannot be reached.
let kUpdateFeedURL = ProcessInfo.processInfo.environment["DSH_NATIVE_UPDATE_FEED"]
    ?? "https://update.harness.mieru.or.id/update.json"
let kUpdateFeedFallback: String? = ProcessInfo.processInfo.environment["DSH_NATIVE_UPDATE_FEED"] == nil
    ? "https://dsh-native.ruzman.my.id/update.json" : nil

struct UpdateError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct UpdateInfo {
    let version: String
    let notes: String?
    let minMacOS: String?
    let dmgURL: URL?
    let sha256: String?
}

func versionComponents(_ v: String) -> [Int] {
    let core = v.split(separator: "-").first.map(String.init) ?? v
    return core.split(separator: ".").compactMap { Int($0) }
}

/// The numbers of a pre-release tag: "1.5.0-preview.0.1" → [0, 1]; none → nil.
func preReleaseComponents(_ v: String) -> [Int]? {
    guard let dash = v.firstIndex(of: "-") else { return nil }
    return v[v.index(after: dash)...].split(separator: ".").compactMap { Int($0) }
}

/// Semantic order: 1.5.0-preview.0.1 < 1.5.0-preview.0.2 < 1.5.0 < 1.5.1.
func isNewerVersion(_ a: String, than b: String) -> Bool {
    let ca = versionComponents(a)
    let cb = versionComponents(b)
    for i in 0..<max(ca.count, cb.count) {
        let x = i < ca.count ? ca[i] : 0
        let y = i < cb.count ? cb[i] : 0
        if x != y { return x > y }
    }
    switch (preReleaseComponents(a), preReleaseComponents(b)) {
    case (nil, nil), (nil, _?): return preReleaseComponents(b) != nil
    case (_?, nil): return false
    case let (pa?, pb?):
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0
            let y = i < pb.count ? pb[i] : 0
            if x != y { return x > y }
        }
        return false
    }
}

// ---------------------------------------------------------------------------
// Steps. All of these block, so call them off the main thread.
// ---------------------------------------------------------------------------

enum Updater {
    static var workDir: String { appSupportDir() + "/update" }
    static var logPath: String { appSupportDir() + "/update.log" }

    /// HTTPS only, except for a local test server.
    static func isAllowed(_ url: URL) -> Bool {
        if url.scheme == "https" { return true }
        return url.scheme == "http" && ["127.0.0.1", "localhost"].contains(url.host ?? "")
    }

    static func fetchLatest() throws -> UpdateInfo {
        do { return try fetchLatest(from: kUpdateFeedURL) } catch {
            guard let old = kUpdateFeedFallback else { throw error }
            note("feed \(kUpdateFeedURL) failed (\(error.localizedDescription)); trying \(old)")
            return try fetchLatest(from: old)
        }
    }

    static func fetchLatest(from feed: String) throws -> UpdateInfo {
        guard let url = URL(string: feed), isAllowed(url) else {
            throw UpdateError("The update address is not valid.")
        }
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.timeoutInterval = 15

        let sem = DispatchSemaphore(value: 0)
        var reply: (data: Data?, response: URLResponse?, error: Error?)
        URLSession.shared.dataTask(with: req) { d, r, e in
            reply = (d, r, e)
            sem.signal()
        }.resume()
        sem.wait()

        if let error = reply.error { throw error }
        let status = (reply.response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw UpdateError("The update server answered with HTTP \(status).") }
        return try parse(reply.data ?? Data())
    }

    static func parse(_ data: Data) throws -> UpdateInfo {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let latest = root["latest"] as? [String: Any],
              let version = latest["version"] as? String,
              // The version ends up in file names, so accept plain versions only.
              version.range(of: "^[0-9]+(\\.[0-9]+)*(-[0-9A-Za-z.]+)?$", options: .regularExpression) != nil
        else { throw UpdateError("The update server sent a reply this app cannot read.") }

        let downloads = latest["downloads"] as? [String: String] ?? [:]
        let hashes = latest["sha256"] as? [String: String] ?? [:]
        // The build for this Mac's chip first (smaller), the universal one otherwise.
        let key = ["macos-\(machineArch())", "macos-universal"].first { downloads[$0] != nil }
        let url = key.flatMap { downloads[$0] }.flatMap { URL(string: $0) }
        return UpdateInfo(version: version,
                          notes: latest["notes"] as? String,
                          minMacOS: latest["minMacOS"] as? String,
                          dmgURL: url.flatMap { isAllowed($0) ? $0 : nil },
                          sha256: key.flatMap { hashes[$0] }?.lowercased())
    }

    static func isSupportedHere(_ info: UpdateInfo) -> Bool {
        guard let min = info.minMacOS else { return true }
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return !isNewerVersion(min, than: "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)")
    }

    /// False when the app runs from the DMG, is translocated by Gatekeeper, or
    /// sits in a folder this user cannot write to.
    static func canReplaceRunningApp() -> Bool {
        let app = Bundle.main.bundleURL
        let fm = FileManager.default
        return app.pathExtension == "app"
            && fm.isWritableFile(atPath: app.path)
            && fm.isWritableFile(atPath: app.deletingLastPathComponent().path)
    }

    static func resetWorkDir() throws {
        try? FileManager.default.removeItem(atPath: workDir)
        try FileManager.default.createDirectory(atPath: workDir, withIntermediateDirectories: true)
    }

    static func sha256(of file: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: file)
        defer { try? h.close() }
        var hasher = SHA256()
        while try autoreleasepool(invoking: {
            let chunk = h.readData(ofLength: 4 << 20)   // the older call: read(upToCount:) needs 10.15.4
            guard !chunk.isEmpty else { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func verifyChecksum(_ dmg: URL, _ info: UpdateInfo) throws {
        guard let expected = info.sha256 else { return }
        guard try sha256(of: dmg) == expected else {
            throw UpdateError("The downloaded file does not match its published checksum, so it was not installed.")
        }
    }

    /// Appends a timestamped line to update.log, so a stuck or failed update can be traced.
    static func note(_ line: String) {
        try? FileManager.default.createDirectory(atPath: appSupportDir(), withIntermediateDirectories: true)
        let text = ISO8601DateFormatter().string(from: Date()) + " " + line + "\n"
        if let h = FileHandle(forWritingAtPath: logPath) { h.seekToEndOfFile(); h.write(Data(text.utf8)); h.closeFile() }
        else { try? text.write(toFile: logPath, atomically: true, encoding: .utf8) }
    }

    /// Runs one step of the update with a time limit; `stage` can stop it. Output goes to
    /// files, not pipes: a helper that hdiutil leaves running could hold a pipe open forever.
    static func step(_ name: String, _ exec: String, _ args: [String], timeout: Double, _ stage: StageProgress?) throws -> RunResult {
        try stage?.check()
        note("start \(name)")
        let started = Date()
        let out = workDir + "/step.out", err = workDir + "/step.err"
        FileManager.default.createFile(atPath: out, contents: nil)
        FileManager.default.createFile(atPath: err, contents: nil)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exec)
        p.arguments = args
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle(forWritingAtPath: out)
        p.standardError = FileHandle(forWritingAtPath: err)
        do { try p.run() } catch { throw UpdateError("The update could not run \(name): \(error.localizedDescription)") }
        stage?.running(p)
        var timedOut = false
        while p.isRunning {
            if Date().timeIntervalSince(started) > timeout { timedOut = true; p.terminate(); break }
            Thread.sleep(forTimeInterval: 0.2)
        }
        p.waitUntilExit()
        stage?.running(nil)
        let r = RunResult(status: p.terminationStatus,
                          stdout: (try? String(contentsOfFile: out, encoding: .utf8)) ?? "",
                          stderr: (try? String(contentsOfFile: err, encoding: .utf8)) ?? "")
        note("end \(name) status \(r.status) after \(Int(Date().timeIntervalSince(started))) s" + (r.stderr.isEmpty ? "" : ": " + String(r.stderr.prefix(500))))
        try stage?.check()
        if timedOut { throw UpdateError("The update stopped: \(name) took longer than \(Int(timeout / 60)) minutes.") }
        return r
    }

    /// The size of every file in a folder, for copy progress.
    static func folderSize(_ path: String) -> Int64 {
        guard let e = FileManager.default.enumerator(at: URL(fileURLWithPath: path), includingPropertiesForKeys: [.fileSizeKey], options: []) else { return 0 }
        var total: Int64 = 0
        for case let u as URL in e { total += Int64((try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
        return total
    }

    /// Copies the new app out of the DMG and checks it. Returns the copy.
    static func stage(_ dmg: URL, _ info: UpdateInfo, progress stage: StageProgress? = nil) throws -> URL {
        let mount = workDir + "/mnt"
        try FileManager.default.createDirectory(atPath: mount, withIntermediateDirectories: true)
        stage?.set("Opening the disk image…", 0.80)
        let attach = try step("opening the disk image", "/usr/bin/hdiutil", ["attach", dmg.path, "-nobrowse", "-readonly",
                                                  "-noautoopen", "-noverify", "-mountpoint", mount], timeout: 180, stage)
        guard attach.status == 0 else {
            throw UpdateError("The update disk image could not be opened.\n" + attach.stderr)
        }
        defer { _ = try? step("closing the disk image", "/usr/bin/hdiutil", ["detach", mount, "-force"], timeout: 60, nil) }

        // 1.2 renamed the app; older images carry DeepSeek.app.
        guard let source = ["Mieru.app", "DeepSeek.app"].map({ mount + "/" + $0 }).first(where: { exists($0) }) else {
            throw UpdateError("The update disk image does not contain Mieru.app.")
        }

        let staged = URL(fileURLWithPath: workDir + "/Mieru.app")
        let total = folderSize(source)
        let fmt = ByteCountFormatter()
        var copying = true
        stage?.set("Copying Mieru \(info.version)…", 0.83)
        DispatchQueue.global().async {
            while copying {
                let done = folderSize(staged.path)
                if total > 0, done > 0 { stage?.set("Copying Mieru \(info.version)… \(fmt.string(fromByteCount: done)) of \(fmt.string(fromByteCount: total))", 0.83 + 0.14 * min(1, Double(done) / Double(total))) }
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
        let copy: RunResult
        do { copy = try step("copying the app", "/usr/bin/ditto", [source, staged.path], timeout: 600, stage) } catch { copying = false; throw error }
        copying = false
        guard copy.status == 0 else { throw UpdateError("The update could not be unpacked.\n" + copy.stderr) }

        let plist = NSDictionary(contentsOf: staged.appendingPathComponent("Contents/Info.plist"))
        guard plist?["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier else {
            throw UpdateError("The update is not a copy of this app.")
        }
        let found = plist?["CFBundleShortVersionString"] as? String ?? "unknown"
        guard found == info.version else {
            throw UpdateError("The update server announced \(info.version), but the download contains \(found).")
        }
        stage?.set("Checking the signature…", 0.97)
        let seal = try step("checking the signature", "/usr/bin/codesign", ["--verify", "--deep", "--strict", staged.path], timeout: 600, stage)
        guard seal.status == 0 else { throw UpdateError("The update is damaged.\n" + seal.stderr) }
        return staged
    }

    /// Puts the staged app where the running one is, now: the running copy keeps working
    /// from memory until it relaunches. The previous version is kept until the move worked.
    static func replaceInPlace(staged: URL) throws -> URL {
        let fm = FileManager.default
        let current = Bundle.main.bundleURL
        var dest = current
        if current.lastPathComponent == "DeepSeek.app" {
            let renamed = current.deletingLastPathComponent().appendingPathComponent("Mieru.app")
            if !fm.fileExists(atPath: renamed.path) { dest = renamed }
        }
        let old = current.deletingLastPathComponent().appendingPathComponent(".\(current.lastPathComponent).old-\(getpid())")
        try? fm.removeItem(at: old)
        try fm.moveItem(at: current, to: old)
        do {
            try fm.moveItem(at: staged, to: dest)
        } catch {
            try? fm.moveItem(at: old, to: current)
            throw UpdateError("Couldn't put the new version in place: \(error.localizedDescription)")
        }
        try? fm.removeItem(at: old)
        try? fm.removeItem(at: staged.deletingLastPathComponent())
        note("replaced \(current.path) with the new version at \(dest.path)")
        return dest
    }

    /// Opens the app at `path` once this process has quit.
    static func relaunch(_ path: URL) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "while kill -0 \(getpid()) 2>/dev/null; do sleep 0.2; done; open \"$0\"", path.path]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
    }

    /// Starts the script that waits for `pids` to exit and then swaps the bundles.
    static func launchInstaller(staged: URL, waitFor pids: [Int32], relaunch: Bool) throws {
        let script = """
        app=$1; new=$2; relaunch=$3; dest=$4; shift 4
        echo "$(date) installing $new over $app"
        tries=0
        for pid in "$@"; do
            while kill -0 "$pid" 2>/dev/null && [ $tries -lt 150 ]; do
                sleep 0.2; tries=$((tries + 1))
            done
        done
        old="$app.old-$$"
        if mv "$app" "$old"; then
            if mv "$new" "$dest"; then
                rm -rf "$old"
                echo "installed at $dest"
            else
                rm -rf "$app"; mv "$old" "$app"
                echo "FAILED: kept the previous version"
            fi
        else
            echo "FAILED: could not move the previous version"
        fi
        rm -rf "$(dirname "$new")"
        if [ "$relaunch" = 1 ]; then open "$dest"; fi
        """
        FileManager.default.createFile(atPath: logPath, contents: nil)
        let log = try FileHandle(forWritingTo: URL(fileURLWithPath: logPath))
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        // A copy still named DeepSeek.app (before the rename) comes back as Mieru.app.
        let current = Bundle.main.bundleURL
        var dest = current
        if current.lastPathComponent == "DeepSeek.app" {
            let renamed = current.deletingLastPathComponent().appendingPathComponent("Mieru.app")
            if !FileManager.default.fileExists(atPath: renamed.path) { dest = renamed }
        }
        p.arguments = ["-c", script, "dsh-updater", current.path, staged.path,
                       relaunch ? "1" : "0", dest.path] + pids.map(String.init)
        p.currentDirectoryURL = URL(fileURLWithPath: "/")
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = log
        p.standardError = log
        try p.run()
    }
}

/// What the steps after the download report to the window, and how Cancel stops them.
final class StageProgress {
    private let lock = NSLock()
    private var cancelled = false
    private var process: Process?
    let onChange: (String, Double) -> Void

    init(_ onChange: @escaping (String, Double) -> Void) { self.onChange = onChange }

    func set(_ text: String, _ fraction: Double) { onChange(text, fraction) }
    func running(_ p: Process?) {
        lock.lock(); process = p; let stop = cancelled; lock.unlock()
        if stop, let p = p, p.isRunning { p.terminate() }
    }
    func cancel() {
        lock.lock(); cancelled = true; let p = process; lock.unlock()
        if let p = p, p.isRunning { p.terminate() }
    }
    func check() throws {
        lock.lock(); let stop = cancelled; lock.unlock()
        if stop { throw URLError(.cancelled) }
    }
}

/// One blocking, cancellable download with progress, by /usr/bin/curl: it follows
/// redirects, retries, and resumes a dropped connection, where URLSession left updates
/// stuck. Progress is the file's size against the length the server announced.
final class UpdateDownload {
    private let url: URL
    private let dest: URL
    private let onProgress: (Int64, Int64) -> Void
    private var process: Process?
    private var cancelled = false

    init(from url: URL, to dest: URL, onProgress: @escaping (Int64, Int64) -> Void) {
        self.url = url
        self.dest = dest
        self.onProgress = onProgress
    }

    /// The size the server gives for `url`, following redirects; 0 when it says nothing.
    static func length(of url: URL) -> Int64 {
        let r = runSync("/usr/bin/curl", ["-sSIL", "--max-time", "20", url.absoluteString])
        let lengths = r.stdout.components(separatedBy: "\n").compactMap { line -> Int64? in
            let l = line.lowercased()
            guard l.hasPrefix("content-length:") else { return nil }
            return Int64(l.dropFirst(15).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return lengths.last ?? 0
    }

    func run() throws {
        let total = UpdateDownload.length(of: url)
        try? FileManager.default.removeItem(at: dest)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        p.arguments = ["-fsSL", "--retry", "4", "--retry-delay", "2", "--retry-all-errors", "--connect-timeout", "20",
                       "-C", "-", "-o", dest.path, url.absoluteString]
        let err = Pipe()
        p.standardError = err
        p.standardOutput = FileHandle.nullDevice
        process = p
        try p.run()
        let watch = DispatchSource.makeTimerSource(queue: .global())
        watch.schedule(deadline: .now(), repeating: 0.3)
        watch.setEventHandler { [weak self] in
            guard let self = self else { return }
            let got = ((try? FileManager.default.attributesOfItem(atPath: self.dest.path)[.size]) as? NSNumber)?.int64Value ?? 0
            self.onProgress(got, total)
        }
        watch.resume()
        p.waitUntilExit()
        watch.cancel()
        if cancelled { throw URLError(.cancelled) }
        guard p.terminationStatus == 0 else {
            let why = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw UpdateError("The download failed" + (why.isEmpty ? " (curl \(p.terminationStatus))." : ": " + why))
        }
        let got = ((try? FileManager.default.attributesOfItem(atPath: dest.path)[.size]) as? NSNumber)?.int64Value ?? 0
        onProgress(got, max(total, got))
    }

    func cancel() {
        cancelled = true
        process?.terminate()
    }
}

// ---------------------------------------------------------------------------
// UI
// ---------------------------------------------------------------------------

final class UpdateController: NSObject {
    private var busy = false
    private var ready: (version: String, app: URL)?
    private var relaunch = false
    private var download: UpdateDownload?
    private var staging: StageProgress?
    private var stepText = ""
    private var stepStarted = Date()
    private var ticker: Timer?
    private var cancelling = false

    private var panel: NSPanel?
    private let bar = NSProgressIndicator()
    private let label = NSTextField(labelWithString: "")
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)

    /// `userInitiated` false = the quiet check at launch: only speaks up for an update.
    func check(userInitiated: Bool) {
        if let ready = ready { return askToRelaunch(ready.version) }
        if installed != nil { return askToRelaunch("update") }
        if busy { panel?.makeKeyAndOrderFront(nil); return }
        busy = true
        DispatchQueue.global(qos: .utility).async {
            let result = Result { try Updater.fetchLatest() }
            DispatchQueue.main.async {
                self.busy = false
                switch result {
                case .failure(let error):
                    print("[Mieru] update check failed: \(error.localizedDescription)")
                    if userInitiated { self.alert("Couldn't check for updates", error.localizedDescription) }
                case .success(let info):
                    self.handle(info, userInitiated: userInitiated)
                }
            }
        }
    }

    private func handle(_ info: UpdateInfo, userInitiated: Bool) {
        guard isNewerVersion(info.version, than: kAppVersion) else {
            if userInitiated {
                alert("You're up to date", "Mieru \(kAppVersion) is the latest version.")
            }
            return
        }
        guard Updater.isSupportedHere(info) else {
            if userInitiated {
                alert("Mieru \(info.version) needs a newer macOS",
                      "It requires macOS \(info.minMacOS ?? "") or later. You can keep using \(kAppVersion).")
            }
            return
        }
        guard let url = info.dmgURL else {
            if userInitiated { alert("No download link", "The update feed did not provide a download for this Mac.") }
            return
        }
        let a = NSAlert()
        a.messageText = "Update available: \(info.version)"
        a.informativeText = "Current version: \(kAppVersion)."
            + (info.notes.map { $0.isEmpty ? "" : "\n\n" + $0 } ?? "")
        a.addButton(withTitle: "Download & Install")
        a.addButton(withTitle: "Later")
        let done: (NSApplication.ModalResponse) -> Void = { [weak self] r in if r == .alertFirstButtonReturn { self?.startDownload(info, url) } }
        // A sheet: an app-modal alert would hold up the running turns until it is answered.
        if let w = NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }), w.attachedSheet == nil { a.beginSheetModal(for: w, completionHandler: done) }
        else { done(a.runModal()) }
    }

    /// Shows one step: its text, the overall progress, and after a while how long it has run.
    private func show(_ text: String, _ fraction: Double?) {
        guard !cancelling else { return }
        if text != stepText { stepText = text; stepStarted = Date() }
        if let f = fraction {
            bar.isIndeterminate = false
            bar.stopAnimation(nil)
            bar.doubleValue = f
        }
        tick()
    }
    private func tick() {
        let seconds = Int(Date().timeIntervalSince(stepStarted))
        label.stringValue = stepText + (seconds >= 5 && !stepText.contains(" of ") ? "  (\(seconds) s)" : "")
    }

    private func startDownload(_ info: UpdateInfo, _ url: URL) {
        busy = true
        cancelling = false
        showPanel("Downloading Mieru \(info.version)…")
        Updater.note("update to \(info.version) from \(kAppVersion): downloading \(url.absoluteString)")
        // Keep macOS from napping the app while it works in the background.
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled],
                                                             reason: "Downloading and checking a Mieru update")
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        ticker = t
        let dmg = URL(fileURLWithPath: Updater.workDir + "/Mieru-\(info.version)-macos.dmg")
        let fmt = ByteCountFormatter()
        let dl = UpdateDownload(from: url, to: dmg) { got, total in
            DispatchQueue.main.async {
                guard total > 0 else { return }
                // The download is the first three quarters of the bar; checking the rest.
                self.show("Downloading Mieru \(info.version)… "
                    + "\(fmt.string(fromByteCount: got)) of \(fmt.string(fromByteCount: total))", 0.75 * Double(got) / Double(total))
            }
        }
        download = dl
        let stage = StageProgress { text, fraction in DispatchQueue.main.async { self.show(text, fraction) } }
        staging = stage
        // Without a checksum, or where we cannot write, hand the DMG to the user instead.
        let automatic = info.sha256 != nil && Updater.canReplaceRunningApp()

        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { () -> URL in
                try Updater.resetWorkDir()
                try dl.run()
                Updater.note("downloaded")
                stage.set("Verifying the download…", 0.76)
                try Updater.verifyChecksum(dmg, info)
                try stage.check()
                if automatic {
                    let app = try Updater.stage(dmg, info, progress: stage)
                    try? FileManager.default.removeItem(at: dmg)
                    stage.set("Installing…", 0.98)
                    // Replaced where it is now; if that fails, at quit as before.
                    if let placed = try? Updater.replaceInPlace(staged: app) { return placed }
                    return app
                }
                let dest = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent(dmg.lastPathComponent)
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.moveItem(at: dmg, to: dest)
                return dest
            }
            DispatchQueue.main.async {
                self.busy = false
                self.download = nil
                self.staging = nil
                self.ticker?.invalidate()
                self.ticker = nil
                ProcessInfo.processInfo.endActivity(activity)
                self.panel?.orderOut(nil)
                switch result {
                case .failure(let error):
                    try? FileManager.default.removeItem(atPath: Updater.workDir)
                    if (error as? URLError)?.code == .cancelled { Updater.note("cancelled"); return }
                    Updater.note("failed: \(error.localizedDescription)")
                    self.failed(info, error.localizedDescription)
                case .success(let app) where automatic:
                    if !app.path.hasPrefix(Updater.workDir) {
                        self.installed = app
                    } else {
                        self.ready = (info.version, app)
                    }
                    self.askToRelaunch(info.version)
                case .success(let file):
                    NSWorkspace.shared.open(file)
                    self.alert("Downloaded \(info.version)",
                               "Mieru can't replace itself where it is now. Quit it, then drag the new Mieru.app into Applications.")
                }
            }
        }
    }

    /// The new version already in place (replaced while running): only a relaunch is left.
    private var installed: URL?

    private func askToRelaunch(_ version: String) {
        let a = NSAlert()
        a.messageText = "Mieru \(version) is ready"
        a.informativeText = installed != nil
            ? "It is installed. Relaunch to start using it; running tasks stop."
            : "Relaunching stops any task that is still running in Mieru."
        a.addButton(withTitle: "Relaunch Now")
        a.addButton(withTitle: installed != nil ? "Later" : "Install When I Quit")
        if a.runModal() == .alertFirstButtonReturn {
            relaunch = true
            if let app = installed { Updater.relaunch(app) }
            NSApplication.shared.terminate(nil)
        }
    }

    /// Called while the app terminates. `serverPid` is the DSH process, which must
    /// release its port before the new version starts.
    func installIfReady(serverPid: Int32?) {
        guard let ready = ready else { return }
        do {
            try Updater.launchInstaller(staged: ready.app,
                                        waitFor: [getpid()] + (serverPid.map { [$0] } ?? []),
                                        relaunch: relaunch)
        } catch { print("[Mieru] could not start the installer: \(error)") }
    }

    @objc private func cancelDownload(_ sender: Any?) {
        cancelling = true
        cancelButton.isEnabled = false
        label.stringValue = "Cancelling…"
        download?.cancel()
        staging?.cancel()
    }

    /// The update failed: say why, and offer to report it with the update log.
    private func failed(_ info: UpdateInfo, _ why: String) {
        let a = NSAlert()
        a.messageText = "Update failed"
        a.informativeText = why + "\n\nMieru \(kAppVersion) was not changed. You can also install \(info.version) by hand from harness.mieru.or.id."
        a.addButton(withTitle: "OK")
        a.addButton(withTitle: "Report Bug")
        guard a.runModal() == .alertSecondButtonReturn else { return }
        let log = (try? String(contentsOfFile: Updater.logPath, encoding: .utf8)).map { String($0.suffix(6000)) } ?? ""
        var report = Reporter.base(kind: "error", title: "Update to \(info.version) failed: " + (why.components(separatedBy: "\n").first ?? why),
                                   message: why + "\n\nupdate.log:\n" + Reporter.scrub(log))
        report["code"] = "UPDATE"
        Reporter.present(report, prompt: "Report this update problem?", in: nil) { _ in }
    }

    private func alert(_ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.runModal()
    }

    private func showPanel(_ text: String) {
        if panel == nil {
            let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 400, height: 110),
                            styleMask: [.titled], backing: .buffered, defer: false)
            p.title = "Mieru Update"
            p.isReleasedWhenClosed = false
            label.frame = NSRect(x: 20, y: 74, width: 360, height: 18)
            bar.frame = NSRect(x: 20, y: 48, width: 360, height: 20)
            bar.maxValue = 1
            cancelButton.frame = NSRect(x: 290, y: 10, width: 96, height: 32)
            cancelButton.bezelStyle = .rounded
            cancelButton.keyEquivalent = "\u{1b}"
            cancelButton.target = self
            cancelButton.action = #selector(cancelDownload(_:))
            [label, bar, cancelButton].forEach { p.contentView?.addSubview($0) }
            p.center()
            panel = p
        }
        stepText = text
        stepStarted = Date()
        label.stringValue = text
        bar.isIndeterminate = true
        bar.startAnimation(nil)
        cancelButton.isEnabled = true
        panel?.makeKeyAndOrderFront(nil)
    }
}

// ---------------------------------------------------------------------------
// Terminal:  Mieru --check-update | --install-update
// ---------------------------------------------------------------------------

func runUpdateCommand(install: Bool) -> Int32 {
    do {
        let info = try Updater.fetchLatest()
        print("installed = \(kAppVersion)\nlatest    = \(info.version)")
        guard isNewerVersion(info.version, than: kAppVersion) else { print("Up to date."); return 0 }
        guard Updater.isSupportedHere(info) else {
            throw UpdateError("\(info.version) requires macOS \(info.minMacOS ?? "") or later.")
        }
        guard install else { print("Update available."); return 0 }
        guard let url = info.dmgURL else { throw UpdateError("The feed has no download for this Mac.") }
        guard info.sha256 != nil else { throw UpdateError("The feed has no checksum, so it cannot be installed automatically.") }
        guard Updater.canReplaceRunningApp() else {
            throw UpdateError("This copy of the app cannot be replaced (read-only location).")
        }
        try Updater.resetWorkDir()
        let dmg = URL(fileURLWithPath: Updater.workDir + "/update.dmg")
        print("Downloading \(url.absoluteString)")
        let download = UpdateDownload(from: url, to: dmg) { got, total in
            if total > 0 { print(String(format: "\r  %.0f%%", 100 * Double(got) / Double(total)), terminator: "") }
        }
        try download.run()
        print("")
        try Updater.verifyChecksum(dmg, info)
        print("Checksum OK. Unpacking…")
        let app = try Updater.stage(dmg, info)
        let placed = try Updater.replaceInPlace(staged: app)
        print("Installed \(info.version) at \(placed.path). Log: \(Updater.logPath)")
        return 0
    } catch {
        try? FileManager.default.removeItem(atPath: Updater.workDir)
        print("ERROR: \(error.localizedDescription)")
        return 1
    }
}
