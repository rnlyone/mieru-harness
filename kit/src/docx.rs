//! Word documents. `read` turns a .docx into blocks the document page can show and edit; `write`
//! puts the changed ones back. A block that did not change is copied byte for byte, and what the
//! page cannot edit (drawings, fields, footnotes, tracked changes, content controls) travels
//! through it as a number and comes back as the XML it was. Both walk the document the same way,
//! so a number means the same thing in each: `write` always starts from the file that was read.

use std::collections::HashMap;
use std::fs::File;
use std::io::{Read, Write};
use std::path::Path;

use serde_json::{json, Map, Value};

use crate::deck::{esc, parse, read as part, rels, Node, Zip};

pub(crate) const REL: &str = "http://schemas.openxmlformats.org/officeDocument/2006/relationships";
const W: &str = "http://schemas.openxmlformats.org/wordprocessingml/2006/main";

/// Twips (1/20 pt), as points.
fn pt(v: f64) -> String {
    format!("{}pt", (v * 5.0).round() / 100.0)
}
/// A switch such as <w:b/>: on unless it says otherwise.
fn on(n: &Node) -> bool {
    !matches!(n.attr("w:val"), Some("0" | "false" | "none" | "off"))
}
fn val<'a>(n: &'a Node, path: &str) -> Option<&'a str> {
    n.at(path).and_then(|x| x.attr("w:val"))
}
fn hex(c: Option<&str>) -> Option<String> {
    c.filter(|c| c.len() == 6 && c.chars().all(|x| x.is_ascii_hexdigit())).map(|c| format!("#{c}"))
}

#[derive(Default)]
struct Style {
    name: String,
    kind: String,
    based: String,
    css: String,
    run: String,
    num: Option<(String, u64)>,
    /// A table style: its borders and what it does to the first row.
    table: Option<Look>,
    level: Option<u64>,
}

/// How a table draws its cells.
#[derive(Default, Clone)]
struct Look {
    borders: HashMap<String, String>,
    head: String,
    band: String,
    pad: String,
}

#[derive(Default)]
struct Fonts {
    major: String,
    minor: String,
}

fn border(b: &Node) -> String {
    match b.attr("w:val") {
        None | Some("nil" | "none") => "none".into(),
        Some(v) => {
            let w = (b.num("w:sz") / 8.0).clamp(0.5, 6.0);
            let line = match v { "double" => "double", "dotted" => "dotted", "dashed" | "dashSmallGap" | "dotDash" => "dashed", _ => "solid" };
            format!("{}pt {line} {}", if v == "double" { w.max(2.25) } else { w }, hex(b.attr("w:color")).unwrap_or("currentColor".into()))
        }
    }
}
fn borders(n: Option<&Node>) -> HashMap<String, String> {
    n.map(|n| n.kids.iter().map(|b| (match b.name.as_str() { "start" => "left", "end" => "right", o => o }.to_string(), border(b))).collect()).unwrap_or_default()
}
fn shade(n: &Node) -> Option<String> {
    hex(n.get("shd").and_then(|s| s.attr("w:fill")))
}

impl Fonts {
    fn run(&self, n: &Node) -> String {
        let mut c = String::new();
        for k in &n.kids {
            let v = k.attr("w:val").unwrap_or("");
            match k.name.as_str() {
                "b" => c += if on(k) { "font-weight:700;" } else { "font-weight:400;" },
                "i" => c += if on(k) { "font-style:italic;" } else { "font-style:normal;" },
                "u" => c += if on(k) { "text-decoration:underline;" } else { "text-decoration:none;" },
                "strike" | "dstrike" if on(k) => c += "text-decoration:line-through;",
                "caps" if on(k) => c += "text-transform:uppercase;",
                "smallCaps" if on(k) => c += "font-variant:small-caps;",
                "vanish" if on(k) => c += "display:none;",
                "color" => c += &hex(Some(v)).map(|x| format!("color:{x};")).unwrap_or("color:inherit;".into()),
                "sz" => c += &format!("font-size:{}pt;", k.num("w:val") / 2.0),
                "highlight" if v != "none" => c += &format!("background:{};", match v { "darkYellow" => "olive", "lightGray" => "lightgray", "darkGray" => "darkgray", o => o }),
                "shd" => c += &hex(k.attr("w:fill")).map(|x| format!("background:{x};")).unwrap_or_default(),
                "vertAlign" => c += match v { "superscript" => "vertical-align:super;font-size:.65em;", "subscript" => "vertical-align:sub;font-size:.65em;", _ => "" },
                "spacing" if k.num("w:val") != 0.0 => c += &format!("letter-spacing:{};", pt(k.num("w:val"))),
                "rFonts" => {
                    let theme = k.attr("w:asciiTheme").or(k.attr("w:hAnsiTheme")).map(|t| if t.starts_with("major") { self.major.as_str() } else { self.minor.as_str() });
                    if let Some(f) = theme.filter(|f| !f.is_empty()).or(k.attr("w:ascii")).or(k.attr("w:hAnsi")) {
                        c += &format!("font-family:'{}',var(--fallback);", f.replace(['\'', '"', ';', '\\', '<'], ""));
                    }
                }
                _ => {}
            }
        }
        c
    }
}

fn para_css(n: &Node) -> String {
    let mut c = String::new();
    for k in &n.kids {
        match k.name.as_str() {
            "jc" => c += &format!("text-align:{};", match k.attr("w:val") { Some("center") => "center", Some("right" | "end") => "right", Some("both" | "distribute") => "justify", _ => "left" }),
            "spacing" => {
                for (a, b) in [("w:before", "top"), ("w:after", "bottom")] {
                    if k.attr(a).is_some() { c += &format!("margin-{b}:{};", pt(k.num(a))); }
                }
                if k.attr("w:line").is_some() {
                    let l = k.num("w:line");
                    c += &match k.attr("w:lineRule") { Some("exact" | "atLeast") => format!("line-height:{};", pt(l)), _ => format!("line-height:{:.3};", l / 240.0 * 1.2) };
                }
            }
            "ind" => {
                for (l, a, b) in [("left", "w:left", "w:start"), ("right", "w:right", "w:end")] {
                    if let Some(x) = k.attr(a).or(k.attr(b)) { c += &format!("margin-{l}:{};", pt(x.parse().unwrap_or(0.0))); }
                }
                if k.attr("w:hanging").is_some() { c += &format!("text-indent:{};", pt(-k.num("w:hanging"))); }
                else if k.attr("w:firstLine").is_some() { c += &format!("text-indent:{};", pt(k.num("w:firstLine"))); }
            }
            "bidi" if on(k) => c += "direction:rtl;",
            "shd" => c += &hex(k.attr("w:fill")).map(|x| format!("background:{x};")).unwrap_or_default(),
            "pBdr" => for (side, b) in borders(Some(k)) {
                if ["top", "bottom", "left", "right"].contains(&side.as_str()) { c += &format!("border-{side}:{b};padding-{side}:3pt;"); }
            },
            _ => {}
        }
    }
    c
}

fn num_of(p: &Node) -> Option<(String, u64)> {
    let n = p.get("numPr")?;
    Some((val(n, "numId")?.into(), val(n, "ilvl").and_then(|v| v.parse().ok()).unwrap_or(0)))
}

/// The start of a changed block: where it is in the source, and its properties as written there.
#[derive(Clone, Default)]
struct Piece {
    span: (usize, usize),
    props: String,
}

struct Walk<'a> {
    xml: &'a str,
    rels: HashMap<String, (String, String)>,
    links: HashMap<String, String>,
    media: Option<&'a Path>,
    pics: HashMap<String, String>,
    fonts: &'a Fonts,
    styles: &'a HashMap<String, Style>,
    normal: &'a str,
    pieces: Vec<Piece>,
    runs: Vec<String>,
    run_css: Vec<String>,
    raws: Vec<String>,
    opens: Vec<String>,
    notes: Vec<String>,
    /// Complex fields left open by the paragraphs before (a table of contents).
    open: i32,
}

