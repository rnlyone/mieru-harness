//! Mieru Creation: whiteboards (*.board.json) and slide decks (*.deck.json), plain JSON that the
//! agent changes element by element instead of rewriting. Whatever writes one, the agent or the
//! editor, goes through here, which keeps the earlier version.

use serde_json::{json, Map, Value};
use std::collections::HashSet;
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

const MAX_BYTES: usize = 8 << 20;
const MAX_ELEMENTS: usize = 3000;
const KEPT: usize = 30;

#[derive(Clone, Copy, PartialEq, Debug)]
enum Kind {
    Board,
    Deck,
}

fn kind_of(path: &Path) -> Result<Kind, String> {
    let n = path.file_name().and_then(|n| n.to_str()).unwrap_or("").to_ascii_lowercase();
    if n.ends_with(".board.json") {
        Ok(Kind::Board)
    } else if n.ends_with(".deck.json") {
        Ok(Kind::Deck)
    } else {
        Err("Mieru Creation works on .board.json and .deck.json files.".into())
    }
}

pub fn guide(kind: &str) -> Result<String, String> {
    match kind {
        "board" | "whiteboard" => Ok(include_str!("../guides/board.md").into()),
        "slides" | "deck" => Ok(include_str!("../guides/slides.md").into()),
        _ => Err("Types: board, slides.".into()),
    }
}

fn parse(kind: Kind, text: &str) -> Result<Value, String> {
    if text.len() > MAX_BYTES {
        return Err("The file is larger than 8 MB.".into());
    }
    let v: Value = serde_json::from_str(text).map_err(|e| format!("Not valid JSON: {e}"))?;
    let list = if kind == Kind::Board { "elements" } else { "slides" };
    if !v[list].is_array() {
        return Err(format!("It has no list of {list}."));
    }
    Ok(v)
}

fn load(path: &Path) -> Result<(Kind, Value), String> {
    let kind = kind_of(path)?;
    let text = fs::read_to_string(path).map_err(|e| format!("Could not read {}: {e}", path.display()))?;
    let mut doc = parse(kind, &text)?;
    if kind == Kind::Board {
        for (n, e) in doc["elements"].as_array_mut().into_iter().flatten().enumerate() {
            if e.is_object() && e["id"].is_null() {
                e["id"] = json!(format!("e{n}x"));
            }
        }
    }
    Ok((kind, doc))
}

/// An empty board or deck under a name that is free.
pub fn new(path: &Path) -> Result<String, String> {
    let kind = kind_of(path)?;
    if path.exists() {
        return Err("There is a file there already.".into());
    }
    let name = path.file_name().and_then(|n| n.to_str()).unwrap_or("Untitled");
    let title = name.trim_end_matches(".json").trim_end_matches(".board").trim_end_matches(".deck");
    let doc = match kind {
        Kind::Board => json!({"schema": 1, "kind": "board", "title": title, "pages": [{"id": "p1", "name": "Page 1"}], "elements": [], "comments": []}),
        Kind::Deck => json!({"schema": 1, "title": title, "size": {"w": 1600, "h": 900},
            "theme": {"fonts": {"head": "Avenir Next", "body": "System"}, "colors": {"bg": "#FFFFFF", "ink": "#14181F", "accent": "#4F6BFF"}},
            "slides": [{"id": "s1", "bg": "bg", "transition": "none", "notes": "", "elements": [
                {"id": "e1", "type": "text", "role": "title", "x": 120, "y": 340, "w": 1360, "h": 160, "text": title, "style": {"size": 80, "weight": "bold", "color": "ink"}}]}]}),
    };
    write(path, &pretty(&doc))?;
    Ok(path.display().to_string())
}

fn pretty(v: &Value) -> String {
    serde_json::to_string_pretty(v).unwrap_or_default()
}

fn write(path: &Path, text: &str) -> Result<(), String> {
    let mut tmp = path.as_os_str().to_owned();
    tmp.push(format!(".{}.tmp", std::process::id()));
    let tmp = PathBuf::from(tmp);
    let _ = fs::remove_file(&tmp);
    let fresh = fs::OpenOptions::new().write(true).create_new(true).open(&tmp);
    fresh.and_then(|mut f| f.write_all(text.as_bytes())).and_then(|_| fs::rename(&tmp, path)).map_err(|e| {
        let _ = fs::remove_file(&tmp);
        format!("Not saved: {e}")
    })
}

// -- earlier versions -----------------------------------------------------------------------

fn versions_dir(path: &Path, root: &Path) -> PathBuf {
    // FNV-1a: the name only has to tell two files of one name apart.
    let hash = path.as_os_str().as_encoded_bytes().iter().fold(0xcbf29ce484222325u64, |h, b| (h ^ *b as u64).wrapping_mul(0x100000001b3));
    let name = path.file_name().and_then(|n| n.to_str()).unwrap_or("file");
    root.join(format!("{name}-{hash:016x}"))
}

