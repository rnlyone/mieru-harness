//! PowerPoint and Mieru decks (*.deck.json): `import` reads a .pptx into deck JSON so it can
//! be shown and edited in Mieru Slides; `export` writes a deck as a .pptx whose text, tables,
//! shapes, pictures and notes stay editable. Charts reach `export` already drawn as pictures.

use std::collections::HashMap;
use std::fs::File;
use std::io::{Read, Write};
use std::path::Path;

use quick_xml::events::Event;
use serde_json::{json, Map, Value};

pub(crate) type Zip = zip::ZipArchive<File>;

// -- a small XML tree ------------------------------------------------------------------------

#[derive(Default, Debug)]
pub(crate) struct Node {
    pub name: String, // without its prefix: "sp", "off", "t"
    pub attrs: Vec<(String, String)>,
    pub kids: Vec<Node>,
    pub text: String,
    /// Where it stands in the source, for copying it as it is.
    pub span: (usize, usize),
}

impl Node {
    pub fn get(&self, name: &str) -> Option<&Node> {
        self.kids.iter().find(|k| k.name == name)
    }
    /// A child by path: "spPr/xfrm/off".
    pub fn at(&self, path: &str) -> Option<&Node> {
        path.split('/').try_fold(self, |n, p| n.get(p))
    }
    pub fn attr(&self, name: &str) -> Option<&str> {
        self.attrs.iter().find(|a| a.0 == name).map(|a| a.1.as_str())
    }
    pub fn num(&self, name: &str) -> f64 {
        self.attr(name).and_then(|v| v.parse().ok()).unwrap_or(0.0)
    }
    pub fn find(&self, name: &str) -> Option<&Node> {
        self.kids.iter().find_map(|k| if k.name == name { Some(k) } else { k.find(name) })
    }
    pub fn all<'a>(&'a self, name: &str, out: &mut Vec<&'a Node>) {
        for k in &self.kids {
            if k.name == name {
                out.push(k);
            } else {
                k.all(name, out);
            }
        }
    }
}

pub(crate) fn parse(xml: &str) -> Node {
    fn node(e: &quick_xml::events::BytesStart) -> Node {
        Node {
            name: String::from_utf8_lossy(e.local_name().as_ref()).into(),
            attrs: e
                .attributes()
                .flatten()
                .map(|a| (String::from_utf8_lossy(a.key.as_ref()).into(), { let v = String::from_utf8_lossy(&a.value).to_string(); quick_xml::escape::unescape(&v).map(|s| s.to_string()).unwrap_or(v) }))
                .collect(),
            ..Default::default()
        }
    }
    let mut r = quick_xml::Reader::from_str(xml);
    let mut stack = vec![Node::default()];
    loop {
        let from = r.buffer_position();
        let event = r.read_event();
        let to = r.buffer_position();
        match event {
            // A file nested this deep is not a document; stop rather than run out of stack.
            Ok(Event::Start(e)) if stack.len() < 200 => stack.push(Node { span: (from, to), ..node(&e) }),
            Ok(Event::Empty(e)) => stack.last_mut().unwrap().kids.push(Node { span: (from, to), ..node(&e) }),
            Ok(Event::Text(t)) => stack.last_mut().unwrap().text.push_str(&t.unescape().unwrap_or_default()),
            Ok(Event::End(_)) if stack.len() > 1 => {
                let mut n = stack.pop().unwrap();
                n.span.1 = to;
                stack.last_mut().unwrap().kids.push(n);
            }
            Ok(Event::Eof) | Err(_) | Ok(Event::Start(_)) => break,
            _ => {}
        }
    }
    while stack.len() > 1 {
        let n = stack.pop().unwrap();
        stack.last_mut().unwrap().kids.push(n);
    }
    stack.pop().unwrap()
}

pub(crate) fn read(z: &mut Zip, name: &str) -> Option<Node> {
    let mut s = String::new();
    z.by_name(name).ok()?.take(64 << 20).read_to_string(&mut s).ok()?;
    Some(parse(&s))
}

/// "ppt/slides" + "../media/a.png" → "ppt/media/a.png"
fn join(dir: &str, target: &str) -> String {
    if let Some(t) = target.strip_prefix('/') {
        return t.into();
    }
    let mut parts: Vec<&str> = dir.split('/').collect();
    for p in target.split('/') {
        if p == ".." { parts.pop(); } else if p != "." { parts.push(p); }
    }
    parts.join("/")
}

/// A part's relationships: id → (type's last word, full path).
pub(crate) fn rels(z: &mut Zip, part: &str) -> HashMap<String, (String, String)> {
    let (dir, file) = part.rsplit_once('/').unwrap_or(("", part));
    let Some(n) = read(z, &format!("{dir}/_rels/{file}.rels")) else { return HashMap::new() };
    let mut l = vec![];
    n.all("Relationship", &mut l);
    l.iter()
        .filter(|r| r.attr("TargetMode") != Some("External"))
        .map(|r| {
            let kind = r.attr("Type").unwrap_or("").rsplit('/').next().unwrap_or("").to_string();
            (r.attr("Id").unwrap_or("").to_string(), (kind, join(dir, r.attr("Target").unwrap_or(""))))
        })
        .collect()
}

pub(crate) fn of_kind(r: &HashMap<String, (String, String)>, kind: &str) -> Option<String> {
    r.values().find(|v| v.0 == kind).map(|v| v.1.clone())
}

// -- import ----------------------------------------------------------------------------------

struct Look {
    scheme: HashMap<String, String>,
    map: HashMap<String, String>,
    k: f64, // px per EMU
}

impl Look {
    /// A colour element's parent (solidFill, fillRef…) as #RRGGBB.
    fn color(&self, n: &Node) -> Option<String> {
        let c = n.kids.iter().find(|k| k.name.ends_with("Clr"))?;
        let v = c.attr("val").unwrap_or("");
        let hex = match c.name.as_str() {
            "srgbClr" => v.to_string(),
            "sysClr" => c.attr("lastClr").unwrap_or("000000").to_string(),
            "schemeClr" => self.scheme.get(self.map.get(v).map(String::as_str).unwrap_or(v))?.clone(),
            _ => return None,
        };
        let n = u32::from_str_radix(&hex, 16).ok()?;
        let pct = |k: &str| c.get(k).map(|m| m.num("val") / 100_000.0);
        let (m, o) = (pct("lumMod").unwrap_or(1.0), pct("lumOff").unwrap_or(0.0));
        let ch = |s: u32| ((((n >> s) & 255) as f64 * m + 255.0 * o).clamp(0.0, 255.0)) as u32;
        Some(format!("#{:02X}{:02X}{:02X}", ch(16), ch(8), ch(0)))
    }
    /// The fill of a shape's properties; Some("") for "no fill".
    fn fill(&self, pr: &Node) -> Option<String> {
        if pr.get("noFill").is_some() {
            return Some(String::new());
        }
        if let Some(f) = pr.get("solidFill") {
            return self.color(f);
        }
        pr.at("gradFill/gsLst").and_then(|g| g.kids.first()).and_then(|g| self.color(g))
    }
}

