// Side chat: a quick question beside the session, without adding it to the session.
//
// It forks the current session (so the side chat knows the whole conversation), keeps the
// fork out of the sidebar (archived), and talks to it in a small panel attached to the
// window. "Open as Session" brings it back into the sidebar; closing leaves the main
// conversation exactly as it was.

import AppKit

final class SideChat: NSObject, NSWindowDelegate {
    private let panel: NSPanel
    private weak var api: DSHAPI?
    private weak var parentWindow: NSWindow?
    private let transcript = TranscriptView()
    private let field = NSTextField()
    private let send = NSButton()
    private let status = makeLabel("Starting a side chat…", size: 11.5, color: Theme.inkSoft)
    private var model: SessionModel?
    private(set) var sessionId: String?
    private var running = false
    private var renderScheduled = false
    var onOpenSession: ((String) -> Void)?
    var onClose: (() -> Void)?
    var onOpenPath: ((String) -> Void)?

    init(api: DSHAPI, parent: NSWindow, from session: String, title: String) {
        self.api = api
        parentWindow = parent
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 560),
                        styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .utilityWindow], backing: .buffered, defer: false)
        super.init()
        panel.title = "Side Chat"
        if #available(macOS 11.0, *) { panel.subtitle = title } else { panel.title = "Side Chat · " + title }
        panel.titlebarAppearsTransparent = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.minSize = NSSize(width: 340, height: 360)
        panel.delegate = self
        build()
        let f = parent.frame
        panel.setFrameOrigin(NSPoint(x: max(f.minX + 20, f.maxX - 440), y: f.minY + 60))
        parent.addChildWindow(panel, ordered: .above)
        panel.makeKeyAndOrderFront(nil)
        fork(session, title: title)
    }

    private func build() {
        let back = SeaBackdrop()
        panel.contentView = back
        let note = makeLabel("Questions here don't change the main conversation.", size: 11.5, color: Theme.inkSoft)
        let openAs = ActionButton("Open as Session", symbol: "arrow.up.forward.app", size: 11.5) { [weak self] in self?.openAsSession() }
        openAs.toolTip = "Keep this side chat as its own session in the sidebar"
        field.placeholderString = "Ask on the side…"
        field.font = .systemFont(ofSize: 13)
        field.bezelStyle = .roundedBezel
        field.target = self
        field.action = #selector(submit)
        field.isEnabled = false
        send.image = symbol("arrow.up.circle.fill", "Send", size: 16)
        send.isBordered = false
        send.imageScaling = .scaleProportionallyUpOrDown
        send.target = self
        send.action = #selector(submit)
        send.toolTip = "Send"
        send.widthAnchor.constraint(equalToConstant: 24).isActive = true
        send.heightAnchor.constraint(equalToConstant: 24).isActive = true
        let bar = hstack([field, send], spacing: 6)
        let head = hstack([note, NSView(), openAs], spacing: 6)
        transcript.onOpenPath = { [weak self] p in self?.onOpenPath?(p) }
        transcript.translatesAutoresizingMaskIntoConstraints = false
        for v in [head, transcript, status, bar] { v.translatesAutoresizingMaskIntoConstraints = false; back.addSubview(v) }
        NSLayoutConstraint.activate([
            head.topAnchor.constraint(equalTo: back.topAnchor, constant: 34),
            head.leadingAnchor.constraint(equalTo: back.leadingAnchor, constant: 14),
            head.trailingAnchor.constraint(equalTo: back.trailingAnchor, constant: -10),
            transcript.topAnchor.constraint(equalTo: head.bottomAnchor, constant: 6),
            transcript.leadingAnchor.constraint(equalTo: back.leadingAnchor),
            transcript.trailingAnchor.constraint(equalTo: back.trailingAnchor),
            status.topAnchor.constraint(equalTo: transcript.bottomAnchor, constant: 4),
            status.leadingAnchor.constraint(equalTo: back.leadingAnchor, constant: 14),
            status.trailingAnchor.constraint(lessThanOrEqualTo: back.trailingAnchor, constant: -14),
            bar.topAnchor.constraint(equalTo: status.bottomAnchor, constant: 6),
            bar.leadingAnchor.constraint(equalTo: back.leadingAnchor, constant: 12),
            bar.trailingAnchor.constraint(equalTo: back.trailingAnchor, constant: -12),
            bar.bottomAnchor.constraint(equalTo: back.bottomAnchor, constant: -12),
        ])
    }

    private func fork(_ session: String, title: String) {
        api?.call("session/fork", ["request": ["sessionId": session]]) { [weak self] r in
            guard let self = self else { return }
            switch r {
            case .failure(let e): self.status.stringValue = "Couldn't start a side chat: " + e.message
            case .success(let v):
                guard let nid = (v as? J)?.str("sessionId") else { return }
                self.sessionId = nid
                // Out of the sidebar until the user keeps it.
                self.api?.call("workspace/archiveSession", ["request": ["sessionId": nid]])
                self.api?.call("session/rename", ["request": ["sessionId": nid, "title": "Side chat: " + title]])
                self.attach(nid)
            }
        }
    }

    private func attach(_ id: String) {
        guard let api = api else { return }
        let m = SessionModel(api: api, sessionId: id)
        model = m
        m.onChange = { [weak self] in self?.renderSoon() }
        m.onLive = { [weak self] in self?.renderSoon() }
        m.start()
        status.stringValue = "The side chat knows the conversation so far."
        field.isEnabled = true
        panel.makeFirstResponder(field)
    }

    private func renderSoon() {
        guard !renderScheduled else { return }
        renderScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak self] in
            guard let self = self, let m = self.model else { return }
            self.renderScheduled = false
            // Answering: the last word since the first question is a message, not a turn's end.
            if let start = self.firstSeq {
                let last = m.events.last { ($0.int("seq") ?? 0) >= start && ["user/message", "turn/end"].contains($0.str("type") ?? "") }
                self.running = m.isStreaming || last?.str("type") == "user/message" || (self.running && last == nil)
            }
            // Only what was said here: the forked history stays in the main window.
            let items = m.items()
            let start = self.firstSeq ?? Int.max
            self.transcript.show(items.filter { $0.seq >= start || $0.live }, hasMore: false, loadEarlier: nil)
            self.refresh()
        }
    }

    /// The seq of the first message sent in the side chat.
    private var firstSeq: Int?

    private func refresh() {
        send.isEnabled = field.isEnabled && !running
        if running { status.stringValue = "Answering…" }
        else if firstSeq != nil { status.stringValue = "" }
    }

    @objc private func submit() {
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let id = sessionId, !running else { return }
        if firstSeq == nil { firstSeq = (model?.events.last?.int("seq") ?? 0) + 1 }
        field.stringValue = ""
        running = true
        refresh()
        api?.call("session/prompt", ["request": ["sessionId": id, "content": [["type": "text", "text": text]]]]) { [weak self] r in
            if case .failure(let e) = r { self?.running = false; self?.status.stringValue = e.message }
        }
    }

    private func openAsSession() {
        guard let id = sessionId else { return }
        api?.call("workspace/unarchiveSession", ["request": ["sessionId": id]]) { [weak self] _ in
            self?.sessionId = nil
            self?.onOpenSession?(id)
            self?.panel.close()
        }
    }

    func focus() { panel.makeKeyAndOrderFront(nil) }

    /// Puts text in the box (a quote to ask about) with the cursor after it.
    func draft(_ text: String) {
        field.stringValue = text
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(field)
        field.currentEditor()?.selectedRange = NSRange(location: (text as NSString).length, length: 0)
    }

    func windowWillClose(_ notification: Notification) {
        model?.stop()
        parentWindow?.removeChildWindow(panel)
        onClose?()
    }
}