/// The ids (milliseconds since 1970) of the versions kept, oldest first.
fn kept(dir: &Path) -> Vec<u128> {
    let mut v: Vec<u128> = fs::read_dir(dir)
        .into_iter()
        .flatten()
        .filter_map(|e| e.ok()?.file_name().to_str()?.strip_suffix(".json")?.parse().ok())
        .collect();
    v.sort_unstable();
    v
}

/// Keeps what is on disk now, unless the newest kept is younger than `every` milliseconds:
/// the editor saves at every stroke, and thirty strokes are no history.
fn keep(path: &Path, root: &Path, every: u128) {
    let Ok(now) = SystemTime::now().duration_since(UNIX_EPOCH) else { return };
    let (now, dir) = (now.as_millis(), versions_dir(path, root));
    let mut had = kept(&dir);
    if !path.exists() || had.last().is_some_and(|t| now.saturating_sub(*t) < every) || fs::create_dir_all(&dir).is_err() {
        return;
    }
    // Two edits within a millisecond are still two versions.
    let now = now.max(had.last().map_or(0, |t| t + 1));
    if fs::copy(path, dir.join(format!("{now}.json"))).is_ok() {
        had.push(now);
        let over = had.len().saturating_sub(KEPT);
        for t in had.drain(..over) {
            let _ = fs::remove_file(dir.join(format!("{t}.json")));
        }
    }
}

pub fn history(path: &Path, root: &Path) -> Result<String, String> {
    kind_of(path)?;
    let dir = versions_dir(path, root);
    let list: Vec<Value> = kept(&dir)
        .iter()
        .rev()
        .map(|t| {
            let n = fs::read_to_string(dir.join(format!("{t}.json"))).ok().and_then(|s| serde_json::from_str::<Value>(&s).ok());
            let count = n.map(|d| d["elements"].as_array().map(Vec::len).unwrap_or_else(|| d["slides"].as_array().map(Vec::len).unwrap_or(0)));
            json!({"id": t.to_string(), "at": *t as u64, "count": count})
        })
        .collect();
    Ok(Value::Array(list).to_string())
}

/// Puts an earlier version back; what was there is kept first, so this too can be undone.
pub fn restore(path: &Path, root: &Path, id: &str) -> Result<String, String> {
    let kind = kind_of(path)?;
    let t: u128 = id.parse().map_err(|_| "No such version.".to_string())?;
    let old = fs::read_to_string(versions_dir(path, root).join(format!("{t}.json"))).map_err(|_| "No such version.".to_string())?;
    parse(kind, &old)?;
    keep(path, root, 0);
    write(path, &old)?;
    Ok(String::new())
}

/// What the editor holds, written over the file.
pub fn save(path: &Path, text: &str, root: &Path) -> Result<String, String> {
    parse(kind_of(path)?, text)?;
    keep(path, root, 60_000);
    write(path, text)?;
    Ok(String::new())
}

// -- reading --------------------------------------------------------------------------------

fn num(v: &Value, k: &str) -> f64 {
    v[k].as_f64().unwrap_or(0.0)
}

fn text<'a>(v: &'a Value, k: &str) -> &'a str {
    v[k].as_str().unwrap_or("")
}

fn list<'a>(v: &'a Value, k: &str) -> &'a [Value] {
    v[k].as_array().map(Vec::as_slice).unwrap_or(&[])
}

fn short(s: &str) -> String {
    let flat = s.replace('\n', " ");
    let mut out: String = flat.chars().take(48).collect();
    if flat.chars().count() > 48 {
        out.push('…');
    }
    out
}

fn line(e: &Value) -> String {
    let mut s = format!("{} {}", text(e, "id"), text(e, "type"));
    for k in ["kind", "role", "shape", "chart"] {
        if let Some(v) = e[k].as_str() {
            s += &format!("/{v}");
        }
    }
    if text(e, "type") == "arrow" {
        let end = |v: &Value| v.as_str().map(str::to_string).unwrap_or_else(|| v.to_string());
        s += &format!(" {}>{}", end(&e["from"]), end(&e["to"]));
    } else {
        s += &format!(" {},{}", num(e, "x"), num(e, "y"));
        if e["w"].is_number() {
            s += &format!(" {}x{}", num(e, "w"), num(e, "h"));
        }
    }
    if let Some(c) = e["color"].as_str() {
        s += &format!(" {c}");
    }
    for k in ["text", "label", "alt", "src"] {
        if let Some(t) = e[k].as_str().filter(|t| !t.is_empty() && !t.starts_with("data:")) {
            s += &format!(" \"{}\"", short(t));
            break;
        }
    }
    if e["rows"].is_array() {
        s += &format!(" ({} rows) \"{}\"", list(e, "rows").len(), short(&list(e, "rows").first().map(Value::to_string).unwrap_or_default()));
    }
    if e["points"].is_array() {
        s += &format!(" {} points", list(e, "points").len() / 2);
    }
    s
}