impl<'a> Walk<'a> {
    fn new(xml: &'a str, fonts: &'a Fonts, styles: &'a HashMap<String, Style>, normal: &'a str) -> Self {
        Walk { xml, rels: HashMap::new(), links: HashMap::new(), media: None, pics: HashMap::new(), fonts, styles, normal, pieces: vec![], runs: vec![], run_css: vec![], raws: vec![], opens: vec![], notes: vec![], open: 0 }
    }
    fn raw(&self, n: &Node) -> &'a str {
        &self.xml[n.span.0..n.span.1]
    }
    fn piece(&mut self, n: &Node, props: &[&str]) -> usize {
        let props = props.iter().filter_map(|p| n.get(p)).map(|p| self.raw(p)).collect();
        self.pieces.push(Piece { span: n.span, props });
        self.pieces.len() - 1
    }

    fn blocks(&mut self, z: &mut Zip, n: &Node) -> Vec<Value> {
        n.kids
            .iter()
            .filter(|k| !["sectPr", "tcPr", "pPr", "sdtPr", "sdtEndPr"].contains(&k.name.as_str()))
            .map(|k| match k.name.as_str() {
                "p" => self.para(z, k),
                "tbl" => self.table(z, k),
                _ => {
                    // Content controls and markers: shown, kept, not edited.
                    let id = self.piece(k, &[]);
                    let inner = k.get("sdtContent").map(|c| self.blocks(z, c)).unwrap_or_default();
                    json!({"t": "raw", "id": id, "blocks": inner})
                }
            })
            .collect()
    }

    fn para(&mut self, z: &mut Zip, p: &Node) -> Value {
        let id = self.piece(p, &["pPr"]);
        let none = Node::default();
        let pr = p.get("pPr").unwrap_or(&none);
        let style = val(pr, "pStyle").unwrap_or(self.normal);
        let was = self.open;
        let runs = self.inline(z, p, None);
        let mut o = json!({"t": "p", "id": id, "s": style, "runs": runs});
        let css = para_css(pr);
        if !css.is_empty() { o["css"] = json!(css); }
        if let Some((n, l)) = num_of(pr).or_else(|| self.styles.get(style).and_then(|s| s.num.clone())) {
            if n != "0" { o["num"] = json!([n, l]); }
        }
        if let Some(r) = pr.get("rPr") {
            let k = self.run_index(self.raw(r).to_string(), Some(r));
            o["mark"] = json!(k);
        }
        if val(pr, "pageBreakBefore").is_some() || pr.get("pageBreakBefore").is_some_and(on) { o["pb"] = json!(true); }
        if let Some(s) = pr.get("sectPr") { o["sect"] = json!(val(s, "type").unwrap_or("nextPage")); }
        if was > 0 || self.open > 0 { o["locked"] = json!(true); }
        self.open = self.open.max(0);
        o
    }

    fn run_index(&mut self, raw: String, n: Option<&Node>) -> usize {
        if let Some(i) = self.runs.iter().position(|r| *r == raw) { return i; }
        let mut css = String::new();
        if let Some(n) = n {
            if let Some(s) = val(n, "rStyle").and_then(|s| self.styles.get(s)) { css += &s.run; }
            css += &self.fonts.run(n);
        }
        self.runs.push(raw);
        self.run_css.push(css);
        self.runs.len() - 1
    }

    fn atom(&mut self, raw: String, mut o: Map<String, Value>) -> Value {
        self.raws.push(raw);
        o.insert("x".into(), json!(self.raws.len() - 1));
        Value::Object(o)
    }

    /// The words in a piece, for showing what cannot be edited.
    fn words(n: &Node, out: &mut String) {
        for k in &n.kids {
            match k.name.as_str() {
                "t" => out.push_str(&k.text),
                "tab" => out.push('\t'),
                "p" => { if !out.is_empty() { out.push('\n'); } Self::words(k, out) }
                "delText" | "instrText" | "del" | "Fallback" => {}
                _ => Self::words(k, out),
            }
        }
    }

    fn inline(&mut self, z: &mut Zip, p: &Node, link: Option<usize>) -> Vec<Value> {
        let mut out: Vec<Value> = vec![];
        let field = |r: &Node| r.kids.iter().map(|k| match (k.name.as_str(), k.attr("w:fldCharType")) { ("fldChar", Some("begin")) => 1, ("fldChar", Some("end")) => -1, _ => 0 }).sum::<i32>();
        let mut i = 0;
        while i < p.kids.len() {
            let k = &p.kids[i];
            i += 1;
            match k.name.as_str() {
                "pPr" | "proofErr" => {}
                "r" if field(k) != 0 => {
                    // A field, whole, when it ends in this paragraph.
                    let (mut depth, mut j) = (field(k), i);
                    while depth > 0 && j < p.kids.len() { depth += if p.kids[j].name == "r" { field(&p.kids[j]) } else { 0 }; j += 1; }
                    if field(k) > 0 && depth == 0 {
                        let (mut text, mut shown, mut code) = (String::new(), false, String::new());
                        for q in &p.kids[i - 1..j] {
                            for c in &q.kids {
                                match c.name.as_str() { "fldChar" => shown = c.attr("w:fldCharType") == Some("separate"), "instrText" => code += &c.text, _ => {} }
                            }
                            if shown { Self::words(q, &mut text); }
                        }
                        let mut m = Map::from_iter([("text".to_string(), json!(text))]);
                        let c = code.trim().to_uppercase();
                        if c.starts_with("PAGE") && !c.starts_with("PAGEREF") { m.insert("page".into(), json!(true)); }
                        let raw = self.xml[k.span.0..p.kids[j - 1].span.1].to_string();
                        let css = k.get("rPr").map(|r| self.fonts.run(r)).unwrap_or_default();
                        if !css.is_empty() { m.insert("css".into(), json!(css)); }
                        out.push(self.atom(raw, m));
                        i = j;
                    } else {
                        self.open += field(k);
                        let mut text = String::new();
                        Self::words(k, &mut text);
                        let raw = self.raw(k).to_string();
                        out.push(self.atom(raw, Map::from_iter([("text".to_string(), json!(text))])));
                    }
                }
                "r" => self.run(z, k, link, &mut out),
                "hyperlink" if link.is_none() && k.kids.iter().all(|q| q.name == "r" && field(q) == 0 || q.name == "proofErr") => {
                    let raw = self.raw(k);
                    let end = raw.find('>').map(|e| e + 1).unwrap_or(raw.len());
                    self.opens.push(raw[..end].trim_end_matches("/>").trim_end_matches('>').to_string() + ">");
                    let to = k.attr("r:id").and_then(|r| self.links.get(r)).cloned().or(k.attr("w:anchor").map(|a| format!("#{a}"))).unwrap_or_default();
                    let h = self.opens.len() - 1;
                    for mut v in self.inline(z, k, Some(h)) { v["h"] = json!(h); v["to"] = json!(to); out.push(v); }
                }
                _ => {
                    let mut m = Map::new();
                    let mut text = String::new();
                    if !k.name.contains("oveFrom") { Self::words(k, &mut text); }
                    if k.name == "ins" { m.insert("css".into(), json!("text-decoration:underline;color:#b3261e;")); }
                    if k.name == "commentRangeStart" { m.insert("c".into(), json!(k.attr("w:id").unwrap_or(""))); }
                    m.insert("text".into(), json!(text));
                    let raw = self.raw(k).to_string();
                    out.push(self.atom(raw, m));
                }
            }
        }
        out
    }

    fn run(&mut self, z: &mut Zip, r: &Node, link: Option<usize>, out: &mut Vec<Value>) {
        let pr = r.get("rPr");
        let raw_pr = pr.map(|n| self.raw(n).to_string()).unwrap_or_default();
        let ri = self.run_index(raw_pr.clone(), pr);
        for c in &r.kids {
            let text = match (c.name.as_str(), c.attr("w:type")) {
                ("rPr" | "lastRenderedPageBreak", _) => continue,
                ("t", _) => c.text.clone(),
                ("tab", _) => "\t".into(),
                ("br", None | Some("textWrapping")) | ("cr", _) => "\n".into(),
                ("noBreakHyphen", _) => "\u{2011}".into(),
                ("softHyphen", _) => "\u{ad}".into(),
                _ => {
                    let raw = format!("<w:r>{raw_pr}{}</w:r>", self.raw(c));
                    let m = self.thing(z, c);
                    let mut v = self.atom(raw, m);
                    v["r"] = json!(ri);
                    out.push(v);
                    continue;
                }
            };
            if let Some(l) = out.last_mut().filter(|l| l.get("t").is_some() && l["r"] == json!(ri) && link.is_none() && l.get("h").is_none()) {
                l["t"] = json!(l["t"].as_str().unwrap_or("").to_string() + &text);
            } else {
                out.push(json!({"r": ri, "t": text}));
            }
        }
    }

    /// How something inside a run is shown: a picture, a page break, a note's number, else its words.
    fn thing(&mut self, z: &mut Zip, c: &Node) -> Map<String, Value> {
        let mut m = Map::new();
        match c.name.as_str() {
            "br" => { m.insert("brk".into(), json!(c.attr("w:type"))); }
            "footnoteReference" | "endnoteReference" => {
                self.notes.push(format!("{}:{}", &c.name[..1], c.attr("w:id").unwrap_or("")));
                m.insert("note".into(), json!(self.notes.len()));
            }
            "sym" => { m.insert("text".into(), json!("\u{25aa}")); }
            "drawing" | "pict" | "AlternateContent" | "object" => {
                let blip = c.find("blip").and_then(|b| b.attr("r:embed")).or(c.find("imagedata").and_then(|b| b.attr("r:id")));
                if let Some(f) = blip.and_then(|b| self.rels.get(b).cloned()).and_then(|(_, f)| self.picture(z, &f)) {
                    m.insert("img".into(), json!(f));
                    m.insert("alt".into(), json!(c.find("docPr").and_then(|d| d.attr("descr")).unwrap_or("")));
                }
                if let Some(e) = c.find("extent") {
                    m.insert("w".into(), json!((e.num("cx") / 9525.0).round()));
                    m.insert("h".into(), json!((e.num("cy") / 9525.0).round()));
                }
                if let Some(a) = c.find("anchor") {
                    let side = a.at("positionH/align").map(|x| x.text.clone()).unwrap_or_default();
                    if a.get("wrapSquare").is_some() || a.get("wrapTight").is_some() { m.insert("float".into(), json!(if side == "right" { "right" } else { "left" })); }
                }
                let mut text = String::new();
                Self::words(c, &mut text);
                if !text.is_empty() { m.insert("box".into(), json!(text)); }
                if m.get("img").is_none() && text.is_empty() {
                    m.insert("what".into(), json!(if c.find("chart").is_some() { "Chart" } else if c.find("relIds").is_some() { "Diagram" } else { "Drawing" }));
                }
            }
            _ => {
                let mut text = String::new();
                Self::words(c, &mut text);
                m.insert("text".into(), json!(text));
            }
        }
        m
    }

    fn picture(&mut self, z: &mut Zip, f: &str) -> Option<String> {
        if let Some(p) = self.pics.get(f) { return Some(p.clone()); }
        let dir = self.media?;
        let name = f.rsplit('/').next()?;
        let ext = name.rsplit('.').next()?.to_ascii_lowercase();
        if !["png", "jpg", "jpeg", "gif", "bmp", "tif", "tiff", "webp", "svg"].contains(&ext.as_str()) { return None; }
        let mut data = vec![];
        z.by_name(f).ok()?.take(100 << 20).read_to_end(&mut data).ok()?;
        std::fs::create_dir_all(dir).ok()?;
        let to = dir.join(name);
        std::fs::write(&to, data).ok()?;
        self.pics.insert(f.into(), to.display().to_string());
        self.pics.get(f).cloned()
    }

    fn table(&mut self, z: &mut Zip, t: &Node) -> Value {
        let id = self.piece(t, &["tblPr", "tblGrid"]);
        let none = Node::default();
        let pr = t.get("tblPr").unwrap_or(&none);
        let mut look = val(pr, "tblStyle").and_then(|s| self.styles.get(s)).and_then(|s| s.table.clone()).unwrap_or_default();
        look.borders.extend(borders(pr.get("tblBorders")));
        let first = pr.get("tblLook").is_none_or(|l| l.attr("w:firstRow").map_or_else(|| u32::from_str_radix(l.attr("w:val").unwrap_or("0020"), 16).unwrap_or(0x20) & 0x20 != 0, |v| v == "1"));
        let grid: Vec<f64> = t.get("tblGrid").map(|g| g.kids.iter().map(|c| c.num("w:w") / 20.0).collect()).unwrap_or_default();
        let rows: Vec<&Node> = t.kids.iter().filter(|k| k.name == "tr").collect();
        let last = rows.len().saturating_sub(1);
        let mut list = vec![];
        for k in &t.kids {
            if k.name != "tr" {
                // Rows in a content control or marked as inserted: kept as they are.
                if !["tblPr", "tblGrid"].contains(&k.name.as_str()) { let id = self.piece(k, &[]); list.push(json!({"id": id, "raw": true})); }
                continue;
            }
            let ri = rows.iter().position(|r| std::ptr::eq(*r, k)).unwrap_or(0);
            let rid = self.piece(k, &["tblPrEx", "trPr"]);
            let cells: Vec<&Node> = k.kids.iter().filter(|c| c.name == "tc").collect();
            let odd = k.kids.iter().any(|c| !["tc", "trPr", "tblPrEx"].contains(&c.name.as_str()));
            let mut out = vec![];
            for (ci, c) in cells.iter().enumerate() {
                let cid = self.piece(c, &["tcPr"]);
                let cp = c.get("tcPr").unwrap_or(&none);
                let own = borders(cp.get("tcBorders"));
                let mut css = String::new();
                for (side, outer, inner) in [("top", ri == 0, "insideH"), ("bottom", ri == last, "insideH"), ("left", ci == 0, "insideV"), ("right", ci + 1 == cells.len(), "insideV")] {
                    if let Some(b) = own.get(side).or(look.borders.get(if outer { side } else { inner })) { css += &format!("border-{side}:{b};"); }
                }
                css += &look.pad;
                if first && ri == 0 { css += &look.head; } else if (ri + usize::from(!first)) % 2 == 1 { css += &look.band; }
                if let Some(f) = shade(cp) { css += &format!("background:{f};"); }
                if let Some(v) = val(cp, "vAlign") { css += &format!("vertical-align:{};", if v == "center" { "middle" } else { v }); }
                let blocks = self.blocks(z, c);
                let mut o = json!({"id": cid, "css": css, "blocks": blocks});
                if let Some(s) = val(cp, "gridSpan").and_then(|v| v.parse::<u64>().ok()).filter(|s| *s > 1) { o["span"] = json!(s); }
                if let Some(v) = cp.get("vMerge") { o["vm"] = json!(v.attr("w:val").unwrap_or("continue")); }
                out.push(o);
            }
            let mut r = json!({"id": rid, "cells": out});
            if odd { r["raw"] = json!(true); }
            list.push(r);
        }
        let mut css = String::new();
        match val(pr, "jc") { Some("center") => css += "margin-left:auto;margin-right:auto;", Some("right" | "end") => css += "margin-left:auto;", _ => {} }
        if let Some(w) = pr.get("tblW") {
            match w.attr("w:type") { Some("pct") => css += &format!("width:{}%;", w.num("w:w") / 50.0), Some("dxa") if w.num("w:w") > 0.0 => css += &format!("width:{};", pt(w.num("w:w"))), _ => {} }
        }
        json!({"t": "tbl", "id": id, "css": css, "grid": grid, "rows": list})
    }
}

