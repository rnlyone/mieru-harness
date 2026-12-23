//! Spreadsheets. `read` gives the sheet page what it shows: values, formulas, looks, sizes, merged
//! cells, filters, charts and pictures. `write` puts the changes into the file that was read: a cell
//! nobody touched is copied as it was, and what the page doesn't know (conditional formats,
//! validation, tables, comments, macros, print settings) stays, moved along with rows and columns.
//! Old and other kinds (xls, xlsb, ods) are read by calamine and saved as a new .xlsx.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs::File;
use std::io::Write;
use std::path::Path;

use calamine::{open_workbook_auto, Data, Reader};
use serde_json::{json, Map, Value};

use crate::deck::{esc, parse, Node, Zip};
use crate::docx::{repack, text_part, REL};

/// More than this opens for reading only, cut off.
const MAX_ROWS: usize = 20_000;
const MAX_CELLS: usize = 600_000;
const DECL: &str = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n";
const MAIN: &str = "http://schemas.openxmlformats.org/spreadsheetml/2006/main";
const EMU: f64 = 9525.0;

// -- cell names and formulas --------------------------------------------------------------------

type Axis = Option<(i64, bool)>;
/// A1, or a whole column (A) or row (1) of a range: zero-based, with its dollar signs.
#[derive(Clone, Copy)]
struct Ref {
    r: Axis,
    c: Axis,
}

pub(crate) fn column(mut c: usize) -> String {
    let mut s = String::new();
    c += 1;
    while c > 0 {
        s.insert(0, (b'A' + ((c - 1) % 26) as u8) as char);
        c = (c - 1) / 26;
    }
    s
}
fn name(r: usize, c: usize) -> String {
    format!("{}{}", column(c), r + 1)
}
fn reference(s: &str) -> Option<Ref> {
    let b = s.as_bytes();
    let mut i = 0;
    let dollar = |i: &mut usize| { let d = b.get(*i) == Some(&b'$'); if d { *i += 1; } d };
    let d1 = dollar(&mut i);
    let from = i;
    let mut c = 0i64;
    while i < b.len() && b[i].is_ascii_alphabetic() && i - from < 4 { c = c * 26 + (b[i].to_ascii_uppercase() - b'A' + 1) as i64; i += 1; }
    let col = if i > from { Some((c - 1, d1)) } else { None };
    if col.is_some_and(|c| c.0 > 16383) { return None; }
    if i == b.len() { return col.map(|c| Ref { r: None, c: Some(c) }); }
    let d2 = if col.is_some() { dollar(&mut i) } else { d1 };
    let n = &s[i..];
    if n.is_empty() || n.len() > 7 || !n.bytes().all(|x| x.is_ascii_digit()) { return None; }
    let r: i64 = n.parse().ok()?;
    if !(1..=1_048_576).contains(&r) { return None; }
    Some(Ref { r: Some((r - 1, d2)), c: col })
}
/// "B5" → (4, 1)
fn place(s: &str) -> Option<(usize, usize)> {
    reference(s).and_then(|x| Some((x.r?.0 as usize, x.c?.0 as usize)))
}
fn area(s: &str) -> Option<(usize, usize, usize, usize)> {
    let (a, b) = s.split_once(':').unwrap_or((s, s));
    let (a, b) = (place(&a.replace('$', ""))?, place(&b.replace('$', ""))?);
    Some((a.0.min(b.0), a.1.min(b.1), a.0.max(b.0), a.1.max(b.1)))
}
impl Ref {
    fn text(&self) -> String {
        let d = |x: bool| if x { "$" } else { "" };
        format!("{}{}", self.c.map(|(c, a)| format!("{}{}", d(a), column(c as usize))).unwrap_or_default(), self.r.map(|(r, a)| format!("{}{}", d(a), r + 1)).unwrap_or_default())
    }
}

enum Tok<'a> {
    Func(&'a str),
    /// A cell or range, with the sheet it names.
    Ref(Option<&'a str>, Ref, Option<Ref>),
}

/// Walks a formula; what `f` answers takes the place of a token (a reference with its sheet name).
fn scan(s: &str, f: &mut dyn FnMut(Tok) -> Option<String>) -> String {
    let b = s.as_bytes();
    let word = |x: u8| x.is_ascii_alphanumeric() || matches!(x, b'_' | b'.' | b'$' | b'\\' | b'?') || x >= 128;
    let until = |from: usize| { let mut j = from; while j < b.len() && word(b[j]) { j += 1; } j };
    let (mut out, mut i) = (String::new(), 0);
    while i < b.len() {
        let start = i;
        let mut sheet: Option<String> = None;
        if b[i] == b'"' || b[i] == b'\'' {
            let q = b[i];
            i += 1;
            while i < b.len() { if b[i] == q { if b.get(i + 1) == Some(&q) { i += 1; } else { break; } } i += 1; }
            i = (i + 1).min(b.len());
            if q == b'"' || b.get(i) != Some(&b'!') { out += &s[start..i]; continue; }
            sheet = Some(s[start + 1..i - 1].replace("''", "'"));
            i += 1;
        } else if b[i] == b'[' {
            let mut deep = 0;
            while i < b.len() { if b[i] == b'[' { deep += 1 } else if b[i] == b']' { deep -= 1; } i += 1; if deep == 0 { break; } }
            // [1]Sheet1!A1 names another file.
            let j = until(i);
            if b.get(j) != Some(&b'!') || start > 0 && word(b[start - 1]) { out += &s[start..i]; continue; }
            sheet = Some(s[start..j].to_string());
            i = j + 1;
        } else if !word(b[i]) {
            while i < b.len() && !word(b[i]) && !matches!(b[i], b'"' | b'\'' | b'[') { i += 1; }
            out += &s[start..i];
            continue;
        }
        let mut j = until(i);
        if sheet.is_none() && b.get(j) == Some(&b'!') { sheet = Some(s[i..j].to_string()); i = j + 1; j = until(i); }
        if b.get(j) == Some(&b'(') {
            out += &f(Tok::Func(&s[i..j])).unwrap_or_else(|| s[start..j].to_string());
        } else {
            let a = if b.get(j) == Some(&b'[') { None } else { reference(&s[i..j]) };
            let second = if b.get(j) == Some(&b':') { let k = until(j + 1); if b.get(k) == Some(&b'(') { None } else { reference(&s[j + 1..k]).map(|r| (r, k)) } } else { None };
            let new = match (a, second) {
                (Some(a), Some((z, k))) if a.r.is_some() == z.r.is_some() && a.c.is_some() == z.c.is_some() => { j = k; f(Tok::Ref(sheet.as_deref(), a, Some(z))) }
                (Some(a), _) if a.r.is_some() && a.c.is_some() => f(Tok::Ref(sheet.as_deref(), a, None)),
                _ => None,
            };
            out += &new.unwrap_or_else(|| s[start..j].to_string());
        }
        i = j;
    }
    out
}

fn quoted(sheet: Option<&str>) -> String {
    match sheet {
        None => String::new(),
        Some(s) if s.starts_with('[') || reference(s).is_none() && !s.is_empty() && !s.as_bytes()[0].is_ascii_digit() && s.chars().all(|c| c.is_alphanumeric() || c == '_' || c == '.') => format!("{s}!"),
        Some(s) => format!("'{}'!", s.replace('\'', "''")),
    }
}

/// A formula as it reads `dr` rows down and `dc` columns to the right.
fn translate(f: &str, dr: i64, dc: i64) -> String {
    scan(f, &mut |t| {
        let Tok::Ref(sheet, a, b) = t else { return None };
        let go = |x: Ref| { let m = |v: Axis, d: i64| v.map(|(i, abs)| (if abs { i } else { i + d }, abs)); Ref { r: m(x.r, dr), c: m(x.c, dc) } };
        let ok = |x: &Ref| x.r.map_or(true, |r| r.0 >= 0) && x.c.map_or(true, |c| c.0 >= 0);
        let (a, b) = (go(a), b.map(go));
        if !ok(&a) || b.as_ref().is_some_and(|b| !ok(b)) { return Some("#REF!".into()); }
        Some(quoted(sheet) + &a.text() + &b.map(|b| format!(":{}", b.text())).unwrap_or_default())
    })
}

/// What was done to the shape of the workbook, in order.
enum Op {
    /// `n` rows (or columns) put in before `at`, or taken out from `at` on when negative.
    Move { rows: bool, sheet: String, at: i64, n: i64 },
    Name(String, String),
    Drop(String),
}
fn ops(v: &Value) -> Vec<Op> {
    let s = |x: &Value| x.as_str().unwrap_or("").to_string();
    v.as_array().map(|l| l.iter().map(|o| match o[0].as_str() {
        Some("name") => Op::Name(s(&o[1]), s(&o[2])),
        Some("drop") => Op::Drop(s(&o[1])),
        k => Op::Move { rows: k == Some("r"), sheet: s(&o[1]), at: o[2].as_i64().unwrap_or(0), n: o[3].as_i64().unwrap_or(0) },
    }).collect()).unwrap_or_default()
}
/// First and last of a range after a move; None when it is all gone.
fn moved(a: i64, b: i64, at: i64, n: i64) -> Option<(i64, i64)> {
    if n >= 0 { return Some((if a >= at { a + n } else { a }, if b >= at { b + n } else { b })); }
    let k = -n;
    let x = if a < at { a } else if a < at + k { at } else { a - k };
    let y = if b < at { b } else if b < at + k { at - 1 } else { b - k };
    (x <= y).then_some((x, y))
}
fn shifted(op: &Op, own: &str, f: &str) -> String {
    scan(f, &mut |t| {
        let Tok::Ref(sheet, a, b) = t else { return None };
        let on = sheet.unwrap_or(own);
        match op {
            Op::Name(old, new) => sheet.filter(|s| s.eq_ignore_ascii_case(old)).map(|_| quoted(Some(new)) + &a.text() + &b.map(|b| format!(":{}", b.text())).unwrap_or_default()),
            Op::Drop(old) => sheet.filter(|s| s.eq_ignore_ascii_case(old)).map(|_| "#REF!".into()),
            Op::Move { rows, sheet: s, at, n } => {
                if !on.eq_ignore_ascii_case(s) { return None; }
                let (mut a, mut b2) = (a, b.unwrap_or(a));
                let (x, y) = if *rows { (&mut a.r, &mut b2.r) } else { (&mut a.c, &mut b2.c) };
                let (Some(p), Some(q)) = (x.as_mut(), y.as_mut()) else { return None };
                let Some((i, j)) = moved(p.0, q.0, *at, *n) else { return Some("#REF!".into()) };
                p.0 = i;
                q.0 = j;
                Some(quoted(sheet) + &a.text() + &if b.is_some() { format!(":{}", b2.text()) } else { String::new() })
            }
        }
    })
}
fn after(ops: &[Op], own: &str, f: &str) -> String {
    // The sheet may be renamed on the way.
    let mut own = own.to_string();
    ops.iter().fold(f.to_string(), |f, o| { let r = shifted(o, &own, &f); if let Op::Name(a, b) = o { if own.eq_ignore_ascii_case(a) { own = b.clone(); } } r })
}

// -- XML as it stands ----------------------------------------------------------------------------

/// One tag of a file, by where it stands: for sheets too big for a tree, and to copy what stays.
struct Tag<'a> {
    at: usize,
    end: usize,
    /// Without its prefix.
    name: &'a str,
    raw: &'a str,
    close: bool,
    empty: bool,
}
struct Tags<'a>(&'a str, usize);
impl<'a> Iterator for Tags<'a> {
    type Item = Tag<'a>;
    fn next(&mut self) -> Option<Tag<'a>> {
        let (x, b) = (self.0, self.0.as_bytes());
        loop {
            let at = self.1 + x[self.1..].find('<')?;
            for (open, shut) in [("<!--", "-->"), ("<![CDATA[", "]]>"), ("<?", "?>"), ("<!", ">")] {
                if x[at..].starts_with(open) { self.1 = x[at..].find(shut).map(|i| at + i + shut.len())?; break; }
            }
            if self.1 > at { continue; }
            let (mut i, mut q) = (at + 1, 0u8);
            while i < b.len() && (q != 0 || b[i] != b'>') { if q != 0 { if b[i] == q { q = 0; } } else if b[i] == b'"' || b[i] == b'\'' { q = b[i]; } i += 1; }
            if i >= b.len() { return None; }
            self.1 = i + 1;
            let (close, empty) = (b[at + 1] == b'/', b[i - 1] == b'/');
            let from = at + 1 + close as usize;
            let full = x[from..i].split(|c: char| c.is_ascii_whitespace() || c == '/').next().unwrap_or("");
            return Some(Tag { at, end: i + 1, name: full.rsplit(':').next().unwrap_or(full), raw: &x[at..i + 1], close, empty });
        }
    }
}
fn plain(s: &str) -> String {
    if !s.contains('&') { return s.to_string(); }
    quick_xml::escape::unescape(s).map(|x| x.to_string()).unwrap_or_else(|_| s.to_string())
}
/// Where an attribute's value stands in a tag.
fn spot(tag: &str, name: &str) -> Option<(usize, usize)> {
    let b = tag.as_bytes();
    let mut i = 0;
    while let Some(p) = tag[i..].find(name).map(|p| p + i) {
        let e = p + name.len();
        if p > 0 && b[p - 1].is_ascii_whitespace() && b.get(e) == Some(&b'=') && matches!(b.get(e + 1), Some(b'"' | b'\'')) {
            return tag[e + 2..].find(b[e + 1] as char).map(|n| (e + 2, e + 2 + n));
        }
        i = e;
    }
    None
}
fn attr(tag: &str, name: &str) -> Option<String> {
    spot(tag, name).map(|(a, b)| plain(&tag[a..b]))
}
/// A tag's attributes but for some, ready to go into another.
fn others(tag: &str, but: &[&str]) -> String {
    let n = parse(&if tag.ends_with("/>") { tag.to_string() } else { format!("{}/>", tag.trim_end_matches('>')) });
    n.kids.first().map(|n| n.attrs.iter().filter(|a| !but.contains(&a.0.as_str())).map(|a| format!(" {}=\"{}\"", a.0, esc(&a.1))).collect()).unwrap_or_default()
}
/// What XML can hold, escaped.
fn safe(s: &str) -> String {
    let s: String = s.chars().filter(|c| !matches!(*c, '\0'..='\x08' | '\x0b' | '\x0c' | '\x0e'..='\x1f' | '\u{fffe}' | '\u{ffff}')).collect();
    quick_xml::escape::escape(&s).to_string()
}