/// The outline: a line an element, so reading costs a fraction of the file. With ids, those in full.
pub fn outline(path: &Path, ids: Option<&str>) -> Result<String, String> {
    let (kind, doc) = load(path)?;
    if let Some(ids) = ids.filter(|s| !s.is_empty()) {
        let want: HashSet<&str> = ids.split(',').map(str::trim).collect();
        let mut out = Vec::new();
        let mut take = |v: &Value, slide: Option<&str>| {
            if want.contains(text(v, "id")) {
                let mut v = v.clone();
                if let Some(s) = slide {
                    v["slide"] = json!(s);
                }
                out.push(v);
            }
        };
        if kind == Kind::Board {
            list(&doc, "elements").iter().for_each(|e| take(e, None));
        } else {
            for s in list(&doc, "slides") {
                take(s, None);
                list(s, "elements").iter().for_each(|e| take(e, Some(text(s, "id"))));
            }
        }
        list(&doc, "comments").iter().for_each(|c| take(c, None));
        return if out.is_empty() { Err(format!("No element, slide or comment with id {ids}.")) } else { Ok(Value::Array(out).to_string()) };
    }
    let mut out = String::new();
    if kind == Kind::Board {
        let elements = list(&doc, "elements");
        let pages = list(&doc, "pages");
        let first = pages.first().map(|p| text(p, "id")).unwrap_or("p1");
        out += &format!("\"{}\" whiteboard, {} elements", text(&doc, "title"), elements.len());
        for p in pages {
            let id = text(p, "id");
            out += &format!("\n[{id} \"{}\"]", text(p, "name"));
            for e in elements.iter().filter(|e| e["page"].as_str().unwrap_or(first) == id) {
                out += "\n";
                out += &line(e);
            }
        }
    } else {
        let slides = list(&doc, "slides");
        out += &format!("\"{}\" deck {}x{}, {} slides", text(&doc, "title"), num(&doc["size"], "w"), num(&doc["size"], "h"), slides.len());
        for s in slides {
            out += &format!("\n{} transition={}", text(s, "id"), s["transition"].as_str().unwrap_or("fade"));
            if !text(s, "notes").is_empty() {
                out += &format!(" notes=\"{}\"", short(text(s, "notes")));
            }
            for e in list(s, "elements") {
                out += "\n ";
                out += &line(e);
            }
        }
    }
    // Those Mieru has not answered: the others wait for the user, and notes ask nothing.
    let open: Vec<&Value> = list(&doc, "comments").iter().filter(|c| c["done"] != true && waits(c)).collect();
    if !open.is_empty() {
        out += "\nOpen comments:";
        for c in open {
            let on = c["on"].as_str().or(c["element"].as_str()).or(c["slide"].as_str()).unwrap_or("the board");
            out += &format!("\n{} on {on}: {}", text(c, "id"), text(c, "text"));
            if let Some(r) = list(c, "replies").last() {
                out += &format!(" / then: {}", text(r, "text"));
            }
        }
    }
    Ok(out)
}

/// A comment whose last word is a request to Mieru.
fn waits(c: &Value) -> bool {
    let last = list(c, "replies").last().unwrap_or(c);
    c["reply"].is_null() && last["by"] != "mieru" && last["ask"] != false
}

// -- editing --------------------------------------------------------------------------------

/// Where an id is: an element (of a slide, in a deck) or a slide itself.
enum At {
    Element(Option<usize>, usize),
    Slide(usize),
}

fn elements<'a>(doc: &'a mut Value, slide: Option<usize>) -> &'a mut Vec<Value> {
    let holder = match slide {
        Some(i) => &mut doc["slides"][i],
        None => doc,
    };
    if !holder["elements"].is_array() {
        holder["elements"] = json!([]);
    }
    holder["elements"].as_array_mut().expect("just made an array")
}

fn slide_at(doc: &Value, id: &str) -> Result<usize, String> {
    list(doc, "slides").iter().position(|s| text(s, "id") == id).ok_or_else(|| format!("There is no slide {id}."))
}

fn find(doc: &Value, kind: Kind, id: &str, slide: Option<&str>) -> Result<At, String> {
    let at = |v: &[Value]| v.iter().position(|e| text(e, "id") == id);
    if kind == Kind::Board {
        return at(list(doc, "elements")).map(|i| At::Element(None, i)).ok_or_else(|| format!("There is no element {id}."));
    }
    let only = slide.map(|s| slide_at(doc, s)).transpose()?;
    let hits: Vec<(usize, usize)> = list(doc, "slides")
        .iter()
        .enumerate()
        .filter(|(n, _)| only.is_none_or(|o| o == *n))
        .filter_map(|(n, s)| at(list(s, "elements")).map(|i| (n, i)))
        .collect();
    match hits[..] {
        [(s, i)] => Ok(At::Element(Some(s), i)),
        [] => slide_at(doc, id).map(At::Slide).map_err(|_| format!("There is no element or slide {id}.")),
        _ => Err(format!("{id} is on several slides: add \"slide\" to say which.")),
    }
}

fn next_id(doc: &Value, kind: Kind, prefix: &str) -> String {
    let n = |v: &Value| text(v, "id").strip_prefix(prefix).and_then(|r| r.parse::<u64>().ok()).unwrap_or(0);
    let mut max = list(doc, "elements").iter().map(n).max().unwrap_or(0);
    if kind == Kind::Deck {
        for s in list(doc, "slides") {
            max = max.max(n(s)).max(list(s, "elements").iter().map(n).max().unwrap_or(0));
        }
    }
    format!("{prefix}{}", max + 1)
}

