import Foundation

/// Finds a phrase in what was said in the sessions: your messages and the agent's replies,
/// not tool output. Each log is read once and again only after it grows.
/// ponytail: a plain scan of the text held in memory, and rewound turns still match; an
/// index on disk if thousands of long sessions make this slow.
final class ContentSearch {
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInitiated
        return q
    }()
    /// Touched on `queue` only.
    private var read: [String: (size: Int, text: NSString)] = [:]

    /// `done` gets, on the main thread, a snippet for each session that says `query`.
    /// A newer search cancels this one.
    func find(_ query: String, in ids: [String], sessionsDir: String, done: @escaping ([String: String]) -> Void) {
        queue.cancelAllOperations()
        let op = BlockOperation()
        op.addExecutionBlock { [weak self, weak op] in
            var hits: [String: String] = [:]
            for id in ids {
                guard let self = self, let op = op, !op.isCancelled else { return }
                let text = self.text(id, sessionsDir + "/" + id + "/events.jsonl")
                // NSString with a literal compare: about twenty times faster than String's own.
                let r = text.range(of: query, options: [.caseInsensitive, .literal])
                if r.location != NSNotFound { hits[id] = ContentSearch.snippet(text, r) }
            }
            DispatchQueue.main.async { if op?.isCancelled != true { done(hits) } }
        }
        queue.addOperation(op)
    }

    private func text(_ id: String, _ path: String) -> NSString {
        let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int ?? 0
        if let c = read[id], c.size == size { return c.text }
        let text = ContentSearch.messages(path) as NSString
        read[id] = (size, text)
        return text
    }

    static func messages(_ path: String) -> String {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe) else { return "" }
        let markers = ["\"event\":{\"UserInput\"", "\"event\":{\"AgentMessage\""].map { Data($0.utf8) }
        var out: [String] = []
        for line in data.split(separator: UInt8(ascii: "\n")) {
            // The marker is near the start; a megabyte of tool result is not searched for it.
            let head = line.prefix(200)
            guard markers.contains(where: { head.range(of: $0) != nil }),
                  let event = ((try? JSONSerialization.jsonObject(with: line)) as? J)?["event"] as? J else { continue }
            if let t = event["UserInput"] as? String { out += UserText.content(t).compactMap { $0["text"] as? String } }
            if let t = event["AgentMessage"] as? String { out.append(t) }
        }
        return out.joined(separator: "\n")
    }

    private static func snippet(_ text: NSString, _ r: NSRange) -> String {
        let from = max(0, r.location - 40), to = min(text.length, NSMaxRange(r) + 80)
        let cut = text.rangeOfComposedCharacterSequences(for: NSRange(location: from, length: to - from))
        return text.substring(with: cut).replacingOccurrences(of: "\n", with: " ")
    }
}