/// Rewrites attributes and texts of a piece of XML; None from either takes the element around it out.
fn rewrite(x: &str, attrs: &[&str], texts: &[&str], f: &dyn Fn(&str, bool) -> Option<String>) -> String {
    let (mut out, mut at) = (String::new(), 0);
    let mut tags = Tags(x, 0);
    while let Some(t) = tags.next() {
        out += &x[at..t.at];
        at = t.end;
        if t.close { out += t.raw; continue; }
        let mut raw = t.raw.to_string();
        let mut gone = false;
        for a in attrs {
            if let Some((p, q)) = spot(&raw, a) { match f(&plain(&raw[p..q]), true) { Some(v) => raw = format!("{}{}{}", &raw[..p], safe(&v), &raw[q..]), None => gone = true } }
        }
        if gone {
            // To its own end.
            let mut deep = !t.empty as i32;
            while deep > 0 { let Some(n) = tags.next() else { break }; if n.name == t.name { if n.close { deep -= 1 } else if !n.empty { deep += 1 } } at = n.end; }
            continue;
        }
        out += &raw;
        if !t.empty && texts.contains(&t.name) {
            let end = x[at..].find('<').map(|i| i + at).unwrap_or(x.len());
            out += &safe(&f(&plain(&x[at..end]), t.name == "sqref").unwrap_or_default());
            at = end;
        }
    }
    out + &x[at..]
}

struct Cell<'a> {
    c: usize,
    tag: &'a str,
    inner: &'a str,
}
struct Row<'a> {
    r: usize,
    tag: &'a str,
    cells: Vec<Cell<'a>>,
}
/// A worksheet: its rows, and all else with an empty <sheetData/> where they were.
struct Grid<'a> {
    frame: String,
    /// "x:" in files that name every element so.
    p: String,
    rows: Vec<Row<'a>>,
}
fn grid(x: &str) -> Grid<'_> {
    let mut tags = Tags(x, 0);
    let mut g = Grid { frame: x.to_string(), p: String::new(), rows: vec![] };
    let Some(open) = tags.by_ref().find(|t| t.name == "sheetData") else { return g };
    g.p = open.raw[1..].split("sheetData").next().unwrap_or("").to_string();
    let mut end = open.end;
    if !open.empty {
        let mut cell: Option<(usize, &str, usize)> = None;
        while let Some(t) = tags.next() {
            match (t.name, t.close) {
                ("row", false) => {
                    let r = attr(t.raw, "r").and_then(|r| r.parse::<usize>().ok()).map(|r| r.max(1) - 1).unwrap_or(g.rows.last().map(|r| r.r + 1).unwrap_or(0));
                    g.rows.push(Row { r, tag: t.raw, cells: vec![] });
                }
                ("c", false) => {
                    let Some(row) = g.rows.last_mut() else { continue };
                    let c = attr(t.raw, "r").and_then(|r| place(&r)).map(|p| p.1).unwrap_or(row.cells.last().map(|c| c.c + 1).unwrap_or(0));
                    if t.empty { row.cells.push(Cell { c, tag: t.raw, inner: "" }); } else { cell = Some((c, t.raw, t.end)); }
                }
                ("c", true) => if let (Some((c, tag, from)), Some(row)) = (cell.take(), g.rows.last_mut()) { row.cells.push(Cell { c, tag, inner: &x[from..t.at] }); },
                ("sheetData", true) => { end = t.end; break; }
                _ => {}
            }
        }
    }
    g.frame = format!("{}<{}sheetData/>{}", &x[..open.at], g.p, &x[end..]);
    g
}

/// The words of <t> elements, without the reading aids (furigana) beside them.
fn words(x: &str) -> String {
    let (mut s, mut aid) = (String::new(), false);
    for t in Tags(x, 0) {
        if t.name == "rPh" { aid = !t.close; }
        if t.name == "t" && !t.close && !t.empty && !aid { s += &plain(&x[t.end..x[t.end..].find('<').map(|i| i + t.end).unwrap_or(x.len())]); }
    }
    s.replace("_x000D_", "")
}
fn strings(x: &str) -> Vec<String> {
    let (mut out, mut from) = (vec![], 0);
    for t in Tags(x, 0) {
        if t.name == "si" { if t.empty { out.push(String::new()) } else if t.close { out.push(words(&x[from..t.at])) } else { from = t.end } }
    }
    out
}

fn number(f: f64) -> Value {
    if f.fract() == 0.0 && f.abs() < 1e15 { json!(f as i64) } else { json!(f) }
}

/// A cell's value and formula. `shared` holds the formulas others in the sheet repeat.
fn decode(c: &Cell, r: usize, strings: &[String], shared: &mut HashMap<String, (usize, usize, String)>) -> (Value, Option<String>, Option<String>) {
    let kind = attr(c.tag, "t").unwrap_or_default();
    let (mut v, mut f, mut array) = (None, None, None);
    for t in Tags(c.inner, 0) {
        if t.close { continue; }
        let text = || if t.empty { String::new() } else { plain(&c.inner[t.end..c.inner[t.end..].find('<').map(|i| i + t.end).unwrap_or(c.inner.len())]) };
        match t.name {
            "v" => v = Some(text()),
            "f" => {
                let own = text();
                match attr(t.raw, "t").as_deref() {
                    Some("shared") => {
                        let id = attr(t.raw, "si").unwrap_or_default();
                        if own.is_empty() { f = shared.get(&id).map(|(r0, c0, f)| translate(f, r as i64 - *r0 as i64, c.c as i64 - *c0 as i64)); } else { shared.insert(id, (r, c.c, own.clone())); f = Some(own); }
                    }
                    Some("array" | "dataTable") => { array = attr(t.raw, "ref"); f = Some(own); }
                    _ => f = Some(own),
                }
            }
            "is" => { v = Some(words(c.inner)); break; }
            _ => {}
        }
    }
    let val = match (kind.as_str(), v) {
        (_, None) => Value::Null,
        ("s", Some(v)) => json!(v.trim().parse::<usize>().ok().and_then(|i| strings.get(i)).cloned().unwrap_or_default()),
        ("b", Some(v)) => json!(v.trim() == "1" || v.trim() == "true"),
        ("str" | "inlineStr" | "e" | "d", Some(v)) => json!(v),
        (_, Some(v)) => v.trim().parse::<f64>().ok().filter(|f| f.is_finite()).map(number).unwrap_or(json!(v)),
    };
    (val, f.filter(|f| !f.is_empty()).map(|f| f.replace("_xlfn.", "").replace("_xlws.", "")), array)
}

// -- how cells look -------------------------------------------------------------------------------

fn tinted(hex: &str, tint: f64) -> String {
    let Ok(v) = u32::from_str_radix(hex, 16) else { return hex.into() };
    let [r, g, b] = [v >> 16 & 255, v >> 8 & 255, v & 255].map(|x| x as f64 / 255.0);
    let (mx, mn) = (r.max(g).max(b), r.min(g).min(b));
    let (mut h, mut s, mut l) = (0.0, 0.0, (mx + mn) / 2.0);
    if mx != mn {
        let d = mx - mn;
        s = if l > 0.5 { d / (2.0 - mx - mn) } else { d / (mx + mn) };
        h = (if mx == r { (g - b) / d + if g < b { 6.0 } else { 0.0 } } else if mx == g { (b - r) / d + 2.0 } else { (r - g) / d + 4.0 }) / 6.0;
    }
    l = if tint < 0.0 { l * (1.0 + tint) } else { l * (1.0 - tint) + tint };
    let q = if l < 0.5 { l * (1.0 + s) } else { l + s - l * s };
    let p = 2.0 * l - q;
    let hue = |t: f64| { let t = t.rem_euclid(1.0); if t < 1.0 / 6.0 { p + (q - p) * 6.0 * t } else if t < 0.5 { q } else if t < 2.0 / 3.0 { p + (q - p) * (2.0 / 3.0 - t) * 6.0 } else { p } };
    [h + 1.0 / 3.0, h, h - 1.0 / 3.0].iter().map(|t| format!("{:02X}", (hue(*t) * 255.0).round() as u8)).collect()
}
const INDEXED: [&str; 56] = ["000000", "FFFFFF", "FF0000", "00FF00", "0000FF", "FFFF00", "FF00FF", "00FFFF", "800000", "008000", "000080", "808000", "800080", "008080", "C0C0C0", "808080", "9999FF", "993366", "FFFFCC", "CCFFFF",
    "660066", "FF8080", "0066CC", "CCCCFF", "000080", "FF00FF", "FFFF00", "00FFFF", "800080", "800000", "008080", "0000FF", "00CCFF", "CCFFFF", "CCFFCC", "FFFF99", "99CCFF", "FF99CC", "CC99FF", "FFCC99", "3366FF", "33CCCC", "99CC00",
    "FFCC00", "FF9900", "FF6600", "666699", "969696", "003366", "339966", "003300", "333300", "993300", "993366", "333399", "333333"];
const FORMATS: [(u32, &str); 28] = [(1, "0"), (2, "0.00"), (3, "#,##0"), (4, "#,##0.00"), (9, "0%"), (10, "0.00%"), (11, "0.00E+00"), (12, "# ?/?"), (13, "# ??/??"), (14, "dd/mm/yyyy"), (15, "d-mmm-yy"), (16, "d-mmm"), (17, "mmm-yy"),
    (18, "h:mm AM/PM"), (19, "h:mm:ss AM/PM"), (20, "h:mm"), (21, "h:mm:ss"), (22, "dd/mm/yyyy h:mm"), (37, "#,##0 ;(#,##0)"), (38, "#,##0 ;[Red](#,##0)"), (39, "#,##0.00;(#,##0.00)"), (40, "#,##0.00;[Red](#,##0.00)"),
    (44, "_($* #,##0.00_);_($* (#,##0.00);_($* \"-\"??_);_(@_)"), (45, "mm:ss"), (46, "[h]:mm:ss"), (47, "mm:ss.0"), (48, "##0.0E+0"), (49, "@")];

fn palette(theme: Option<Node>) -> Vec<String> {
    let mut l: Vec<String> = ["FFFFFF", "000000", "E7E6E6", "44546A", "4472C4", "ED7D31", "A5A5A5", "FFC000", "5B9BD5", "70AD47", "0563C1", "954F72"].map(String::from).into();
    if let Some(s) = theme.as_ref().and_then(|t| t.find("clrScheme")) {
        for (i, k) in ["lt1", "dk1", "lt2", "dk2", "accent1", "accent2", "accent3", "accent4", "accent5", "accent6", "hlink", "folHlink"].iter().enumerate() {
            if let Some(c) = s.get(k).and_then(|k| k.kids.first()).and_then(|c| c.attr("lastClr").or(c.attr("val"))) { l[i] = c.into(); }
        }
    }
    l
}
fn color(c: Option<&Node>, theme: &[String]) -> Option<String> {
    let c = c?;
    let i = |k: &str| c.attr(k).and_then(|v| v.parse::<usize>().ok());
    let hex = if let Some(v) = c.attr("rgb").filter(|v| v.len() >= 6 && v.is_ascii()) { v[v.len() - 6..].to_string() } else if let Some(t) = i("theme") { theme.get(t)?.clone() }
        else { match i("indexed")? { 64 => "000000".into(), 65 => "FFFFFF".into(), n => INDEXED.get(if n < 8 { n } else { n - 8 })?.to_string() } };
    let t = c.num("tint");
    Some(if t == 0.0 { hex.to_uppercase() } else { tinted(&hex, t) })
}
fn on(n: Option<&Node>) -> bool {
    n.is_some_and(|n| !matches!(n.attr("val"), Some("0" | "false" | "none")))
}

/// The look of every cell format, by number.
fn looks(styles: &Node, theme: &[String]) -> Vec<Value> {
    let list = |k: &str| styles.find(k).map(|n| n.kids.iter().collect::<Vec<_>>()).unwrap_or_default();
    let (fonts, fills, borders) = (list("fonts"), list("fills"), list("borders"));
    let codes: HashMap<u32, String> = list("numFmts").iter().map(|n| (n.num("numFmtId") as u32, n.attr("formatCode").unwrap_or("").to_string())).collect();
    list("cellXfs").iter().map(|x| {
        let mut o = Map::new();
        if let Some(f) = fonts.get(x.num("fontId") as usize) {
            if let Some(n) = f.get("name").and_then(|n| n.attr("val")) { o.insert("font".into(), json!(n)); }
            if let Some(s) = f.get("sz") { o.insert("size".into(), json!(s.num("val"))); }
            for (k, t) in [("b", "b"), ("i", "i"), ("u", "u"), ("st", "strike")] { if on(f.get(t)) { o.insert(k.into(), json!(true)); } }
            if let Some(c) = color(f.get("color"), theme).filter(|c| c != "000000") { o.insert("color".into(), json!(c)); }
        }
        if let Some(p) = fills.get(x.num("fillId") as usize).and_then(|f| f.get("patternFill")).filter(|p| !matches!(p.attr("patternType"), None | Some("none"))) {
            if let Some(c) = color(p.get("fgColor"), theme).or(color(p.get("bgColor"), theme)) { o.insert("fill".into(), json!(c)); }
        }
        if let Some(b) = borders.get(x.num("borderId") as usize) {
            let mut bd = Map::new();
            for s in &b.kids {
                let side = match s.name.as_str() { "left" | "start" => "left", "right" | "end" => "right", "top" => "top", "bottom" => "bottom", _ => continue };
                if let Some(k) = s.attr("style").filter(|k| *k != "none") { bd.insert(side.into(), json!([k, color(s.get("color"), theme).unwrap_or("000000".into())])); }
            }
            if !bd.is_empty() { o.insert("bd".into(), json!(bd)); }
        }
        if let Some(a) = x.get("alignment") {
            for (k, t) in [("h", "horizontal"), ("v", "vertical")] { if let Some(v) = a.attr(t) { o.insert(k.into(), json!(v)); } }
            if matches!(a.attr("wrapText"), Some("1" | "true")) { o.insert("wrap".into(), json!(true)); }
            if a.num("indent") > 0.0 { o.insert("ind".into(), json!(a.num("indent"))); }
        }
        let id = x.num("numFmtId") as u32;
        if let Some(c) = codes.get(&id).cloned().or(FORMATS.iter().find(|f| f.0 == id).map(|f| f.1.to_string())).filter(|c| c != "General") { o.insert("nf".into(), json!(c)); }
        Value::Object(o)
    }).collect()
}