fn patch(target: &mut Value, with: &Map<String, Value>, skip: &[&str]) {
    let Some(t) = target.as_object_mut() else { return };
    for (k, v) in with.iter().filter(|(k, _)| !skip.contains(&k.as_str())) {
        match (t.get_mut(k), v) {
            (_, Value::Null) => {
                t.remove(k);
            }
            (Some(Value::Object(old)), Value::Object(new)) => {
                for (k, v) in new {
                    if v.is_null() {
                        old.remove(k);
                    } else {
                        old.insert(k.clone(), v.clone());
                    }
                }
            }
            _ => {
                t.insert(k.clone(), v.clone());
            }
        }
    }
}

#[derive(Default)]
struct Done {
    added: Vec<String>,
    changed: Vec<String>,
    removed: Vec<String>,
}

fn apply(doc: &mut Value, kind: Kind, op: &Value, done: &mut Done) -> Result<(), String> {
    let op = op.as_object().ok_or("Each op is an object.")?;
    let slide = op.get("slide").and_then(Value::as_str);
    if op.get("soft") == Some(&Value::Bool(true)) {
        if let Some(id) = op.get("set").or_else(|| op.get("del")).and_then(Value::as_str) {
            if find(doc, kind, id, slide).is_err() {
                return Ok(());
            }
        }
    }
    if let Some(id) = op.get("set").and_then(Value::as_str) {
        match find(doc, kind, id, slide)? {
            At::Element(s, i) => patch(&mut elements(doc, s)[i], op, &["set", "slide", "id", "soft"]),
            At::Slide(i) => patch(&mut doc["slides"][i], op, &["set", "slide", "id", "elements", "soft"]),
        }
        done.changed.push(id.into());
    } else if let Some(el) = op.get("add") {
        let mut el = el.clone();
        if !el.is_object() {
            return Err("\"add\" takes an element object.".into());
        }
        let s = match kind {
            Kind::Board => None,
            Kind::Deck => Some(slide_at(doc, slide.ok_or("Which \"slide\" is the element for?")?)?),
        };
        let id = match el["id"].as_str() {
            Some(i) => i.to_string(),
            None => next_id(doc, kind, "e"),
        };
        el["id"] = json!(id);
        let soft = op.get("soft") == Some(&Value::Bool(true));
        let all = elements(doc, s);
        if all.iter().any(|e| text(e, "id") == id) {
            return if soft { Ok(()) } else { Err(format!("The id {id} is taken.")) };
        }
        let at = match op.get("before").and_then(Value::as_str) {
            Some(b) => match all.iter().position(|e| text(e, "id") == b) {
                Some(i) => i,
                None if soft => all.len(),
                None => return Err(format!("There is no element {b} to put it before.")),
            },
            None => all.len(),
        };
        all.insert(at, el);
        done.added.push(id);
    } else if let Some(id) = op.get("del").and_then(Value::as_str) {
        match find(doc, kind, id, slide)? {
            At::Element(s, i) => {
                elements(doc, s).remove(i);
                if kind == Kind::Board {
                    elements(doc, None).retain(|e| !(e["type"] == "arrow" && (e["from"] == id || e["to"] == id)));
                }
            }
            At::Slide(i) => {
                let slides = doc["slides"].as_array_mut().expect("checked at load");
                if slides.len() == 1 {
                    return Err("A deck keeps at least one slide.".into());
                }
                slides.remove(i);
            }
        }
        done.removed.push(id.into());
    } else if let Some(new) = op.get("slide").filter(|v| v.is_object()) {
        if kind != Kind::Deck {
            return Err("Only a deck has slides.".into());
        }
        let mut new = new.clone();
        let id = match new["id"].as_str() {
            Some(i) => i.to_string(),
            None => next_id(doc, kind, "s"),
        };
        if slide_at(doc, &id).is_ok() {
            return Err(format!("The id {id} is taken."));
        }
        new["id"] = json!(id);
        if !new["elements"].is_array() {
            new["elements"] = json!([]);
        }
        let number = |e: &Value| text(e, "id").strip_prefix('e').and_then(|r| r.parse::<u64>().ok()).unwrap_or(0);
        let mut max = list(&new, "elements").iter().map(number).max().unwrap_or(0).max(next_id(doc, kind, "e")[1..].parse().unwrap_or(0));
        let mut seen = HashSet::new();
        for e in new["elements"].as_array_mut().expect("just made an array") {
            if !e.is_object() {
                return Err("A slide's elements are objects.".into());
            }
            if e["id"].is_null() {
                max += 1;
                e["id"] = json!(format!("e{max}"));
            }
            if !seen.insert(e["id"].to_string()) {
                return Err(format!("The id {} is on the new slide twice.", e["id"]));
            }
        }
        let at = match op.get("after").and_then(Value::as_str) {
            Some(a) => slide_at(doc, a)? + 1,
            None => list(doc, "slides").len(),
        };
        done.added.extend(list(&new, "elements").iter().map(|e| text(e, "id").to_string()));
        doc["slides"].as_array_mut().expect("checked at load").insert(at, new);
        done.added.push(id);
    } else if let Some(p) = op.get("page").filter(|v| v.is_object()) {
        if kind != Kind::Board {
            return Err("Only a whiteboard has pages.".into());
        }
        let name = text(p, "name");
        if name.is_empty() {
            return Err("A page needs a \"name\".".into());
        }
        if !doc["pages"].is_array() {
            doc["pages"] = json!([{"id": "p1", "name": "Page 1"}]);
        }
        let taken: Vec<String> = list(doc, "pages").iter().map(|p| text(p, "id").to_string()).collect();
        let id = p["id"].as_str().map(str::to_string).unwrap_or_else(|| (1..).map(|n| format!("p{n}")).find(|i| !taken.contains(i)).unwrap_or_default());
        let pages = doc["pages"].as_array_mut().expect("just made an array");
        match pages.iter_mut().find(|p| text(p, "id") == id) {
            Some(old) => old["name"] = json!(name),
            None => pages.push(json!({"id": id, "name": name})),
        }
        done.changed.push(id);
    } else if let Some(id) = op.get("delpage").and_then(Value::as_str) {
        let first = list(doc, "pages").first().map(|p| text(p, "id").to_string()).unwrap_or_else(|| "p1".into());
        if list(doc, "pages").len() < 2 || !list(doc, "pages").iter().any(|p| text(p, "id") == id) {
            if op.get("soft") == Some(&Value::Bool(true)) {
                return Ok(());
            }
            return Err(format!("There is no page {id} to remove, or it is the only one."));
        }
        elements(doc, None).retain(|e| e["page"].as_str().unwrap_or(&first) != id);
        // What had no "page" was on the first one: say so before another takes its place.
        if id != first {
            elements(doc, None).iter_mut().filter(|e| e["page"].is_null()).for_each(|e| e["page"] = json!(first));
        }
        doc["pages"].as_array_mut().expect("has pages").retain(|p| text(p, "id") != id);
        done.removed.push(id.into());
    } else if let Some(d) = op.get("doc").and_then(Value::as_object) {
        patch(doc, d, &["slides", "elements", "pages", "comments", "schema", "kind"]);
        done.changed.push("document".into());
    } else if let Some(id) = op.get("comment").and_then(Value::as_str) {
        if !doc["comments"].is_array() {
            doc["comments"] = json!([]);
        }
        let all = doc["comments"].as_array_mut().expect("just made an array");
        let room = all.len() < 500;
        if op.get("drop") == Some(&Value::Bool(true)) {
            all.retain(|c| text(c, "id") != id);
            done.removed.push(id.into());
            return Ok(());
        }
        match all.iter_mut().find(|c| text(c, "id") == id) {
            // One more reply in its thread, whatever else was said meanwhile.
            Some(c) if op.get("say").is_some_and(Value::is_object) => {
                if !c["replies"].is_array() {
                    c["replies"] = json!([]);
                }
                let replies = c["replies"].as_array_mut().expect("just made an array");
                if replies.len() >= 200 {
                    replies.remove(0);
                }
                replies.push(op["say"].clone());
            }
            None if op.get("say").is_some() && op.get("soft") == Some(&Value::Bool(true)) => return Ok(()),
            Some(c) => patch(c, op, &["comment", "id"]),
            // With words of its own it is a new one, pinned by the whiteboard.
            None if op.get("text").is_some_and(Value::is_string) && room => {
                let mut c = json!({"id": id, "done": false});
                patch(&mut c, op, &["comment", "id"]);
                all.push(c);
            }
            None => return Err(format!("There is no comment {id}.")),
        }
        done.changed.push(id.into());
    } else {
        return Err("An op has one of: set, add, del, slide, page, delpage, doc, comment.".into());
    }
    Ok(())
}

