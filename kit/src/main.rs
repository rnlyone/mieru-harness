//! mieru-kit: the file work Mieru's Browser tab hands to Rust.
//!
//!   mieru-kit sheet-read <path>    JSON {sheets:[{name, rows, truncated}], readOnly?, saveAs?}
//!   mieru-kit sheet-write <path>   grid JSON on stdin {sheets:[{name, rows}]}; prints {path}
//!   mieru-kit md                   Markdown on stdin, HTML on stdout (GitHub flavoured)
//!   mieru-kit annotate <path>     notes JSON on stdin {out, notes:[{page, quote, comment}]}; writes a
//!                                  Markdown review draft to `out`, each note placed in the file
//!   mieru-kit md-blocks            Markdown on stdin; JSON [{kind, html, open}] by top-level block,
//!                                  the last one marked open while it may still be growing
//!
//!   mieru-kit pptx-deck <path> <dir>   a PowerPoint file as deck JSON, its pictures written to <dir>
//!   mieru-kit deck-pptx <out>      deck JSON on stdin (picture paths absolute), written as PowerPoint
//!
//! Errors go to stderr with a non-zero exit, in words a person can act on.

mod annotate;
mod deck;

use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};

use calamine::{open_workbook_auto, Data, Reader};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

/// Rows a sheet shows before it turns read-only (the grid is for looking and small edits).
const MAX_ROWS: usize = 2000;

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let result = match args.first().map(String::as_str) {
        Some("sheet-read") => args.get(1).ok_or("Which file?".to_string()).and_then(|p| sheet_read(Path::new(p))),
        Some("sheet-write") => args.get(1).ok_or("Which file?".to_string()).and_then(|p| sheet_write(Path::new(p))),
        Some("md") => stdin().map(|t| markdown(&t)),
        Some("md-blocks") => stdin().map(|t| md_blocks(&t)),
        Some("annotate") => args.get(1).ok_or("Which file?".to_string()).and_then(|p| stdin().and_then(|t| annotate::annotate(Path::new(p), &t))),
        Some("pptx-deck") => args.get(1).zip(args.get(2)).ok_or("Which file, and which folder for its pictures?".to_string()).and_then(|(p, d)| deck::import(Path::new(p), Path::new(d))),
        Some("deck-pptx") => args.get(1).ok_or("Where to?".to_string()).and_then(|p| stdin().and_then(|t| deck::export(&t, Path::new(p)))),
        Some("--version") => Ok(env!("CARGO_PKG_VERSION").to_string()),
        _ => Err("usage: mieru-kit sheet-read|sheet-write|annotate <path> | pptx-deck <path> <dir> | deck-pptx <out> | md | md-blocks".into()),
    };
    match result {
        Ok(out) => {
            let _ = io::stdout().write_all(out.as_bytes());
        }
        Err(e) => {
            eprintln!("{e}");
            std::process::exit(1);
        }
    }
}

fn stdin() -> Result<String, String> {
    let mut s = String::new();
    io::stdin().read_to_string(&mut s).map_err(|e| e.to_string())?;
    Ok(s)
}

fn ext(path: &Path) -> String {
    path.extension().and_then(|e| e.to_str()).unwrap_or("").to_ascii_lowercase()
}

// -- spreadsheets ---------------------------------------------------------------------

#[derive(Serialize, Deserialize)]
struct Sheet {
    name: String,
    rows: Vec<Vec<Value>>,
    #[serde(default)]
    truncated: bool,
}

#[derive(Deserialize)]
struct Book {
    sheets: Vec<Sheet>,
}

fn cell(d: &Data) -> Value {
    match d {
        Data::Empty => Value::Null,
        Data::String(s) => Value::String(s.clone()),
        Data::Float(f) => json!(f),
        Data::Int(i) => json!(i),
        Data::Bool(b) => json!(b),
        Data::DateTime(dt) => match dt.as_datetime() {
            Some(t) => Value::String(t.format("%Y-%m-%d %H:%M").to_string().replace(" 00:00", "")),
            None => json!(dt.as_f64()),
        },
        Data::DateTimeIso(s) | Data::DurationIso(s) => Value::String(s.clone()),
        Data::Error(e) => Value::String(format!("#{e:?}")),
    }
}