/// Whether a number format writes dates or times.
fn dated(code: &str) -> bool {
    let (mut q, mut skip, mut b) = (false, false, false);
    code.split(';').next().unwrap_or("").chars().any(|c| {
        if skip { skip = false; return false; }
        match c { '\\' | '_' | '*' => skip = true, '"' => q = !q, '[' => b = true, ']' => b = false, _ => {} }
        !q && !b && matches!(c.to_ascii_lowercase(), 'y' | 'm' | 'd' | 'h' | 's')
    }) || ["[h", "[m]", "[mm]", "[s"].iter().any(|k| code.to_lowercase().contains(k))
}
fn iso(v: f64) -> Option<String> {
    let t = chrono::NaiveDate::from_ymd_opt(1899, 12, 30)?.and_hms_opt(0, 0, 0)?.checked_add_signed(chrono::Duration::try_seconds((v * 86400.0).round() as i64)?)?;
    Some(if v.fract() == 0.0 { t.format("%Y-%m-%d").to_string() } else if v.abs() < 1.0 { t.format("%H:%M:%S").to_string() } else { t.format("%Y-%m-%d %H:%M").to_string() })
}

// -- parts ---------------------------------------------------------------------------------------

struct Rel {
    id: String,
    kind: String,
    to: String,
}
fn rel_file(part: &str) -> String {
    let (d, f) = part.rsplit_once('/').map(|(d, f)| (format!("{d}/"), f)).unwrap_or((String::new(), part));
    format!("{d}_rels/{f}.rels")
}
fn rels(x: &str, part: &str) -> Vec<Rel> {
    let dir = part.rsplit_once('/').map(|x| x.0).unwrap_or("");
    Tags(x, 0).filter(|t| t.name == "Relationship" && !t.close && attr(t.raw, "TargetMode").as_deref() != Some("External")).map(|t| {
        let to = attr(t.raw, "Target").unwrap_or_default();
        let mut parts: Vec<&str> = if to.starts_with('/') || dir.is_empty() { vec![] } else { dir.split('/').collect() };
        for p in to.split('/') { if p == ".." { parts.pop(); } else if !p.is_empty() && p != "." { parts.push(p); } }
        Rel { id: attr(t.raw, "Id").unwrap_or_default(), kind: attr(t.raw, "Type").unwrap_or_default().rsplit('/').next().unwrap_or("").into(), to: parts.join("/") }
    }).collect()
}
/// The workbook's parts, with what has been changed so far.
struct Package {
    z: Zip,
    change: HashMap<String, String>,
}
impl Package {
    fn open(path: &Path) -> Result<Package, String> {
        let bad = |_| "This workbook is damaged, or locked with a password.".to_string();
        Ok(Package { z: zip::ZipArchive::new(File::open(path).map_err(|e| e.to_string())?).map_err(bad)?, change: HashMap::new() })
    }
    fn text(&mut self, part: &str) -> Option<String> {
        self.change.get(part).cloned().or_else(|| text_part(&mut self.z, part).ok())
    }
    fn rels(&mut self, part: &str) -> Vec<Rel> {
        self.text(&rel_file(part)).map(|x| rels(&x, part)).unwrap_or_default()
    }
    fn book(&mut self) -> Result<String, String> {
        self.rels("").into_iter().find(|r| r.kind == "officeDocument").map(|r| r.to).ok_or("This isn't a workbook.".into())
    }
    fn link(&mut self, part: &str, id: &str, kind: &str, target: &str) {
        let x = self.text(&rel_file(part)).unwrap_or(format!("{DECL}<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\"></Relationships>"));
        let x = if x.contains("</Relationships>") { x } else { x.trim_end().trim_end_matches("/>").to_string() + "></Relationships>" };
        self.change.insert(rel_file(part), x.replacen("</Relationships>", &format!("<Relationship Id=\"{id}\" Type=\"{REL}/{kind}\" Target=\"{target}\"/></Relationships>"), 1));
    }
    fn kind(&mut self, part: &str, what: &str) {
        let x = self.text("[Content_Types].xml").unwrap_or_default();
        self.change.insert("[Content_Types].xml".into(), x.replacen("</Types>", &format!("<Override PartName=\"/{part}\" ContentType=\"application/vnd.openxmlformats-officedocument.{what}+xml\"/></Types>"), 1));
    }
    fn free(&self, dir: &str, stem: &str) -> String {
        (1..).map(|n| format!("{dir}/{stem}{n}.xml")).find(|n| !self.change.contains_key(n) && self.z.index_for_name(n).is_none()).unwrap()
    }
    fn reach(&mut self) -> HashSet<String> {
        let (mut seen, mut todo) = (HashSet::new(), vec![String::new()]);
        while let Some(p) = todo.pop() { for r in self.rels(&p) { if seen.insert(r.to.clone()) { todo.push(r.to); } } }
        seen
    }
}

/// An element whose children come in a set order, taken apart.
struct Frame {
    head: String,
    kids: Vec<(String, String)>,
    tail: String,
}
impl Frame {
    fn new(x: &str) -> Option<Frame> {
        let t = parse(x);
        let root = t.kids.first()?;
        let (Some(a), Some(b)) = (root.kids.first(), root.kids.last()) else { return None };
        Some(Frame { head: x[..a.span.0].into(), kids: root.kids.iter().map(|k| (k.name.clone(), x[k.span.0..k.span.1].to_string())).collect(), tail: x[b.span.1..].into() })
    }
    fn get(&self, name: &str) -> Option<&str> {
        self.kids.iter().find(|k| k.0 == name).map(|k| k.1.as_str())
    }
    /// Puts a child in its place, or takes it out ("").
    fn set(&mut self, order: &[&str], name: &str, xml: String) {
        let old = self.kids.iter().position(|k| k.0 == name);
        if let Some(i) = old { self.kids.remove(i); }
        if xml.is_empty() { return; }
        let rank = |n: &str| order.iter().position(|o| *o == n);
        let i = old.unwrap_or_else(|| self.kids.iter().position(|k| rank(&k.0).is_some_and(|r| Some(r) > rank(name))).unwrap_or(self.kids.len()));
        self.kids.insert(i, (name.into(), xml));
    }
    fn text(self) -> String {
        self.head + &self.kids.into_iter().map(|k| k.1).collect::<String>() + &self.tail
    }
}
const SHEET: [&str; 38] = ["sheetPr", "dimension", "sheetViews", "sheetFormatPr", "cols", "sheetData", "sheetCalcPr", "sheetProtection", "protectedRanges", "scenarios", "autoFilter", "sortState", "dataConsolidate", "customSheetViews", "mergeCells",
    "phoneticPr", "conditionalFormatting", "dataValidations", "hyperlinks", "printOptions", "pageMargins", "pageSetup", "headerFooter", "rowBreaks", "colBreaks", "customProperties", "cellWatches", "ignoredErrors", "smartTags", "drawing",
    "legacyDrawing", "legacyDrawingHF", "picture", "oleObjects", "controls", "webPublishItems", "tableParts", "extLst"];
const BOOK: [&str; 17] = ["fileVersion", "fileSharing", "workbookPr", "workbookProtection", "bookViews", "sheets", "functionGroups", "externalReferences", "definedNames", "calcPr", "oleSize", "customWorkbookViews", "pivotCaches", "smartTagPr",
    "smartTagTypes", "webPublishing", "extLst"];

struct Listed {
    name: String,
    rid: String,
    state: String,
    part: String,
    kind: String,
}
fn listed(p: &mut Package, book: &str) -> Result<(Node, Vec<Listed>), String> {
    let t = parse(&p.text(book).ok_or("This isn't a workbook.")?);
    let rels = p.rels(book);
    let mut l = vec![];
    if let Some(s) = t.find("sheets") { for n in s.kids.iter().filter(|k| k.name == "sheet") {
        let rid = n.attrs.iter().find(|a| a.0.ends_with(":id")).map(|a| a.1.clone()).unwrap_or_default();
        let r = rels.iter().find(|r| r.id == rid);
        l.push(Listed { name: n.attr("name").unwrap_or("Sheet").into(), state: n.attr("state").unwrap_or("").into(), part: r.map(|r| r.to.clone()).unwrap_or_default(), kind: r.map(|r| r.kind.clone()).unwrap_or_default(), rid });
    } }
    Ok((t, l))
}

// -- reading -------------------------------------------------------------------------------------

/// `media`: a folder for the pictures. Without one, only the values are read, dates as words.
pub fn read(path: &Path, media: Option<&Path>) -> Result<String, String> {
    if !matches!(crate::ext(path).as_str(), "xlsx" | "xlsm") { return foreign(path, media.is_none()); }
    let mut p = Package::open(path)?;
    let book = p.book()?;
    let (tree, list) = listed(&mut p, &book)?;
    let parts = p.rels(&book);
    let part = |k: &str| parts.iter().find(|r| r.kind == k).map(|r| r.to.clone());
    let words = part("sharedStrings").and_then(|f| p.text(&f)).map(|x| strings(&x)).unwrap_or_default();
    let theme = palette(part("theme").and_then(|f| p.text(&f)).map(|x| parse(&x)));
    let looks = part("styles").and_then(|f| p.text(&f)).map(|x| looks(&parse(&x), &theme)).unwrap_or(vec![json!({})]);
    let dates: Vec<bool> = looks.iter().map(|l| l["nf"].as_str().is_some_and(dated)).collect();
    let mut sheets = vec![];
    let mut total = 0;
    for l in &list {
        let mut o = Map::new();
        o.insert("name".into(), json!(l.name));
        if !l.state.is_empty() { o.insert("state".into(), json!(l.state)); }
        let x = if l.kind == "worksheet" { p.text(&l.part) } else { None };
        let Some(x) = x else { o.insert("rows".into(), json!([])); o.insert("other".into(), json!(true)); sheets.push(Value::Object(o)); continue };
        let g = grid(&x);
        let (mut rows, mut styles, mut formulas, mut heights, mut hidden, mut locked) = (vec![], vec![], Map::new(), Map::new(), vec![], vec![]);
        let mut shared = HashMap::new();
        let mut cut = false;
        for row in &g.rows {
            if row.r >= MAX_ROWS || total > MAX_CELLS { cut = true; break; }
            while rows.len() <= row.r { rows.push(vec![]); styles.push(vec![]); }
            if let Some(h) = attr(row.tag, "ht").and_then(|h| h.parse::<f64>().ok()) { heights.insert(row.r.to_string(), json!(h)); }
            if matches!(attr(row.tag, "hidden").as_deref(), Some("1" | "true")) { hidden.push(row.r); }
            total += row.cells.len();
            for c in &row.cells {
                let (mut v, f, array) = decode(c, row.r, &words, &mut shared);
                let s = attr(c.tag, "s").and_then(|s| s.parse::<usize>().ok()).unwrap_or(0);
                if media.is_none() && dates.get(s) == Some(&true) { if let Some(d) = v.as_f64().and_then(iso) { v = json!(d); } }
                let (vals, st): (&mut Vec<Value>, &mut Vec<Value>) = (&mut rows[row.r], &mut styles[row.r]);
                while vals.len() <= c.c { vals.push(Value::Null); st.push(Value::Null); }
                if media.is_none() { if let (Value::Null, Some(f)) = (&v, &f) { v = json!(format!("={f}")); } }
                vals[c.c] = v;
                st[c.c] = json!(s);
                if let Some(f) = f { formulas.insert(format!("{},{}", row.r, c.c), json!(f)); }
                if let Some((a, b, y, z)) = array.and_then(|a| area(&a)) { locked.push(json!([a, b, y, z])); }
            }
        }
        if media.is_none() {
            while rows.last().is_some_and(|r| r.iter().all(Value::is_null)) { rows.pop(); }
            for r in rows.iter_mut() { while r.last() == Some(&Value::Null) { r.pop(); } }
        }
        o.insert("rows".into(), json!(rows));
        if cut { o.insert("truncated".into(), json!(true)); }
        let Some(dir) = media else { sheets.push(Value::Object(o)); continue };
        o.insert("s".into(), json!(styles));
        o.insert("f".into(), json!(formulas));
        o.insert("heights".into(), json!(heights));
        o.insert("hidden".into(), json!(hidden));
        o.insert("arrays".into(), json!(locked));
        around(&mut p, &l.part, &g.frame, dir, &theme, &mut o);
        sheets.push(Value::Object(o));
    }
    let mut out = json!({ "sheets": sheets });
    if media.is_some() {
        out["looks"] = json!(looks);
        out["names"] = Value::Object(tree.find("definedNames").map(|n| n.kids.iter().filter(|n| n.attr("hidden") != Some("1") && !n.attr("name").unwrap_or("").starts_with("_xlnm")).map(|n| (n.attr("name").unwrap_or("").to_string(), json!(n.text))).collect()).unwrap_or_default());
        if tree.find("workbookPr").is_some_and(|n| matches!(n.attr("date1904"), Some("1" | "true"))) { out["d1904"] = json!(true); }
        out["at"] = json!(tree.find("workbookView").map(|v| v.num("activeTab")).unwrap_or(0.0) as usize);
    }
    Ok(out.to_string())
}