// -- checking -------------------------------------------------------------------------------

fn check(e: &Value, kind: Kind, doc: &Value, page: &str, beside: &[Value]) -> Result<(), String> {
    let id = text(e, "id");
    let no = |why: &str| Err(format!("{id}: {why}"));
    if id.is_empty() || id.len() > 40 || !id.chars().all(|c| c.is_ascii_alphanumeric() || "_.-".contains(c)) {
        return no("an id is 1 to 40 letters, digits, _ . or -");
    }
    let types: &[&str] = match kind {
        Kind::Board => &["shape", "note", "text", "section", "arrow", "stroke", "sticker", "table", "image"],
        Kind::Deck => &["text", "shape", "image", "chart", "table"],
    };
    let ty = text(e, "type");
    if !types.contains(&ty) {
        return no(&format!("\"type\" is one of {}", types.join(", ")));
    }
    for k in ["x", "y", "w", "h"] {
        if !e[k].is_null() && !e[k].as_f64().is_some_and(|v| v.abs() <= 1e6 && (v >= 0.0 || k == "x" || k == "y")) {
            return no(&format!("\"{k}\" is a number of px"));
        }
    }
    if ["text", "label"].iter().any(|k| e[*k].as_str().is_some_and(|t| t.len() > 16_000)) {
        return no("too many words for one element");
    }
    if let Some(rows) = e.get("rows") {
        if !rows.as_array().is_some_and(|r| r.len() <= 500 && r.iter().all(Value::is_array)) {
            return no("\"rows\" is a list of rows, each a list");
        }
    }
    if kind == Kind::Deck {
        return Ok(());
    }
    if !list(doc, "pages").is_empty() && !list(doc, "pages").iter().any(|p| text(p, "id") == page) {
        return no(&format!("there is no page {page}"));
    }
    if ty != "arrow" && !(e["x"].is_number() && e["y"].is_number()) {
        return no("needs \"x\" and \"y\"");
    }
    if ["shape", "note", "section", "image"].contains(&ty) && !(num(e, "w") > 0.0 && num(e, "h") > 0.0) {
        return no("needs \"w\" and \"h\"");
    }
    if ty == "arrow" {
        for end in ["from", "to"] {
            let v = &e[end];
            let point = v.as_array().is_some_and(|p| p.len() == 2 && p.iter().all(Value::is_number));
            let joined = v.as_str().is_some_and(|t| beside.iter().any(|o| text(o, "id") == t && o["page"].as_str().unwrap_or(first_page(doc)) == page && o["type"] != "arrow" && o["type"] != "stroke"));
            if !point && !joined {
                return no(&format!("\"{end}\" is [x,y] or the id of an element on the same page"));
            }
        }
    }
    if ty == "stroke" && !e["points"].as_array().is_some_and(|p| (4..=8000).contains(&p.len()) && p.len() % 2 == 0 && p.iter().all(Value::is_number)) {
        return no("\"points\" is [x0,y0,x1,y1,…]");
    }
    // A board shows only pictures that travel with it: no other file of the Mac, nothing online.
    if ty == "image" {
        let s = text(e, "src");
        if !(s.starts_with("data:image/") || (!s.is_empty() && !s.starts_with('/') && !s.contains(':') && !s.split('/').any(|p| p == ".."))) {
            return no("\"src\" is a picture's path relative to the board");
        }
    }
    Ok(())
}