// -- the parts around the text ---------------------------------------------------------------

struct Around {
    styles: HashMap<String, Style>,
    order: Vec<String>,
    normal: String,
    base: String,
    fonts: Fonts,
}

fn around(z: &mut Zip) -> Around {
    let mut fonts = Fonts::default();
    if let Some(t) = part(z, "word/theme/theme1.xml") {
        let f = |k: &str| t.find(k).and_then(|m| m.get("latin")).and_then(|l| l.attr("typeface")).unwrap_or("").to_string();
        fonts = Fonts { major: f("majorFont"), minor: f("minorFont") };
    }
    let mut a = Around { styles: HashMap::new(), order: vec![], normal: "Normal".into(), base: String::new(), fonts };
    let Some(doc) = part(z, "word/styles.xml") else { return a };
    let mut l = vec![];
    doc.all("style", &mut l);
    if let Some(d) = doc.find("docDefaults") {
        a.base = d.at("pPrDefault/pPr").map(para_css).unwrap_or_default() + &d.at("rPrDefault/rPr").map(|r| a.fonts.run(r)).unwrap_or_default();
    }
    for s in &l {
        let id = s.attr("w:styleId").unwrap_or("").to_string();
        let kind = s.attr("w:type").unwrap_or("").to_string();
        if kind == "paragraph" && s.attr("w:default").is_some_and(|d| d == "1" || d == "true") { a.normal = id.clone(); }
        let run = s.get("rPr").map(|r| a.fonts.run(r)).unwrap_or_default();
        let pr = s.get("pPr");
        let table = (kind == "table").then(|| {
            let cond = |k: &str| s.kids.iter().find(|c| c.name == "tblStylePr" && c.attr("w:type") == Some(k)).map(|c| {
                c.at("tcPr").and_then(shade).map(|f| format!("background:{f};")).unwrap_or_default() + &c.get("rPr").map(|r| a.fonts.run(r)).unwrap_or_default()
            }).unwrap_or_default();
            let pad = s.at("tblPr/tblCellMar").map(|m| m.kids.iter().filter_map(|k| {
                let side = match k.name.as_str() { "start" => "left", "end" => "right", o => o };
                ["top", "bottom", "left", "right"].contains(&side).then(|| format!("padding-{side}:{};", pt(k.num("w:w"))))
            }).collect()).unwrap_or_default();
            Look { borders: borders(s.at("tblPr/tblBorders")), head: cond("firstRow"), band: cond("band1Horz"), pad }
        });
        a.styles.insert(id.clone(), Style {
            name: val(s, "name").unwrap_or(&id).into(),
            based: val(s, "basedOn").unwrap_or("").into(),
            css: pr.map(para_css).unwrap_or_default(),
            num: pr.and_then(num_of),
            level: pr.and_then(|p| val(p, "outlineLvl")).and_then(|v| v.parse().ok()),
            kind, run, table,
        });
        a.order.push(id);
    }
    // Each style on top of the one it is based on.
    let resolved: Vec<(String, Style)> = a.order.iter().map(|id| {
        let mut chain = vec![];
        let mut at = id.as_str();
        while let Some(s) = a.styles.get(at) { if chain.len() > 20 { break; } chain.push(s); at = &s.based; }
        let mut o = Style::default();
        for s in chain.iter().rev() {
            o.css += &s.css;
            o.run += &s.run;
            o.num = s.num.clone().or(o.num);
            o.level = s.level.or(o.level);
            if let Some(t) = &s.table {
                let mut l = o.table.take().unwrap_or_default();
                l.borders.extend(t.borders.clone());
                for (a, b) in [(&mut l.head, &t.head), (&mut l.band, &t.band), (&mut l.pad, &t.pad)] { a.push_str(b); }
                o.table = Some(l);
            }
        }
        (id.clone(), Style { name: a.styles[id].name.clone(), kind: a.styles[id].kind.clone(), ..o })
    }).collect();
    a.styles = resolved.into_iter().collect();
    a
}