/// The matching placeholder of a layout or master.
fn placeholder<'a>(tree: &'a Node, ph: &Node) -> Option<&'a Node> {
    let kind = |p: &Node| match p.attr("type").unwrap_or("body") { "ctrTitle" => "title".to_string(), "subTitle" | "obj" => "body".into(), t => t.to_string() };
    let mut sps = vec![];
    tree.all("sp", &mut sps);
    let ph_of = |s: &'a Node| s.at("nvSpPr/nvPr/ph");
    let idx = ph.attr("idx");
    sps.iter()
        .find(|s| ph_of(s).is_some_and(|p| idx.is_some() && p.attr("idx") == idx))
        .or_else(|| sps.iter().find(|s| ph_of(s).is_some_and(|p| kind(p) == kind(ph))))
        .copied()
}

type Frame = (f64, f64, f64, f64);

fn frame(x: &Node, k: f64) -> Option<Frame> {
    let (o, e) = (x.get("off")?, x.get("ext")?);
    Some((o.num("x") * k, o.num("y") * k, e.num("cx") * k, e.num("cy") * k))
}

struct Slide<'a> {
    look: &'a Look,
    layout: &'a Node,
    master: &'a Node,
    rels: HashMap<String, (String, String)>,
    media: &'a Path,
    out: Vec<Value>,
}