fn first_page(doc: &Value) -> &str {
    list(doc, "pages").first().map(|p| text(p, "id")).unwrap_or("p1")
}

// -- warnings, so that no screenshot is needed ------------------------------------------------

fn size_of(e: &Value, or: f64) -> f64 {
    let s = if e["size"].is_null() { &e["style"]["size"] } else { &e["size"] };
    match s.as_str() {
        Some("small") => 14.0,
        Some("body") => 16.0,
        Some("large") => 28.0,
        Some("title") => 48.0,
        Some("huge") => 96.0,
        _ => s.as_f64().unwrap_or(or),
    }
}

/// How high the words stand when wrapped at `width`; a letter is about half its size wide.
fn height(words: &str, size: f64, width: f64) -> f64 {
    words.split('\n').map(|p| (p.chars().count() as f64 * size * 0.52 / width.max(size)).ceil().max(1.0)).sum::<f64>() * size * 1.25
}

/// x, y, w, h of what takes room on the canvas.
fn room(e: &Value, kind: Kind) -> Option<(f64, f64, f64, f64)> {
    match text(e, "type") {
        "arrow" | "stroke" | "section" | "sticker" => None,
        "text" if kind == Kind::Board => {
            let (size, words) = (size_of(e, 16.0), text(e, "text"));
            let longest = words.split('\n').map(|l| l.chars().count()).max().unwrap_or(0) as f64 * size * 0.52;
            let w = e["wrap"].as_f64().unwrap_or(longest);
            Some((num(e, "x"), num(e, "y"), w, height(words, size, w)))
        }
        "table" if e["h"].is_null() => Some((num(e, "x"), num(e, "y"), num(e, "w"), list(e, "rows").len() as f64 * size_of(e, 14.0) * 2.0)),
        _ => Some((num(e, "x"), num(e, "y"), num(e, "w"), num(e, "h"))),
    }
}

