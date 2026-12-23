// `--ui-bench`: times the window the way a person uses it and prints one JSON line.
// MIERU_STYLE=glass|minimal picks the look. Run from a copy with its own bundle id.

import AppKit
import IOKit

private func processStart() -> Double {
    var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
    sysctl(&mib, 4, &info, &size, nil, 0)
    let t = info.kp_proc.p_un.__p_starttime
    return Double(t.tv_sec) + Double(t.tv_usec) / 1e6
}
private func wall() -> Double { var t = timeval(); gettimeofday(&t, nil); return Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
private func ownCPU() -> Double {
    var u = rusage(); getrusage(RUSAGE_SELF, &u)
    return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6
}
private func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let r = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return r == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
}
private func gpuBusy() -> Double {
    var it: io_iterator_t = 0
    guard IOServiceGetMatchingServices(0, IOServiceMatching("IOAccelerator"), &it) == KERN_SUCCESS else { return -1 }
    defer { IOObjectRelease(it) }
    var best = -1
    while case let s = IOIteratorNext(it), s != 0 {
        if let p = IORegistryEntryCreateCFProperty(s, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any],
           let u = p["Device Utilization %"] as? Int { best = max(best, u) }
        IOObjectRelease(s)
    }
    return Double(best)
}
private func shell(_ path: String, _ args: [String]) -> String {
    let p = Process(), pipe = Pipe()
    p.executableURL = URL(fileURLWithPath: path); p.arguments = args; p.standardOutput = pipe
    try? p.run(); let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return String(data: d, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
}
/// CPU seconds WindowServer has used: the blur of the glass is drawn there, not in Mieru.
private func serverCPU(_ pid: String) -> Double {
    shell("/bin/ps", ["-o", "time=", "-p", pid]).split(separator: ":").reduce(0) { $0 * 60 + (Double($1) ?? 0) }
}

func runUIBench() -> Never {
    let start = processStart()
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.accessory)   // never takes the keyboard from the app in front
    setvbuf(stdout, nil, _IOLBF, 0)
    let id = Bundle.main.bundleIdentifier ?? ""
    guard id != "app.dsh.native", id != "app.dsh.native.preview" else { print("Not with the user's preferences."); exit(2) }
    var out: [String: Double] = [:]
    let server = shell("/usr/bin/pgrep", ["-x", "WindowServer"])

    func wait(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
    func all(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(all) }

    InterfaceFont.install()
    let mw = MainWindow()
    if ProcessInfo.processInfo.environment["MIERU_BENCH_LIGHT"] != nil { NSApp.appearance = NSAppearance(named: .aqua) }
    // On top, so that WindowServer really draws it; blur as in the window in use.
    mw.window.level = .floating
    mw.window.setFrame(NSRect(x: 40, y: 60, width: 1280, height: 800), display: false)
    mw.window.orderFrontRegardless()
    func shot(_ name: String) {
        guard let base = ProcessInfo.processInfo.environment["MIERU_BENCH_SHOT"] else { return }
        _ = shell("/usr/sbin/screencapture", ["-x", "-o", "-l", String(mw.window.windowNumber), "\(base)-\(name).png"])
    }
    func liven() { for v in all(mw.window.contentView!) { (v as? NSVisualEffectView).map { if $0.state == .followsWindowActiveState { $0.state = .active } } } }
    func draw() { mw.window.layoutIfNeeded(); mw.window.displayIfNeeded(); CATransaction.flush() }
    liven(); draw()
    out["launch_ms"] = (wall() - start) * 1000
    // MIERU_BENCH_LAUNCH: only the time to the first frame.
    if ProcessInfo.processInfo.environment["MIERU_BENCH_LAUNCH"] != nil { print("LAUNCH \(Int(out["launch_ms"]!))"); exit(0) }
    wait(1)
    out["mem_empty_mb"] = footprintMB()

    // A long session: 150 questions, each answered with a heading, a list, code and a table.
    let model = SessionModel(api: nil, sessionId: "bench")
    for i in 0..<300 {
        let q = i % 2 == 0
        let text = q ? "Question \(i / 2): how does the parser handle nested input, and what should change?"
            : "## Result \(i / 2)\n\nThe parser walks the input **once** and keeps a small stack. See `parse()`.\n\n- Reads a token\n- Pushes on open, pops on close\n- Reports the first mismatch\n\n```swift\nfunc parse(_ s: String) -> Bool {\n    var depth = 0\n    for c in s { depth += c == \"(\" ? 1 : c == \")\" ? -1 : 0 }\n    return depth == 0\n}\n```\n\n| Case | Before | After |\n|---|---|---|\n| small | 12 ms | 3 ms |\n| large | 340 ms | 41 ms |"
        let body: J = ["content": [["type": "text", "text": text]]]
        let data: J = q ? ["id": "m\(i)", "source": ["kind": "user"], "content": [["type": "text", "text": text]]] : ["message": body]
        model.feed(["type": "event", "event": ["seq": i + 1, "type": q ? "user/message" : "assistant/message", "time": Date().timeIntervalSince1970 * 1000, "data": data] as J])
    }
    let items = model.items()
    mw.composer.isHidden = false
    // As the app does it: the last 3 turns on opening, 3 more each time the reader scrolls up.
    let users = items.indices.filter { items[$0].kind == .user }
    guard users.count == 150 else { print("expected 150 turns, got \(users.count)"); exit(1) }
    func last(_ turns: Int) -> [Item] { Array(items[users[users.count - turns]...]) }
    var t = wall()
    mw.transcript.show(last(3), hasMore: false, loadEarlier: nil); mw.transcript.scrollToEnd(); liven(); draw()
    out["open_session_ms"] = (wall() - t) * 1000
    wait(1.5)
    out["mem_session_mb"] = footprintMB()
    shot("open")
    mw.transcript.scrollToEnd(); wait(0.3)
    out["panel_shown"] = mw.rightPanel.isHidden ? 0 : 1
    /// Runs `step` `n` times: the time each takes to lay out, draw and commit, and what it costs.
    func phase(_ name: String, _ n: Int, _ step: (Int) -> Void) {
        var frames: [Double] = [], gpu: [Double] = []
        let cpu = ownCPU(), ws = serverCPU(server), began = wall()
        for i in 0..<n {
            let f = wall()
            step(i); draw()
            frames.append((wall() - f) * 1000)
            wait(max(0, 1.0 / 60 - (wall() - f)))
            if i % 6 == 0 { gpu.append(gpuBusy()) }
        }
        frames.sort()
        let lasted = wall() - began
        out[name + "_ms_median"] = frames[n / 2]
        out[name + "_ms_p95"] = frames[n * 95 / 100]
        out[name + "_over_16ms_pct"] = Double(frames.filter { $0 > 16.7 }.count) * 100 / Double(n)
        out[name + "_gpu_pct"] = gpu.reduce(0, +) / Double(max(gpu.count, 1))
        out[name + "_cpu_pct"] = (ownCPU() - cpu) / lasted * 100
        out[name + "_server_cpu_pct"] = (serverCPU(server) - ws) / lasted * 100
    }

    guard let scroll = all(mw.transcript).compactMap({ $0 as? NSScrollView }).first, let doc = scroll.documentView else { print("no scroll view"); exit(1) }
    let clip = scroll.contentView
    func scrollBy(_ i: Int) {
        let max = Swift.max(0, doc.frame.height - clip.bounds.height)
        let y = doc.isFlipped ? Swift.max(0, max - CGFloat(i) * 60) : Swift.min(max, CGFloat(i) * 60)
        clip.scroll(to: NSPoint(x: 0, y: y)); scroll.reflectScrolledClipView(clip)
    }
    phase("scroll", 240, scrollBy)
    phase("scroll_again", 240, scrollBy)   // rows already built once
    mw.transcript.scrollToEnd(); wait(0.3)

    // Older turns, a page at a time.
    var loaded = 3
    for n in stride(from: 6, through: 30, by: 3) {
        t = wall()
        mw.transcript.show(last(n), hasMore: false, loadEarlier: nil); liven(); draw()
        let ms = (wall() - t) * 1000
        loaded = n
        if n == 6 || n == 15 || n == 30 { out["load_to_\(n)_turns_ms"] = ms }
        wait(0.05)
        if ms > 4000 { out["load_stopped_at_turns"] = Double(n); break }
    }
    out["mem_30_turns_mb"] = footprintMB()
    phase("scroll_long", 240) { scrollBy($0); wait(0.001) }   // back through the long session; queued work is in the frame
    out["mem_scrolled_mb"] = footprintMB()
    mw.transcript.scrollToEnd(); wait(0.3)
    mw.transcript.scrollToEnd(); wait(0.5)
    phase("resize", 60) { i in
        let w = 1280 - CGFloat(i < 30 ? i : 60 - i) * 10
        mw.window.setFrame(NSRect(x: 40, y: 60, width: w, height: 800), display: false)
    }
    mw.window.setFrame(NSRect(x: 40, y: 60, width: 1280, height: 800), display: false); wait(0.5)
    mw.transcript.scrollToEnd(); wait(1)
    shot("resized")
    out["column_pt"] = Double(all(mw.transcript).compactMap { $0 as? RowView }.last?.frame.width ?? -1)
    out["area_pt"] = Double(mw.transcript.frame.width)
    phase("idle", 300) { _ in }

    // The agent at work: the running step's loader and the sheen on its title.
    var tool = Item(id: "run", kind: .tool, seq: 301); tool.name = "bash"; tool.status = "running"; tool.live = true; tool.args = ["command": "swift build"]
    mw.transcript.show(last(loaded) + [tool], hasMore: false, loadEarlier: nil); mw.transcript.scrollToEnd(); liven(); draw(); wait(1)
    out["live_steps"] = Double(all(mw.window.contentView!).filter { $0 is StepHeader }.count)
    phase("working", 360) { _ in }

    out["mem_end_mb"] = footprintMB()
    out["effect_views"] = Double(all(mw.window.contentView!).filter { $0 is NSVisualEffectView }.count)
    out["views"] = Double(all(mw.window.contentView!).count)
    shot("end")
    // Switching the style in Settings changes the surfaces in place, both ways.
    let was = Theme.minimal
    for (i, on) in [!was, was].enumerated() {
        Theme.minimal = on
        NotificationCenter.default.post(name: Theme.styleChanged, object: nil)
        wait(0.3)
        out["switch\(i)_effect_views"] = Double(all(mw.window.contentView!).filter { $0 is NSVisualEffectView }.count)
    }
    if let base = ProcessInfo.processInfo.environment["MIERU_BENCH_SHOT"], let w = mw.openSettings() {
        w.show(page: 7); w.window.level = .floating; w.window.orderFrontRegardless(); wait(0.8)
        _ = shell("/usr/sbin/screencapture", ["-x", "-o", "-l", String(w.window.windowNumber), "\(base)-settings.png"])
    }
    let data = try! JSONSerialization.data(withJSONObject: out.mapValues { ($0 * 100).rounded() / 100 }, options: [.sortedKeys])
    print("BENCH " + String(data: data, encoding: .utf8)!)
    exit(0)
}
