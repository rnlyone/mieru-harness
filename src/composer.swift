// The message box: text with `/` commands and `@` references, attachments, access mode,
// agent preset, model and effort, send and stop, and the queue of waiting prompts.

import AppKit
import UniformTypeIdentifiers

struct Suggestion { let title: String; let detail: String; let insert: String; let replaceFrom: Int; var image: NSImage? = nil }

final class ComposerText: NSTextView {
    var onSend: (() -> Void)?
    var onChange: (() -> Void)?
    var onPasteFiles: (([URL]) -> Void)?
    var onPasteImage: ((Data) -> Void)?
    static let usual = "Describe what you want to build, / commands, @ files or sessions"
    var placeholder = usual
    /// While suggestions show, arrows and Return/Tab drive them.
    var suggestionKeys: ((UInt16) -> Bool)?
    /// Up in an empty box brings back earlier messages of this session, Down the later ones.
    var recall: (() -> [String])?
    private var recalled = 0   // how far back the box shows
    /// Esc, where there is something to cancel (editing a sent message).
    var onCancel: (() -> Void)?

    func setUp() {
        font = .systemFont(ofSize: 14)
        textColor = Theme.ink
        insertionPointColor = Theme.ink
        drawsBackground = false
        isRichText = false
        allowsUndo = true
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        textContainerInset = NSSize(width: 4, height: 4)
        isVerticallyResizable = true
        autoresizingMask = [.width]
        textContainer?.widthTracksTextView = true
    }

    /// The height its text needs, within limits.
    func fittingHeight(max most: CGFloat) -> CGFloat {
        guard let lm = layoutManager, let tc = textContainer else { return 24 }
        lm.ensureLayout(for: tc)
        return min(most, max(24, lm.usedRect(for: tc).height + 10))
    }

    private func step(back: Bool, _ flags: NSEvent.ModifierFlags) -> Bool {
        guard !hasMarkedText(), flags.intersection([.shift, .command, .option, .control]).isEmpty, let past = recall?() else { return false }
        // Still showing a message as recalled, with the cursor on its first (Up) or last (Down) line.
        let text = string as NSString, at = selectedRange().location
        let shown = recalled > 0 && recalled <= past.count && string == past[past.count - recalled]
            && !(back ? text.substring(to: at) : text.substring(from: at)).contains("\n")
        guard shown || back && string.isEmpty else { return false }
        let next = shown ? recalled + (back ? 1 : -1) : 1
        guard next <= past.count else { return false }
        recalled = next
        string = next == 0 ? "" : past[past.count - next]
        didChangeText()
        setSelectedRange(NSRange(location: (string as NSString).length, length: 0))
        return true
    }

    override func keyDown(with e: NSEvent) {
        if e.keyCode == 53, !hasMarkedText(), let cancel = onCancel { cancel(); return }
        if e.keyCode == 126 || e.keyCode == 125, step(back: e.keyCode == 126, e.modifierFlags) { return }
        if !hasMarkedText(), let handle = suggestionKeys, [125, 126, 36, 48, 53].contains(e.keyCode), handle(e.keyCode) { return }
        if e.keyCode == 36, !e.modifierFlags.contains(.shift), !e.modifierFlags.contains(.option), !hasMarkedText() { onSend?() } else { super.keyDown(with: e) }
    }
    override func didChangeText() { super.didChangeText(); needsDisplay = true; onChange?() }
    override func draw(_ r: NSRect) {
        super.draw(r)
        guard string.isEmpty else { return }
        (placeholder as NSString).draw(at: NSPoint(x: textContainerInset.width + 5, y: textContainerInset.height),
                                       withAttributes: [.font: font ?? .systemFont(ofSize: 14), .foregroundColor: Theme.inkSoft.withAlphaComponent(0.6)])
    }
    override func paste(_ sender: Any?) {
        let pb = NSPasteboard.general
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty { onPasteFiles?(urls); return }
        // Any picture AppKit reads (PNG, TIFF, JPEG, HEIC, AVIF…), sent as PNG.
        if onPasteImage != nil, let img = pb.data(forType: .png) ?? NSImage(pasteboard: pb)?.tiffRepresentation.flatMap({ NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) }) {
            onPasteImage?(img); return
        }
        pasteAsPlainText(sender)
    }
    /// AppKit turns Paste off when the clipboard holds no text; pictures and files paste here too.
    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)), onPasteImage != nil, isEditable,
           NSImage.canInit(with: .general) || NSPasteboard.general.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) { return true }
        return super.validateUserInterfaceItem(item)
    }
    override func readSelection(from pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        if let urls = pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty { onPasteFiles?(urls); return true }
        return super.readSelection(from: pboard, type: type)
    }
}