fn warnings(doc: &Value, kind: Kind, touched: &HashSet<&str>) -> Vec<String> {
    let mut out = Vec::new();
    let groups: Vec<(&str, &[Value])> = if kind == Kind::Board {
        vec![("", list(doc, "elements"))]
    } else {
        list(doc, "slides").iter().map(|s| (text(s, "id"), list(s, "elements"))).collect()
    };
    let (sw, sh) = (num(&doc["size"], "w"), num(&doc["size"], "h"));
    for (slide, all) in groups {
        let at = if slide.is_empty() { String::new() } else { format!(" on {slide}") };
        for (i, e) in all.iter().enumerate().filter(|(_, e)| touched.contains(text(e, "id"))) {
            let (id, ty) = (text(e, "id"), text(e, "type"));
            let words = text(e, "text");
            let boxed = if kind == Kind::Board { ["shape", "note"].contains(&ty) } else { ["shape", "text"].contains(&ty) };
            if boxed && !words.is_empty() && num(e, "h") > 0.0 {
                let pad = if ty == "text" { 0.0 } else { 16.0 };
                let size = size_of(e, if kind == Kind::Board { 15.0 } else { 32.0 });
                if height(words, size, num(e, "w") - pad) > num(e, "h") + 4.0 {
                    out.push(format!("{id}{at}: its text likely does not fit the box"));
                }
            }
            let Some((x, y, w, h)) = room(e, kind) else { continue };
            if kind == Kind::Deck && sw > 0.0 && (x < 0.0 || y < 0.0 || x + w > sw + 1.0 || y + h > sh + 1.0) {
                out.push(format!("{id}{at} reaches outside the slide"));
            }
            let page = e["page"].as_str().unwrap_or(first_page(doc));
            for (j, o) in all.iter().enumerate() {
                // In a deck a text on a shape is design; two texts across each other are not.
                if i == j || (touched.contains(text(o, "id")) && j < i) || o["page"].as_str().unwrap_or(first_page(doc)) != page || (kind == Kind::Deck && !(ty == "text" && o["type"] == "text")) {
                    continue;
                }
                let Some((a, b, c, d)) = room(o, kind) else { continue };
                let (dx, dy) = ((x + w).min(a + c) - x.max(a), (y + h).min(b + d) - y.max(b));
                let inside = (x >= a && y >= b && x + w <= a + c && y + h <= b + d) || (a >= x && b >= y && a + c <= x + w && b + d <= y + h);
                if dx > 6.0 && dy > 6.0 && !inside {
                    out.push(format!("{id} overlaps {}{at}", text(o, "id")));
                }
            }
        }
    }
    out.truncate(8);
    out
}