impl Slide<'_> {
    fn push(&mut self, f: Frame, mut e: Map<String, Value>) {
        for (k, v) in [("x", f.0), ("y", f.1), ("w", f.2.max(1.0)), ("h", f.3.max(1.0))] {
            e.insert(k.into(), json!(v.round()));
        }
        e.insert("id".into(), json!(format!("e{}", self.out.len() + 1)));
        self.out.push(Value::Object(e));
    }

    /// Text and its style; `None` without any text.
    fn words(&self, sp: &Node, body: &Node, ph: Option<&Node>) -> Option<(String, Map<String, Value>)> {
        let parents: Vec<&Node> = ph.map(|p| [self.layout, self.master].iter().filter_map(|t| placeholder(t, p)).collect()).unwrap_or_default();
        let kind = ph.map(|p| p.attr("type").unwrap_or("body")).unwrap_or("");
        let title = kind == "title" || kind == "ctrTitle";
        let listed = ph.is_some() && matches!(kind, "body" | "obj");
        let base = self.master.find("txStyles").and_then(|t| t.get(if title { "titleStyle" } else if ph.is_some() { "bodyStyle" } else { "otherStyle" }));
        let mut lines = vec![];
        let (mut first_run, mut first_p): (Option<&Node>, Option<&Node>) = (None, None);
        for p in body.kids.iter().filter(|k| k.name == "p") {
            let mut t = String::new();
            for r in &p.kids {
                match r.name.as_str() {
                    "r" | "fld" => {
                        let s = r.get("t").map(|t| t.text.as_str()).unwrap_or("");
                        if first_run.is_none() && !s.trim().is_empty() {
                            first_run = r.get("rPr");
                            first_p = p.get("pPr");
                        }
                        t.push_str(s);
                    }
                    "br" => t.push('\n'),
                    _ => {}
                }
            }
            let pr = p.get("pPr");
            let lvl = pr.map(|q| q.num("lvl") as usize).unwrap_or(0).min(8);
            let own = pr.is_some_and(|q| q.get("buChar").is_some() || q.get("buAutoNum").is_some());
            let none = pr.is_some_and(|q| q.get("buNone").is_some());
            let inherited = listed && base.and_then(|b| b.get("lvl1pPr")).map_or(true, |l| l.get("buNone").is_none())
                && !parents.iter().any(|n| n.at("txBody/lstStyle/lvl1pPr/buNone").is_some());
            lines.push(if !t.trim().is_empty() && (own || inherited && !none) { format!("{}- {}", "  ".repeat(lvl), t) } else { t });
        }
        let text = lines.join("\n").trim_end().to_string();
        if text.trim().is_empty() {
            return None;
        }
        // The first run speaks for the box; then its own list style, the layout's, the master's.
        let levels: Vec<&Node> = std::iter::once(body.at("lstStyle/lvl1pPr"))
            .chain(parents.iter().map(|n| n.at("txBody/lstStyle/lvl1pPr")))
            .chain(std::iter::once(base.and_then(|b| b.get("lvl1pPr"))))
            .flatten()
            .collect();
        let runs = || first_run.into_iter().chain(levels.iter().filter_map(|l| l.get("defRPr")));
        let get = |a: &str| runs().find_map(|r| r.attr(a));
        let shrink = body.at("bodyPr/normAutofit").and_then(|n| n.attr("fontScale")).and_then(|v| v.parse::<f64>().ok()).map_or(1.0, |v| v / 100_000.0);
        let pt = get("sz").and_then(|v| v.parse::<f64>().ok()).map_or(18.0, |v| v / 100.0) * shrink;
        let mut st = Map::new();
        st.insert("size".into(), json!((pt * 12700.0 * self.look.k * 10.0).round() / 10.0));
        if get("b") == Some("1") { st.insert("weight".into(), json!("bold")); }
        if get("i") == Some("1") { st.insert("italic".into(), json!(true)); }
        if first_run.and_then(|r| r.attr("u")).is_some_and(|u| u != "none") { st.insert("underline".into(), json!(true)); }
        let color = runs().find_map(|r| r.get("solidFill").and_then(|f| self.look.color(f))).or_else(|| sp.at("style/fontRef").and_then(|f| self.look.color(f)));
        st.insert("color".into(), json!(color.unwrap_or_else(|| "ink".into())));
        let algn = first_p.and_then(|p| p.attr("algn")).or_else(|| levels.iter().find_map(|l| l.attr("algn")));
        st.insert("align".into(), json!(match algn { Some("ctr") => "center", Some("r") => "right", Some("just") => "justify", _ => "left" }));
        let anchor = body.get("bodyPr").and_then(|b| b.attr("anchor")).or_else(|| parents.iter().find_map(|n| n.at("txBody/bodyPr").and_then(|b| b.attr("anchor"))));
        st.insert("valign".into(), json!(match anchor { Some("ctr") => "middle", Some("b") => "bottom", _ => "top" }));
        if let Some(f) = first_run.and_then(|r| r.get("latin")).and_then(|l| l.attr("typeface")).filter(|f| !f.starts_with('+')) {
            st.insert("font".into(), json!(f));
        }
        Some((text, st))
    }

    fn shape(&mut self, z: &mut Zip, n: &Node, to: &dyn Fn(Frame) -> Frame) {
        let k = self.look.k;
        match n.name.as_str() {
            "sp" | "cxnSp" => {
                let ph = n.at("nvSpPr/nvPr/ph");
                if ph.is_some_and(|p| matches!(p.attr("type"), Some("dt" | "ftr" | "sldNum"))) {
                    return;
                }
                let empty = Node::default();
                let pr = n.get("spPr").unwrap_or(&empty);
                let own = pr.get("xfrm").and_then(|x| frame(x, k));
                let Some(f) = own.or_else(|| ph.and_then(|p| [self.layout, self.master].iter().find_map(|t| placeholder(t, p)?.at("spPr/xfrm").and_then(|x| frame(x, k))))) else { return };
                let f = to(f);
                let geom = pr.get("prstGeom").and_then(|g| g.attr("prst")).unwrap_or("rect");
                let line = n.name == "cxnSp" || geom == "line" || geom.contains("Connector");
                let style = |r: &str| n.get("style").and_then(|s| s.get(r)).filter(|r| r.num("idx") > 0.0).and_then(|r| self.look.color(r));
                let fill = self.look.fill(pr).or_else(|| style("fillRef")).filter(|c| !c.is_empty());
                let ln = pr.get("ln");
                let stroke = ln.and_then(|l| self.look.fill(l)).or_else(|| style("lnRef")).filter(|c| !c.is_empty());
                let words = n.get("txBody").and_then(|b| self.words(n, b, ph));
                let mut e = Map::new();
                if line || fill.is_some() || stroke.is_some() {
                    let kind = match geom {
                        _ if line => if ln.is_some_and(|l| l.get("tailEnd").is_some_and(|t| t.attr("type") != Some("none"))) { "arrow" } else { "line" },
                        "ellipse" => "oval",
                        "roundRect" => "roundedRect",
                        "diamond" | "flowChartDecision" => "diamond",
                        "triangle" => "triangle",
                        _ => "rect",
                    };
                    e.insert("type".into(), json!("shape"));
                    e.insert("shape".into(), json!(kind));
                    e.insert("fill".into(), json!(fill.unwrap_or_else(|| "transparent".into())));
                    if let Some(s) = stroke {
                        e.insert("stroke".into(), json!(s));
                        e.insert("strokeWidth".into(), json!((ln.map_or(9525.0, |l| l.num("w").max(9525.0)) * k).round().max(1.0)));
                    }
                    if kind == "roundedRect" { e.insert("radius".into(), json!((f.2.min(f.3) * 0.1667).round())); }
                    if pr.get("xfrm").is_some_and(|x| x.attr("flipV") == Some("1") || x.attr("flipH") == Some("1")) { e.insert("flip".into(), json!(true)); }
                } else if words.is_some() {
                    e.insert("type".into(), json!("text"));
                } else {
                    return;
                }
                if let Some((t, s)) = words {
                    e.insert("text".into(), json!(t));
                    e.insert("style".into(), Value::Object(s));
                }
                if let Some(p) = ph {
                    e.insert("role".into(), json!(match p.attr("type") { Some("title" | "ctrTitle") => "title", Some("subTitle") => "subtitle", _ => "body" }));
                }
                self.push(f, e);
            }
            "pic" => {
                let Some(f) = n.at("spPr/xfrm").and_then(|x| frame(x, k)) else { return };
                let Some(part) = n.at("blipFill/blip").and_then(|b| b.attr("r:embed")).and_then(|id| self.rels.get(id)).map(|r| r.1.clone()) else { return };
                let name = part.rsplit('/').next().unwrap_or("picture").to_string();
                let path = self.media.join(&name);
                if !path.exists() {
                    let mut data = vec![];
                    if z.by_name(&part).ok().and_then(|p| p.take(256 << 20).read_to_end(&mut data).ok()).is_none() || std::fs::create_dir_all(self.media).is_err() || std::fs::write(&path, data).is_err() {
                        return;
                    }
                }
                let alt = n.at("nvPicPr/cNvPr").and_then(|c| c.attr("descr")).unwrap_or("");
                let e = json!({"type": "image", "src": path.to_string_lossy(), "alt": alt, "fit": "cover"});
                self.push(to(f), e.as_object().unwrap().clone());
            }
            "graphicFrame" => {
                let Some(f) = n.get("xfrm").and_then(|x| frame(x, k)) else { return };
                if let Some(t) = n.find("tbl") {
                    let cell = |c: &Node| { let mut ps = vec![]; c.all("p", &mut ps); ps.iter().map(|p| { let mut ts = vec![]; p.all("t", &mut ts); ts.iter().map(|t| t.text.as_str()).collect::<String>() }).collect::<Vec<_>>().join("\n") };
                    let rows: Vec<Vec<String>> = t.kids.iter().filter(|r| r.name == "tr").map(|r| r.kids.iter().filter(|c| c.name == "tc").map(cell).collect()).collect();
                    let sz = t.find("rPr").map(|r| r.num("sz")).filter(|s| *s > 0.0).unwrap_or(1800.0) / 100.0 * 12700.0 * k;
                    self.push(to(f), json!({"type": "table", "rows": rows, "style": {"size": sz.round()}}).as_object().unwrap().clone());
                } else if let Some(part) = n.find("chart").and_then(|c| c.attr("r:id")).and_then(|id| self.rels.get(id)).map(|r| r.1.clone()) {
                    if let Some(c) = read(z, &part).and_then(|c| chart(&c)) {
                        self.push(to(f), c);
                    }
                }
            }
            "grpSp" => {
                // Children are placed in the group's own coordinates.
                let map = n.at("grpSpPr/xfrm").and_then(|x| Some((frame(x, k)?, x.get("chOff")?, x.get("chExt")?))).map(|(g, o, e)| {
                    let (sx, sy) = (g.2 / (e.num("cx") * k).max(1e-6), g.3 / (e.num("cy") * k).max(1e-6));
                    let (ox, oy) = (o.num("x") * k, o.num("y") * k);
                    move |f: Frame| (g.0 + (f.0 - ox) * sx, g.1 + (f.1 - oy) * sy, f.2 * sx, f.3 * sy)
                });
                for c in &n.kids {
                    self.shape(z, c, &|f| to(map.as_ref().map_or(f, |m| m(f))));
                }
            }
            _ => {}
        }
    }
}

fn chart(c: &Node) -> Option<Map<String, Value>> {
    let kind = if c.find("pieChart").or(c.find("doughnutChart")).is_some() { "pie" } else if c.find("lineChart").is_some() { "line" } else { "bar" };
    let mut sers = vec![];
    c.all("ser", &mut sers);
    let points = |n: Option<&Node>| -> Vec<String> { let mut v = vec![]; if let Some(n) = n { n.all("pt", &mut v); } v.iter().map(|p| p.get("v").map(|v| v.text.clone()).unwrap_or_default()).collect() };
    let cats = points(sers.first()?.get("cat"));
    let vals: Vec<Vec<String>> = sers.iter().map(|s| points(s.get("val"))).collect();
    let mut rows = vec![std::iter::once(json!("")).chain(sers.iter().map(|s| json!(points(s.get("tx")).first().cloned().unwrap_or_default()))).collect::<Vec<_>>()];
    for i in 0..vals.iter().map(Vec::len).max()? {
        rows.push(std::iter::once(json!(cats.get(i).cloned().unwrap_or_else(|| (i + 1).to_string()))).chain(vals.iter().map(|v| json!(v.get(i).and_then(|x| x.parse::<f64>().ok()).unwrap_or(0.0)))).collect());
    }
    json!({"type": "chart", "chart": kind, "rows": rows}).as_object().cloned()
}