/// All of a sheet but its cells.
fn around(p: &mut Package, part: &str, frame: &str, dir: &Path, theme: &[String], o: &mut Map<String, Value>) {
    let t = parse(frame);
    let Some(root) = t.kids.first() else { return };
    if let Some(f) = root.get("sheetFormatPr") {
        if let Some(w) = f.attr("defaultColWidth").and_then(|w| w.parse::<f64>().ok()) { o.insert("width".into(), json!(w)); }
        if f.attr("defaultRowHeight").is_some() { o.insert("height".into(), json!(f.num("defaultRowHeight"))); }
    }
    o.insert("cols".into(), json!(root.get("cols").map(|c| c.kids.iter().map(|c| {
        let x: String = c.attrs.iter().filter(|a| !matches!(a.0.as_str(), "min" | "max" | "width" | "hidden" | "style" | "customWidth" | "bestFit")).map(|a| format!(" {}=\"{}\"", a.0, esc(&a.1))).collect();
        json!([c.num("min") as i64 - 1, c.num("max") as i64 - 1, c.attr("width").map(|_| c.num("width")), matches!(c.attr("hidden"), Some("1" | "true")), c.attr("style").map(|_| c.num("style") as i64), x])
    }).collect::<Vec<_>>()).unwrap_or_default()));
    if let Some(v) = root.at("sheetViews/sheetView") {
        if matches!(v.attr("showGridLines"), Some("0" | "false")) { o.insert("grid".into(), json!(false)); }
        if let Some(f) = v.get("pane").filter(|f| f.attr("state").is_some_and(|s| s.starts_with("frozen"))) { o.insert("freeze".into(), json!([f.num("ySplit") as i64, f.num("xSplit") as i64])); }
    }
    let box4 = |s: Option<&str>| s.and_then(area).map(|(a, b, c, d)| json!([a, b, c, d]));
    o.insert("merges".into(), json!(root.get("mergeCells").map(|m| m.kids.iter().filter_map(|m| box4(m.attr("ref"))).collect::<Vec<_>>()).unwrap_or_default()));
    if let Some(f) = root.get("autoFilter") {
        let cols: Map<String, Value> = f.kids.iter().filter(|k| k.name == "filterColumn").map(|k| (k.attr("colId").unwrap_or("0").to_string(),
            k.get("filters").filter(|f| f.kids.iter().all(|x| x.name == "filter")).map(|f| json!(f.kids.iter().map(|x| x.attr("val").unwrap_or("").to_string()).chain(f.attr("blank").map(|_| String::new())).collect::<Vec<_>>())).unwrap_or(Value::Null))).collect();
        if let Some(b) = box4(f.attr("ref")) { o.insert("filter".into(), json!({"box": b, "cols": cols})); }
    }
    if root.get("sheetProtection").is_some_and(|s| matches!(s.attr("sheet"), Some("1" | "true"))) { o.insert("locked".into(), json!(true)); }
    let (mut tables, mut notes) = (vec![], Map::new());
    for r in p.rels(part) {
        match r.kind.as_str() {
            "table" => if let Some(t) = p.text(&r.to) { if let Some(b) = parse(&t).kids.first().and_then(|t| box4(t.attr("ref"))) { tables.push(b); } },
            "pivotTable" => { o.insert("pivot".into(), json!(true)); }
            "comments" => if let Some(t) = p.text(&r.to) {
                let t = parse(&t);
                let mut l = vec![];
                t.all("comment", &mut l);
                for c in l {
                    let mut w = vec![];
                    c.all("t", &mut w);
                    if let Some((r, k)) = c.attr("ref").and_then(place) { notes.insert(format!("{r},{k}"), json!(w.iter().map(|t| t.text.as_str()).collect::<String>())); }
                }
            },
            "drawing" => if let Some(d) = p.text(&r.to) { o.insert("draw".into(), json!(drawings(p, &r.to, &parse(&d), dir, theme))); },
            _ => {}
        }
    }
    if !tables.is_empty() { o.insert("tables".into(), json!(tables)); }
    if !notes.is_empty() { o.insert("notes".into(), json!(notes)); }
}

fn drawings(p: &mut Package, part: &str, t: &Node, dir: &Path, theme: &[String]) -> Vec<Value> {
    let links = p.rels(part);
    let to = |id: Option<&str>| links.iter().find(|r| Some(r.id.as_str()) == id).map(|r| r.to.clone());
    t.kids.first().map(|root| root.kids.iter().enumerate().map(|(i, a)| {
        let n = |k: &str| a.at(k).and_then(|n| n.text.trim().parse::<f64>().ok()).unwrap_or(0.0);
        let end = |k: &str| json!([n(&format!("{k}/col")), n(&format!("{k}/colOff")) / EMU, n(&format!("{k}/row")), n(&format!("{k}/rowOff")) / EMU]);
        let mut o = json!({"i": i});
        if a.get("from").is_some() { o["from"] = end("from"); }
        if a.get("to").is_some() { o["to"] = end("to"); } else if let Some(e) = a.get("ext") { o["size"] = json!([e.num("cx") / EMU, e.num("cy") / EMU]); }
        if let Some(b) = a.get("pic").and_then(|g| g.find("blip")).and_then(|b| to(b.attr("r:embed"))) {
            let kind = b.rsplit('.').next().unwrap_or("").to_lowercase();
            let f = dir.join(b.rsplit('/').next().unwrap_or("picture"));
            if matches!(kind.as_str(), "png" | "jpg" | "jpeg" | "gif" | "bmp" | "tiff" | "tif") && std::fs::create_dir_all(dir).is_ok() {
                if let Ok(mut z) = p.z.by_name(&b) { if File::create(&f).and_then(|mut o| std::io::copy(&mut z, &mut o)).is_ok() { o["pic"] = json!(f.to_string_lossy()); } }
            }
        } else if let Some(c) = a.find("chart").and_then(|c| to(c.attr("r:id"))).and_then(|c| p.text(&c)) { o["chart"] = chart(&parse(&c), theme); }
        else { let mut w = vec![]; a.all("t", &mut w); o["text"] = json!(w.iter().map(|t| t.text.as_str()).collect::<Vec<_>>().join(" ")); }
        o
    }).collect()).unwrap_or_default()
}

fn chart(t: &Node, theme: &[String]) -> Value {
    let kinds = [("pieChart", "pie"), ("doughnutChart", "pie"), ("lineChart", "line"), ("areaChart", "area"), ("scatterChart", "scatter"), ("barChart", "col")];
    let Some((plot, kind)) = kinds.iter().find_map(|(n, k)| t.find(n).map(|p| (p, *k))) else { return json!({"kind": "?"}) };
    let kind = if kind == "col" && plot.get("barDir").and_then(|d| d.attr("val")) == Some("bar") { "bar" } else { kind };
    let mut sers = vec![];
    t.all("ser", &mut sers);
    let data = |n: Option<&Node>| -> Value {
        let Some(n) = n else { return Value::Null };
        let mut pts = vec![];
        n.all("pt", &mut pts);
        let mut l: Vec<Value> = vec![];
        for p in pts.iter().take(2000) { let i = (p.num("idx") as usize).min(5000); while l.len() <= i { l.push(Value::Null); } let v = p.get("v").map(|v| v.text.clone()).unwrap_or_default(); l[i] = v.parse::<f64>().map(|f| json!(f)).unwrap_or(json!(v)); }
        json!({"ref": n.find("f").map(|f| f.text.clone()), "l": l})
    };
    let mut title = vec![];
    if let Some(t) = t.at("chartSpace/chart/title") { t.all("t", &mut title); }
    json!({"kind": kind, "stack": plot.get("grouping").and_then(|g| g.attr("val")).is_some_and(|g| g.to_lowercase().contains("stacked")), "title": title.iter().map(|t| t.text.as_str()).collect::<String>(),
        "series": sers.iter().map(|s| json!({"name": data(s.get("tx")), "cat": data(s.get("cat").or(s.get("xVal"))), "val": data(s.get("val").or(s.get("yVal"))),
            "color": s.at("spPr/solidFill").or(s.at("spPr/ln/solidFill")).and_then(|f| f.kids.first()).and_then(|c| c.attr("val")).map(|v| if v.len() == 6 { v.to_string() } else { v.strip_prefix("accent").and_then(|i| i.parse::<usize>().ok()).and_then(|i| theme.get(i + 3)).cloned().unwrap_or_default() })})).collect::<Vec<_>>()})
}

/// What calamine reads: values and formulas, no looks but for dates.
fn foreign(path: &Path, flat: bool) -> Result<String, String> {
    let mut wb = open_workbook_auto(path).map_err(|e| format!("Couldn't read the workbook: {e}"))?;
    let mut sheets = vec![];
    for name in wb.sheet_names().to_vec() {
        let Ok(range) = wb.worksheet_range(&name) else { continue }; // chart sheets and the like
        let (r0, c0) = range.start().map(|s| (s.0 as usize, s.1 as usize)).unwrap_or((0, 0));
        let (mut rows, mut styles, mut formulas) = (vec![vec![]; r0], vec![vec![]; r0], Map::new());
        let mut cut = false;
        for r in range.rows() {
            if rows.len() >= MAX_ROWS { cut = true; break; }
            let (mut vals, mut st) = (vec![Value::Null; c0], vec![Value::Null; c0]);
            for d in r {
                let mut s = 0;
                vals.push(match d {
                    Data::Empty => Value::Null,
                    Data::String(t) => json!(t),
                    Data::Float(f) => number(*f),
                    Data::Int(i) => json!(i),
                    Data::Bool(b) => json!(b),
                    Data::DateTime(t) if flat => iso(t.as_f64()).map(|d| json!(d)).unwrap_or(json!(t.as_f64())),
                    Data::DateTime(t) => { let f = t.as_f64(); s = if f.fract() == 0.0 { 1 } else if f < 1.0 { 3 } else { 2 }; json!(f) }
                    Data::DateTimeIso(t) | Data::DurationIso(t) => json!(t),
                    Data::Error(e) => json!(e.to_string()),
                });
                st.push(json!(s));
            }
            while vals.last() == Some(&Value::Null) { vals.pop(); st.pop(); }
            rows.push(vals);
            styles.push(st);
        }
        if let Ok(f) = wb.worksheet_formula(&name) {
            for (r, c, t) in f.used_cells().filter(|c| !c.2.is_empty()) {
                let s = f.start().unwrap_or((0, 0));
                formulas.insert(format!("{},{}", s.0 as usize + r, s.1 as usize + c), json!(t.trim_start_matches("of:").trim_start_matches('=')));
            }
        }
        let mut o = json!({"name": name, "rows": rows});
        if cut { o["truncated"] = json!(true); }
        // OpenDocument writes formulas in its own way ([.A1]); only the values come along.
        if !flat { o["s"] = json!(styles); o["f"] = if crate::ext(path) == "ods" { json!({}) } else { json!(formulas) }; }
        sheets.push(o);
    }
    Ok(json!({"sheets": sheets, "looks": [{}, {"nf": "yyyy-mm-dd"}, {"nf": "yyyy-mm-dd hh:mm"}, {"nf": "hh:mm:ss"}], "loose": true}).to_string())
}

// -- writing -------------------------------------------------------------------------------------

/// Functions newer than the file format: Excel wants them marked.
const NEWER: [&str; 42] = ["IFS", "SWITCH", "XLOOKUP", "XMATCH", "CONCAT", "TEXTJOIN", "MAXIFS", "MINIFS", "FILTER", "SORT", "SORTBY", "UNIQUE", "SEQUENCE", "RANDARRAY", "LET", "LAMBDA", "TEXTBEFORE", "TEXTAFTER", "TEXTSPLIT", "VSTACK", "HSTACK",
    "TAKE", "DROP", "CHOOSECOLS", "CHOOSEROWS", "TOCOL", "TOROW", "WRAPROWS", "WRAPCOLS", "EXPAND", "STDEV.S", "STDEV.P", "VAR.S", "VAR.P", "RANK.EQ", "RANK.AVG", "PERCENTILE.INC", "PERCENTILE.EXC", "QUARTILE.INC", "QUARTILE.EXC", "MODE.SNGL", "IFNA"];
fn marked(f: &str) -> String {
    scan(f, &mut |t| match t {
        Tok::Func(n) if NEWER.contains(&n.to_uppercase().as_str()) => Some(format!("{}{n}", if matches!(n.to_uppercase().as_str(), "FILTER" | "SORT") { "_xlfn._xlws." } else { "_xlfn." })),
        _ => None,
    })
}

const FONT: [&str; 15] = ["b", "i", "strike", "condense", "extend", "outline", "shadow", "u", "vertAlign", "sz", "color", "name", "family", "charset", "scheme"];