/// All ops or none: a refused one leaves the file as it was. The agent's edits and the
/// whiteboard's own both come through here, so neither writes over what the other did.
pub fn edit(path: &Path, ops: &str, root: &Path, editor: bool) -> Result<String, String> {
    let (kind, mut doc) = load(path)?;
    let ops: Value = serde_json::from_str(ops).map_err(|e| format!("The ops are not valid JSON: {e}"))?;
    let ops = ops.as_array().filter(|a| !a.is_empty()).ok_or("Give the ops as a list.")?;
    let mut done = Done::default();
    for (n, op) in ops.iter().enumerate() {
        apply(&mut doc, kind, op, &mut done).map_err(|e| format!("Op {}: {e} Nothing was changed.", n + 1))?;
    }
    let touched: HashSet<&str> = done.added.iter().chain(&done.changed).map(String::as_str).collect();
    let first = first_page(&doc);
    let groups: Vec<&[Value]> = if kind == Kind::Board { vec![list(&doc, "elements")] } else { list(&doc, "slides").iter().map(|s| list(s, "elements")).collect() };
    let mut count = 0;
    for all in &groups {
        count += all.len();
        for e in all.iter().filter(|e| touched.contains(text(e, "id"))) {
            check(e, kind, &doc, e["page"].as_str().unwrap_or(first), all).map_err(|e| format!("{e}. Nothing was changed."))?;
        }
    }
    if count > MAX_ELEMENTS {
        return Err(format!("More than {MAX_ELEMENTS} elements. Nothing was changed."));
    }
    let out = pretty(&doc);
    if out.len() > MAX_BYTES {
        return Err("The file would pass 8 MB. Nothing was changed.".into());
    }
    let warn = warnings(&doc, kind, &touched);
    keep(path, root, if editor { 60_000 } else { 0 });
    write(path, &out)?;
    let mut said = Vec::new();
    for (what, ids) in [("Added", &done.added), ("Changed", &done.changed), ("Removed", &done.removed)] {
        if !ids.is_empty() {
            said.push(format!("{what} {}.", ids.join(", ")));
        }
    }
    if !warn.is_empty() {
        said.push(format!("Check: {}.", warn.join("; ")));
    }
    Ok(said.join(" "))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn edit(f: &Path, ops: &str, h: &Path) -> Result<String, String> {
        super::edit(f, ops, h, false)
    }

    fn dir(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("mieru-creation-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn a_board_is_changed_element_by_element() {
        let d = dir("board");
        let (f, h) = (d.join("Plan.board.json"), d.join("history"));
        new(&f).unwrap();
        let said = edit(&f, r#"[{"add":{"type":"shape","x":0,"y":0,"w":200,"h":80,"text":"One"}},
            {"add":{"type":"shape","x":150,"y":20,"w":200,"h":80,"text":"Two"}},
            {"add":{"type":"arrow","from":"e1","to":"e2"}}]"#, &h).unwrap();
        assert!(said.contains("Added e1, e2, e3.") && said.contains("e1 overlaps e2"), "{said}");
        let before = fs::read_to_string(&f).unwrap();
        // One bad op, and nothing of the batch is written.
        assert!(edit(&f, r#"[{"set":"e1","x":5},{"add":{"type":"arrow","from":"e1","to":"nobody"}}]"#, &h).is_err());
        assert!(edit(&f, r#"[{"add":{"type":"image","x":0,"y":0,"w":9,"h":9,"src":"/etc/passwd"}}]"#, &h).is_err());
        assert_eq!(fs::read_to_string(&f).unwrap(), before);
        edit(&f, r#"[{"set":"e2","x":400,"color":"blue"},{"page":{"name":"Later"}},{"del":"e1"}]"#, &h).unwrap();
        let seen = outline(&f, None).unwrap();
        assert!(seen.contains("e2 shape 400,20 200x80 blue \"Two\"") && seen.contains("[p2 \"Later\"]"), "{seen}");
        assert!(!seen.contains("e1 ") && !seen.contains("e3 arrow"), "{seen}");
        assert!(outline(&f, Some("e2")).unwrap().starts_with('['));
        assert_eq!(kept(&versions_dir(&f, &h)).len(), 2);
        edit(&f, r#"[{"add":{"id":"e2","type":"sticker","x":0,"y":0},"soft":true},{"delpage":"p9","soft":true}]"#, &h).unwrap();
        // The editor speaks of what is gone without losing the rest, and pins a comment.
        edit(&f, r#"[{"del":"e1","soft":true},{"set":"e2","y":60},{"comment":"c1","text":"bigger","on":"e2"}]"#, &h).unwrap();
        assert!(outline(&f, None).unwrap().contains("c1 on e2: bigger"));
        assert!(edit(&f, r#"[{"comment":"c9","done":true}]"#, &h).is_err());
        // A thread: replies add up, an answered comment is no longer listed, and one can go.
        assert!(outline(&f, None).unwrap().contains("c1 on e2: bigger"));
        edit(&f, r#"[{"comment":"c1","say":{"by":"mieru","text":"Done."}}]"#, &h).unwrap();
        assert!(!outline(&f, None).unwrap().contains("Open comments"));
        edit(&f, r#"[{"comment":"c1","say":{"by":"R","text":"smaller","ask":true}}]"#, &h).unwrap();
        assert!(outline(&f, None).unwrap().contains("bigger / then: smaller"));
        assert!(edit(&f, r#"[{"comment":"c9","say":{"text":"x"}}]"#, &h).is_err());
        edit(&f, r#"[{"comment":"c9","say":{"text":"x"},"soft":true},{"comment":"c1","drop":true}]"#, &h).unwrap();
        assert!(!outline(&f, None).unwrap().contains("bigger"));
        let oldest = kept(&versions_dir(&f, &h))[0];
        restore(&f, &h, &oldest.to_string()).unwrap();
        assert!(outline(&f, None).unwrap().contains("whiteboard, 0 elements"));
        assert!(restore(&f, &h, "../x").is_err() && edit(&d.join("notes.json"), "[]", &h).is_err());
        fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn a_deck_keeps_what_an_edit_does_not_name() {
        let d = dir("deck");
        let (f, h) = (d.join("Talk.deck.json"), d.join("history"));
        new(&f).unwrap();
        assert!(edit(&f, r#"[{"slide":{"elements":[{"id":"a","type":"text"},{"id":"a","type":"text"}]}}]"#, &h).unwrap_err().contains("twice"));
        edit(&f, r#"[{"set":"e1","style":{"size":60}},{"slide":{"id":"s2","elements":[]}},{"add":{"id":"e1","type":"text","x":0,"y":0,"w":400,"h":60,"text":"x"},"slide":"s2"}]"#, &h).unwrap();
        let e: Value = serde_json::from_str(&outline(&f, Some("e1")).unwrap()).unwrap();
        assert!(e[0]["style"]["size"] == 60 && e[0]["style"]["weight"] == "bold", "{e}");
        assert!(edit(&f, r#"[{"set":"e1","x":3}]"#, &h).unwrap_err().contains("several slides"));
        assert!(edit(&f, r#"[{"set":"e1","slide":"s2","x":1500,"w":400}]"#, &h).unwrap().contains("outside the slide"));
        fs::remove_dir_all(&d).unwrap();
    }

    /// What the slide editor offers the user, the agent's guide must name.
    #[test]
    fn the_slides_guide_names_all_the_editor_can_do() {
        let page = fs::read_to_string(Path::new(env!("CARGO_MANIFEST_DIR")).join("../assets/deck/deck.html")).unwrap();
        let told = guide("slides").unwrap();
        let mut offered = Vec::new();
        for (start, end) in [("const ANIMS = ", ";"), ("const FONTS = ", ";"), ("menu(now().transition || 'fade', ", "]]")] {
            let from = page.find(start).unwrap_or_else(|| panic!("deck.html has no {start}")) + start.len();
            let part = &page[from..from + page[from..].find(end).unwrap() + end.len()];
            for (n, piece) in part.split('\'').enumerate() {
                // Values come first in ['value', 'Label'] pairs.
                let pair = start != "const FONTS = " && !part.split('\'').nth(n.wrapping_sub(1)).is_some_and(|b| b.ends_with('['));
                if n % 2 == 1 && !pair && !piece.is_empty() {
                    offered.push(piece);
                }
            }
        }
        assert!(offered.len() > 20, "{offered:?}");
        let missing: Vec<_> = offered.iter().filter(|w| !told.contains(*w)).collect();
        assert!(missing.is_empty(), "the slides guide does not name {missing:?}");
    }
}