final class ComposerView: NSView {
    let text = ComposerText()
    private let textScroll = NSScrollView()
    private var textHeight: NSLayoutConstraint!
    let send = InkButton()
    let plus = NSPopUpButton(frame: .zero, pullsDown: true)
    /// Approval (Always Ask, Auto Mode, Always Allow) and sandbox (Read Only, Workspace Write,
    /// Full Access): two choices on the line under the box.
    let access = NSPopUpButton(frame: .zero, pullsDown: false)
    let sandbox = NSPopUpButton(frame: .zero, pullsDown: false)
    let model = NSPopUpButton(frame: .zero, pullsDown: true)
    /// What is attached, three to a row: a long row would not get narrower with the column.
    private let chips = vstack([], spacing: 6)
    /// Text quoted from the conversation, sent above the message as a Markdown quote.
    private var quotes: [Quote] = []
    /// A quote, or a comment made on a document: where it is, what it is about, what to do.
    private struct Quote { var title = "Quote"; let shown: String; let sent: String; var context: String? }
    private let quoteStack = vstack([], spacing: 4)
    private let suggestionCard = FillView(Theme.solid, radius: 12, border: Theme.hairline)
    private let suggestionStack = vstack([], spacing: 0)
    private var suggestions: [Suggestion] = []
    private var selected = 0
    let queueStack = vstack([], spacing: 6)

    /// Attachments waiting to be sent.
    struct Attachment { let id = UUID(); let name: String; let image: Data?; let mediaType: String; var receipt: String?; var uploading: Bool }
    private(set) var attachments: [Attachment] = []

    var running = false { didSet { if oldValue != running { refreshSend() } } }
    /// The message, its attachments, and notes only the agent reads.
    /// False when it cannot go: it stays in the box.
    var onSend: ((String, [Attachment], [String]) -> Bool)?
    /// Return in an empty box: true when a card took it.
    var onReturn: ((NSEvent) -> Bool)?
    var onStop: (() -> Void)?
    /// A meeting room's box: a message goes out at once, and each bot has its own model.
    var inRoom = false { didSet { model.isHidden = inRoom } }
    var onUpload: ((URL, @escaping (String?) -> Void) -> Void)?
    var suggest: ((String, Int, @escaping ([Suggestion]) -> Void) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        let glass = GlassPanel(radius: 20)
        glass.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glass)

        text.setUp()
        text.registerForDraggedTypes([.fileURL])
        text.setAccessibilityLabel("Message")
        text.onSend = { [weak self] in
            guard let self = self else { return }
            // Return in an empty box answers the card that waits ("Return allows"); it must not stop the work.
            if self.empty, let e = NSApp.currentEvent, self.onReturn?(e) == true { return }
            self.sendOrStop()
        }
        text.onChange = { [weak self] in self?.textChanged() }
        text.onPasteFiles = { [weak self] urls in urls.forEach { self?.attach($0) } }
        text.onPasteImage = { [weak self] data in self?.attachImage(data, name: "Pasted image.png", type: "image/png") }
        text.suggestionKeys = { [weak self] key in self?.suggestionKey(key) ?? false }
        textScroll.documentView = text
        textScroll.drawsBackground = false
        textScroll.hasVerticalScroller = true
        textScroll.autohidesScrollers = true
        textScroll.translatesAutoresizingMaskIntoConstraints = false

        send.image = symbol("arrow.up", "Send", size: 14, weight: .bold)
        send.target = self
        send.action = #selector(sendOrStop)
        send.translatesAutoresizingMaskIntoConstraints = false

