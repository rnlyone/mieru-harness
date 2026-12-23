// Local files in the Browser tab: video and audio in a player that follows the panel's
// size, spreadsheets in an editable grid, Markdown rendered; anything WebKit shows by
// itself (HTML, PDF, images, text) is loaded as it is.
//
// Spreadsheets and Markdown are read and written by mieru-kit, a small Rust program in
// the app (Resources/kit/mieru-kit): calamine reads xlsx, xlsm, xls and ods; rust_xlsxwriter
// and csv write them back; pulldown-cmark renders Markdown.

import AppKit
import PDFKit
import WebKit

// ---------------------------------------------------------------------------
// mieru-kit
// ---------------------------------------------------------------------------

enum Kit {
    static var path: String? {
        if let p = ProcessInfo.processInfo.environment["MIERU_KIT"], FileManager.default.isExecutableFile(atPath: p) { return p }
        let p = Bundle.main.resourcePath.map { $0 + "/kit/mieru-kit" }
        return p.flatMap { FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil }
    }

    struct Failure: Error { let message: String }

    /// Runs one command; its JSON answer, or the error it printed.
    static func run(_ args: [String], input: Data? = nil, timeout: Double = 30) -> Result<Data, Failure> {
        guard let bin = path else { return .failure(Failure(message: "This copy of Mieru does not include mieru-kit.")) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = args
        let out = Pipe(), err = Pipe(), inp = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = inp
        do { try p.run() } catch { return .failure(Failure(message: error.localizedDescription)) }
        if let d = input { inp.fileHandleForWriting.write(d) }
        try? inp.fileHandleForWriting.close()
        // Read before waiting: a big answer would fill the pipe and stall the program.
        var data = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async { data = out.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        if group.wait(timeout: .now() + timeout) == .timedOut { p.terminate(); return .failure(Failure(message: "mieru-kit took too long.")) }
        p.waitUntilExit()
        if p.terminationStatus != 0 {
            let e = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(Failure(message: e.isEmpty ? "mieru-kit failed (\(p.terminationStatus))." : e))
        }
        return .success(data)
    }

    /// Markdown to HTML; Mieru's own renderer when the kit is missing.
    static func markdown(_ text: String) -> String {
        guard path != nil else { return KitLite.markdown(text) }
        switch run(["md"], input: Data(text.utf8), timeout: 10) {
        case .success(let d): return String(decoding: d, as: UTF8.self)
        case .failure: return KitLite.markdown(text)
        }
    }

    /// xlsx and xlsm are read in Swift, which also reads how they look; the kit reads the rest.
    static func sheetRead(_ file: String) -> Result<Data, Failure> {
        let ext = (file as NSString).pathExtension.lowercased()
        return path == nil || ["xlsx", "xlsm", "csv", "tsv"].contains(ext) ? KitLite.sheetRead(file) : run(["sheet-read", file], timeout: 60)
    }

    static func sheetWrite(_ file: String, _ data: Data) -> Result<Data, Failure> {
        path == nil ? KitLite.sheetWrite(file, data) : run(["sheet-write", file], input: data, timeout: 60)
    }
}

func htmlEscape(_ s: String) -> String {
    s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
}

// ---------------------------------------------------------------------------
// Pages for local files
// ---------------------------------------------------------------------------

enum LocalViewer {
    static let media: Set<String> = ["mp4", "m4v", "mov", "webm", "mp3", "m4a", "wav", "aac", "ogg", "oga", "flac"]
    static let sheets: Set<String> = ["xlsx", "xlsm", "xls", "xlsb", "ods", "csv", "tsv"]
    static let markdown: Set<String> = ["md", "markdown", "mdown"]
    static let html: Set<String> = ["html", "htm"]
    static let word: Set<String> = ["docx", "doc", "rtf", "odt"]
    /// What WebKit shows by itself.
    private static let web: Set<String> = ["html", "htm", "xhtml", "pdf", "svg", "png", "jpg", "jpeg", "gif", "webp", "heic", "avif", "tiff", "bmp", "ico", "txt"]

    /// Kinds that open in the Browser tab rather than as a preview: it can play, edit, or run them.
    static func inBrowser(_ path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        return media.contains(ext) || sheets.contains(ext) || markdown.contains(ext) || html.contains(ext) || Deck.isDeck(path)
    }

    /// A path typed in the address bar: /…, ~/…, or file://….
    static func parse(_ input: String) -> URL? {
        let s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        var u: URL?
        if s.hasPrefix("file://") { u = URL(string: s) }
        else if s.hasPrefix("/") || s.hasPrefix("~") { u = URL(fileURLWithPath: (s as NSString).expandingTildeInPath) }
        guard let f = u, FileManager.default.fileExists(atPath: f.path) else { return nil }
        return f
    }

    /// A page Mieru wrote to show a local file (Markdown, a sheet, media).
    static func isViewerPage(_ u: URL) -> Bool {
        u.isFileURL && u.resolvingSymlinksInPath().path.hasPrefix(pagesDir.resolvingSymlinksInPath().path + "/")
    }

    static var pagesDir: URL {
        let d = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mieru-viewer", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// What to load for `file`, and the folder the page may read.
    static func page(for file: URL) -> Result<(URL, URL), Kit.Failure> {
        let ext = file.pathExtension.lowercased()
        let html: String
        guard let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int else { return .failure(Kit.Failure(message: "There is no file at \(file.path).")) }
        if size == 0 { return .failure(Kit.Failure(message: "\(file.lastPathComponent) is empty.")) }
        if Deck.isDeck(file.path) {
            switch Deck.page(for: file) {
            case .success(let h): html = h
            case .failure(let f): return .failure(f)
            }
        } else if word.contains(ext) {
            guard let p = wordPage(file) else { return .failure(Kit.Failure(message: "\(file.lastPathComponent) is damaged, or isn't a Word document.")) }
            return .success((p, p.deletingLastPathComponent()))
        } else if ext == "pdf", PDFDocument(url: file) == nil {
            return .failure(Kit.Failure(message: "\(file.lastPathComponent) is damaged, or isn't a PDF."))
        } else if media.contains(ext) { html = mediaPage(file) }
        else if sheets.contains(ext) { html = sheetPage(file) }
        else if markdown.contains(ext), let text = try? String(contentsOf: file, encoding: .utf8) { html = notePage(file, text, live: false) }
        else if !web.contains(ext) {
            // Code and other plain text; anything else has no page to show.
            guard size < 4_000_000, let text = try? String(contentsOf: file, encoding: .utf8) else {
                return .failure(Kit.Failure(message: "\(file.lastPathComponent) can't be shown here: Mieru doesn't read .\(ext) files."))
            }
            html = "<!doctype html><html><head>\(base)<title>\(htmlEscape(file.lastPathComponent))</title></head><body><pre style='margin:14px;font:12px/1.55 ui-monospace,Menlo,monospace;white-space:pre-wrap;overflow-wrap:anywhere'>\(htmlEscape(text))</pre></body></html>"
        }
        else { return .success((file, file.deletingLastPathComponent())) }
        guard let page = write(html, for: file) else { return .failure(Kit.Failure(message: "There is no room to show \(file.lastPathComponent): the disk may be full.")) }
        // The wrapper page reads the file where it is.
        return .success((page, URL(fileURLWithPath: "/")))
    }

    /// Which file each viewer page shows. Its messages may save that file and no other: any web
    /// page in the Browser can post to the same handlers.
    private static var shows: [String: String] = [:]
    private static let lock = NSLock()
    static func write(_ html: String, for file: URL) -> URL? {
        let page = pagesDir.appendingPathComponent(UUID().uuidString + ".html")
        guard (try? html.write(to: page, atomically: true, encoding: .utf8)) != nil else { return nil }
        lock.lock(); shows[page.lastPathComponent] = file.path; lock.unlock()
        return page
    }
    /// The file `path` a page's message is about, when that page is the viewer of it.
    static func file(_ m: WKScriptMessage, _ path: String?) -> URL? {
        guard m.frameInfo.isMainFrame, let u = m.frameInfo.request.url ?? m.webView?.url, isViewerPage(u), let p = path else { return nil }
        lock.lock(); defer { lock.unlock() }
        return shows[u.lastPathComponent] == p ? URL(fileURLWithPath: p) : nil
    }

    /// A Word document as the page Quick Look makes of it (pictures, tables, headers), else as
    /// textutil does (text and simple styles). Both come with macOS.
    static func wordPage(_ file: URL) -> URL? {
        let dir = pagesDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // One that hangs on a strange file is ended.
        let limit: (Process) -> Void = { p in DispatchQueue.global().asyncAfter(deadline: .now() + 20) { if p.isRunning { p.terminate() } } }
        _ = runSync("/usr/bin/qlmanage", ["-p", "-o", dir.path, file.path], onStart: limit)
        let page = dir.appendingPathComponent(file.lastPathComponent + ".qlpreview/Preview.html")
        if let html = try? String(contentsOf: page, encoding: .utf8) {
            // Quick Look's sizes have no unit, which a page in standards mode would ignore.
            try? html.replacingOccurrences(of: "</head>", with: "<style>body{background:#fff;color:#000}body>div{margin:0 auto}</style></head>", options: [], range: html.range(of: "</head>")).write(to: page, atomically: true, encoding: .utf8)
            return page
        }
        let plain = dir.appendingPathComponent("page.html")
        _ = runSync("/usr/bin/textutil", ["-convert", "html", "-output", plain.path, file.path], onStart: limit)
        return FileManager.default.fileExists(atPath: plain.path) ? plain : nil
    }

    private static let base = """
    <meta charset="utf-8"><meta name="viewport" content="width=device-width">
    <style>
    :root { color-scheme: light dark; --ink:#14181f; --soft:#5b6472; --line:rgba(20,24,31,.12); --bg:#fff; --head:#f3f5f8; --sel:rgba(43,108,176,.16); }
    @media (prefers-color-scheme: dark) { :root { --ink:#eef1f5; --soft:#9aa3b0; --line:rgba(255,255,255,.12); --bg:#1c2027; --head:#252a33; --sel:rgba(111,168,220,.25); } }
    html, body { margin:0; background:var(--bg); color:var(--ink); font:13px -apple-system, system-ui, sans-serif; }
    </style>
    """

    static func mediaPage(_ file: URL) -> String {
        let audio = ["mp3", "m4a", "wav", "aac", "ogg", "oga", "flac"].contains(file.pathExtension.lowercased())
        let src = htmlEscape(file.absoluteString)
        // Sized by the page, so the player follows the panel as it is resized.
        return """
        <!doctype html><html><head>\(base)<title>\(htmlEscape(file.lastPathComponent))</title>
        <style>html,body{height:100%;background:#0d0f12}body{display:flex;align-items:center;justify-content:center}
        video{width:100%;height:100%;object-fit:contain;display:block}audio{width:92%}</style></head>
        <body>\(audio ? "<audio src=\"\(src)\" controls></audio>" : "<video src=\"\(src)\" controls playsinline></video>")</body></html>
        """
    }

    /// A page for a note the agent is writing: the editor page in its live state.
    static func livePage(for file: URL) -> URL {
        write(notePage(file, "", live: true), for: file) ?? file
    }

    /// Markdown, rendered and editable: Edit shows the source beside the preview, which
    /// follows as you type; ⌘S saves. While the agent writes the note (`live`), what has
    /// arrived is rendered and skeleton lines stand in for the rest.
    static func notePage(_ file: URL, _ text: String, live: Bool) -> String {
        """
        <!doctype html><html><head>\(base)<title>\(htmlEscape(file.lastPathComponent))</title>
        <style>
        body{display:flex;flex-direction:column;height:100vh;overflow:hidden}
        .bar{display:flex;gap:8px;align-items:center;padding:6px 10px;border-bottom:1px solid var(--line);background:var(--head)}
        .bar .name{font-weight:600;flex:1;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
        .bar .note{color:var(--soft);white-space:nowrap}
        button{font:inherit;border:1px solid var(--line);background:var(--bg);color:var(--ink);border-radius:6px;padding:3px 10px;cursor:pointer}
        button:disabled{opacity:.45;cursor:default}
        button.on{background:var(--sel)}
        .main{flex:1;display:flex;min-height:0}
        textarea{flex:1;border:none;border-right:1px solid var(--line);resize:none;outline:none;padding:16px 18px;background:var(--bg);color:var(--ink);font:12.5px/1.6 ui-monospace,Menlo,monospace;display:none}
        body.editing textarea{display:block}
        .doc{flex:1;overflow:auto;padding:18px 22px 40px;line-height:1.6}
        .doc>*{max-width:820px}
        .doc pre,.doc code{font:12px ui-monospace,Menlo,monospace}
        .doc pre{background:var(--head);padding:10px 12px;border-radius:8px;overflow:auto}
        .doc :not(pre)>code{background:var(--head);padding:1px 4px;border-radius:4px}
        .doc table{border-collapse:collapse}.doc td,.doc th{border:1px solid var(--line);padding:4px 8px}
        .doc a{color:inherit;text-decoration:underline}.doc img{max-width:100%}
        .doc blockquote{margin:0;padding-left:12px;border-left:3px solid var(--line);color:var(--soft)}
        .fresh{animation:rise .35s ease-out}
        @keyframes rise{from{opacity:0;transform:translateY(4px)}to{opacity:1;transform:none}}
        .skeleton{margin-top:14px;max-width:820px}
        .skeleton i{display:block;height:11px;margin:10px 0;border-radius:6px;
          background:linear-gradient(90deg,var(--head) 0%,var(--line) 40%,var(--head) 80%);background-size:300% 100%;animation:shimmer 1.4s linear infinite}
        .skeleton i:nth-child(1){width:92%}.skeleton i:nth-child(2){width:78%}.skeleton i:nth-child(3){width:85%}.skeleton i:nth-child(4){width:48%}
        .skeleton i.h{height:16px;width:36%;margin-bottom:14px}
        @keyframes shimmer{from{background-position:100% 0}to{background-position:-200% 0}}
        @media (prefers-reduced-motion: reduce){.skeleton i,.fresh{animation:none}}
        </style></head><body>
        <div class="bar"><span class="name"></span><span class="note"></span>
        <button id="edit" title="Edit the Markdown beside the preview">Edit</button><button id="save" disabled title="Save (⌘S)">Save</button></div>
        <div class="main"><textarea id="src" spellcheck="false"></textarea><div class="doc" id="doc"></div></div>
        <script>
        const path = \(jsonString(file.path));
        let text = \(jsonString(text)), live = \(live ? "true" : "false"), dirty = false, seq = 0, shown = 0;
        const $ = s => document.querySelector(s), doc = $('#doc'), src = $('#src');
        $('.name').textContent = path.split('/').pop();
        const post = m => window.webkit.messageHandlers.mieruNote.postMessage(JSON.stringify(m));
        const skeleton = '<div class="skeleton"><i class="h"></i><i></i><i></i><i></i><i></i></div>';
        function paint(html, growing){
          const before = doc.children.length;
          doc.innerHTML = html + (growing ? skeleton : '');
          // New blocks rise in; the rest stays still.
          [...doc.children].forEach((el,i)=>{ if(i >= shown && !el.classList.contains('skeleton')) el.classList.add('fresh') });
          shown = doc.querySelectorAll(':scope > :not(.skeleton)').length;
          if (growing) doc.scrollTop = doc.scrollHeight;
        }
        function state(){
          $('#edit').disabled = live; $('#edit').classList.toggle('on', document.body.classList.contains('editing'));
          $('#save').disabled = live || !dirty;
          $('.note').textContent = live ? 'The agent is writing…' : (dirty ? 'Edited' : '');
        }
        window.mieruStream = (html, done) => { live = !done; paint(html, !done); state(); };
        window.mieruLoad = (t, html) => { if (dirty) return; text = t; src.value = t; live = false; paint(html, false); state(); };
        window.mieruRendered = (id, html) => { if (id === seq) paint(html, false); };
        window.mieruSaved = (ok, msg) => { if (ok) { dirty = false; } $('.note').textContent = ok ? 'Saved' : msg; $('#save').disabled = ok; };
        let timer;
        src.addEventListener('input', () => { dirty = true; state(); clearTimeout(timer); timer = setTimeout(() => post({op:'render', id: ++seq, text: src.value}), 180); });
        $('#edit').onclick = () => { document.body.classList.toggle('editing'); if (document.body.classList.contains('editing')) src.focus(); state(); };
        $('#save').onclick = () => post({op:'save', path, text: src.value});
        document.addEventListener('keydown', e => { if ((e.metaKey||e.ctrlKey) && e.key === 's') { e.preventDefault(); if (dirty && !live) $('#save').click(); } });
        src.value = text;
        if (live) paint('', true); else paint(\(jsonString(live ? "" : Kit.markdown(text))), false);
        state();
        post({op:'hello', path, live});
        </script></body></html>
        """
    }

    static func sheetPage(_ file: URL) -> String {
        let json: String
        switch Kit.sheetRead(file.path) {
        case .success(let d): json = String(decoding: d, as: UTF8.self)
        case .failure(let f):
            return "<!doctype html><html><head>\(base)</head><body style='padding:20px'><b>\(htmlEscape(file.lastPathComponent))</b><p style='color:var(--soft)'>\(htmlEscape(f.message))</p></body></html>"
        }
        return """
        <!doctype html><html><head>\(base)<title>\(htmlEscape(file.lastPathComponent))</title>
        <style>
        body{display:flex;flex-direction:column;height:100vh;overflow:hidden}
        .bar{display:flex;gap:8px;align-items:center;padding:6px 8px;border-bottom:1px solid var(--line);background:var(--head)}
        .bar .name{font-weight:600;flex:1;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
        .bar .note{color:var(--soft)}
        .ann{display:none;align-items:center;gap:6px;padding:5px 8px;border-bottom:1px solid var(--line);background:var(--head)}
        body.annotating .ann{display:flex}
        .ann input{flex:1;font:inherit;padding:3px 6px;border:1px solid var(--line);border-radius:6px;background:var(--bg);color:var(--ink)}
        .ann .where{color:var(--soft);white-space:nowrap}
        td.noted{box-shadow:inset 0 0 0 2px rgba(234,179,8,.9);background:rgba(234,179,8,.14)}
        button{font:inherit;border:1px solid var(--line);background:var(--bg);color:var(--ink);border-radius:6px;padding:3px 10px;cursor:pointer}
        button:disabled{opacity:.45;cursor:default}
        .grid{flex:1;overflow:auto}
        table{border-collapse:collapse;font-variant-numeric:tabular-nums}
        th,td{border:1px solid var(--line);padding:3px 6px;min-width:64px;max-width:320px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
        th{position:sticky;top:0;background:var(--head);color:var(--soft);font-weight:500;z-index:1}
        td.rn,th.rn{position:sticky;left:0;background:var(--head);color:var(--soft);min-width:36px;text-align:right;z-index:2}
        td.num{text-align:right}
        td:focus{outline:2px solid #2b6cb0;outline-offset:-2px;background:var(--sel)}
        td.changed{background:rgba(255,196,0,.16)}
        .tabs{display:flex;gap:2px;padding:4px 6px;border-top:1px solid var(--line);background:var(--head);overflow-x:auto}
        .tabs button{border:none;background:transparent;border-radius:5px}
        .tabs button.on{background:var(--bg);box-shadow:0 0 0 1px var(--line)}
        /* A workbook with its own formatting is drawn as it prints: on paper, in its fonts and colours. */
        body.paper .grid{background:#fff}
        body.paper table{table-layout:fixed;color:#000;background:#fff}
        body.paper td{border:1px solid transparent;padding:1px 4px;max-width:none;min-width:0;vertical-align:bottom;line-height:1.25}
        body.paper.lines td{border-color:#e2e2e2}
        body.paper th{background:#f3f3f3;color:#666;border:1px solid #d4d4d4;min-width:0}
        body.paper td.rn{background:#f3f3f3;color:#666;border:1px solid #d4d4d4;text-align:center}
        body.paper td.hc,body.paper th.hc{padding:0;border:none;font-size:0}
        </style><style id="xf"></style></head><body>
        <div class="bar"><span class="name"></span><span class="note"></span><button id="annotate" title="Click a cell, then comment on it">Annotate</button><button id="draft" style="display:none" title="Write the comments into a review file and attach it to your next message">Draft as Attachment</button><button id="save" disabled>Save</button></div>
        <div class="ann"><span class="where">Click a cell</span><input id="comment" placeholder="What should change here?" disabled><button id="add" disabled>Comment</button></div>
        <div class="grid"><table id="t"></table></div>
        <div class="tabs" id="tabs"></div>
        <script>
        const book = \(json);
        const path = \(jsonString(file.path));
        let cur = 0, dirty = false;
        const $ = s => document.querySelector(s);
        $('.name').textContent = path.split('/').pop();
        function col(i){let s='';i++;while(i>0){const m=(i-1)%26;s=String.fromCharCode(65+m)+s;i=Math.floor((i-1)/26)}return s}
        function note(){const sh=book.sheets[cur];$('.note').textContent=(sh.truncated?'Showing the first '+sh.rows.length+' rows · read only':book.styled?'View only: saving here would drop its formatting':'')+(book.saveAs?' · saves as '+book.saveAs.split('/').pop():'')}
        if(book.styled){
          document.body.classList.add('paper');
          $('#xf').textContent=(book.baseFont?'body.paper table{'+book.baseFont+'}':'')+(book.css||[]).map((c,i)=>c?'body.paper td.x'+i+'{'+c+'}':'').join('');
        }
        function draw(){
          const sh=book.sheets[cur]||{rows:[]}; const t=$('#t'); t.innerHTML='';
          const styled=!!book.styled;
          document.body.classList.toggle('lines',styled&&sh.gridLines!==false);
          let w=Math.max(1,...sh.rows.map(r=>r.length));
          // Merged ranges: the first cell spans the rest, which are not drawn.
          const span={}, covered=new Set();
          (sh.merges||[]).forEach(([r1,c1,r2,c2])=>{span[r1+','+c1]=[r2-r1+1,c2-c1+1]; w=Math.max(w,c2+1);
            for(let r=r1;r<=r2;r++)for(let c=c1;c<=c2;c++)if(r!==r1||c!==c1)covered.add(r+','+c);});
          const widths=[], hidden=new Set();
          if(styled){
            const def=sh.defaultWidth||8.43;
            for(let i=0;i<w;i++)widths[i]=def;
            (sh.cols||[]).forEach(c=>{for(let i=c.min;i<=Math.min(c.max,w-1);i++){widths[i]=c.width; if(c.hidden)hidden.add(i);}});
            const cg=document.createElement('colgroup'); cg.innerHTML='<col style="width:40px">'+widths.map((x,i)=>'<col style="width:'+(hidden.has(i)?0:Math.round(x*7+5))+'px">').join('');
            t.appendChild(cg);
          }
          const head=t.insertRow(); head.innerHTML='<th class="rn"></th>'+Array.from({length:w},(_,i)=>'<th'+(hidden.has(i)?' class="hc"':'')+'>'+col(i)+'</th>').join('');
          sh.rows.forEach((r,ri)=>{const tr=t.insertRow(); const n=tr.insertCell(); n.className='rn'; n.textContent=ri+1;
            const h=sh.heights&&sh.heights[ri]; if(styled&&h)tr.style.height=Math.round(h*4/3)+'px';
            const sr=(sh.s&&sh.s[ri])||[], tx=(sh.text&&sh.text[ri])||[];
            for(let ci=0;ci<w;ci++){if(covered.has(ri+','+ci))continue; const td=tr.insertCell(); const v=r[ci]; const shown=tx[ci];
              td.textContent=shown!=null?shown:v==null?'':String(v); if(typeof v==='number')td.className='num';
              if(styled){const x=sr[ci]; if(x!=null)td.classList.add('x'+x); if(hidden.has(ci))td.classList.add('hc');
                const sp=span[ri+','+ci]; if(sp){td.rowSpan=sp[0]; td.colSpan=sp[1];}
                if(td.textContent.length>12)td.title=td.textContent;}
              if(!sh.truncated&&!book.readOnly){td.contentEditable='true'; td.oninput=()=>{const x=td.textContent; while(r.length<=ci)r.push(''); const num=x.trim()!==''&&!isNaN(Number(x))&&!/^0\\d/.test(x.trim()); r[ci]=num?Number(x):x; td.classList.add('changed'); dirty=true; $('#save').disabled=false;};
                td.onkeydown=e=>{if(e.key==='Enter'){e.preventDefault(); const next=t.rows[ri+2]&&t.rows[ri+2].cells[ci+1]; if(next)next.focus();}}}}});
          const tabs=$('#tabs'); tabs.innerHTML=''; book.sheets.forEach((s,i)=>{const b=document.createElement('button'); b.textContent=s.name; if(i===cur)b.className='on'; b.onclick=()=>{cur=i;draw()}; tabs.appendChild(b)});
          tabs.style.display=book.sheets.length>1?'flex':'none'; note(); if(typeof refreshNotes==='function')refreshNotes();
        }
        // Annotation mode: a comment on a cell, kept until drafted into a review file.
        let annotating=false, at=null; const notes=[];
        function refreshNotes(){ $('#draft').style.display=notes.length?'':'none'; $('#draft').textContent='Draft '+notes.length+' Comment'+(notes.length===1?'':'s');
          document.querySelectorAll('td.noted').forEach(td=>td.classList.remove('noted'));
          const sh=book.sheets[cur]; notes.forEach(n=>{ if(n.sheet!==cur)return; const tr=$('#t').rows[n.r+1]; const td=tr&&tr.cells[n.c+1]; if(td){td.classList.add('noted'); td.title='Comment: '+n.comment;} }); }
        $('#annotate').onclick=()=>{ annotating=!annotating; document.body.classList.toggle('annotating',annotating); $('#annotate').classList.toggle('on',annotating); };
        $('#t').addEventListener('focusin',e=>{ const td=e.target.closest('td'); if(!td||td.classList.contains('rn'))return;
          const ri=td.parentElement.rowIndex-1, ci=td.cellIndex-1; at={r:ri,c:ci,text:td.textContent};
          $('.ann .where').textContent=book.sheets[cur].name+'!'+col(ci)+(ri+1); $('#comment').disabled=false; $('#add').disabled=false; });
        function addNote(){ if(!at)return; const c=$('#comment').value.trim(); if(!c)return;
          notes.push({sheet:cur,r:at.r,c:at.c,location:'Cell '+book.sheets[cur].name+'!'+col(at.c)+(at.r+1),quote:at.text,comment:c,page:1});
          $('#comment').value=''; refreshNotes(); }
        $('#add').onclick=addNote; $('#comment').onkeydown=e=>{ if(e.key==='Enter'){e.preventDefault(); addNote();} };
        $('#draft').onclick=()=>{ window.webkit.messageHandlers.mieruAnnotate.postMessage(JSON.stringify({path, notes:notes.map(n=>({page:1,location:n.location,quote:n.quote,comment:n.comment}))})); };
        window.mieruDrafted=(ok,msg)=>{ $('.note').textContent=ok?'Attached '+msg.split('/').pop():msg; if(ok){notes.length=0; refreshNotes();} };
        $('#save').onclick=()=>{ $('#save').disabled=true; window.webkit.messageHandlers.mieruSheet.postMessage(JSON.stringify({path, sheets:book.sheets.map(s=>({name:s.name,rows:s.rows}))})); };
        window.mieruSaved=(ok,msg)=>{ if(ok){dirty=false; document.querySelectorAll('td.changed').forEach(td=>td.classList.remove('changed')); $('.note').textContent='Saved '+msg.split('/').pop();} else {$('#save').disabled=false; $('.note').textContent=msg;} };
        document.addEventListener('keydown',e=>{if((e.metaKey||e.ctrlKey)&&e.key==='s'){e.preventDefault(); if(dirty)$('#save').click();}});
        draw();
        </script></body></html>
        """
    }

    /// Saves a grid sent back by the page; the path written, or why not.
    static func saveSheet(_ message: String) -> Result<String, Kit.Failure> {
        guard let d = message.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? J, let path = o.str("path") else {
            return .failure(Kit.Failure(message: "The grid could not be read."))
        }
        switch Kit.sheetWrite(path, d) {
        case .success(let out):
            let written = (try? JSONSerialization.jsonObject(with: out) as? J)?.str("path") ?? path
            return .success(written)
        case .failure(let f): return .failure(f)
        }
    }
}

func jsonString(_ s: String) -> String {
    (try? JSONSerialization.data(withJSONObject: [s])).map { String(decoding: $0, as: UTF8.self) }.map { String($0.dropFirst().dropLast()) } ?? "\"\""
}

// ---------------------------------------------------------------------------
// The note pages and Mieru: rendering while you type, saving, and the agent's writing
// ---------------------------------------------------------------------------

final class NoteBridge: NSObject, WKScriptMessageHandler {
    static let shared = NoteBridge()
    private final class Weak { weak var web: WKWebView?; init(_ w: WKWebView) { web = w } }
    private var views: [String: [Weak]] = [:]
    /// What the agent has written so far, by path, and whether it is finished.
    private var streams: [String: (html: String, done: Bool)] = [:]

    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? String, let d = body.data(using: .utf8),
              let m = (try? JSONSerialization.jsonObject(with: d)) as? J, let web = message.webView,
              m.str("op") == "render" || LocalViewer.file(message, m.str("path")) != nil else { return }
        switch m.str("op") {
        case "hello":
            let p = m.str("path") ?? ""
            views[p, default: []].removeAll { $0.web == nil || $0.web === web }
            views[p, default: []].append(Weak(web))
            if let s = streams[p] { web.evaluateJavaScript("mieruStream(\(jsonString(s.html)), \(s.done))") }
            // A live page that opened after the writing ended: the note as it is now.
            else if m.bool("live"), typers[p] == nil { complete(p) }
        case "render":
            let id = m.int("id") ?? 0, text = m.str("text") ?? ""
            DispatchQueue.global(qos: .userInitiated).async {
                let html = Kit.markdown(text)
                DispatchQueue.main.async { web.evaluateJavaScript("mieruRendered(\(id), \(jsonString(html)))") }
            }
        case "save":
            let p = m.str("path") ?? "", text = m.str("text") ?? ""
            do {
                try text.write(toFile: p, atomically: true, encoding: .utf8)
                web.evaluateJavaScript("mieruSaved(true, \(jsonString(p)))")
            } catch {
                web.evaluateJavaScript("mieruSaved(false, \(jsonString(error.localizedDescription)))")
            }
        default: break
        }
    }

    private func push(_ path: String, _ js: String) {
        views[path]?.removeAll { $0.web == nil }
        for v in views[path] ?? [] { v.web?.evaluateJavaScript(js) }
    }

    // -- the agent writing a note -------------------------------------------------------

    private var typers: [String: Timer] = [:]

    /// Shows `text` arriving in the pages open on `path`, a block at a time, with skeleton
    /// lines below until `finish` (the write is done and the whole note is there).
    func write(_ path: String, _ text: String) {
        typers[path]?.invalidate()
        // Cut at block ends (blank lines), so a half table or list never shows.
        var cuts: [String.Index] = []
        var i = text.startIndex
        while let r = text.range(of: "\n\n", range: i..<text.endIndex) { cuts.append(r.upperBound); i = r.upperBound }
        cuts.append(text.endIndex)
        var step = 0
        let total = cuts.count
        let interval = min(0.12, max(0.035, 2.4 / Double(max(total, 1))))
        streams[path] = ("", false)
        let t = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] timer in
            guard let self = self else { timer.invalidate(); return }
            step += 1
            let part = String(text[..<cuts[min(step, total) - 1]])
            let html = KitLite.markdown(part)
            let last = step >= total
            self.streams[path] = (html, false)
            self.push(path, "mieruStream(\(jsonString(html)), false)")
            if last { timer.invalidate(); self.typers[path] = nil; if self.finished.contains(path) { self.complete(path) } }
        }
        typers[path] = t
    }

    private var finished: Set<String> = []

    /// The write ended: once the reveal has caught up, the page gets the note from disk.
    func finish(_ path: String) {
        if typers[path] == nil { complete(path) } else { finished.insert(path) }
    }

    private func complete(_ path: String) {
        finished.remove(path)
        streams[path] = nil
        let text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        DispatchQueue.global(qos: .userInitiated).async {
            let html = Kit.markdown(text)
            DispatchQueue.main.async { self.push(path, "mieruLoad(\(jsonString(text)), \(jsonString(html)))") }
        }
    }
}