/// The page's new looks, each an old format with changes, added to styles.xml; their numbers.
fn restyle(x: &mut String, want: &[Value]) -> Vec<usize> {
    let mut nums = vec![];
    // Adds to a list of the file, or finds the same thing there.
    fn put(x: &mut String, list: &str, item: String) -> usize {
        let t = parse(x);
        let Some(l) = t.find(list) else {
            let at = Tags(x, 0).find(|t| t.name == "styleSheet").map(|t| t.end).unwrap_or(0);
            x.insert_str(at, &format!("<{list} count=\"1\">{item}</{list}>"));
            return 0;
        };
        if let Some(i) = l.kids.iter().position(|k| x[k.span.0..k.span.1] == item) { return i; }
        let n = l.kids.len();
        let raw = &x[l.span.0..l.span.1];
        let open = Tags(raw, 0).next().map(|t| t.end).unwrap_or(0);
        let tag = format!("<{list}{} count=\"{}\">", others(&raw[..open], &["count"]), n + 1);
        let body = if raw[..open].ends_with("/>") { String::new() } else { raw[open..raw.rfind("</").unwrap_or(raw.len())].to_string() };
        let new = format!("{tag}{body}{item}</{list}>");
        x.replace_range(l.span.0..l.span.1, &new);
        n
    }
    for w in want {
        let t = parse(x);
        let nth = |l: &str, i: usize| t.find(l).and_then(|l| l.kids.get(i));
        let raw = |n: &Node| x[n.span.0..n.span.1].to_string();
        let set = &w["set"];
        let Some(base) = nth("cellXfs", w["base"].as_u64().unwrap_or(0) as usize) else { nums.push(0); continue };
        let mut ids: BTreeMap<&str, usize> = ["numFmtId", "fontId", "fillId", "borderId", "xfId"].iter().map(|k| (*k, base.num(k) as usize)).collect();
        let kids: Vec<(String, String)> = base.kids.iter().map(|k| (k.name.clone(), raw(k))).collect();
        let mut align: Vec<(String, String)> = base.get("alignment").map(|a| a.attrs.clone()).unwrap_or_default();
        let has = |ks: &[&str]| ks.iter().any(|k| set.get(k).is_some());
        let old = |l: &str, id: &str| nth(l, base.num(id) as usize).map(|n| n.kids.iter().map(|k| (k.name.clone(), raw(k))).collect::<Vec<_>>()).unwrap_or_default();
        let (mut font, mut border) = (old("fonts", "fontId"), old("borders", "borderId"));
        let most = t.find("numFmts").map(|l| l.kids.iter().map(|n| n.num("numFmtId") as usize).max().unwrap_or(0)).unwrap_or(0);
        let known = set["nf"].as_str().and_then(|c| FORMATS.iter().find(|f| f.1 == c && f.0 != 14 && f.0 != 22).map(|f| f.0 as usize).or(t.find("numFmts").and_then(|l| l.kids.iter().find(|n| n.attr("formatCode") == Some(c))).map(|n| n.num("numFmtId") as usize)));

        if has(&["b", "i", "u", "st", "color", "size", "font"]) {
            let mut swap = |k: &str, v: String| { font.retain(|f| f.0 != k); if !v.is_empty() { font.push((k.into(), v)); } };
            for (k, t) in [("b", "b"), ("i", "i"), ("u", "u"), ("st", "strike")] { if let Some(v) = set[k].as_bool() { swap(t, if v { format!("<{t}/>") } else { String::new() }); } }
            if let Some(c) = set["color"].as_str() { swap("color", if c.is_empty() { "<color theme=\"1\"/>".into() } else { format!("<color rgb=\"FF{}\"/>", esc(c)) }); }
            if let Some(s) = set["size"].as_f64() { swap("sz", format!("<sz val=\"{s}\"/>")); }
            if let Some(f) = set["font"].as_str() { swap("name", format!("<name val=\"{}\"/>", esc(f))); swap("scheme", String::new()); swap("family", String::new()); }
            font.sort_by_key(|f| FONT.iter().position(|k| *k == f.0));
            ids.insert("fontId", put(x, "fonts", format!("<font>{}</font>", font.into_iter().map(|f| f.1).collect::<String>())));
        }
        if let Some(c) = set["fill"].as_str() {
            ids.insert("fillId", if c.is_empty() { 0 } else { put(x, "fills", format!("<fill><patternFill patternType=\"solid\"><fgColor rgb=\"FF{}\"/><bgColor indexed=\"64\"/></patternFill></fill>", esc(c))) });
        }
        if let Some(b) = set["bd"].as_object() {
            for (side, v) in b {
                border.retain(|k| k.0 != *side && !(side == "left" && k.0 == "start") && !(side == "right" && k.0 == "end"));
                border.push((side.clone(), v[0].as_str().map(|s| format!("<{side} style=\"{}\"><color rgb=\"FF{}\"/></{side}>", esc(s), esc(v[1].as_str().unwrap_or("000000")))).unwrap_or(format!("<{side}/>"))));
            }
            border.sort_by_key(|k| ["start", "left", "end", "right", "top", "bottom", "diagonal", "vertical", "horizontal"].iter().position(|s| *s == k.0));
            ids.insert("borderId", put(x, "borders", format!("<border>{}</border>", border.into_iter().map(|b| b.1).collect::<String>())));
        }
        if let Some(c) = set["nf"].as_str() {
            ids.insert("numFmtId", if c.is_empty() { 0 } else if let Some(id) = known { id } else { let id = most.max(163) + 1; put(x, "numFmts", format!("<numFmt numFmtId=\"{id}\" formatCode=\"{}\"/>", safe(c))); id });
        }
        for (k, a) in [("h", "horizontal"), ("v", "vertical")] { if let Some(v) = set[k].as_str() { align.retain(|x| x.0 != a); if !v.is_empty() { align.push((a.into(), v.into())); } } }
        if let Some(v) = set["wrap"].as_bool() { align.retain(|x| x.0 != "wrapText"); if v { align.push(("wrapText".into(), "1".into())); } }
        if let Some(v) = set["ind"].as_f64() { align.retain(|x| x.0 != "indent"); if v > 0.0 { align.push(("indent".into(), v.to_string())); } }
        let a: String = align.iter().map(|a| format!(" {}=\"{}\"", a.0, esc(&a.1))).collect();
        let inner = (if a.is_empty() { String::new() } else { format!("<alignment{a}/>") }) + &kids.iter().filter(|k| k.0 != "alignment").map(|k| k.1.as_str()).collect::<String>();
        let xf = format!("<xf{} applyNumberFormat=\"1\" applyFont=\"1\" applyFill=\"1\" applyBorder=\"1\" applyAlignment=\"1\">{inner}</xf>", ids.iter().map(|(k, v)| format!(" {k}=\"{v}\"")).collect::<String>());
        nums.push(put(x, "cellXfs", xf));
    }
    nums
}

/// A new workbook with one empty sheet, for what has no file to start from.
fn blank(at: &Path) -> Result<Package, String> {
    let ct = "application/vnd.openxmlformats-officedocument.spreadsheetml";
    let ns = "http://schemas.openxmlformats.org/package/2006";
    let mut z = zip::ZipWriter::new(File::create(at).map_err(|e| format!("Couldn't save: {e}"))?);
    for (n, s) in [
        ("[Content_Types].xml", format!("<Types xmlns=\"{ns}/content-types\"><Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/><Default Extension=\"xml\" ContentType=\"application/xml\"/><Override PartName=\"/xl/workbook.xml\" ContentType=\"{ct}.sheet.main+xml\"/><Override PartName=\"/xl/styles.xml\" ContentType=\"{ct}.styles+xml\"/></Types>")),
        ("_rels/.rels", format!("<Relationships xmlns=\"{ns}/relationships\"><Relationship Id=\"rId1\" Type=\"{REL}/officeDocument\" Target=\"xl/workbook.xml\"/></Relationships>")),
        ("xl/workbook.xml", format!("<workbook xmlns=\"{MAIN}\" xmlns:r=\"{REL}\"><bookViews><workbookView/></bookViews><sheets></sheets></workbook>")),
        ("xl/_rels/workbook.xml.rels", format!("<Relationships xmlns=\"{ns}/relationships\"><Relationship Id=\"rId1\" Type=\"{REL}/styles\" Target=\"styles.xml\"/></Relationships>")),
        ("xl/styles.xml", format!("<styleSheet xmlns=\"{MAIN}\"><fonts count=\"1\"><font><sz val=\"11\"/><color theme=\"1\"/><name val=\"Calibri\"/><family val=\"2\"/></font></fonts><fills count=\"2\"><fill><patternFill patternType=\"none\"/></fill><fill><patternFill patternType=\"gray125\"/></fill></fills><borders count=\"1\"><border><left/><right/><top/><bottom/><diagonal/></border></borders><cellStyleXfs count=\"1\"><xf numFmtId=\"0\" fontId=\"0\" fillId=\"0\" borderId=\"0\"/></cellStyleXfs><cellXfs count=\"1\"><xf numFmtId=\"0\" fontId=\"0\" fillId=\"0\" borderId=\"0\" xfId=\"0\"/></cellXfs><cellStyles count=\"1\"><cellStyle name=\"Normal\" xfId=\"0\" builtinId=\"0\"/></cellStyles></styleSheet>")),
    ] {
        z.start_file(n, zip::write::SimpleFileOptions::default()).map_err(|e| e.to_string())?;
        z.write_all((DECL.to_string() + &s).as_bytes()).map_err(|e| e.to_string())?;
    }
    z.finish().map_err(|e| e.to_string())?;
    Package::open(at)
}

/// Cells and rows as the page left them.
fn rows_xml(s: &Value, g: &Grid, nums: &dyn Fn(&Value) -> usize, words: &[String]) -> String {
    let old: HashMap<usize, &Row> = g.rows.iter().map(|r| (r.r, r)).collect();
    let mut cells: HashMap<(usize, usize), &Cell> = HashMap::new();
    let mut shared = HashMap::new();
    let mut repeated: HashMap<(usize, usize), String> = HashMap::new();
    for r in &g.rows { for c in &r.cells {
        cells.insert((r.r, c.c), c);
        // Formulas kept once for many cells are written out: the cell that holds them may move or go.
        if c.inner.contains("shared") { if let (_, Some(f), _) = decode(c, r.r, words, &mut shared) { repeated.insert((r.r, c.c), f); } }
    } }
    let p = &g.p;
    let mut out = format!("<{p}sheetData>");
    for row in s["rows"].as_array().map(|r| r.as_slice()).unwrap_or(&[]) {
        let r = row["r"].as_u64().unwrap_or(0) as usize;
        let was = row["o"].as_u64().and_then(|o| old.get(&(o as usize)));
        out += &format!("<{p}row r=\"{}\"{}", r + 1, was.map(|w| others(w.tag, &["r", "spans", "hidden", if row.get("h").is_some() { "ht" } else { "" }, if row.get("h").is_some() { "customHeight" } else { "" }])).unwrap_or_default());
        if let Some(h) = row["h"].as_f64() { out += &format!(" ht=\"{h}\" customHeight=\"1\""); }
        if row["hid"] == json!(true) { out += " hidden=\"1\""; }
        out += ">";
        for c in row["c"].as_array().map(|c| c.as_slice()).unwrap_or(&[]) {
            let col = c[0].as_u64().unwrap_or(0) as usize;
            let st = nums(&c[1]);
            let head = format!("<{p}c r=\"{}\"{}", name(r, col), if st > 0 { format!(" s=\"{st}\"") } else { String::new() });
            let formula = |f: &str| format!("<{p}f>{}</{p}f>", safe(&marked(f)));
            // [column, look, row, column]: as in the file. [column, look, null, null, value, formula]: new.
            if let Some(key) = c[2].as_u64().zip(c[3].as_u64()).map(|(a, b)| (a as usize, b as usize)) {
                let Some(o) = cells.get(&key) else { out += &(head + "/>"); continue };
                let mut inner = o.inner.to_string();
                if let Some(f) = repeated.get(&key) { let v = inner.find(&format!("<{p}v")).map(|i| inner[i..].to_string()).unwrap_or_default(); inner = formula(f) + &v; }
                else if key != (r, col) && inner.contains("ref=") { let (dr, dc) = (r as i64 - key.0 as i64, col as i64 - key.1 as i64); inner = rewrite(&inner, &["ref"], &[], &|a, _| Some(translate(a, dr, dc))); }
                out += &format!("{head}{}>{inner}</{p}c>", others(o.tag, &["r", "s"]));
                continue;
            }
            let f = c[5].as_str();
            let v = match &c[4] {
                Value::Number(n) => (String::new(), format!("<{p}v>{n}</{p}v>")),
                Value::Bool(b) => (" t=\"b\"".into(), format!("<{p}v>{}</{p}v>", *b as u8)),
                Value::String(t) if ["#N/A", "#DIV/0!", "#REF!", "#VALUE!", "#NAME?", "#NUM!", "#NULL!"].contains(&t.as_str()) => (" t=\"e\"".to_string(), format!("<{p}v>{t}</{p}v>")),
                Value::String(t) if f.is_some() => (" t=\"str\"".into(), format!("<{p}v>{}</{p}v>", safe(t))),
                Value::String(t) if !t.is_empty() => (" t=\"inlineStr\"".into(), format!("<{p}is><{p}t xml:space=\"preserve\">{}</{p}t></{p}is>", safe(t))),
                _ => (String::new(), String::new()),
            };
            let inner = f.map(formula).unwrap_or_default() + &v.1;
            out += &if inner.is_empty() { head + "/>" } else { format!("{head}{}>{inner}</{p}c>", v.0) };
        }
        out += &format!("</{p}row>");
    }
    out + &format!("</{p}sheetData>")
}

fn n(v: &Value) -> i64 {
    v.as_i64().or(v.as_f64().map(|f| f as i64)).unwrap_or(0)
}
fn range(b: &Value) -> String {
    let (a, z) = (name(n(&b[0]) as usize, n(&b[1]) as usize), name(n(&b[2]) as usize, n(&b[3]) as usize));
    if a == z { a } else { format!("{a}:{z}") }
}