        plus.isBordered = false
        plus.addItem(withTitle: "")
        plus.item(at: 0)?.image = symbol("plus", "Add files or run commands", size: 13)
        (plus.cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow
        plus.setAccessibilityLabel("Add files or run commands")
        for p in [access, sandbox, model] {
            p.isBordered = false
            p.font = .systemFont(ofSize: 12, weight: .medium)
            p.contentTintColor = Theme.inkSoft
        }
        access.setAccessibilityLabel("Approval")
        sandbox.setAccessibilityLabel("Sandbox")
        model.setAccessibilityLabel("Model")
        access.toolTip = "When the agent stops to ask you"
        sandbox.toolTip = "Where the agent may write"

        // Approval and sandbox live on the line under the box (MainWindow's footer).
        let bar = hstack([plus, NSView(), model, send], spacing: 6)
        // In a narrow column the pickers shorten their titles instead of widening the window.
        for (v, p) in [(model, 300)] as [(NSView, Float)] {
            v.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(p), for: .horizontal)
        }
        let column = vstack([quoteStack, chips, textScroll, bar], spacing: 6)
        chips.isHidden = true
        quoteStack.isHidden = true
        quoteStack.translatesAutoresizingMaskIntoConstraints = false
        quoteStack.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        pin(column, in: glass.content, NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 10))

        suggestionCard.translatesAutoresizingMaskIntoConstraints = false
        suggestionCard.isHidden = true
        pin(suggestionStack, in: suggestionCard, NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6))
        addSubview(suggestionCard)
        queueStack.isHidden = true
        addSubview(queueStack)

        textHeight = textScroll.heightAnchor.constraint(equalToConstant: 24)
        NSLayoutConstraint.activate([
            queueStack.topAnchor.constraint(equalTo: topAnchor),
            queueStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            queueStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            glass.topAnchor.constraint(equalTo: queueStack.bottomAnchor, constant: 6),
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
            textHeight,
            column.widthAnchor.constraint(equalTo: glass.content.widthAnchor, constant: -22),
            textScroll.widthAnchor.constraint(equalTo: column.widthAnchor),
            bar.widthAnchor.constraint(equalTo: column.widthAnchor),
            send.widthAnchor.constraint(equalToConstant: 32),
            send.heightAnchor.constraint(equalToConstant: 32),
            suggestionCard.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            suggestionCard.widthAnchor.constraint(lessThanOrEqualToConstant: 520),
            suggestionCard.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            suggestionCard.bottomAnchor.constraint(equalTo: glass.topAnchor, constant: -6),
        ])
        refreshSend()
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    /// The suggestion card hangs above the message box, outside this view's frame, where
    /// AppKit would not look for it: clicks and the scroll wheel there reach it anyway.
    override func hitTest(_ point: NSPoint) -> NSView? {
        if !suggestionCard.isHidden, let sv = superview {
            let local = convert(point, from: sv)
            if suggestionCard.frame.contains(local) { return suggestionCard.hitTest(local) ?? suggestionCard }
        }
        return super.hitTest(point)
    }

    // -- sending ------------------------------------------------------------------

    private var empty: Bool { text.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.isEmpty && quotes.isEmpty }

    @objc func sendOrStop() {
        var value = text.string.trimmingCharacters(in: .whitespacesAndNewlines)
        if empty { if running { onStop?() }; return }
        guard !attachments.contains(where: { $0.uploading }) else { NSSound.beep(); return }
        if !quotes.isEmpty {
            let quoted = quotes.map { $0.sent }.joined(separator: "\n\n")
            value = value.isEmpty ? quoted : quoted + "\n\n" + value
        }
        guard onSend?(value, attachments, quotes.compactMap { $0.context }) == true else { return }
        text.string = ""
        attachments = []
        quotes = []
        refreshQuotes()
        refreshChips()
        textChanged()
    }

    /// Puts a starting message in the box when it is empty, ready to send or change.
    func suggest(text t: String) {
        if text.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { text.string = t; textChanged() }
        window?.makeFirstResponder(text)
    }

    /// Quotes a part of the conversation: shown above the box, like "Reply to" in a chat app.
    func quote(_ s: String) {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !quotes.contains(where: { $0.shown == t }) else { return }
        quotes.append(Quote(shown: t, sent: ComposerView.quoted(t)))
        refreshQuotes()
        window?.makeFirstResponder(text)
    }
    private static func quoted(_ t: String) -> String { t.components(separatedBy: "\n").map { "> " + $0 }.joined(separator: "\n") }

    /// A comment made on a document: a card above the box, sent with the message.
    func comment(_ c: DocComment) {
        let about = c.quote.trimmingCharacters(in: .whitespacesAndNewlines), place = [c.place, "“\(c.name)”"].filter { !$0.isEmpty }.joined(separator: " of ")
        quotes.append(Quote(title: place, shown: about.isEmpty ? c.text : c.text + "\n“" + about.replacingOccurrences(of: "\n", with: " ") + "”",
                            sent: ComposerView.quoted(place + (about.isEmpty ? "" : ":\n" + about)) + "\n\n" + c.text,
                            context: "File: \(c.file.path). \(c.place). \(c.context)"))
        refreshQuotes()
        window?.makeFirstResponder(text)
    }

    private func refreshQuotes() {
        quoteStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (i, q) in quotes.enumerated() {
            let card = FillView(Theme.fillStrong, radius: 8)
            let accent = FillView(Theme.inkSoft, radius: 1.5)
            accent.widthAnchor.constraint(equalToConstant: 3).isActive = true
            let icon = NSImageView(image: symbol(q.context == nil ? "arrowshape.turn.up.left" : "text.bubble", q.title, size: 11))
            icon.contentTintColor = Theme.inkSoft
            let title = makeLabel(q.title, size: 11, weight: .semibold, color: Theme.inkSoft)
            let body = makeLabel(q.shown, size: 12, color: Theme.ink)
            body.maximumNumberOfLines = 3
            body.lineBreakMode = .byTruncatingTail
            body.cell?.truncatesLastVisibleLine = true
            body.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            body.toolTip = q.shown
            title.lineBreakMode = .byTruncatingMiddle
            title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let remove = ActionButton("", symbol: "xmark", size: 9) { [weak self] in
                guard let self = self, i < self.quotes.count else { return }
                self.quotes.remove(at: i)
                self.refreshQuotes()
            }
            remove.toolTip = q.context == nil ? "Remove quote" : "Remove comment"
            let words = vstack([hstack([icon, title], spacing: 4), body], spacing: 2)
            let row = hstack([accent, words, NSView(), remove], spacing: 8)
            row.alignment = .top
            accent.heightAnchor.constraint(equalTo: words.heightAnchor).isActive = true
            pin(row, in: card, NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6))
            card.translatesAutoresizingMaskIntoConstraints = false
            quoteStack.addArrangedSubview(card)
            card.widthAnchor.constraint(equalTo: quoteStack.widthAnchor).isActive = true
        }
        quoteStack.isHidden = quotes.isEmpty
        refreshSend()
    }

    private var lastSendKey = ""
    private func refreshSend() {
        let s = text.string
        let hasText = (!s.isEmpty && s.rangeOfCharacter(from: CharacterSet.whitespacesAndNewlines.inverted) != nil)
            || !attachments.isEmpty || !quotes.isEmpty
        let stop = running && !hasText
        let key = "\(stop)|\(running)|\(hasText)"
        guard key != lastSendKey else { return }
        lastSendKey = key
        send.image = symbol(stop ? "stop.fill" : "arrow.up", stop ? "Stop" : "Send", size: stop ? 11 : 14, weight: .bold)
        send.toolTip = stop ? "Stop" : running && !inRoom ? "Queue this message" : "Send"
        send.setAccessibilityLabel(send.toolTip)
        send.isEnabled = stop || hasText
    }

    private func textChanged() {
        refreshSend()
        let height = text.fittingHeight(max: 200)
        if abs(textHeight.constant - height) > 0.5 { textHeight.constant = height }
        updateSuggestions()
    }

    // -- attachments --------------------------------------------------------------

    func attach(_ url: URL) {
        let ext = url.pathExtension.lowercased()
        let images = ["png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif", "webp": "image/webp"]
        if let type = images[ext], let data = try? Data(contentsOf: url) { attachImage(data, name: url.lastPathComponent, type: type); return }
        attachments.append(Attachment(name: url.lastPathComponent, image: nil, mediaType: "", receipt: nil, uploading: true))
        let id = attachments[attachments.count - 1].id
        refreshChips()
        onUpload?(url) { [weak self] receipt in
            // By id: the list may have changed while this file was uploading.
            guard let self = self, let index = self.attachments.firstIndex(where: { $0.id == id }) else { return }
            if let r = receipt { self.attachments[index].receipt = r; self.attachments[index].uploading = false }
            else { self.attachments.remove(at: index) }
            self.refreshChips()
        }
    }

    func attachImage(_ data: Data, name: String, type: String) {
        attachments.append(Attachment(name: name, image: data, mediaType: type, receipt: nil, uploading: false))
        refreshChips()
    }

    private func refreshChips() {
        chips.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (i, a) in attachments.enumerated() {
            let chip = FillView(Theme.fillStrong, radius: 8, border: Theme.hairline)
            chip.translatesAutoresizingMaskIntoConstraints = false
            let icon = NSImageView(image: a.image.flatMap { NSImage(data: $0) } ?? symbol("doc", "file", size: 12))
            icon.imageScaling = .scaleProportionallyUpOrDown
            icon.widthAnchor.constraint(equalToConstant: 18).isActive = true
            icon.heightAnchor.constraint(equalToConstant: 18).isActive = true
            let name = makeLabel(a.uploading ? a.name + " (uploading…)" : a.name, size: 11.5)
            name.widthAnchor.constraint(lessThanOrEqualToConstant: 180).isActive = true
            let remove = ActionButton("", symbol: "xmark", size: 9) { [weak self] in
                guard let self = self else { return }
                self.attachments.removeAll { $0.id == a.id }
                self.refreshChips()
            }
            remove.toolTip = "Remove \(a.name)"
            pin(hstack([icon, name, remove], spacing: 4), in: chip, NSEdgeInsets(top: 3, left: 6, bottom: 3, right: 6))
            if i % 3 == 0 { chips.addArrangedSubview(hstack([], spacing: 6)) }
            (chips.arrangedSubviews.last as? NSStackView)?.addArrangedSubview(chip)
        }
        chips.isHidden = attachments.isEmpty
        refreshSend()
    }

    // -- suggestions --------------------------------------------------------------

    /// The `/command` or `@reference` being typed at the cursor, if any.
    private func currentToken() -> (String, Int)? {
        let s = text.string as NSString
        let cursor = text.selectedRange().location
        guard cursor <= s.length else { return nil }
        var start = cursor
        while start > 0 {
            let c = s.character(at: start - 1)
            if c == 32 || c == 10 || c == 9 || c == 13 { break }
            start -= 1
        }
        let token = s.substring(with: NSRange(location: start, length: cursor - start))
        if token.hasPrefix("@") { return (token, start) }
        // "/" opens the list at the start of the message or after any space or line break, as
        // often as wanted; a path being typed ("/Users/…") matches nothing and shows nothing.
        if token.hasPrefix("/") && !token.dropFirst().contains("/") { return (token, start) }
        return nil
    }

    private var suggestWork: DispatchWorkItem?
    private var suggestGeneration = 0
    private var lastSuggestionKey = ""

    private func updateSuggestions() {
        suggestWork?.cancel()
        suggestGeneration &+= 1
        guard let (token, start) = currentToken(), let suggest = suggest else { hideSuggestions(); return }
        let generation = suggestGeneration
        // File references walk the workspace; wait until the user pauses typing.
        let delay: TimeInterval = token.hasPrefix("@") ? 0.12 : 0
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.suggestGeneration == generation, self.currentToken()?.0 == token else { return }
            suggest(token, start) { [weak self] list in
                guard let self = self, self.suggestGeneration == generation, self.currentToken()?.0 == token else { return }
                self.showSuggestions(list)
            }
        }
        suggestWork = work
        if delay > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work) } else { work.perform() }
    }

    private func showSuggestions(_ list: [Suggestion]) {
        let shown = Array(list.prefix(9))
        let key = shown.map { "\($0.title)\u{1}\($0.detail)\u{1}\($0.insert)" }.joined(separator: "\u{2}")
        if key == lastSuggestionKey, !suggestionCard.isHidden { return }
        lastSuggestionKey = key
        suggestions = shown
        selected = 0
        suggestionStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard !suggestions.isEmpty else { hideSuggestions(); return }
        for (i, s) in suggestions.enumerated() {
            let row = ClosureButton(title: "") { [weak self] in self?.choose(i) }
            row.isBordered = false
            row.alignment = .left
            let t = NSMutableAttributedString(attributedString: plain(s.title, size: 13, weight: .medium))
            if !s.detail.isEmpty { t.append(plain("   " + s.detail, size: 12, color: Theme.inkSoft)) }
            row.attributedTitle = t
            if let p = s.image { row.image = p; row.imagePosition = .imageLeading }
            row.lineBreakMode = .byTruncatingTail
            row.wantsLayer = true
            row.layer?.cornerRadius = 7
            row.layer?.backgroundColor = i == selected ? Theme.fillStrong.cgColor : nil
            row.translatesAutoresizingMaskIntoConstraints = false
            row.heightAnchor.constraint(equalToConstant: 26).isActive = true
            addFull(row, to: suggestionStack)
        }
        suggestionCard.isHidden = false
    }

    private func hideSuggestions() {
        suggestWork?.cancel()
        lastSuggestionKey = ""
        suggestions = []
        suggestionCard.isHidden = true
    }

    private func highlight() {
        for (i, v) in suggestionStack.arrangedSubviews.enumerated() { v.layer?.backgroundColor = i == selected ? Theme.fillStrong.cgColor : nil }
    }

    private func suggestionKey(_ key: UInt16) -> Bool {
        guard !suggestions.isEmpty else { return false }
        switch key {
        case 125: selected = (selected + 1) % suggestions.count; highlight()
        case 126: selected = (selected - 1 + suggestions.count) % suggestions.count; highlight()
        case 36, 48: choose(selected)
        case 53: hideSuggestions()
        default: return false
        }
        return true
    }

    private func choose(_ i: Int) {
        guard suggestions.indices.contains(i) else { return }
        let s = suggestions[i]
        let cursor = text.selectedRange().location
        text.insertText(s.insert, replacementRange: NSRange(location: s.replaceFrom, length: cursor - s.replaceFrom))
        hideSuggestions()
        window?.makeFirstResponder(text)
    }

    // -- queue ----------------------------------------------------------------------

    /// Prompts waiting for the agent, with edit, remove and steer.
    func showQueue(_ items: [J], edit: @escaping (J, String) -> Void, remove: @escaping (J) -> Void, steer: @escaping (J) -> Void) {
        queueStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for it in items {
            let t = SessionModel.content(it.objs("content")).text
            let card = FillView(Theme.fill, radius: 10, border: Theme.hairline)
            let label = makeLabel(t.replacingOccurrences(of: "\n", with: " "), size: 12.5)
            let e = ActionButton("", symbol: "pencil", size: 11) { [weak self] in
                prompt("Edit queued message", value: t, in: self?.window) { edit(it, $0) }
            }
            e.toolTip = "Edit"
            let s = ActionButton("", symbol: "arrow.turn.down.right", size: 11) { steer(it) }
            s.toolTip = "Send now, without waiting for the current step"
            let r = ActionButton("", symbol: "trash", size: 11) { remove(it) }
            r.toolTip = "Remove"
            let icon = NSImageView(image: symbol("clock", "Queued", size: 11))
            icon.contentTintColor = Theme.inkSoft
            pin(hstack([icon, label, NSView(), s, e, r], spacing: 8), in: card, NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10))
            addFull(card, to: queueStack)
        }
        queueStack.isHidden = items.isEmpty
    }
}