/// Drops empty cells at the end of each row, and empty rows at the end.
fn trim(mut rows: Vec<Vec<Value>>) -> Vec<Vec<Value>> {
    for r in rows.iter_mut() {
        while matches!(r.last(), Some(Value::Null)) {
            r.pop();
        }
    }
    while matches!(rows.last(), Some(r) if r.is_empty()) {
        rows.pop();
    }
    rows
}

fn sheet_read(path: &Path) -> Result<String, String> {
    let e = ext(path);
    if e == "csv" || e == "tsv" {
        let mut rdr = csv::ReaderBuilder::new()
            .has_headers(false)
            .flexible(true)
            .delimiter(if e == "tsv" { b'\t' } else { b',' })
            .from_path(path)
            .map_err(|e| format!("Couldn't open the file: {e}"))?;
        let mut rows = Vec::new();
        let mut truncated = false;
        for rec in rdr.records() {
            let rec = rec.map_err(|e| format!("The file isn't valid {}: {e}", e_name(&ext(path))))?;
            if rows.len() >= MAX_ROWS {
                truncated = true;
                break;
            }
            rows.push(rec.iter().map(|s| number_or_text(s)).collect());
        }
        let name = path.file_stem().and_then(|s| s.to_str()).unwrap_or("Sheet").to_string();
        return Ok(json!({ "sheets": [Sheet { name, rows: trim(rows), truncated }] }).to_string());
    }
    let mut wb = open_workbook_auto(path).map_err(|e| format!("Couldn't read the workbook: {e}"))?;
    let mut sheets = Vec::new();
    for name in wb.sheet_names().to_vec() {
        let range = match wb.worksheet_range(&name) {
            Ok(r) => r,
            Err(_) => continue, // chart sheets and the like
        };
        let mut rows = Vec::new();
        let mut truncated = false;
        for r in range.rows() {
            if rows.len() >= MAX_ROWS {
                truncated = true;
                break;
            }
            rows.push(r.iter().map(cell).collect());
        }
        sheets.push(Sheet { name, rows: trim(rows), truncated });
    }
    let mut out = json!({ "sheets": sheets });
    // xlsb can't be written back; xls and ods are saved as an .xlsx beside them.
    match e.as_str() {
        "xlsb" => out["readOnly"] = json!(true),
        "xls" | "ods" => out["saveAs"] = json!(path.with_extension("xlsx").to_string_lossy()),
        _ => {}
    }
    Ok(out.to_string())
}

fn e_name(e: &str) -> &'static str {
    if e == "tsv" {
        "TSV"
    } else {
        "CSV"
    }
}

fn number_or_text(s: &str) -> Value {
    let t = s.trim();
    // "007" and "+62…" stay text: leading zeros and phone numbers are not numbers.
    if !t.is_empty() && !(t.len() > 1 && t.starts_with('0') && !t.starts_with("0.")) && !t.starts_with('+') {
        if let Ok(i) = t.parse::<i64>() {
            return json!(i);
        }
        if let Ok(f) = t.parse::<f64>() {
            if f.is_finite() {
                return json!(f);
            }
        }
    }
    Value::String(s.to_string())
}

fn text_of(v: &Value) -> String {
    match v {
        Value::Null => String::new(),
        Value::String(s) => s.clone(),
        other => other.to_string(),
    }
}