/// The rest of a sheet as the page left it.
fn frame_set(f: &mut Frame, s: &Value, p: &str, nums: &dyn Fn(&Value) -> usize) {
    if let Some(l) = s["cols"].as_array() {
        let c: String = l.iter().map(|c| format!("<{p}col min=\"{}\" max=\"{}\" width=\"{}\"{}{}{}/>", n(&c[0]) + 1, n(&c[1]) + 1, c[2].as_f64().unwrap_or(8.43), if c[2].is_null() { "" } else { " customWidth=\"1\"" },
            if c[3] == json!(true) { " hidden=\"1\"" } else { "" }, if c[4].is_null() { String::new() } else { format!(" style=\"{}\"", nums(&c[4])) }) .replace("/>", &format!("{}/>", c[5].as_str().unwrap_or("")))).collect();
        f.set(&SHEET, "cols", if c.is_empty() { c } else { format!("<{p}cols>{c}</{p}cols>") });
    }
    if let Some(l) = s["merges"].as_array() {
        f.set(&SHEET, "mergeCells", if l.is_empty() { String::new() } else { format!("<{p}mergeCells count=\"{}\">{}</{p}mergeCells>", l.len(), l.iter().map(|b| format!("<{p}mergeCell ref=\"{}\"/>", range(b))).collect::<String>()) });
    }
    if let Some(x) = s.get("filter") {
        let cols: String = x["cols"].as_object().map(|c| {
            let mut l: Vec<(i64, String)> = c.iter().filter_map(|(k, v)| v.as_array().map(|v| (k.parse().unwrap_or(0), format!("<{p}filterColumn colId=\"{k}\"><{p}filters{}>{}</{p}filters></{p}filterColumn>",
                if v.contains(&json!("")) { " blank=\"1\"" } else { "" }, v.iter().filter(|v| **v != json!("")).map(|v| format!("<{p}filter val=\"{}\"/>", safe(v.as_str().unwrap_or("")))).collect::<String>())))).collect();
            l.sort();
            l.into_iter().map(|x| x.1).collect()
        }).unwrap_or_default();
        f.set(&SHEET, "autoFilter", if x.is_null() { String::new() } else { format!("<{p}autoFilter ref=\"{}\">{cols}</{p}autoFilter>", range(&x["box"])) });
        f.set(&SHEET, "sortState", String::new());
    }
    if let Some(z) = s["freeze"].as_array() {
        let (r, c) = (n(&z[0]), n(&z[1]));
        let pane = if r + c == 0 { String::new() } else {
            let side = if r > 0 && c > 0 { "bottomRight" } else if r > 0 { "bottomLeft" } else { "topRight" };
            format!("<{p}pane{}{} topLeftCell=\"{}\" activePane=\"{side}\" state=\"frozen\"/><{p}selection pane=\"{side}\"/>", if c > 0 { format!(" xSplit=\"{c}\"") } else { String::new() }, if r > 0 { format!(" ySplit=\"{r}\"") } else { String::new() }, name(r as usize, c as usize))
        };
        let grid = if s["grid"] == json!(false) { " showGridLines=\"0\"" } else { "" };
        let at = f.get("sheetViews").and_then(|v| Tags(v, 0).find(|t| t.name == "sheetView").map(|t| others(t.raw, &["showGridLines", "topLeftCell", "tabSelected"]))).unwrap_or(" workbookViewId=\"0\"".into());
        f.set(&SHEET, "sheetViews", format!("<{p}sheetViews><{p}sheetView{grid}{at}>{pane}</{p}sheetView></{p}sheetViews>"));
    }
}

/// Moves what refers to cells along with them, in a part that isn't cells.
fn follow(x: &str, ops: &[Op], own: &str) -> String {
    if ops.is_empty() { return x.into(); }
    rewrite(x, &["ref", "sqref", "activeCell", "topLeftCell"], &["formula", "formula1", "formula2", "f", "sqref"], &|v, place| {
        if !place { return Some(after(ops, own, v)); }
        let l: Vec<String> = v.split_whitespace().map(|r| after(ops, own, r)).filter(|r| !r.contains('#')).collect();
        (!l.is_empty()).then(|| l.join(" "))
    })
}

fn chart_xml(c: &Value) -> String {
    let kind = c["kind"].as_str().unwrap_or("col");
    let cache = |v: &Value, words: bool| {
        let l = v["l"].as_array().map(|l| l.as_slice()).unwrap_or(&[]);
        let pts: String = l.iter().enumerate().filter(|(_, v)| words || v.is_number()).map(|(i, v)| format!("<c:pt idx=\"{i}\"><c:v>{}</c:v></c:pt>", safe(&v.as_str().map(String::from).unwrap_or(if v.is_null() { String::new() } else { v.to_string() })))).collect();
        let (r, k) = if words { ("strRef", "strCache") } else { ("numRef", "numCache") };
        format!("<c:{r}><c:f>{}</c:f><c:{k}>{}<c:ptCount val=\"{}\"/>{pts}</c:{k}></c:{r}>", safe(v["ref"].as_str().unwrap_or("")), if words { "" } else { "<c:formatCode>General</c:formatCode>" }, l.len())
    };
    let line = kind == "line";
    let sers: String = c["series"].as_array().map(|l| l.iter().enumerate().map(|(i, s)| {
        let fill = format!("<a:solidFill><a:schemeClr val=\"accent{}\"/></a:solidFill>", i % 6 + 1);
        format!("<c:ser><c:idx val=\"{i}\"/><c:order val=\"{i}\"/>{}{}{}{}{}{}</c:ser>", if s["name"].is_null() { String::new() } else { format!("<c:tx>{}</c:tx>", cache(&s["name"], true)) },
            if kind == "pie" { String::new() } else if line { format!("<c:spPr><a:ln w=\"28575\">{fill}</a:ln></c:spPr><c:marker><c:symbol val=\"none\"/></c:marker>") } else { format!("<c:spPr>{fill}</c:spPr>") },
            if matches!(kind, "col" | "bar") { "<c:invertIfNegative val=\"0\"/>" } else { "" },
            if s["cat"].is_null() { String::new() } else { format!("<c:cat>{}</c:cat>", cache(&s["cat"], true)) }, format!("<c:val>{}</c:val>", cache(&s["val"], false)), if line { "<c:smooth val=\"0\"/>" } else { "" })
    }).collect()).unwrap_or_default();
    let axes = if kind == "pie" { String::new() } else {
        let (a, b) = if kind == "bar" { ("l", "b") } else { ("b", "l") };
        format!("<c:catAx><c:axId val=\"111\"/><c:scaling><c:orientation val=\"{}\"/></c:scaling><c:delete val=\"0\"/><c:axPos val=\"{a}\"/><c:numFmt formatCode=\"General\" sourceLinked=\"1\"/><c:majorTickMark val=\"none\"/><c:minorTickMark val=\"none\"/><c:tickLblPos val=\"nextTo\"/><c:crossAx val=\"222\"/><c:crosses val=\"autoZero\"/></c:catAx><c:valAx><c:axId val=\"222\"/><c:scaling><c:orientation val=\"minMax\"/></c:scaling><c:delete val=\"0\"/><c:axPos val=\"{b}\"/><c:majorGridlines><c:spPr><a:ln w=\"9525\"><a:solidFill><a:srgbClr val=\"D9D9D9\"/></a:solidFill></a:ln></c:spPr></c:majorGridlines><c:numFmt formatCode=\"General\" sourceLinked=\"1\"/><c:majorTickMark val=\"none\"/><c:minorTickMark val=\"none\"/><c:tickLblPos val=\"nextTo\"/><c:crossAx val=\"111\"/><c:crosses val=\"{}\"/></c:valAx>",
            if kind == "bar" { "maxMin" } else { "minMax" }, if kind == "bar" { "max" } else { "autoZero" })
    };
    let ids = "<c:axId val=\"111\"/><c:axId val=\"222\"/>";
    let plot = match kind {
        "pie" => format!("<c:pieChart><c:varyColors val=\"1\"/>{sers}<c:firstSliceAng val=\"0\"/></c:pieChart>"),
        "line" => format!("<c:lineChart><c:grouping val=\"standard\"/><c:varyColors val=\"0\"/>{sers}<c:marker val=\"1\"/>{ids}</c:lineChart>"),
        "area" => format!("<c:areaChart><c:grouping val=\"standard\"/><c:varyColors val=\"0\"/>{sers}{ids}</c:areaChart>"),
        k => format!("<c:barChart><c:barDir val=\"{}\"/><c:grouping val=\"clustered\"/><c:varyColors val=\"0\"/>{sers}<c:gapWidth val=\"80\"/>{ids}</c:barChart>", if k == "bar" { "bar" } else { "col" }),
    };
    let title = c["title"].as_str().filter(|t| !t.is_empty()).map(|t| format!("<c:title><c:tx><c:rich><a:bodyPr/><a:p><a:r><a:rPr lang=\"en-US\" sz=\"1400\"/><a:t>{}</a:t></a:r></a:p></c:rich></c:tx><c:overlay val=\"0\"/></c:title><c:autoTitleDeleted val=\"0\"/>", safe(t))).unwrap_or("<c:autoTitleDeleted val=\"1\"/>".into());
    let many = kind == "pie" || c["series"].as_array().map_or(0, Vec::len) > 1;
    format!("{DECL}<c:chartSpace xmlns:c=\"http://schemas.openxmlformats.org/drawingml/2006/chart\" xmlns:a=\"http://schemas.openxmlformats.org/drawingml/2006/main\" xmlns:r=\"{REL}\"><c:roundedCorners val=\"0\"/><c:chart>{title}<c:plotArea><c:layout/>{plot}{axes}</c:plotArea>{}<c:plotVisOnly val=\"1\"/><c:dispBlanksAs val=\"gap\"/></c:chart></c:chartSpace>",
        if many { "<c:legend><c:legendPos val=\"b\"/><c:overlay val=\"0\"/></c:legend>" } else { "" })
}

/// Charts and pictures: the ones that stay, where they are now, and new charts.
fn draw(p: &mut Package, part: &str, f: &mut Frame, pre: &str, list: &[Value]) {
    let end = |k: &str, v: &Value| format!("<xdr:{k}><xdr:col>{}</xdr:col><xdr:colOff>{}</xdr:colOff><xdr:row>{}</xdr:row><xdr:rowOff>{}</xdr:rowOff></xdr:{k}>", n(&v[0]), (v[1].as_f64().unwrap_or(0.0) * EMU) as i64, n(&v[2]), (v[3].as_f64().unwrap_or(0.0) * EMU) as i64);
    let have = p.rels(part).into_iter().find(|r| r.kind == "drawing").map(|r| r.to);
    let file = have.clone().unwrap_or_else(|| p.free("xl/drawings", "mieruDrawing"));
    let old = have.as_ref().and_then(|h| p.text(h));
    let tree = old.as_deref().map(parse);
    let kids = tree.as_ref().and_then(|t| t.kids.first()).map(|r| r.kids.as_slice()).unwrap_or(&[]);
    if have.is_none() {
        if !list.iter().any(|d| d.get("chart").is_some()) { return; }
        p.kind(&file, "drawing");
        p.link(part, "mieruDrawing", "drawing", &format!("/{file}"));
        f.set(&SHEET, "drawing", format!("<{pre}drawing xmlns:r=\"{REL}\" r:id=\"mieruDrawing\"/>"));
    }
    let mut body = String::new();
    for (i, d) in list.iter().enumerate() {
        if let Some(k) = d["i"].as_u64() {
            let (Some(k), Some(src)) = (kids.get(k as usize), old.as_ref()) else { continue };
            let mut raw = src[k.span.0..k.span.1].to_string();
            for e in ["to", "from"] {
                if let (Some(v), Some(x)) = (d.get(e).filter(|v| v.is_array()), k.get(e)) { raw.replace_range(x.span.0 - k.span.0..x.span.1 - k.span.0, &end(e, v)); }
            }
            body += &raw;
        } else {
            let c = p.free("xl/charts", "mieruChart");
            p.change.insert(c.clone(), chart_xml(&d["chart"]));
            p.kind(&c, "drawingml.chart");
            let id = format!("mieru{}", c.trim_start_matches("xl/charts/mieruChart").trim_end_matches(".xml"));
            p.link(&file, &id, "chart", &format!("/{c}"));
            body += &format!("<xdr:twoCellAnchor>{}{}<xdr:graphicFrame macro=\"\"><xdr:nvGraphicFramePr><xdr:cNvPr id=\"{}\" name=\"Chart {}\"/><xdr:cNvGraphicFramePr/></xdr:nvGraphicFramePr><xdr:xfrm><a:off x=\"0\" y=\"0\"/><a:ext cx=\"0\" cy=\"0\"/></xdr:xfrm><a:graphic><a:graphicData uri=\"http://schemas.openxmlformats.org/drawingml/2006/chart\"><c:chart xmlns:c=\"http://schemas.openxmlformats.org/drawingml/2006/chart\" xmlns:r=\"{REL}\" r:id=\"{id}\"/></a:graphicData></a:graphic></xdr:graphicFrame><xdr:clientData/></xdr:twoCellAnchor>",
                end("from", &d["from"]), end("to", &d["to"]), 9000 + i, i + 1);
        }
    }
    let ns = "xmlns:xdr=\"http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing\" xmlns:a=\"http://schemas.openxmlformats.org/drawingml/2006/main\"";
    p.change.insert(file, match (&old, kids.first(), kids.last()) {
        (Some(o), Some(a), Some(b)) => {
            // Anchors are written with the prefix xdr: a file that uses another gets the names it needs.
            let head = &o[..a.span.0];
            let head = if head.contains("xmlns:xdr=") { head.to_string() } else { let at = head.rfind('>').unwrap_or(0); format!("{} {}{}", &head[..at], ns.split(" xmlns:a").next().unwrap_or(""), &head[at..]) };
            let head = if head.contains("xmlns:a=") { head } else { let at = head.rfind('>').unwrap_or(0); format!("{} xmlns:a=\"http://schemas.openxmlformats.org/drawingml/2006/main\"{}", &head[..at], &head[at..]) };
            format!("{head}{body}{}", &o[b.span.1..])
        }
        _ => format!("{DECL}<xdr:wsDr {ns}>{body}</xdr:wsDr>"),
    });
}