pub fn import(path: &Path, media: &Path) -> Result<String, String> {
    let bad = |_| "This file is damaged, or isn't a PowerPoint presentation.".to_string();
    let mut z = Zip::new(File::open(path).map_err(|e| e.to_string())?).map_err(|e| bad(e.to_string()))?;
    let pres = read(&mut z, "ppt/presentation.xml").ok_or_else(|| bad(String::new()))?;
    let prels = rels(&mut z, "ppt/presentation.xml");
    let size = pres.find("sldSz").map(|s| (s.num("cx"), s.num("cy"))).filter(|s| s.0 > 0.0 && s.1 > 0.0).unwrap_or((12192000.0, 6858000.0));
    let k = 1600.0 / size.0;
    let mut ids = vec![];
    if let Some(l) = pres.find("sldIdLst") { l.all("sldId", &mut ids); }
    let (mut slides, mut theme) = (vec![], None);
    for (i, id) in ids.iter().enumerate() {
        let Some((_, part)) = id.attr("r:id").and_then(|r| prels.get(r)).cloned() else { continue };
        let Some(s) = read(&mut z, &part) else { continue };
        let r = rels(&mut z, &part);
        let lp = of_kind(&r, "slideLayout").unwrap_or_default();
        let layout = read(&mut z, &lp).unwrap_or_default();
        let mp = of_kind(&rels(&mut z, &lp), "slideMaster").unwrap_or_default();
        let master = read(&mut z, &mp).unwrap_or_default();
        let t = of_kind(&rels(&mut z, &mp), "theme").and_then(|p| read(&mut z, &p)).unwrap_or_default();
        let mut look = Look { scheme: HashMap::new(), map: HashMap::new(), k };
        for c in t.find("clrScheme").map(|c| c.kids.as_slice()).unwrap_or(&[]) {
            if let Some(h) = look.color(c) { look.scheme.insert(c.name.clone(), h[1..].into()); }
        }
        if let Some(m) = master.find("clrMap") { look.map = m.attrs.iter().cloned().collect(); }
        if theme.is_none() {
            let c = |n: &str, d: &str| look.scheme.get(look.map.get(n).map(String::as_str).unwrap_or(n)).map_or(d.to_string(), |h| format!("#{h}"));
            let f = |n: &str| t.find(n).and_then(|f| f.get("latin")).and_then(|l| l.attr("typeface")).filter(|f| !f.is_empty()).unwrap_or("System").to_string();
            theme = Some(json!({"fonts": {"head": f("majorFont"), "body": f("minorFont")}, "colors": {"bg": c("bg1", "#FFFFFF"), "ink": c("tx1", "#000000"), "accent": c("accent1", "#4F6BFF")}}));
        }
        let bg = [&s, &layout, &master].iter().find_map(|n| { let b = n.find("bg")?; b.get("bgPr").and_then(|p| look.fill(p)).or_else(|| b.get("bgRef").and_then(|p| look.color(p))) }).filter(|c| !c.is_empty());
        let notes = of_kind(&r, "notesSlide").and_then(|p| read(&mut z, &p)).and_then(|n| {
            let mut sps = vec![];
            n.all("sp", &mut sps);
            let b = sps.into_iter().find(|s| s.at("nvSpPr/nvPr/ph").is_some_and(|p| p.attr("type") == Some("body")))?;
            let mut ps = vec![];
            b.all("p", &mut ps);
            Some(ps.iter().map(|p| { let mut ts = vec![]; p.all("t", &mut ts); ts.iter().map(|t| t.text.as_str()).collect::<String>() }).collect::<Vec<_>>().join("\n"))
        });
        let mut sl = Slide { look: &look, layout: &layout, master: &master, rels: r, media, out: vec![] };
        // Pictures and shapes of the layout and master lie under the slide's own.
        for (tree, p) in [(&master, &mp), (&layout, &lp)] {
            let own = std::mem::replace(&mut sl.rels, rels(&mut z, p));
            if s.find("sld").map_or(true, |n| n.attr("showMasterSp") != Some("0")) {
                for n in tree.find("spTree").map(|t| t.kids.as_slice()).unwrap_or(&[]).iter().filter(|n| n.find("ph").is_none()) {
                    sl.shape(&mut z, n, &|f| f);
                }
            }
            sl.rels = own;
        }
        for n in s.find("spTree").map(|t| t.kids.as_slice()).unwrap_or(&[]) {
            sl.shape(&mut z, n, &|f| f);
        }
        slides.push(json!({"id": format!("s{}", i + 1), "layout": "blank", "skip": s.find("sld").is_some_and(|n| n.attr("show") == Some("0")), "bg": bg.unwrap_or_else(|| "bg".into()), "elements": sl.out, "notes": notes.unwrap_or_default()}));
    }
    if slides.is_empty() {
        return Err("This presentation has no slides.".into());
    }
    let title = path.file_stem().map(|s| s.to_string_lossy().to_string()).unwrap_or_default();
    Ok(json!({"schema": 1, "id": "deck_pptx", "title": title, "size": {"w": 1600, "h": (size.1 * k).round(), "unit": "px"}, "theme": theme, "slides": slides}).to_string())
}

// -- export ----------------------------------------------------------------------------------

const NS: &str = r#"xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main""#;
const REL: &str = "http://schemas.openxmlformats.org/officeDocument/2006/relationships";
const GROUP: &str = r#"<p:nvGrpSpPr><p:cNvPr id="1" name=""/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr><p:grpSpPr/>"#;
const CLRMAP: &str = r#"bg1="lt1" tx1="dk1" bg2="lt2" tx2="dk2" accent1="accent1" accent2="accent2" accent3="accent3" accent4="accent4" accent5="accent5" accent6="accent6" hlink="hlink" folHlink="folHlink""#;

pub(crate) fn esc(s: &str) -> String {
    let clean: String = s.chars().filter(|c| *c >= ' ' || *c == '\t').collect();
    quick_xml::escape::escape(&clean).to_string()
}

struct Theme {
    colors: HashMap<String, String>,
    fonts: HashMap<String, String>,
    k: f64, // EMU per px
}