fn sheet_write(path: &Path) -> Result<String, String> {
    let book: Book = serde_json::from_str(&stdin()?).map_err(|e| format!("The grid could not be read: {e}"))?;
    let e = ext(path);
    let target: PathBuf = match e.as_str() {
        "csv" | "tsv" | "xlsx" | "xlsm" => path.to_path_buf(),
        "xls" | "ods" => path.with_extension("xlsx"),
        _ => return Err("Mieru can't save this kind of spreadsheet.".into()),
    };
    // Written beside the file first, then moved over it: a failed save leaves the old one.
    let tmp = target.with_extension(format!("{}.mieru-tmp", ext(&target)));
    let written = if e == "csv" || e == "tsv" {
        let sheet = book.sheets.first().ok_or("There is nothing to save.")?;
        let mut w = csv::WriterBuilder::new()
            .flexible(true)
            .delimiter(if e == "tsv" { b'\t' } else { b',' })
            .from_path(&tmp)
            .map_err(|e| e.to_string())?;
        for r in &sheet.rows {
            w.write_record(r.iter().map(text_of)).map_err(|e| e.to_string())?;
        }
        w.flush().map_err(|e| e.to_string())
    } else {
        let mut wb = rust_xlsxwriter::Workbook::new();
        for s in &book.sheets {
            let ws = wb.add_worksheet();
            let name: String = s.name.chars().filter(|c| !"[]:*?/\\".contains(*c)).take(31).collect();
            ws.set_name(if name.is_empty() { "Sheet" } else { &name }).map_err(|e| e.to_string())?;
            for (ri, r) in s.rows.iter().enumerate() {
                for (ci, v) in r.iter().enumerate() {
                    let (row, col) = (ri as u32, ci as u16);
                    let res = match v {
                        Value::Null => continue,
                        Value::Number(n) => ws.write_number(row, col, n.as_f64().unwrap_or(0.0)).map(|_| ()),
                        Value::Bool(b) => ws.write_boolean(row, col, *b).map(|_| ()),
                        Value::String(t) if t.starts_with('=') => ws.write_formula(row, col, t.as_str()).map(|_| ()),
                        other => ws.write_string(row, col, text_of(other)).map(|_| ()),
                    };
                    res.map_err(|e| e.to_string())?;
                }
            }
        }
        wb.save(&tmp).map_err(|e| e.to_string())
    };
    if let Err(err) = written {
        let _ = std::fs::remove_file(&tmp);
        return Err(format!("Couldn't save: {err}"));
    }
    std::fs::rename(&tmp, &target).map_err(|e| format!("Couldn't save: {e}"))?;
    Ok(json!({ "path": target.to_string_lossy() }).to_string())
}

// -- Markdown ---------------------------------------------------------------------------

fn options() -> pulldown_cmark::Options {
    use pulldown_cmark::Options;
    Options::ENABLE_TABLES
        | Options::ENABLE_STRIKETHROUGH
        | Options::ENABLE_TASKLISTS
        | Options::ENABLE_FOOTNOTES
        | Options::ENABLE_HEADING_ATTRIBUTES
}

fn markdown(text: &str) -> String {
    let parser = pulldown_cmark::Parser::new_ext(text, options());
    let mut html = String::new();
    pulldown_cmark::html::push_html(&mut html, parser);
    html
}

/// Top-level blocks, each rendered on its own, so a page can swap in only what changed
/// while a note is still being written. The last block is "open": it may grow.
fn md_blocks(text: &str) -> String {
    use pulldown_cmark::{Event, Parser, Tag};
    let mut out = Vec::new();
    let mut depth = 0usize;
    let mut start = 0usize;
    let mut kind = String::new();
    for (ev, range) in Parser::new_ext(text, options()).into_offset_iter() {
        match ev {
            Event::Start(tag) => {
                if depth == 0 {
                    start = range.start;
                    kind = match tag {
                        Tag::Heading { .. } => "heading",
                        Tag::List(_) => "list",
                        Tag::CodeBlock(_) => "code",
                        Tag::Table(_) => "table",
                        Tag::BlockQuote(_) => "quote",
                        _ => "text",
                    }
                    .to_string();
                }
                depth += 1;
            }
            Event::End(end) => {
                depth = depth.saturating_sub(1);
                if depth == 0 {
                    let _ = end;
                    let src = &text[start..range.end];
                    out.push(json!({ "kind": kind, "html": markdown(src), "open": false }));
                }
            }
            Event::Rule if depth == 0 => out.push(json!({ "kind": "rule", "html": "<hr>", "open": false })),
            _ => {}
        }
    }
    if let Some(last) = out.last_mut() {
        last["open"] = json!(!text.ends_with("\n\n"));
    }
    Value::Array(out).to_string()
}