/// The styles every document can use, for one that does not define them.
const BUILTIN: [(&str, &str, &str, &str, &str); 7] = [
    ("Title", "title", "", r#"<w:spacing w:after="200"/>"#, r#"<w:b/><w:sz w:val="52"/>"#),
    ("Heading1", "heading 1", "0", r#"<w:keepNext/><w:spacing w:before="360" w:after="120"/><w:outlineLvl w:val="0"/>"#, r#"<w:b/><w:sz w:val="36"/>"#),
    ("Heading2", "heading 2", "1", r#"<w:keepNext/><w:spacing w:before="280" w:after="100"/><w:outlineLvl w:val="1"/>"#, r#"<w:b/><w:sz w:val="28"/>"#),
    ("Heading3", "heading 3", "2", r#"<w:keepNext/><w:spacing w:before="240" w:after="80"/><w:outlineLvl w:val="2"/>"#, r#"<w:b/><w:sz w:val="24"/>"#),
    ("Quote", "Quote", "", r#"<w:ind w:left="567" w:right="567"/>"#, r#"<w:i/>"#),
    ("ListParagraph", "List Paragraph", "", r#"<w:ind w:left="720"/><w:contextualSpacing/>"#, ""),
    ("Hyperlink", "Hyperlink", "", "", r#"<w:color w:val="0563C1"/><w:u w:val="single"/>"#),
];

fn numbering(z: &mut Zip) -> Value {
    let Some(n) = part(z, "word/numbering.xml") else { return json!({}) };
    let abs: HashMap<&str, &Node> = n.find("abstractNum").map(|_| ()).map(|_| {
        let mut l = vec![];
        n.all("abstractNum", &mut l);
        l.into_iter().filter_map(|a| Some((a.attr("w:abstractNumId")?, a))).collect()
    }).unwrap_or_default();
    let mut nums = vec![];
    n.all("num", &mut nums);
    let mut out = Map::new();
    for m in nums {
        let (Some(id), Some(aid)) = (m.attr("w:numId"), val(m, "abstractNumId")) else { continue };
        let Some(a) = abs.get(aid) else { continue };
        let mut levels = vec![];
        for l in a.kids.iter().filter(|k| k.name == "lvl") {
            let over = m.kids.iter().find(|o| o.name == "lvlOverride" && o.attr("w:ilvl") == l.attr("w:ilvl"));
            let start = over.and_then(|o| val(o, "startOverride"));
            let l = over.and_then(|o| o.get("lvl")).unwrap_or(l);
            let num = |x: Option<&str>| x.and_then(|v| v.parse::<i64>().ok());
            levels.push(json!({"fmt": val(l, "numFmt").unwrap_or("decimal"), "text": val(l, "lvlText").unwrap_or(""), "start": num(start).or(num(val(l, "start"))).unwrap_or(1),
                "over": start.is_some(), "css": l.get("pPr").map(para_css).unwrap_or_default(), "bold": l.at("rPr/b").is_some_and(on)}));
        }
        out.insert(id.into(), json!({"abs": aid, "levels": levels}));
    }
    Value::Object(out)
}

pub(crate) fn text_part(z: &mut Zip, name: &str) -> Result<String, String> {
    let mut s = String::new();
    z.by_name(name).map_err(|_| "This isn't an Office document.".to_string())?.take(256 << 20).read_to_string(&mut s).map_err(|e| e.to_string())?;
    // Byte positions are counted from the first character.
    Ok(s.trim_start_matches('\u{feff}').to_string())
}

/// Addresses the part links to, which `rels` leaves out.
fn outside(z: &mut Zip, name: &str) -> HashMap<String, String> {
    let (dir, file) = name.rsplit_once('/').unwrap_or(("", name));
    let Some(n) = part(z, &format!("{dir}/_rels/{file}.rels")) else { return HashMap::new() };
    let mut l = vec![];
    n.all("Relationship", &mut l);
    l.iter().filter(|r| r.attr("TargetMode") == Some("External")).filter_map(|r| Some((r.attr("Id")?.to_string(), r.attr("Target")?.to_string()))).collect()
}

fn body_of(root: &Node) -> Result<&Node, String> {
    root.find("body").ok_or_else(|| "This document has no text in it.".into())
}

/// `media`: where its pictures go; None when only the words are wanted.
pub fn read(path: &Path, media: Option<&Path>) -> Result<String, String> {
    let mut z = zip::ZipArchive::new(File::open(path).map_err(|e| e.to_string())?).map_err(|_| "This isn't a Word document, or it is damaged or protected with a password.")?;
    let xml = text_part(&mut z, "word/document.xml")?;
    if !xml.contains(&format!("xmlns:w=\"{W}\"")) { return Err("This kind of Word document can only be looked at.".into()); }
    let root = parse(&xml);
    let body = body_of(&root)?;
    let a = around(&mut z);
    let mut w = Walk::new(&xml, &a.fonts, &a.styles, &a.normal);
    w.rels = rels(&mut z, "word/document.xml");
    w.links = outside(&mut z, "word/document.xml");
    w.media = media;
    let blocks = w.blocks(&mut z, body);

    let none = Node::default();
    let sect = body.kids.iter().rev().find(|k| k.name == "sectPr").unwrap_or(&none);
    let edge = |k: &str, d: f64| sect.get("pgMar").filter(|m| m.attr(k).is_some()).map(|m| m.num(k).abs() / 20.0).unwrap_or(d);
    let size = |k: &str, d: f64| sect.get("pgSz").map(|m| m.num(k) / 20.0).filter(|v| *v > 50.0).unwrap_or(d);
    let page = json!({"w": size("w:w", 612.0), "h": size("w:h", 792.0), "top": edge("w:top", 72.0), "bottom": edge("w:bottom", 72.0), "left": edge("w:left", 72.0), "right": edge("w:right", 72.0),
        "head": edge("w:header", 36.0), "foot": edge("w:footer", 36.0)});

    // Header, footer, notes and comments: shown around the text, not edited here.
    let mut run_css = std::mem::take(&mut w.run_css);
    let (rel, notes) = (std::mem::take(&mut w.rels), std::mem::take(&mut w.notes));
    let mut side = |z: &mut Zip, name: &str, pick: &dyn Fn(&Node) -> Option<Node>| -> Option<Vec<Value>> {
        let text = text_part(z, name).ok()?;
        let n = parse(&text);
        let n = pick(&n)?;
        let mut w = Walk::new(&text, &a.fonts, &a.styles, &a.normal);
        w.rels = rels(z, name);
        w.links = outside(z, name);
        let folder = media.map(|m| m.join(name.rsplit('/').next().unwrap_or("x").replace('.', "-")));
        w.media = folder.as_deref();
        // Its runs are numbered after the document's.
        let mut v = w.blocks(z, &n);
        let from = run_css.len();
        run_css.extend(w.run_css);
        fn shift(v: &mut Value, by: usize) {
            match v {
                Value::Array(l) => l.iter_mut().for_each(|x| shift(x, by)),
                Value::Object(m) => for (k, x) in m.iter_mut() {
                    if k == "r" || k == "mark" { *x = json!(x.as_u64().unwrap_or(0) as usize + by) } else { shift(x, by) }
                },
                _ => {}
            }
        }
        v.iter_mut().for_each(|x| shift(x, from));
        Some(v)
    };
    let mut o = json!({"page": page, "base": a.base, "normal": a.normal});
    for (key, kind) in [("header", "headerReference"), ("footer", "footerReference")] {
        let r = sect.kids.iter().find(|k| k.name == kind && k.attr("w:type").unwrap_or("default") == "default").and_then(|k| k.attr("r:id"));
        if let Some((_, f)) = r.and_then(|r| rel.get(r)) {
            if let Some(v) = side(&mut z, f, &|n| n.kids.iter().find(|k| k.name == "hdr" || k.name == "ftr").map(copy)) { o[key] = json!(v); }
        }
    }
    let mut foot = vec![];
    for (i, n) in notes.iter().enumerate() {
        let (kind, id) = n.split_at(1);
        let (file, tag) = if kind == "f" { ("word/footnotes.xml", "footnote") } else { ("word/endnotes.xml", "endnote") };
        let id = &id[1..];
        if let Some(v) = side(&mut z, file, &|n| { let mut l = vec![]; n.all(tag, &mut l); l.into_iter().find(|k| k.attr("w:id") == Some(id)).map(copy) }) { foot.push(json!({"n": i + 1, "blocks": v})); }
    }
    let mut comments = vec![];
    if let Some(c) = part(&mut z, "word/comments.xml") {
        let mut l = vec![];
        c.all("comment", &mut l);
        for c in l {
            let mut t = String::new();
            Walk::words(c, &mut t);
            comments.push(json!({"id": c.attr("w:id"), "by": c.attr("w:author").unwrap_or(""), "text": t}));
        }
    }
    let mut styles: Vec<Value> = a.order.iter().filter_map(|id| a.styles.get(id).filter(|s| s.kind == "paragraph").map(|s| json!({"id": id, "name": s.name, "css": s.css.clone() + &s.run, "level": s.level}))).collect();
    for (id, name, level, p, r) in BUILTIN.iter().take(6) {
        if styles.iter().any(|s| s["name"].as_str().is_some_and(|n| n.eq_ignore_ascii_case(name)) || s["id"] == *id) { continue; }
        let css = para_css(&wrap(p)) + &a.fonts.run(&wrap(r));
        styles.push(json!({"id": id, "name": name, "css": css, "level": level.parse::<u64>().ok()}));
    }
    o["styles"] = json!(styles);
    o["nums"] = numbering(&mut z);
    o["runs"] = json!(run_css);
    o["blocks"] = json!(blocks);
    o["notes"] = json!(foot);
    o["comments"] = json!(comments);
    Ok(o.to_string())
}

/// A snippet of properties as one element.
fn wrap(inner: &str) -> Node {
    parse(&format!("<x>{inner}</x>")).kids.into_iter().next().unwrap_or_default()
}
fn copy(n: &Node) -> Node {
    Node { name: n.name.clone(), attrs: n.attrs.clone(), kids: n.kids.iter().map(copy).collect(), text: n.text.clone(), span: n.span }
}

// -- writing ---------------------------------------------------------------------------------

/// The order the format wants a paragraph's properties in.
const PPR: [&str; 35] = ["pStyle", "keepNext", "keepLines", "pageBreakBefore", "framePr", "widowControl", "numPr", "suppressLineNumbers", "pBdr", "shd", "tabs", "suppressAutoHyphens", "kinsoku", "wordWrap",
    "overflowPunct", "topLinePunct", "autoSpaceDE", "autoSpaceDN", "bidi", "adjustRightInd", "snapToGrid", "spacing", "ind", "contextualSpacing", "mirrorIndents", "suppressOverlap", "jc", "textDirection",
    "textAlignment", "textboxTightWrap", "outlineLvl", "divId", "cnfStyle", "rPr", "sectPr"];

/// Properties with some replaced: (name, new XML or "" to take it out).
fn props(tag: &str, raw: &str, set: &[(&str, String)], order: Option<&[&str]>) -> String {
    let n = parse(raw);
    let mut kids: Vec<(String, String)> = n.get(tag).map(|p| p.kids.iter().map(|k| (k.name.clone(), raw[k.span.0..k.span.1].to_string())).collect()).unwrap_or_default();
    for (k, v) in set {
        kids.retain(|x| x.0 != *k);
        if !v.is_empty() { kids.push((k.to_string(), v.clone())); }
    }
    if let Some(o) = order { kids.sort_by_key(|k| o.iter().position(|x| *x == k.0).unwrap_or(o.len())); }
    if kids.is_empty() { String::new() } else { format!("<w:{tag}>{}</w:{tag}>", kids.into_iter().map(|k| k.1).collect::<String>()) }
}

#[derive(Default)]
struct New {
    rels: String,
    types: Vec<String>,
    files: Vec<(String, String)>,
    styles: Vec<String>,
    /// Which of Mieru's own lists were used: bullets, numbers (one for each list started).
    lists: Vec<String>,
    count: usize,
}

struct Writer<'a> {
    w: Walk<'a>,
    new: New,
    next_num: usize,
}

impl Writer<'_> {
    fn blocks(&mut self, l: &[Value]) -> Result<String, String> {
        l.iter().map(|b| self.block(b)).collect()
    }
    fn old(&self, b: &Value, key: &str) -> Result<Option<Piece>, String> {
        match b[key].as_u64() { None => Ok(None), Some(i) => self.w.pieces.get(i as usize).cloned().map(Some).ok_or_else(|| "The document changed since it was opened.".into()) }
    }
    fn block(&mut self, b: &Value) -> Result<String, String> {
        let old = self.old(b, "id")?;
        if b["same"] == json!(true) { let s = old.ok_or("A block without its place.")?.span; return Ok(self.w.xml[s.0..s.1].into()); }
        let like = match old { Some(p) => p, None => self.old(b, "like")?.map(|p| Piece { props: props("pPr", &p.props, &[("sectPr", String::new())], None), ..p }).unwrap_or_default() };
        if b["t"] == "tbl" { return self.table(b, &like); }
        let mut set = vec![];
        let s = &b["set"];
        if let Some(id) = s["s"].as_str() {
            if BUILTIN.iter().any(|x| x.0 == id) { self.new.styles.push(id.into()); }
            set.push(("pStyle", format!("<w:pStyle w:val=\"{}\"/>", esc(id))));
        }
        if let Some(a) = s["al"].as_str() { set.push(("jc", format!("<w:jc w:val=\"{}\"/>", esc(a)))); }
        if let Some(i) = s["ind"].as_f64() { set.push(("ind", if i <= 0.0 { String::new() } else { format!("<w:ind w:left=\"{}\"/>", i as i64) })); }
        if let Some(n) = s.get("num") {
            match n[0].as_str() {
                None => set.push(("numPr", "<w:numPr><w:ilvl w:val=\"0\"/><w:numId w:val=\"0\"/></w:numPr>".into())),
                Some(k) => {
                    // "new…" is a list started here; the rest are the document's own.
                    let id = if k.starts_with("new") {
                        let i = self.new.lists.iter().position(|x| x == k).unwrap_or_else(|| { self.new.lists.push(k.into()); self.new.lists.len() - 1 });
                        (self.next_num + i).to_string()
                    } else { esc(k) };
                    set.push(("numPr", format!("<w:numPr><w:ilvl w:val=\"{}\"/><w:numId w:val=\"{id}\"/></w:numPr>", n[1].as_u64().unwrap_or(0).min(8))));
                }
            }
        }
        let ppr = props("pPr", &like.props, &set, Some(&PPR));
        Ok(format!("<w:p>{ppr}{}</w:p>", self.runs(b["runs"].as_array().map(|v| v.as_slice()).unwrap_or(&[]))?))
    }

    fn runs(&mut self, l: &[Value]) -> Result<String, String> {
        let mut out = String::new();
        let mut open = Value::Null;
        for r in l {
            if r["h"] != open {
                if !open.is_null() { out += "</w:hyperlink>"; }
                open = r["h"].clone();
                if let Some(u) = open.as_str() {
                    self.new.count += 1;
                    let id = format!("mieruLink{}", self.new.count);
                    self.new.rels += &format!("<Relationship Id=\"{id}\" Type=\"{REL}/hyperlink\" Target=\"{}\" TargetMode=\"External\"/>", esc(u));
                    out += &format!("<w:hyperlink r:id=\"{id}\" xmlns:r=\"{REL}\">");
                } else if let Some(i) = open.as_u64() { out += self.w.opens.get(i as usize).ok_or("The document changed since it was opened.")?; }
            }
            out += &self.run(r)?;
        }
        if !open.is_null() { out += "</w:hyperlink>"; }
        Ok(out)
    }

    fn run(&mut self, r: &Value) -> Result<String, String> {
        if let Some(x) = r["x"].as_u64() {
            let raw = self.w.raws.get(x as usize).ok_or("The document changed since it was opened.")?;
            return Ok(match (r["w"].as_f64(), r["h"].as_f64()) { (Some(w), Some(h)) => resized(raw, w, h), _ => raw.clone() });
        }
        if r["brk"] == "page" { return Ok("<w:r><w:br w:type=\"page\"/></w:r>".into()); }
        if let Some(p) = r["img"].as_str() { return self.picture(p, r); }
        let raw = r["r"].as_u64().and_then(|i| self.w.runs.get(i as usize)).cloned().unwrap_or_default();
        let o = &r["o"];
        let mut set: Vec<(&str, String)> = vec![];
        for (k, tag) in [("b", "b"), ("i", "i"), ("st", "strike")] {
            if let Some(v) = o[k].as_bool() { set.push((tag, format!("<w:{tag}{}/>", if v { "" } else { " w:val=\"0\"" }))); }
        }
        if let Some(v) = o["u"].as_bool() { set.push(("u", format!("<w:u w:val=\"{}\"/>", if v { "single" } else { "none" }))); }
        if let Some(v) = o["color"].as_str() { set.push(("color", if hex(Some(v)).is_some() { format!("<w:color w:val=\"{v}\"/>") } else { String::new() })); }
        if let Some(v) = o["hl"].as_str() {
            set.push(("highlight", String::new()));
            set.push(("shd", if hex(Some(v)).is_some() { format!("<w:shd w:val=\"clear\" w:color=\"auto\" w:fill=\"{v}\"/>") } else { String::new() }));
        }
        if let Some(v) = o["size"].as_f64() { let h = (v * 2.0).round().clamp(2.0, 800.0); set.push(("sz", format!("<w:sz w:val=\"{h}\"/>"))); set.push(("szCs", format!("<w:szCs w:val=\"{h}\"/>"))); }
        if let Some(v) = o["font"].as_str() { let f = esc(v); set.push(("rFonts", format!("<w:rFonts w:ascii=\"{f}\" w:hAnsi=\"{f}\" w:cs=\"{f}\"/>"))); }
        if let Some(v) = o["va"].as_str() { set.push(("vertAlign", if v.is_empty() { String::new() } else { format!("<w:vertAlign w:val=\"{}\"/>", esc(v)) })); }
        if r["h"].is_string() { self.new.styles.push("Hyperlink".into()); set.push(("rStyle", "<w:rStyle w:val=\"Hyperlink\"/>".into())); }
        let pr = if set.is_empty() { raw } else { props("rPr", &raw, &set, Some(&["rStyle"])) };
        let mut text = String::new();
        for (i, line) in r["t"].as_str().unwrap_or("").split('\n').enumerate() {
            if i > 0 { text += "<w:br/>"; }
            for (j, t) in line.split('\t').enumerate() {
                if j > 0 { text += "<w:tab/>"; }
                if !t.is_empty() { text += &format!("<w:t xml:space=\"preserve\">{}</w:t>", esc(t)); }
            }
        }
        Ok(if text.is_empty() { String::new() } else { format!("<w:r>{pr}{text}</w:r>") })
    }

    fn picture(&mut self, p: &str, r: &Value) -> Result<String, String> {
        let ext = p.rsplit('.').next().unwrap_or("").to_ascii_lowercase();
        let kind = match ext.as_str() { "png" | "gif" | "bmp" | "tiff" => ext.clone(), "jpg" | "jpeg" => "jpeg".into(), "tif" => "tiff".into(), _ => return Err(format!("Word can't hold .{ext} pictures. Use PNG or JPEG.")) };
        self.new.count += 1;
        let n = self.new.count;
        let name = format!("mieru{n}.{ext}");
        self.new.types.push(format!("<Default Extension=\"{ext}\" ContentType=\"image/{kind}\"/>"));
        self.new.rels += &format!("<Relationship Id=\"mieruPic{n}\" Type=\"{REL}/image\" Target=\"media/{name}\"/>");
        self.new.files.push((format!("word/media/{name}"), p.into()));
        let (cx, cy) = ((r["w"].as_f64().unwrap_or(300.0).max(1.0) * 9525.0) as i64, (r["h"].as_f64().unwrap_or(200.0).max(1.0) * 9525.0) as i64);
        let alt = esc(r["alt"].as_str().unwrap_or(""));
        Ok(format!("<w:r><w:drawing><wp:inline xmlns:wp=\"http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing\" distT=\"0\" distB=\"0\" distL=\"0\" distR=\"0\"><wp:extent cx=\"{cx}\" cy=\"{cy}\"/><wp:docPr id=\"{id}\" name=\"Picture {n}\" descr=\"{alt}\"/>\
<a:graphic xmlns:a=\"http://schemas.openxmlformats.org/drawingml/2006/main\"><a:graphicData uri=\"http://schemas.openxmlformats.org/drawingml/2006/picture\"><pic:pic xmlns:pic=\"http://schemas.openxmlformats.org/drawingml/2006/picture\">\
<pic:nvPicPr><pic:cNvPr id=\"{id}\" name=\"{name}\"/><pic:cNvPicPr/></pic:nvPicPr><pic:blipFill><a:blip r:embed=\"mieruPic{n}\" xmlns:r=\"{REL}\"/><a:stretch><a:fillRect/></a:stretch></pic:blipFill>\
<pic:spPr><a:xfrm><a:off x=\"0\" y=\"0\"/><a:ext cx=\"{cx}\" cy=\"{cy}\"/></a:xfrm><a:prstGeom prst=\"rect\"><a:avLst/></a:prstGeom></pic:spPr></pic:pic></a:graphicData></a:graphic></wp:inline></w:drawing></w:r>", id = 90_000 + n))
    }

    fn table(&mut self, b: &Value, like: &Piece) -> Result<String, String> {
        let none = vec![];
        let rows = b["rows"].as_array().unwrap_or(&none);
        let mut pr = like.props.clone();
        // A new table, or one whose columns were added to or taken from: its grid is made anew.
        if let Some(g) = b["grid"].as_array() {
            let grid = format!("<w:tblGrid>{}</w:tblGrid>", g.iter().map(|w| format!("<w:gridCol w:w=\"{}\"/>", (w.as_f64().unwrap_or(72.0) * 20.0) as i64)).collect::<String>());
            let own = pr.find("<w:tblGrid").map(|i| pr[..i].to_string()).unwrap_or(pr);
            let line = |s: &str| format!("<w:{s} w:val=\"single\" w:sz=\"4\" w:space=\"0\" w:color=\"A6A6A6\"/>");
            pr = if own.is_empty() { format!("<w:tblPr><w:tblW w:w=\"5000\" w:type=\"pct\"/><w:tblBorders>{}</w:tblBorders><w:tblCellMar><w:left w:w=\"108\" w:type=\"dxa\"/><w:right w:w=\"108\" w:type=\"dxa\"/></w:tblCellMar></w:tblPr>",
                ["top", "left", "bottom", "right", "insideH", "insideV"].map(line).concat()) } else { own } + &grid;
        }
        let mut out = format!("<w:tbl>{pr}");
        for r in rows {
            let old = self.old(r, "id")?;
            if r["same"] == json!(true) { let s = old.ok_or("A row without its place.")?.span; out += &self.w.xml[s.0..s.1]; continue; }
            let like = match old { Some(p) => p.props, None => self.old(r, "like")?.map(|p| p.props).unwrap_or_default() };
            out += &format!("<w:tr>{like}");
            for c in r["cells"].as_array().unwrap_or(&none) {
                let old = self.old(c, "id")?;
                if c["same"] == json!(true) { let s = old.ok_or("A cell without its place.")?.span; out += &self.w.xml[s.0..s.1]; continue; }
                let like = match old { Some(p) => p.props, None => self.old(c, "like")?.map(|p| p.props).unwrap_or_default() };
                let inner = self.blocks(c["blocks"].as_array().unwrap_or(&none))?;
                // A cell has to end with a paragraph.
                out += &format!("<w:tc>{like}{inner}{}</w:tc>", if inner.ends_with("</w:p>") { "" } else { "<w:p/>" });
            }
            out += "</w:tr>";
        }
        Ok(out + "</w:tbl>")
    }
}

/// A drawing at another size (pixels): the frame's extent and the picture's own.
fn resized(raw: &str, w: f64, h: f64) -> String {
    let mut out = String::new();
    for (i, part) in raw.split('<').enumerate() {
        if i > 0 { out.push('<'); }
        let size = ["wp:extent ", "a:ext "].iter().find(|t| part.starts_with(**t)).filter(|_| part.contains("cx=\"") && part.contains("cy=\""));
        match (size, part.find('>')) {
            (Some(t), Some(end)) => out += &format!("{t}cx=\"{}\" cy=\"{}\"{}{}", (w.max(1.0) * 9525.0) as i64, (h.max(1.0) * 9525.0) as i64, if part[..end].ends_with('/') { "/" } else { "" }, &part[end..]),
            _ => out += part,
        }
    }
    out
}

/// Writes `base` with its text as the page has it (JSON on stdin: {blocks}) to `out`.
pub fn write(base: &Path, input: &str, out: &Path) -> Result<String, String> {
    let input: Value = serde_json::from_str(input).map_err(|e| e.to_string())?;
    let mut z = zip::ZipArchive::new(File::open(base).map_err(|e| e.to_string())?).map_err(|e| e.to_string())?;
    let xml = text_part(&mut z, "word/document.xml")?;
    let root = parse(&xml);
    let body = body_of(&root)?;
    let a = around(&mut z);
    let mut w = Walk::new(&xml, &a.fonts, &a.styles, &a.normal);
    w.rels = rels(&mut z, "word/document.xml");
    w.blocks(&mut z, body);
    let numbers = text_part(&mut z, "word/numbering.xml").ok();
    let next = |tag: &str, attr: &str| numbers.as_deref().map(|n| { let mut l = vec![]; let t = parse(n); t.all(tag, &mut l); l.iter().map(|x| x.num(attr) as usize).max().unwrap_or(0) + 1 }).unwrap_or(1);
    let (next_num, next_abs) = (next("num", "w:numId"), next("abstractNum", "w:abstractNumId"));
    let mut wr = Writer { w, new: New::default(), next_num };
    let text = wr.blocks(input["blocks"].as_array().ok_or("There is no text to save.")?)?;
    let new = wr.new;

    let end = xml.rfind("</w:body>").ok_or("This document can't be written to.")?;
    let tail = body.kids.iter().rev().find(|k| k.name == "sectPr").map(|k| k.span.0).unwrap_or(end);
    let head = body.kids.first().map(|k| k.span.0).unwrap_or(end);
    let mut change: HashMap<String, String> = HashMap::from([("word/document.xml".to_string(), format!("{}{text}{}", &xml[..head], &xml[tail..]))]);
    let decl = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n";
    let mut links = new.rels;
    let mut types = new.types;

    if !new.lists.is_empty() {
        let (mut abs, mut nums) = (String::new(), String::new());
        for (i, k) in new.lists.iter().enumerate() {
            let dots = k.contains("bullet");
            let levels: String = (0..9).map(|l| {
                let (fmt, text) = if dots { ("bullet", ["•", "◦", "▪"][l % 3].to_string()) } else { (["decimal", "lowerLetter", "lowerRoman"][l % 3], format!("%{}.", l + 1)) };
                format!("<w:lvl w:ilvl=\"{l}\"><w:start w:val=\"1\"/><w:numFmt w:val=\"{fmt}\"/><w:lvlText w:val=\"{text}\"/><w:lvlJc w:val=\"left\"/><w:pPr><w:ind w:left=\"{}\" w:hanging=\"360\"/></w:pPr></w:lvl>", 720 * (l + 1))
            }).collect();
            abs += &format!("<w:abstractNum w:abstractNumId=\"{}\"><w:multiLevelType w:val=\"hybridMultilevel\"/>{levels}</w:abstractNum>", next_abs + i);
            nums += &format!("<w:num w:numId=\"{}\"><w:abstractNumId w:val=\"{}\"/></w:num>", next_num + i, next_abs + i);
        }
        let s = match &numbers {
            // Every abstractNum stands before the first num.
            Some(n) => {
                let end = n.rfind("</w:numbering>").ok_or("This document's lists can't be written to.")?;
                let first = n.find("<w:num ").unwrap_or(end);
                // What may follow the nums (numIdMacAtCleanup) stays last.
                let last = n.rfind("</w:num>").map(|i| i + 8).unwrap_or(first);
                format!("{}{abs}{}{nums}{}", &n[..first], &n[first..last], &n[last..])
            }
            None => {
                links += &format!("<Relationship Id=\"mieruNumbering\" Type=\"{REL}/numbering\" Target=\"numbering.xml\"/>");
                types.push("<Override PartName=\"/word/numbering.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.wordprocessingml.numbering+xml\"/>".into());
                format!("{decl}<w:numbering xmlns:w=\"{W}\">{abs}{nums}</w:numbering>")
            }
        };
        change.insert("word/numbering.xml".into(), s);
    }
    let mut add = String::new();
    for (id, name, _, p, r) in BUILTIN {
        if !new.styles.iter().any(|s| s == id) || a.styles.contains_key(id) { continue; }
        let link = id == "Hyperlink";
        add += &format!("<w:style w:type=\"{}\" w:styleId=\"{id}\"><w:name w:val=\"{name}\"/>{}<w:qFormat/>{}<w:rPr>{r}</w:rPr></w:style>", if link { "character" } else { "paragraph" },
            if link || !a.styles.contains_key(&a.normal) { String::new() } else { format!("<w:basedOn w:val=\"{}\"/><w:next w:val=\"{}\"/>", esc(&a.normal), esc(&a.normal)) }, if link { String::new() } else { format!("<w:pPr>{p}</w:pPr>") });
    }
    if !add.is_empty() {
        let s = match text_part(&mut z, "word/styles.xml") {
            Ok(s) => s.replacen("</w:styles>", &(add + "</w:styles>"), 1),
            Err(_) => {
                links += &format!("<Relationship Id=\"mieruStyles\" Type=\"{REL}/styles\" Target=\"styles.xml\"/>");
                types.push("<Override PartName=\"/word/styles.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml\"/>".into());
                format!("{decl}<w:styles xmlns:w=\"{W}\">{add}</w:styles>")
            }
        };
        change.insert("word/styles.xml".into(), s);
    }
    let rel_file = "word/_rels/document.xml.rels";
    if !links.is_empty() {
        let s = text_part(&mut z, rel_file).unwrap_or(format!("{decl}<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\"></Relationships>"));
        // One without any is a single closed tag.
        let s = if s.contains("</Relationships>") { s } else { s.trim_end().trim_end_matches("/>").to_string() + "></Relationships>" };
        change.insert(rel_file.into(), s.replacen("</Relationships>", &(links + "</Relationships>"), 1));
    }
    if !types.is_empty() {
        let s = text_part(&mut z, "[Content_Types].xml")?;
        types.sort();
        types.dedup();
        let low = s.to_lowercase();
        let add: String = types.into_iter().filter(|t| !(t.starts_with("<Default") && low.contains(&t.split(" Content").next().unwrap_or("").to_lowercase()))).collect();
        change.insert("[Content_Types].xml".into(), s.replacen("</Types>", &(add + "</Types>"), 1));
    }

    repack(&mut z, change, &new.files, &Default::default(), out)?;
    Ok("{}".into())
}

/// The archive again as `out`: some parts changed or added, some files put in, some left out, the rest copied as it is.
pub(crate) fn repack(z: &mut Zip, mut change: HashMap<String, String>, files: &[(String, String)], gone: &std::collections::HashSet<String>, out: &Path) -> Result<(), String> {
    let tmp = out.with_extension("mieru-part");
    let result = (|| -> Result<(), String> {
        let mut o = zip::ZipWriter::new(File::create(&tmp).map_err(|e| format!("Couldn't save: {e}"))?);
        let opt = zip::write::SimpleFileOptions::default().compression_method(zip::CompressionMethod::Deflated);
        for i in 0..z.len() {
            let f = z.by_index_raw(i).map_err(|e| e.to_string())?;
            let made = change.remove(f.name());
            if gone.contains(f.name()) { continue; }
            match made {
                Some(s) => { let n = f.name().to_string(); o.start_file(n, opt).map_err(|e| e.to_string())?; o.write_all(s.as_bytes()).map_err(|e| e.to_string())?; }
                None if files.iter().any(|n| n.0 == f.name()) => {}
                None => o.raw_copy_file(f).map_err(|e| e.to_string())?,
            }
        }
        for (n, s) in change.drain() { o.start_file(n, opt).map_err(|e| e.to_string())?; o.write_all(s.as_bytes()).map_err(|e| e.to_string())?; }
        for (n, p) in files {
            o.start_file(n.as_str(), opt).map_err(|e| e.to_string())?;
            o.write_all(&std::fs::read(p).map_err(|e| format!("The picture {p} could not be read: {e}"))?).map_err(|e| e.to_string())?;
        }
        o.finish().map_err(|e| e.to_string())?;
        std::fs::rename(&tmp, out).map_err(|e| format!("Couldn't save: {e}"))
    })();
    if result.is_err() { let _ = std::fs::remove_file(&tmp); }
    result
}

#[cfg(test)]
mod tests {
    use super::*;

    const DOC: &str = r#"<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main" xmlns:r="x"><w:body><w:p w:rsidR="1"><w:pPr><w:jc w:val="center"/></w:pPr><w:r><w:rPr><w:b/></w:rPr><w:t>Hello</w:t></w:r><w:r><w:t xml:space="preserve"> world</w:t></w:r></w:p><w:p><w:r><w:fldChar w:fldCharType="begin"/></w:r><w:r><w:instrText> DATE </w:instrText></w:r><w:r><w:fldChar w:fldCharType="separate"/></w:r><w:r><w:t>today</w:t></w:r><w:r><w:fldChar w:fldCharType="end"/></w:r><w:ins w:id="4"><w:r><w:t>new</w:t></w:r></w:ins></w:p><w:tbl><w:tblPr/><w:tblGrid><w:gridCol w:w="100"/></w:tblGrid><w:tr><w:tc><w:p><w:r><w:t>cell &amp; more</w:t></w:r></w:p></w:tc></w:tr></w:tbl><w:sectPr><w:pgSz w:w="11906" w:h="16838"/></w:sectPr></w:body></w:document>"#;

    fn file(name: &str) -> std::path::PathBuf {
        let p = std::env::temp_dir().join(format!("mieru-{}-{name}.docx", std::process::id()));
        let mut z = zip::ZipWriter::new(File::create(&p).unwrap());
        for (n, s) in [("[Content_Types].xml", "<Types></Types>"), ("word/document.xml", DOC)] {
            z.start_file(n, zip::write::SimpleFileOptions::default()).unwrap();
            z.write_all(s.as_bytes()).unwrap();
        }
        z.finish().unwrap();
        p
    }
    fn body(p: &Path) -> String {
        text_part(&mut zip::ZipArchive::new(File::open(p).unwrap()).unwrap(), "word/document.xml").unwrap()
    }

    #[test]
    fn unchanged_blocks_come_back_as_they_were() {
        let (p, o) = (file("a"), file("b"));
        let v: Value = serde_json::from_str(&read(&p, None).unwrap()).unwrap();
        assert_eq!(v["blocks"].as_array().unwrap().len(), 3);
        assert_eq!(v["blocks"][0]["runs"][0]["t"], "Hello");
        assert_eq!(v["blocks"][1]["runs"][0]["text"], "today");
        let same: Vec<Value> = v["blocks"].as_array().unwrap().iter().map(|b| json!({"id": b["id"], "same": true})).collect();
        write(&p, &json!({"blocks": same}).to_string(), &o).unwrap();
        assert_eq!(body(&o), DOC);
        // Every run rebuilt: the field and the tracked change are still there, word for word.
        let runs: Vec<Value> = v["blocks"][1]["runs"].as_array().unwrap().iter().map(|r| json!({"x": r["x"]})).collect();
        write(&p, &json!({"blocks": [{"t": "p", "id": 0, "set": {"al": "right", "num": ["new-bullet", 0]}, "runs": [{"r": 0, "o": {"i": true, "b": false}, "t": "A < B\tC"}, {"r": 1, "h": "https://example.com/?a=1&b=2", "t": "link"}]},
            {"t": "p", "id": 1, "runs": runs}]}).to_string(), &o).unwrap();
        let b = body(&o);
        assert!(b.contains(r#"<w:jc w:val="right"/>"#) && !b.contains("center") && b.contains("A &lt; B</w:t><w:tab/>"), "{b}");
        assert!(b.contains(r#"<w:b w:val="0"/>"#) && b.contains("<w:i/>") && b.contains(" DATE ") && b.contains(r#"<w:ins w:id="4">"#), "{b}");
        assert!(b.find("<w:numPr>").unwrap() < b.find("<w:jc").unwrap() && b.contains("16838") && !b.contains("<w:tbl>"));
        parse(&b);
        assert_eq!(resized(r#"<wp:extent cx="1" cy="2"/><a:ext cx="1" cy="2"/><a:ext uri="x"/>"#, 2.0, 1.0), r#"<wp:extent cx="19050" cy="9525"/><a:ext cx="19050" cy="9525"/><a:ext uri="x"/>"#);
        for f in [p, o] { let _ = std::fs::remove_file(f); }
    }
}