impl Theme {
    fn hex(&self, c: &str) -> Option<String> {
        let c = self.colors.get(c).map(String::as_str).unwrap_or(c).trim_start_matches('#').to_uppercase();
        let c = if c.len() == 3 { c.chars().flat_map(|x| [x, x]).collect() } else { c };
        (c.len() == 6 && c.chars().all(|x| x.is_ascii_hexdigit())).then_some(c)
    }
    fn fill(&self, c: &str) -> String {
        self.hex(c).map_or("<a:noFill/>".into(), |h| format!("<a:solidFill><a:srgbClr val=\"{h}\"/></a:solidFill>"))
    }
    fn font(&self, f: &str) -> String {
        let f = self.fonts.get(f).map(String::as_str).unwrap_or(f);
        esc(if f == "System" { "Helvetica Neue" } else { f })
    }
    fn xfrm(&self, e: &Value, tag: &str, extra: &str) -> String {
        let v = |n: &str| (e[n].as_f64().unwrap_or(0.0) * self.k).round() as i64;
        format!("<{tag}{extra}><a:off x=\"{}\" y=\"{}\"/><a:ext cx=\"{}\" cy=\"{}\"/></{tag}>", v("x"), v("y"), v("w").max(0), v("h").max(0))
    }
    /// The paragraphs of a text, "- " lines as bullets.
    fn paras(&self, text: &str, st: &Value, role: &str, color: &str, align: &str) -> String {
        let size = (st["size"].as_f64().unwrap_or(32.0) * self.k / 127.0).round().clamp(100.0, 400000.0);
        let head = ["title", "section", "subtitle"].contains(&role);
        let font = self.font(st["font"].as_str().unwrap_or(if head { "head" } else { "body" }));
        let on = |k: &str| if st[k].as_bool() == Some(true) { "1" } else { "0" };
        let bold = if st["weight"] == "bold" || st["weight"].as_f64().is_some_and(|w| w >= 600.0) { "1" } else { "0" };
        let spc = (st["tracking"].as_f64().unwrap_or(0.0) * self.k / 127.0).round().clamp(-400000.0, 400000.0);
        let run = |bold: &str| format!("lang=\"en-US\" sz=\"{size}\" b=\"{bold}\" i=\"{}\" u=\"{}\" spc=\"{spc}\" dirty=\"0\"", on("italic"), if on("underline") == "1" { "sng" } else { "none" });
        let base = st["color"].as_str().unwrap_or(color);
        let look = |c: &str| format!("{}<a:latin typeface=\"{font}\"/><a:cs typeface=\"{font}\"/>", self.fill(c));
        let algn = match st["align"].as_str().unwrap_or(align) { "center" => "ctr", "right" => "r", "justify" => "just", _ => "l" };
        text.split('\n')
            .map(|l| {
                let body = l.trim_start();
                let (ppr, t) = match body.strip_prefix("- ").or_else(|| body.strip_prefix("• ")) {
                    Some(t) => {
                        let lvl = ((l.len() - body.len()) / 2).min(8);
                        let ind = (size * 127.0 * 1.1) as i64;
                        (format!("<a:pPr marL=\"{}\" lvl=\"{lvl}\" indent=\"-{ind}\" algn=\"{algn}\"><a:buFont typeface=\"Arial\"/><a:buChar char=\"•\"/></a:pPr>", ind * (lvl as i64 + 1)), t)
                    }
                    None => (format!("<a:pPr marL=\"0\" indent=\"0\" algn=\"{algn}\"><a:buNone/></a:pPr>"), l),
                };
                if t.is_empty() { return format!("<a:p>{ppr}<a:endParaRPr {}>{}</a:endParaRPr></a:p>", run(bold), look(base)); }
                let mut parts = Vec::new();
                spans(t, false, None, &|c| c.starts_with('#') || self.colors.contains_key(c), &mut parts);
                let runs: String = parts.iter().filter(|p| !p.0.is_empty())
                    .map(|&(t, b, c)| format!("<a:r><a:rPr {}>{}</a:rPr><a:t>{}</a:t></a:r>", run(if b { "1" } else { bold }), look(c.unwrap_or(base)), esc(t))).collect();
                format!("<a:p>{ppr}{runs}</a:p>")
            })
            .collect()
    }
}

/// `**bold**` and `{accent|coloured}` as runs, as the slide editor draws them.
fn spans<'a>(mut t: &'a str, bold: bool, color: Option<&'a str>, known: &dyn Fn(&str) -> bool, out: &mut Vec<(&'a str, bool, Option<&'a str>)>) {
    let mut from = 0;
    while let Some(at) = t[from..].find(['*', '{']).map(|i| i + from) {
        let rest = &t[at..];
        // what is inside, how it looks, and how much of the text it took
        let hit = if let Some(r) = rest.strip_prefix("**") {
            r.chars().next().and_then(|c| r[c.len_utf8()..].find("**").map(|e| e + c.len_utf8())).map(|e| (&r[..e], true, color, e + 4))
        } else {
            rest.strip_prefix('{').and_then(|r| { let e = r.find('}')?; let (c, body) = r[..e].split_once('|')?; (known(c) && !body.contains('{')).then_some((body, bold, Some(c), e + 2)) })
        };
        match hit {
            Some((body, b, c, len)) => { out.push((&t[..at], bold, color)); spans(body, b, c, known, out); t = &t[at + len..]; from = 0; }
            None => from = at + 1,
        }
    }
    out.push((t, bold, color));
}