/// `base`: the file as it was read, or None for a new one.
pub fn write(base: Option<&Path>, input: &str, out: &Path) -> Result<String, String> {
    let mut v: Value = serde_json::from_str(input).map_err(|e| format!("The grid could not be read: {e}"))?;
    // The editor's own message holds it under "book": handed over as it came, no number is written twice.
    if v["book"].is_object() { v = v["book"].take(); }
    let scratch = out.with_extension("mieru-base");
    let mut p = match base { Some(b) => Package::open(b)?, None => { let p = blank(&scratch); let _ = std::fs::remove_file(&scratch); p? } };
    let before = p.reach();
    let book = p.book()?;
    let (tree, list) = listed(&mut p, &book)?;
    let links = p.rels(&book);
    let ops = ops(&v["ops"]);
    let sheets = v["sheets"].as_array().filter(|s| !s.is_empty()).ok_or("There is nothing to save.")?;

    // Looks: numbers past the file's own are new.
    let styles = links.iter().find(|r| r.kind == "styles").map(|r| r.to.clone());
    let mut sx = styles.as_ref().and_then(|s| p.text(s)).unwrap_or_default();
    let own = if base.is_none() { 0 } else { parse(&sx).find("cellXfs").map_or(1, |l| l.kids.len()) };
    let new = restyle(&mut sx, v["styles"].as_array().map(|s| s.as_slice()).unwrap_or(&[]));
    if let (Some(f), false) = (styles, new.is_empty()) { p.change.insert(f, sx); }
    let nums = |s: &Value| s.as_u64().map(|s| s as usize).map(|s| if s < own { s } else { new.get(s - own).copied().unwrap_or(0) }).unwrap_or(0);
    let words = links.iter().find(|r| r.kind == "sharedStrings").and_then(|r| p.text(&r.to)).map(|x| strings(&x)).unwrap_or_default();

    let from = |s: &Value| s["from"].as_u64().map(|i| i as usize).filter(|i| *i < list.len());
    let whole = sheets.len() == list.len() && sheets.iter().enumerate().all(|(i, s)| from(s) == Some(i) && s["copy"] != json!(true));
    let mut names = String::new();
    let mut id = tree.find("sheets").map(|s| s.kids.iter().map(|k| k.num("sheetId") as usize).max().unwrap_or(0)).unwrap_or(0);
    let folder = book.rsplit_once('/').map(|x| x.0.to_string() + "/").unwrap_or_default();
    for s in sheets {
        let was = from(s).map(|i| &list[i]);
        let copy = s["copy"] == json!(true);
        let title: String = s["name"].as_str().unwrap_or("Sheet").chars().filter(|c| !"[]:*?/\\".contains(*c)).take(31).collect();
        let (part, rid) = match was {
            Some(w) if !copy => (w.part.clone(), w.rid.clone()),
            _ => {
                let f = p.free(&format!("{folder}worksheets"), "mieruSheet");
                let rid = format!("mieru{}", f.rsplit("mieruSheet").next().unwrap_or("1").trim_end_matches(".xml"));
                p.kind(&f, "spreadsheetml.worksheet");
                p.link(&book, &rid, "worksheet", &format!("/{f}"));
                (f, rid)
            }
        };
        let old_id = was.filter(|_| !copy).and_then(|w| tree.find("sheets")?.kids.iter().find(|k| k.attrs.iter().any(|a| a.0.ends_with(":id") && a.1 == w.rid)).map(|k| k.num("sheetId") as usize));
        let sid = old_id.unwrap_or_else(|| { id += 1; id });
        let state = s["state"].as_str().filter(|s| !s.is_empty()).map(|s| format!(" state=\"{}\"", esc(s))).unwrap_or_default();
        names += &format!("<sheet name=\"{}\" sheetId=\"{sid}\"{state} xmlns:r=\"{REL}\" r:id=\"{rid}\"/>", safe(if title.is_empty() { "Sheet" } else { &title }));
        if was.is_some_and(|w| w.kind != "worksheet") { continue; }
        let same = s["same"] == json!(true);
        if same && ops.is_empty() && whole { continue; }

        let src = was.and_then(|w| p.text(&w.part)).unwrap_or(format!("{DECL}<worksheet xmlns=\"{MAIN}\" xmlns:r=\"{REL}\"><sheetData/></worksheet>"));
        let g = grid(&src);
        let own = was.map(|w| w.name.clone()).unwrap_or(title.clone());
        // A copy lived under the first one's name until it was made, and under its own since.
        let made = if copy { (s["at"].as_u64().unwrap_or(0) as usize).min(ops.len()) } else { ops.len() };
        let frame = follow(&g.frame, &ops[..made], &own);
        let frame = if copy { follow(&frame, &ops[made..], s["as"].as_str().unwrap_or(&title)) } else { frame };
        let mut f = Frame::new(&frame).ok_or("One of the sheets can't be written to.")?;
        if copy || !whole { if let Some(x) = f.get("sheetViews") { let x = x.replace(" tabSelected=\"1\"", "").replace(" tabSelected=\"true\"", ""); f.set(&SHEET, "sheetViews", x); } }
        // A copy leaves behind what belongs to the first alone.
        if copy { for k in ["drawing", "legacyDrawing", "legacyDrawingHF", "picture", "oleObjects", "controls", "tableParts", "AlternateContent", "extLst"] { f.set(&SHEET, k, String::new()); }
            let h = f.get("hyperlinks").map(|h| h.contains(":id=")); if h == Some(true) { f.set(&SHEET, "hyperlinks", String::new()); }
            if let Some(x) = f.get("pageSetup").map(|x| rewrite(x, &["r:id"], &[], &|_, _| None)) { f.set(&SHEET, "pageSetup", x); } }
        let cells = if same { let a = src.find(&format!("<{}sheetData", g.p)).unwrap_or(0); let b = src.find(&format!("</{}sheetData>", g.p)).map(|b| b + g.p.len() + 12); b.map(|b| src[a..b].to_string()).unwrap_or(format!("<{}sheetData/>", g.p)) }
            else { f.set(&SHEET, "dimension", String::new()); frame_set(&mut f, s, &g.p, &nums); rows_xml(s, &g, &nums, &words) };
        f.set(&SHEET, "sheetData", cells);
        if let Some(d) = s["draw"].as_array() { draw(&mut p, &part, &mut f, &g.p, d); }
        p.change.insert(part.clone(), f.text());
        if copy || ops.is_empty() { continue; }
        // What lies beside the sheet: comments (and where Excel draws them) and tables.
        for r in p.rels(&part) {
            let Some(x) = p.text(&r.to) else { continue };
            let y = match r.kind.as_str() {
                "comments" | "threadedComment" | "table" => follow(&x, &ops, &own),
                "vmlDrawing" => {
                    let axis = |rows: bool, v: i64| ops.iter().fold(v, |v, o| match o { Op::Move { rows: k, sheet, at, n } if *k == rows && sheet.eq_ignore_ascii_case(&own) => moved(v, v, *at, *n).map_or(*at, |x| x.0), _ => v });
                    let one = |x: &str, t: &str, rows: bool| rewrite(x, &[], &[t], &|v, _| Some(v.trim().parse().map(|v| axis(rows, v).to_string()).unwrap_or(v.into())));
                    one(&one(&x, "Row", true), "Column", false)
                }
                _ => continue,
            };
            p.change.insert(r.to, y);
        }
    }

    let mut f = Frame::new(&p.text(&book).unwrap_or_default()).ok_or("This workbook can't be written to.")?;
    f.set(&BOOK, "sheets", format!("<sheets>{names}</sheets>"));
    // Names follow their cells; one that belonged to a sheet follows the sheet.
    let at = |i: usize| sheets.iter().position(|s| from(s) == Some(i) && s["copy"] != json!(true));
    let mut l: Vec<String> = vec![];
    if let Some(d) = tree.find("definedNames") {
        for n in &d.kids {
            let own = n.attr("localSheetId").and_then(|i| i.parse::<usize>().ok());
            let to = own.map(at);
            if to == Some(None) { continue; }
            let to = to.flatten();
            // The hidden name of a filter that was changed here is written anew below.
            if n.attr("name") == Some("_xlnm._FilterDatabase") && to.is_some_and(|i| sheets[i].get("filter").is_some()) { continue; }
            let text = after(&ops, own.and_then(|i| list.get(i)).map_or("", |s| &s.name), &n.text);
            l.push(format!("<definedName{}{}>{}</definedName>", n.attrs.iter().filter(|a| a.0 != "localSheetId").map(|a| format!(" {}=\"{}\"", a.0, esc(&a.1))).collect::<String>(), to.map(|i| format!(" localSheetId=\"{i}\"")).unwrap_or_default(), safe(&text)));
        }
    }
    for (i, s) in sheets.iter().enumerate() {
        if let Some(b) = s.get("filter").filter(|f| f.is_object()) {
            let b = &b["box"];
            let abs = |r: usize, c: usize| format!("${}${}", column(c), r + 1);
            l.push(format!("<definedName name=\"_xlnm._FilterDatabase\" localSheetId=\"{i}\" hidden=\"1\">{}{}:{}</definedName>", safe(&quoted(s["name"].as_str())), abs(n(&b[0]) as usize, n(&b[1]) as usize), abs(n(&b[2]) as usize, n(&b[3]) as usize)));
        }
    }
    f.set(&BOOK, "definedNames", if l.is_empty() { String::new() } else { format!("<definedNames>{}</definedNames>", l.concat()) });
    let calc = f.get("calcPr").and_then(|c| Tags(c, 0).next().map(|t| others(t.raw, &["fullCalcOnLoad", "calcId"]))).unwrap_or_default();
    f.set(&BOOK, "calcPr", format!("<calcPr{calc} fullCalcOnLoad=\"1\"/>"));
    if !whole { if let Some(x) = f.get("bookViews") { let mut x = x.to_string(); for k in ["activeTab", "firstSheet"] { while let Some((a, b)) = spot(&x, k) { x.replace_range(a - k.len() - 3..b + 1, ""); } } f.set(&BOOK, "bookViews", x); } }
    let text = f.text();
    // The page's sheets and names carry no prefix: a workbook that uses one is told what they are.
    let pre = Tags(&text, 0).find(|t| t.name == "workbook").map(|t| t.raw[1..].starts_with("workbook")).unwrap_or(true);
    p.change.insert(book.clone(), if pre { text } else { ["sheets", "definedNames", "calcPr"].iter().fold(text, |t, k| t.replacen(&format!("<{k}"), &format!("<{k} xmlns=\"{MAIN}\""), 1)) });

    // Every chart that reads moved cells.
    if !ops.is_empty() { for r in before.iter().filter(|r| r.contains("/charts/chart")) { if let Some(x) = p.text(r) { let y = follow(&x, &ops, ""); p.change.insert(r.clone(), y); } } }
    // Sheets no longer listed, and Excel's order of calculation, go with everything only they used.
    let kept: HashSet<String> = sheets.iter().filter(|s| s["copy"] != json!(true)).filter_map(|s| from(s).map(|i| list[i].rid.clone())).collect();
    let rf = rel_file(&book);
    if let Some(x) = p.text(&rf) {
        let mut y = String::new();
        let mut at = 0;
        for t in Tags(&x, 0).filter(|t| t.name == "Relationship" && !t.close) {
            let (id, kind) = (attr(t.raw, "Id").unwrap_or_default(), attr(t.raw, "Type").unwrap_or_default());
            if kind.ends_with("/calcChain") || list.iter().any(|l| l.rid == id) && !kept.contains(&id) { y += &x[at..t.at]; at = t.end; if !t.empty { at += x[at..].find("</Relationship>").map_or(0, |i| i + 15); } }
        }
        p.change.insert(rf, y + &x[at..]);
    }
    let now = p.reach();
    let gone: HashSet<String> = before.difference(&now).flat_map(|g| [g.clone(), rel_file(g)]).collect();
    if let Some(x) = p.text("[Content_Types].xml") {
        let mut x = x;
        for g in &gone { if let Some((a, b)) = Tags(&x, 0).find(|t| t.name == "Override" && attr(t.raw, "PartName").is_some_and(|n| n.trim_start_matches('/') == g)).map(|t| (t.at, t.end)) { x.replace_range(a..b, ""); } }
        p.change.insert("[Content_Types].xml".into(), x);
    }
    repack(&mut p.z, p.change, &[], &gone, out)?;
    Ok("{}".into())
}

#[cfg(test)]
mod tests {
    use super::*;
    use rust_xlsxwriter::*;