pub fn export(input: &str, out: &Path) -> Result<String, String> {
    let d: Value = serde_json::from_str(input).map_err(|e| format!("The deck could not be read: {e}"))?;
    let strings = |v: &Value| -> HashMap<String, String> { v.as_object().map(|o| o.iter().filter_map(|(k, v)| Some((k.clone(), v.as_str()?.to_string()))).collect()).unwrap_or_default() };
    let (w, h) = (d["size"]["w"].as_f64().unwrap_or(1600.0).max(1.0), d["size"]["h"].as_f64().unwrap_or(900.0).max(1.0));
    let t = Theme { colors: strings(&d["theme"]["colors"]), fonts: strings(&d["theme"]["fonts"]), k: 12192000.0 / w };
    let slides: Vec<&Value> = d["slides"].as_array().map(|s| s.iter().filter(|s| s["skip"].as_bool() != Some(true)).collect()).unwrap_or_default();
    if slides.is_empty() {
        return Err("There is no slide to export: all are skipped.".into());
    }
    let tmp = out.with_extension("pptx.tmp");
    let mut z = zip::ZipWriter::new(File::create(&tmp).map_err(|e| format!("Couldn't save: {e}"))?);
    let opt = zip::write::SimpleFileOptions::default().compression_method(zip::CompressionMethod::Deflated);
    let mut put = |name: &str, data: &[u8]| -> Result<(), String> { z.start_file(name, opt).map_err(|e| e.to_string())?; z.write_all(data).map_err(|e| e.to_string()) };
    let xml = |s: String| format!("<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n{s}");
    let relf = |l: &[(String, &str, String)]| xml(format!("<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">{}</Relationships>", l.iter().map(|(id, k, t)| format!("<Relationship Id=\"{id}\" Type=\"{REL}/{k}\" Target=\"{t}\"/>")).collect::<String>()));
    let types = std::cell::RefCell::new(String::new());
    let part = |p: &str, t: &str| types.borrow_mut().push_str(&format!("<Override PartName=\"/ppt/{p}\" ContentType=\"application/vnd.openxmlformats-officedocument.{t}+xml\"/>"));
    let mut pics: HashMap<String, String> = HashMap::new();
    let result = (|| -> Result<(), String> {
        for (i, s) in slides.iter().enumerate() {
            let n = i + 1;
            let mut r = vec![("rId1".to_string(), "slideLayout", "../slideLayouts/slideLayout1.xml".to_string())];
            let mut body = String::new();
            // What left on a click is not on the finished slide, which is what PowerPoint gets.
            for (j, e) in s["elements"].as_array().map(Vec::as_slice).unwrap_or(&[]).iter().filter(|e| e["until"].as_f64().unwrap_or(0.0) <= 0.0).enumerate() {
                let id = j + 2;
                let (kind, role, st) = (e["type"].as_str().unwrap_or(""), e["role"].as_str().unwrap_or(""), &e["style"]);
                let name = esc(e["id"].as_str().unwrap_or(kind));
                match kind {
                    "text" | "shape" => {
                        let shape = kind == "shape";
                        let g = e["shape"].as_str().unwrap_or("rect");
                        let line = shape && (g == "line" || g == "arrow");
                        let prst = match g { _ if !shape => "rect", "roundedRect" => "roundRect", "oval" => "ellipse", "diamond" => "diamond", "triangle" => "triangle", "line" | "arrow" => "line", _ => "rect" };
                        let adj = if prst == "roundRect" { format!("<a:gd name=\"adj\" fmla=\"val {}\"/>", (e["radius"].as_f64().unwrap_or(24.0) / e["w"].as_f64().unwrap_or(1.0).min(e["h"].as_f64().unwrap_or(1.0)).max(1.0) * 100000.0).clamp(0.0, 50000.0) as i64) } else { String::new() };
                        let sw = e["strokeWidth"].as_f64().unwrap_or(if line { 4.0 } else if e["stroke"].is_string() { 2.0 } else { 0.0 });
                        let stroke = e["stroke"].as_str().or(if line { e["fill"].as_str().or(Some("accent")) } else { None });
                        let ln = match stroke { Some(c) if sw > 0.0 => format!("<a:ln w=\"{}\">{}{}</a:ln>", (sw * t.k) as i64, t.fill(c), if g == "arrow" { "<a:tailEnd type=\"triangle\"/>" } else { "" }), _ => "<a:ln><a:noFill/></a:ln>".into() };
                        let fill = if shape && !line { t.fill(e["fill"].as_str().unwrap_or("accent")) } else { "<a:noFill/>".into() };
                        let flip = if e["flip"].as_bool() == Some(true) { " flipV=\"1\"" } else { "" };
                        let anchor = match st["valign"].as_str().unwrap_or(if shape { "middle" } else { "top" }) { "middle" => "ctr", "bottom" => "b", _ => "t" };
                        let ins = if shape { 114300 } else { 0 };
                        body.push_str(&format!("<p:sp><p:nvSpPr><p:cNvPr id=\"{id}\" name=\"{name}\"/><p:cNvSpPr{}/><p:nvPr/></p:nvSpPr><p:spPr>{}<a:prstGeom prst=\"{prst}\"><a:avLst>{adj}</a:avLst></a:prstGeom>{fill}{ln}</p:spPr><p:txBody><a:bodyPr wrap=\"square\" lIns=\"{ins}\" tIns=\"{ins}\" rIns=\"{ins}\" bIns=\"{ins}\" anchor=\"{anchor}\"/><a:lstStyle/>{}</p:txBody></p:sp>",
                            if shape { "" } else { " txBox=\"1\"" }, t.xfrm(e, "a:xfrm", flip), t.paras(e["text"].as_str().unwrap_or(""), st, role, if shape { "bg" } else { "ink" }, if shape { "center" } else { "left" })));
                    }
                    "image" => {
                        let src = e["src"].as_str().unwrap_or("");
                        let ext = src.rsplit('.').next().unwrap_or("").to_lowercase();
                        if !["png", "jpg", "jpeg", "gif", "bmp", "tiff"].contains(&ext.as_str()) { continue; }
                        let file = match pics.get(src) {
                            Some(f) => f.clone(),
                            None => {
                                let Ok(data) = std::fs::read(src) else { continue };
                                let f = format!("image{}.{ext}", pics.len() + 1);
                                put(&format!("ppt/media/{f}"), &data)?;
                                pics.insert(src.into(), f.clone());
                                f
                            }
                        };
                        let rid = format!("rId{}", r.len() + 1);
                        r.push((rid.clone(), "image", format!("../media/{file}")));
                        body.push_str(&format!("<p:pic><p:nvPicPr><p:cNvPr id=\"{id}\" name=\"{name}\" descr=\"{}\"/><p:cNvPicPr/><p:nvPr/></p:nvPicPr><p:blipFill><a:blip r:embed=\"{rid}\"/>{}<a:stretch><a:fillRect/></a:stretch></p:blipFill><p:spPr>{}<a:prstGeom prst=\"rect\"><a:avLst/></a:prstGeom></p:spPr></p:pic>",
                            esc(e["alt"].as_str().unwrap_or("")), e["crop"].as_str().unwrap_or(""), t.xfrm(e, "a:xfrm", "")));
                    }
                    "table" => {
                        let rows: Vec<&Vec<Value>> = e["rows"].as_array().map(|r| r.iter().filter_map(Value::as_array).collect()).unwrap_or_default();
                        let cols = rows.iter().map(|r| r.len()).max().unwrap_or(0);
                        if cols == 0 { continue; }
                        let (cw, rh) = ((e["w"].as_f64().unwrap_or(1.0) * t.k / cols as f64) as i64, (e["h"].as_f64().unwrap_or(1.0) * t.k / rows.len() as f64) as i64);
                        let mut st = st.clone();
                        if !st["size"].is_number() { st["size"] = json!(24); }
                        let edge = ["lnL", "lnR", "lnT", "lnB"].map(|n| format!("<a:{n} w=\"9525\"><a:solidFill><a:srgbClr val=\"{}\"><a:alpha val=\"25000\"/></a:srgbClr></a:solidFill></a:{n}>", t.hex("ink").unwrap_or("000000".into()))).concat();
                        let mut trs = String::new();
                        for (y, row) in rows.iter().enumerate() {
                            let mut s2 = st.clone();
                            if y == 0 { s2["weight"] = json!("bold"); s2["color"] = json!("bg"); }
                            trs.push_str(&format!("<a:tr h=\"{rh}\">"));
                            for x in 0..cols {
                                let v = match row.get(x) { Some(Value::String(s)) => s.clone(), Some(Value::Null) | None => String::new(), Some(v) => v.to_string() };
                                trs.push_str(&format!("<a:tc><a:txBody><a:bodyPr/><a:lstStyle/>{}</a:txBody><a:tcPr anchor=\"ctr\">{edge}{}</a:tcPr></a:tc>", t.paras(&v, &s2, "", "ink", "left"), if y == 0 { t.fill(e["fill"].as_str().unwrap_or("accent")) } else { "<a:noFill/>".into() }));
                            }
                            trs.push_str("</a:tr>");
                        }
                        body.push_str(&format!("<p:graphicFrame><p:nvGraphicFramePr><p:cNvPr id=\"{id}\" name=\"{name}\"/><p:cNvGraphicFramePr/><p:nvPr/></p:nvGraphicFramePr>{}<a:graphic><a:graphicData uri=\"http://schemas.openxmlformats.org/drawingml/2006/table\"><a:tbl><a:tblPr firstRow=\"1\"/><a:tblGrid>{}</a:tblGrid>{trs}</a:tbl></a:graphicData></a:graphic></p:graphicFrame>",
                            t.xfrm(e, "p:xfrm", ""), format!("<a:gridCol w=\"{cw}\"/>").repeat(cols)));
                    }
                    _ => {}
                }
            }
            if let Some(notes) = s["notes"].as_str().filter(|n| !n.trim().is_empty()) {
                r.push((format!("rId{}", r.len() + 1), "notesSlide", format!("../notesSlides/notesSlide{n}.xml")));
                let ps: String = notes.split('\n').map(|l| format!("<a:p><a:r><a:rPr lang=\"en-US\"/><a:t>{}</a:t></a:r></a:p>", esc(l))).collect();
                put(&format!("ppt/notesSlides/notesSlide{n}.xml"), xml(format!("<p:notes {NS}><p:cSld><p:spTree>{GROUP}<p:sp><p:nvSpPr><p:cNvPr id=\"2\" name=\"Notes\"/><p:cNvSpPr><a:spLocks noGrp=\"1\"/></p:cNvSpPr><p:nvPr><p:ph type=\"body\" idx=\"1\"/></p:nvPr></p:nvSpPr><p:spPr/><p:txBody><a:bodyPr/><a:lstStyle/>{ps}</p:txBody></p:sp></p:spTree></p:cSld><p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr></p:notes>")).as_bytes())?;
                put(&format!("ppt/notesSlides/_rels/notesSlide{n}.xml.rels"), relf(&[("rId1".into(), "notesMaster", "../notesMasters/notesMaster1.xml".into()), ("rId2".into(), "slide", format!("../slides/slide{n}.xml"))]).as_bytes())?;
                part(&format!("notesSlides/notesSlide{n}.xml"), "presentationml.notesSlide");
            }
            let bg = t.fill(s["bg"].as_str().unwrap_or("bg"));
            put(&format!("ppt/slides/slide{n}.xml"), xml(format!("<p:sld {NS}><p:cSld><p:bg><p:bgPr>{bg}<a:effectLst/></p:bgPr></p:bg><p:spTree>{GROUP}{body}</p:spTree></p:cSld><p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr></p:sld>")).as_bytes())?;
            put(&format!("ppt/slides/_rels/slide{n}.xml.rels"), relf(&r).as_bytes())?;
            part(&format!("slides/slide{n}.xml"), "presentationml.slide");
        }
        // One theme, master and blank layout for all: the look is on the slides themselves.
        let c = |n: &str, d: &str| t.hex(n).unwrap_or(d.into());
        let clr = |n: &str, v: &str| format!("<a:{n}><a:srgbClr val=\"{v}\"/></a:{n}>");
        let accent = c("accent", "4F6BFF");
        let scheme = [("dk1", c("ink", "14181F")), ("lt1", c("bg", "FFFFFF")), ("dk2", c("ink", "14181F")), ("lt2", c("bg", "FFFFFF"))].iter().map(|(n, v)| clr(n, v)).chain((1..=6).map(|i| clr(&format!("accent{i}"), &accent))).chain([clr("hlink", &accent), clr("folHlink", &accent)]).collect::<String>();
        let face = |f: &str| format!("<a:latin typeface=\"{}\"/><a:ea typeface=\"\"/><a:cs typeface=\"\"/>", t.font(f));
        let ph = "<a:solidFill><a:schemeClr val=\"phClr\"/></a:solidFill>";
        let theme = xml(format!("<a:theme xmlns:a=\"http://schemas.openxmlformats.org/drawingml/2006/main\" name=\"Mieru\"><a:themeElements><a:clrScheme name=\"Mieru\">{scheme}</a:clrScheme><a:fontScheme name=\"Mieru\"><a:majorFont>{}</a:majorFont><a:minorFont>{}</a:minorFont></a:fontScheme><a:fmtScheme name=\"Mieru\"><a:fillStyleLst>{}</a:fillStyleLst><a:lnStyleLst>{}</a:lnStyleLst><a:effectStyleLst>{}</a:effectStyleLst><a:bgFillStyleLst>{}</a:bgFillStyleLst></a:fmtScheme></a:themeElements></a:theme>",
            face("head"), face("body"), ph.repeat(3), format!("<a:ln w=\"9525\">{ph}</a:ln>").repeat(3), "<a:effectStyle><a:effectLst/></a:effectStyle>".repeat(3), ph.repeat(3)));
        put("ppt/theme/theme1.xml", theme.as_bytes())?;
        put("ppt/theme/theme2.xml", theme.as_bytes())?;
        put("ppt/slideMasters/slideMaster1.xml", xml(format!("<p:sldMaster {NS}><p:cSld><p:bg><p:bgRef idx=\"1001\"><a:schemeClr val=\"bg1\"/></p:bgRef></p:bg><p:spTree>{GROUP}</p:spTree></p:cSld><p:clrMap {CLRMAP}/><p:sldLayoutIdLst><p:sldLayoutId id=\"2147483649\" r:id=\"rId1\"/></p:sldLayoutIdLst></p:sldMaster>")).as_bytes())?;
        put("ppt/slideMasters/_rels/slideMaster1.xml.rels", relf(&[("rId1".into(), "slideLayout", "../slideLayouts/slideLayout1.xml".into()), ("rId2".into(), "theme", "../theme/theme1.xml".into())]).as_bytes())?;
        put("ppt/slideLayouts/slideLayout1.xml", xml(format!("<p:sldLayout {NS} type=\"blank\"><p:cSld name=\"Blank\"><p:spTree>{GROUP}</p:spTree></p:cSld><p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr></p:sldLayout>")).as_bytes())?;
        put("ppt/slideLayouts/_rels/slideLayout1.xml.rels", relf(&[("rId1".into(), "slideMaster", "../slideMasters/slideMaster1.xml".into())]).as_bytes())?;
        put("ppt/notesMasters/notesMaster1.xml", xml(format!("<p:notesMaster {NS}><p:cSld><p:bg><p:bgRef idx=\"1001\"><a:schemeClr val=\"bg1\"/></p:bgRef></p:bg><p:spTree>{GROUP}<p:sp><p:nvSpPr><p:cNvPr id=\"2\" name=\"Notes\"/><p:cNvSpPr><a:spLocks noGrp=\"1\"/></p:cNvSpPr><p:nvPr><p:ph type=\"body\" idx=\"1\"/></p:nvPr></p:nvSpPr><p:spPr><a:xfrm><a:off x=\"685800\" y=\"4400550\"/><a:ext cx=\"5486400\" cy=\"3600450\"/></a:xfrm><a:prstGeom prst=\"rect\"><a:avLst/></a:prstGeom></p:spPr><p:txBody><a:bodyPr/><a:lstStyle/><a:p><a:endParaRPr lang=\"en-US\"/></a:p></p:txBody></p:sp></p:spTree></p:cSld><p:clrMap {CLRMAP}/></p:notesMaster>")).as_bytes())?;
        put("ppt/notesMasters/_rels/notesMaster1.xml.rels", relf(&[("rId1".into(), "theme", "../theme/theme2.xml".into())]).as_bytes())?;
        for (p, k) in [("slideMasters/slideMaster1.xml", "presentationml.slideMaster"), ("slideLayouts/slideLayout1.xml", "presentationml.slideLayout"), ("notesMasters/notesMaster1.xml", "presentationml.notesMaster"), ("theme/theme1.xml", "theme"), ("theme/theme2.xml", "theme"), ("presentation.xml", "presentationml.presentation.main")] { part(p, k); }
        let mut pr = vec![("rId1".to_string(), "slideMaster", "slideMasters/slideMaster1.xml".to_string()), ("rId2".into(), "notesMaster", "notesMasters/notesMaster1.xml".into()), ("rId3".into(), "theme", "theme/theme1.xml".into())];
        let ids: String = (1..=slides.len()).map(|n| { let r = format!("rId{}", n + 3); pr.push((r.clone(), "slide", format!("slides/slide{n}.xml"))); format!("<p:sldId id=\"{}\" r:id=\"{r}\"/>", 255 + n) }).collect();
        put("ppt/presentation.xml", xml(format!("<p:presentation {NS}><p:sldMasterIdLst><p:sldMasterId id=\"2147483648\" r:id=\"rId1\"/></p:sldMasterIdLst><p:notesMasterIdLst><p:notesMasterId r:id=\"rId2\"/></p:notesMasterIdLst><p:sldIdLst>{ids}</p:sldIdLst><p:sldSz cx=\"12192000\" cy=\"{}\"/><p:notesSz cx=\"6858000\" cy=\"9144000\"/></p:presentation>", (h * t.k).round() as i64)).as_bytes())?;
        put("ppt/_rels/presentation.xml.rels", relf(&pr).as_bytes())?;
        put("_rels/.rels", relf(&[("rId1".into(), "officeDocument", "ppt/presentation.xml".into())]).as_bytes())?;
        let exts: String = ["png", "jpg", "jpeg", "gif", "bmp", "tiff"].iter().map(|e| format!("<Default Extension=\"{e}\" ContentType=\"image/{}\"/>", if *e == "jpg" { "jpeg" } else { e })).collect();
        put("[Content_Types].xml", xml(format!("<Types xmlns=\"http://schemas.openxmlformats.org/package/2006/content-types\"><Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/><Default Extension=\"xml\" ContentType=\"application/xml\"/>{exts}{}</Types>", types.borrow())).as_bytes())
    })();
    let done = result.and_then(|_| z.finish().map_err(|e| e.to_string())).and_then(|_| std::fs::rename(&tmp, out).map_err(|e| e.to_string()));
    if let Err(e) = done {
        let _ = std::fs::remove_file(&tmp);
        return Err(format!("Couldn't save: {e}"));
    }
    Ok(json!({"path": out.to_string_lossy()}).to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A deck written as PowerPoint and read back keeps its words, places, table, colour and notes.
    #[test]
    fn marks_become_runs_and_what_left_on_a_click_stays_out() {
        let mut p = Vec::new();
        spans("a **b {accent|c}** {no|d} **", false, None, &|c| c == "accent", &mut p);
        let got: Vec<_> = p.into_iter().filter(|x| !x.0.is_empty()).collect();
        assert_eq!(got, [("a ", false, None), ("b ", true, None), ("c", true, Some("accent")), (" {no|d} **", false, None)]);
        let out = std::env::temp_dir().join(format!("mieru-marks-{}.pptx", std::process::id()));
        export(&json!({"slides": [{"elements": [{"id": "a", "type": "text", "text": "Indonesian-{accent|DAS}", "x": 0, "y": 0, "w": 500, "h": 100, "style": {"tracking": 4}},
            {"id": "b", "type": "text", "text": "gone", "until": 1, "x": 0, "y": 200, "w": 500, "h": 100}]}], "theme": {"colors": {"accent": "#B3302A"}}}).to_string(), &out).unwrap();
        let mut xml = String::new();
        std::io::Read::read_to_string(&mut zip::ZipArchive::new(std::fs::File::open(&out).unwrap()).unwrap().by_name("ppt/slides/slide1.xml").unwrap(), &mut xml).unwrap();
        std::fs::remove_file(&out).unwrap();
        assert!(xml.contains("<a:t>DAS</a:t>") && xml.contains("B3302A") && xml.contains("spc=\"") && !xml.contains("accent|") && !xml.contains("gone"), "{xml}");
    }

    #[test]
    fn round_trip() {
        let dir = std::env::temp_dir().join(format!("mieru-deck-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let deck = json!({"size": {"w": 1600, "h": 900}, "theme": {"fonts": {"head": "Georgia", "body": "System"}, "colors": {"bg": "#FFFFFF", "ink": "#112233", "accent": "#4F6BFF"}},
            "slides": [{"elements": [
                {"id": "a", "type": "text", "role": "title", "text": "Tea & <cake>", "x": 100, "y": 80, "w": 900, "h": 120, "style": {"size": 64, "weight": "bold"}},
                {"id": "b", "type": "text", "text": "- one\n  - two", "x": 100, "y": 300, "w": 500, "h": 200, "style": {"size": 32}},
                {"id": "c", "type": "shape", "shape": "oval", "fill": "accent", "x": 900, "y": 300, "w": 200, "h": 200},
                {"id": "d", "type": "table", "rows": [["A", "B"], ["1", 2]], "x": 100, "y": 600, "w": 600, "h": 200}], "notes": "Say hello"},
                {"skip": true, "elements": []}]});
        let out = dir.join("t.pptx");
        export(&deck.to_string(), &out).unwrap();
        let back: Value = serde_json::from_str(&import(&out, &dir.join("media")).unwrap()).unwrap();
        let s = back["slides"].as_array().unwrap();
        assert_eq!(s.len(), 1);
        let e = &s[0]["elements"];
        assert_eq!(e[0]["text"], "Tea & <cake>");
        assert_eq!((e[0]["x"].as_f64(), e[0]["w"].as_f64()), (Some(100.0), Some(900.0)));
        assert_eq!(e[0]["style"]["weight"], "bold");
        assert!((e[0]["style"]["size"].as_f64().unwrap() - 64.0).abs() < 0.5);
        assert_eq!(e[1]["text"], "- one\n  - two");
        assert_eq!((e[2]["shape"].as_str(), e[2]["fill"].as_str()), (Some("oval"), Some("#4F6BFF")));
        assert_eq!(e[3]["rows"][1][1], "2");
        assert_eq!(s[0]["notes"], "Say hello");
        assert!(import(Path::new("Cargo.toml"), &dir).is_err());
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