    fn at(name: &str) -> std::path::PathBuf {
        std::env::temp_dir().join(format!("mieru-{}-{name}.xlsx", std::process::id()))
    }
    /// A workbook with a bit of everything. `cargo test sample -- --ignored` leaves it in $OUT.
    fn sample(p: &Path) {
        let mut wb = Workbook::new();
        let head = Format::new().set_bold().set_background_color(Color::RGB(0x1F7A5C)).set_font_color(Color::White).set_border(FormatBorder::Thin);
        let money = Format::new().set_num_format("#,##0.00");
        let day = Format::new().set_num_format("dd/mm/yyyy");
        let s = wb.add_worksheet().set_name("Sales").unwrap();
        for (c, h) in ["Item", "Date", "Qty", "Price", "Total"].iter().enumerate() { s.write_with_format(0, c as u16, *h, &head).unwrap(); }
        for r in 1..=8u32 {
            s.write(r, 0, format!("Tea {r}")).unwrap();
            s.write_with_format(r, 1, 46000 + r, &day).unwrap();
            s.write(r, 2, r * 3).unwrap();
            s.write_with_format(r, 3, r as f64 * 1.25, &money).unwrap();
            s.write_formula_with_format(r, 4, Formula::new(format!("=C{0}*D{0}", r + 1)).set_result(format!("{}", r as f64 * 3.75 * r as f64)), &money).unwrap();
        }
        s.write_formula(9, 4, Formula::new("=SUM(E2:E9)").set_result("765")).unwrap();
        s.merge_range(11, 0, 11, 2, "Merged & \"quoted\"", &head).unwrap();
        s.set_freeze_panes(1, 0).unwrap();
        s.autofilter(0, 0, 8, 4).unwrap();
        s.set_column_width(0, 22).unwrap();
        s.set_row_height(11, 30).unwrap();
        s.insert_note(3, 0, &Note::new("Check this").set_author("A")).unwrap();
        s.add_conditional_format(1, 2, 8, 2, &ConditionalFormatCell::new().set_rule(ConditionalFormatCellRule::GreaterThan(10)).set_format(Format::new().set_bold())).unwrap();
        s.add_data_validation(1, 0, 8, 0, &DataValidation::new().allow_list_formula(Formula::new("=$H$2:$H$4"))).unwrap();
        let mut ch = Chart::new(ChartType::Column);
        ch.add_series().set_name("Sales!$E$1").set_categories("Sales!$A$2:$A$9").set_values("Sales!$E$2:$E$9");
        ch.title().set_name("Totals");
        s.insert_chart(1, 6, &ch).unwrap();
        let t = wb.add_worksheet().set_name("My Table").unwrap();
        for r in 0..4u32 { t.write(r + 3, 1, r).unwrap(); t.write(r + 3, 2, r * 2).unwrap(); }
        t.add_table(2, 1, 6, 2, &Table::new()).unwrap();
        t.write_formula(0, 0, Formula::new("=SUM(Sales!C2:C9)+Sales!$E$10").set_result("873")).unwrap();
        wb.define_name("Totals", "=Sales!$E$2:$E$9").unwrap();
        wb.save(p).unwrap();
    }
    fn part(p: &Path, n: &str) -> String {
        text_part(&mut zip::ZipArchive::new(File::open(p).unwrap()).unwrap(), n).unwrap_or_default()
    }
    /// The sheet as the page would send it back untouched, its rows `d` lower from row `from` on.
    fn back(v: &Value, i: usize, from: usize, d: usize) -> Value {
        let s = &v["sheets"][i];
        let rows: Vec<Value> = s["rows"].as_array().unwrap().iter().enumerate().map(|(r, row)| {
            let c: Vec<Value> = row.as_array().unwrap().iter().enumerate().filter(|(c, _)| !s["s"][r][*c].is_null()).map(|(c, _)| json!([c, s["s"][r][c], r, c])).collect();
            json!({"r": if r >= from { r + d } else { r }, "o": r, "c": c})
        }).collect();
        json!({"name": s["name"], "from": i, "rows": rows})
    }
    /// Every file in it reads as XML and every link leads somewhere.
    fn sound(p: &Path) {
        let mut k = Package::open(p).unwrap();
        let names: Vec<String> = k.z.file_names().map(String::from).collect();
        for n in &names {
            if !(n.ends_with(".xml") || n.ends_with(".rels") || n.ends_with(".vml")) { continue; }
            let x = k.text(n).unwrap();
            let mut open = vec![];
            for t in Tags(&x, 0) { if t.close { assert_eq!(open.pop().as_deref(), Some(t.name), "{n}: {x}"); } else if !t.empty { open.push(t.name.to_string()); } }
            assert!(open.is_empty(), "{n}");
        }
        for r in k.reach() { assert!(names.contains(&r), "missing {r}"); }
        let ct = k.text("[Content_Types].xml").unwrap();
        for t in Tags(&ct, 0).filter(|t| t.name == "Override") { let n = attr(t.raw, "PartName").unwrap(); assert!(names.contains(&n[1..].to_string()), "listed but missing {n}"); }
    }

    #[test]
    fn formulas_follow_their_cells() {
        let t = |f: &str| translate(f, 1, 2);
        assert_eq!(t("SUM(A1:$B$2)+Sheet2!C3&\"A1\"+LOG10(A$1)+'My Sheet'!$A1"), "SUM(C2:$B$2)+Sheet2!E4&\"A1\"+LOG10(C$1)+'My Sheet'!$A2");
        assert_eq!(translate("A1", -1, 0), "#REF!");
        let ins = [Op::Move { rows: true, sheet: "S".into(), at: 4, n: 2 }];
        assert_eq!(after(&ins, "S", "SUM(A1:A5)+B4+T!A9+A:A+5:6+S!A5*1E5"), "SUM(A1:A7)+B4+T!A9+A:A+7:8+'S'!A7*1E5");
        let del = [Op::Move { rows: true, sheet: "S".into(), at: 1, n: -2 }, Op::Name("S".into(), "New one".into())];
        assert_eq!(after(&del, "", "SUM(S!A1:A5)+S!B2+S!C9"), "SUM('New one'!A1:A3)+#REF!+'New one'!C7");
        assert_eq!(after(&[Op::Drop("S".into())], "T", "S!A1+A1+Table1[Qty]+[1]S!A1"), "#REF!+A1+Table1[Qty]+[1]S!A1");
        assert_eq!(marked("IFNA(XLOOKUP(A1,B:B,C:C),SUM(1))"), "_xlfn.IFNA(_xlfn.XLOOKUP(A1,B:B,C:C),SUM(1))");
        assert!(dated("dd/mm/yyyy") && dated("[h]:mm") && !dated("\"day\" 0") && !dated("#,##0 [Red]") && iso(46000.5).unwrap() == "2025-12-09 12:00");
    }

    #[test]
    fn a_workbook_comes_back_whole() {
        let (p, o, m) = (at("in"), at("out"), std::env::temp_dir().join(format!("mieru-{}-media", std::process::id())));
        sample(&p);
        let v: Value = serde_json::from_str(&read(&p, Some(&m)).unwrap()).unwrap();
        let s = &v["sheets"][0];
        assert_eq!((s["rows"][1][4].clone(), s["f"]["1,4"].clone(), s["freeze"].clone()), (json!(3.75), json!("C2*D2"), json!([1, 0])));
        assert_eq!((s["merges"][0].clone(), s["notes"]["3,0"].as_str().unwrap().contains("Check this")), (json!([11, 0, 11, 2]), true));
        assert_eq!((s["draw"][0]["chart"]["kind"].clone(), s["draw"][0]["chart"]["series"][0]["val"]["ref"].clone()), (json!("col"), json!("Sales!$E$2:$E$9")));
        let look = &v["looks"][s["s"][0][0].as_u64().unwrap() as usize];
        assert_eq!((look["b"].clone(), look["fill"].clone(), look["color"].clone(), look["bd"]["top"][0].clone()), (json!(true), json!("1F7A5C"), json!("FFFFFF"), json!("thin")));
        assert_eq!((v["names"]["Totals"].clone(), v["sheets"][1]["tables"][0].clone()), (json!("Sales!$E$2:$E$9"), json!([2, 1, 6, 2])));
        assert!(read(&p, None).unwrap().contains("2025-12-10"));

        // Untouched: cell for cell the same.
        write(Some(&p), &json!({"sheets": [back(&v, 0, 99, 0), back(&v, 1, 99, 0)]}).to_string(), &o).unwrap();
        sound(&o);
        let w: Value = serde_json::from_str(&read(&o, Some(&m)).unwrap()).unwrap();
        assert_eq!(v["sheets"], w["sheets"]);

        // Two rows put in at row 5, a cell changed, a new look, a sheet renamed, copied and added.
        let n = v["looks"].as_array().unwrap().len();
        let mut a = back(&v, 0, 4, 2);
        a["name"] = json!("Sold");
        a["rows"][1]["c"][2] = json!([2, n, null, null, "line\nbreak <&>", null]);
        a["rows"][9]["c"].as_array_mut().unwrap().push(json!([5, 0, null, null, 7.5, "XLOOKUP(1,A1:A2,B1:B2)"]));
        a["merges"] = json!([[13, 0, 13, 2]]);
        a["freeze"] = json!([2, 1]);
        a["filter"] = json!({"box": [0, 0, 10, 4], "cols": {"0": ["Tea 1", ""]}});
        a["cols"] = json!([[0, 0, 30.5, false, null, ""], [2, 3, null, true, null, " outlineLevel=\"1\""]]);
        a["draw"] = json!([{"i": 0, "from": [6, 0.0, 3, 0.0], "to": [12, 10.0, 20, 0.0]}, {"chart": {"kind": "bar", "title": "New <one>", "series": [{"name": {"ref": "Sold!$C$1", "l": ["Qty"]}, "cat": {"ref": "Sold!$A$2:$A$3", "l": ["a", "b"]}, "val": {"ref": "Sold!$C$2:$C$3", "l": [1, 2]}}]}, "from": [0, 0, 20, 0], "to": [5, 0, 35, 0]}]);
        let mut copy = back(&v, 1, 99, 0);
        copy["copy"] = json!(true);
        copy["name"] = json!("Copy");
        write(Some(&p), &json!({"ops": [["r", "Sales", 4, 2], ["name", "Sales", "Sold"]], "styles": [{"base": s["s"][1][3], "set": {"b": true, "fill": "FFFF00", "nf": "0.000 \"kg\"", "h": "center", "bd": {"top": ["medium", "FF0000"]}}}],
            "sheets": [{"name": "New", "rows": [{"r": 0, "c": [[0, 0, null, null, true, null]]}]}, a, back(&v, 1, 99, 0), copy]}).to_string(), &o).unwrap();
        sound(&o);
        let w: Value = serde_json::from_str(&read(&o, Some(&m)).unwrap()).unwrap();
        let t = &w["sheets"][1];
        assert_eq!((t["rows"][1][2].clone(), t["rows"][10][0].clone(), t["f"]["11,5"].clone(), w["sheets"][0]["rows"][0][0].clone()), (json!("line\nbreak <&>"), json!("Tea 8"), json!("XLOOKUP(1,A1:A2,B1:B2)"), json!(true)));
        let l = &w["looks"][t["s"][1][2].as_u64().unwrap() as usize];
        assert_eq!((l["b"].clone(), l["fill"].clone(), l["nf"].clone(), l["h"].clone(), l["bd"]["top"].clone()), (json!(true), json!("FFFF00"), json!("0.000 \"kg\""), json!("center"), json!(["medium", "FF0000"])));
        assert_eq!((t["freeze"].clone(), t["filter"]["box"].clone(), t["filter"]["cols"]["0"].clone(), t["cols"][1][5].clone()), (json!([2, 1]), json!([0, 0, 10, 4]), json!(["Tea 1", ""]), json!(" outlineLevel=\"1\"")));
        assert_eq!((t["draw"].as_array().unwrap().len(), t["draw"][0]["chart"]["series"][0]["val"]["ref"].clone(), t["draw"][0]["from"][2].clone(), t["draw"][1]["chart"]["title"].clone()), (2, json!("Sold!$E$2:$E$11"), json!(3.0), json!("New <one>")));
        assert_eq!((w["names"]["Totals"].clone(), t["notes"]["3,0"].is_null()), (json!("Sold!$E$2:$E$11"), false));
        assert_eq!((w["sheets"][2]["tables"][0].clone(), w["sheets"][3]["tables"].is_null(), w["sheets"][3]["name"].clone()), (json!([2, 1, 6, 2]), true, json!("Copy")));
        let x = part(&o, "xl/worksheets/sheet1.xml");
        assert!(x.contains("sqref=\"C2:C11\"") && x.contains("$H$2:$H$4") && x.contains("_xlfn.XLOOKUP") && x.contains("ht=\"30\""), "{x}");
        assert!(part(&o, "xl/workbook.xml").contains("fullCalcOnLoad=\"1\""));

        // A sheet taken out takes its parts with it; the other's formulas lose what they read.
        write(Some(&p), &json!({"ops": [["drop", "Sales"]], "sheets": [back(&v, 1, 99, 0)]}).to_string(), &o).unwrap();
        sound(&o);
        let names: Vec<String> = Package::open(&o).unwrap().z.file_names().map(String::from).collect();
        assert!(!names.iter().any(|n| n.contains("chart") || n.contains("comments") || n.contains("sheet1.xml")), "{names:?}");
        assert!(part(&o, "xl/workbook.xml").contains("#REF!") && !part(&o, "xl/workbook.xml").contains("FilterDatabase"));

        // From nothing.
        write(None, &json!({"styles": [{"base": 0, "set": {}}, {"base": 0, "set": {"nf": "yyyy-mm-dd"}}], "sheets": [{"name": "A/B", "rows": [{"r": 2, "c": [[1, 1, null, null, 46000, null], [2, 0, null, null, "x", null]]}], "merges": [], "cols": []}]}).to_string(), &o).unwrap();
        sound(&o);
        let w: Value = serde_json::from_str(&read(&o, Some(&m)).unwrap()).unwrap();
        assert_eq!((w["sheets"][0]["name"].clone(), w["sheets"][0]["rows"][2][1].clone(), w["looks"][w["sheets"][0]["s"][2][1].as_u64().unwrap() as usize]["nf"].clone()), (json!("AB"), json!(46000), json!("yyyy-mm-dd")));
        // Another reader agrees.
        assert_eq!(open_workbook_auto(&o).unwrap().worksheet_range("AB").unwrap().get_value((2, 2)).unwrap().to_string(), "x");
        for f in [p, o] { let _ = std::fs::remove_file(f); }
        let _ = std::fs::remove_dir_all(m);
    }

    #[test]
    fn formulas_kept_once_are_written_out() {
        let x = "<worksheet><sheetData><row r=\"1\" spans=\"1:2\"><c r=\"A1\"><f t=\"shared\" ref=\"A1:A3\" si=\"0\">B1*2</f><v>2</v></c></row><row><c><f t=\"shared\" si=\"0\"/><v>4</v></c><c t=\"inlineStr\"><is><r><t>a</t></r><rPh><t>no</t></rPh><r><t>b</t></r></is></c></row></sheetData><x/></worksheet>";
        let g = grid(x);
        assert_eq!((g.rows.len(), g.frame.as_str()), (2, "<worksheet><sheetData/><x/></worksheet>"));
        let mut sh = HashMap::new();
        assert_eq!(decode(&g.rows[0].cells[0], 0, &[], &mut sh).1.unwrap(), "B1*2");
        assert_eq!(decode(&g.rows[1].cells[0], 1, &[], &mut sh).1.unwrap(), "B2*2");
        assert_eq!(decode(&g.rows[1].cells[1], 1, &[], &mut sh).0, json!("ab"));
        let out = rows_xml(&json!({"rows": [{"r": 0, "o": 1, "c": [[0, 0, 1, 0], [1, 2, 1, 1]]}]}), &g, &|v| v.as_u64().unwrap_or(0) as usize, &[]);
        assert_eq!(out, "<sheetData><row r=\"1\"><c r=\"A1\"><f>B2*2</f><v>4</v></c><c r=\"B1\" s=\"2\" t=\"inlineStr\"><is><r><t>a</t></r><rPh><t>no</t></rPh><r><t>b</t></r></is></c></row></sheetData>");
    }

    #[test]
    #[ignore]
    fn leave_a_sample() {
        sample(Path::new(&std::env::var("OUT").unwrap()));
    }
}
