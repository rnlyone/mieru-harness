//! mieru-kit: the file work Mieru's Browser tab hands to Rust.
//!
//!   mieru-kit sheet-read <path> [<dir>]   a workbook as JSON; with a folder for its pictures also its
//!                                  formulas and looks, without one only the values
//!   mieru-kit sheet-write <path|-> <out>  the changed workbook on stdin, written from the one that was read
//!   mieru-kit md                   Markdown on stdin, HTML on stdout (GitHub flavoured)
//!   mieru-kit annotate <path>     notes JSON on stdin {out, notes:[{page, quote, comment}]}; writes a
//!                                  Markdown review draft to `out`, each note placed in the file
//!   mieru-kit md-blocks            Markdown on stdin; JSON [{kind, html, open}] by top-level block,
//!                                  the last one marked open while it may still be growing
//!
//!   mieru-kit pptx-deck <path> <dir>   a PowerPoint file as deck JSON, its pictures written to <dir>
//!   mieru-kit deck-pptx <out>      deck JSON on stdin (picture paths absolute), written as PowerPoint
//!
//!
//!   mieru-kit creation-guide <board|slides>      what the agent is told to write one
//!   mieru-kit creation-new <path>                an empty .board.json or .deck.json
//!   mieru-kit creation-read <path> [<ids>]       its outline, or the elements with those ids
//!   mieru-kit creation-edit <path> <history> [editor]   ops on stdin, applied all or none
//!   mieru-kit creation-save <path> <history>     the slide editor's copy on stdin, written over the file
//!   mieru-kit creation-history <path> <history>  the versions kept, newest first
//!   mieru-kit creation-restore <path> <history> <id>    puts one of them back
//!
//! Errors go to stderr with a non-zero exit, in words a person can act on.

mod annotate;
mod creation;
mod deck;
mod docx;
mod sheet;

use std::io::{self, Read, Write};
use std::path::Path;

use serde_json::{json, Value};

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let result = match args.first().map(String::as_str) {
        Some("sheet-read") => args.get(1).ok_or("Which file?".to_string()).and_then(|p| sheet::read(Path::new(p), args.get(2).map(Path::new))),
        Some("sheet-write") => args.get(1).zip(args.get(2)).ok_or("From which file, and where to?".to_string()).and_then(|(p, o)| stdin().and_then(|t| sheet::write((p != "-").then(|| Path::new(p)), &t, Path::new(o)))),
        Some("md") => stdin().map(|t| markdown(&t)),
        Some("md-blocks") => stdin().map(|t| md_blocks(&t)),
        Some("annotate") => args.get(1).ok_or("Which file?".to_string()).and_then(|p| stdin().and_then(|t| annotate::annotate(Path::new(p), &t))),
        Some("pptx-deck") => args.get(1).zip(args.get(2)).ok_or("Which file, and which folder for its pictures?".to_string()).and_then(|(p, d)| deck::import(Path::new(p), Path::new(d))),
        Some("deck-pptx") => args.get(1).ok_or("Where to?".to_string()).and_then(|p| stdin().and_then(|t| deck::export(&t, Path::new(p)))),
        Some("docx-read") => args.get(1).zip(args.get(2)).ok_or("Which file, and which folder for its pictures?".to_string()).and_then(|(p, d)| docx::read(Path::new(p), (d != "-").then(|| Path::new(d)))),
        Some("docx-write") => args.get(1).zip(args.get(2)).ok_or("From which file, and where to?".to_string()).and_then(|(p, o)| stdin().and_then(|t| docx::write(Path::new(p), &t, Path::new(o)))),
        Some("creation-guide") => args.get(1).ok_or("Which type?".to_string()).and_then(|k| creation::guide(k)),
        Some("creation-new") => args.get(1).ok_or("Which file?".to_string()).and_then(|p| creation::new(Path::new(p))),
        Some("creation-read") => args.get(1).ok_or("Which file?".to_string()).and_then(|p| creation::outline(Path::new(p), args.get(2).map(String::as_str))),
        Some("creation-edit") => args.get(1).zip(args.get(2)).ok_or("Which file, and where are its versions?".to_string()).and_then(|(p, h)| stdin().and_then(|t| creation::edit(Path::new(p), &t, Path::new(h), args.get(3).is_some_and(|a| a == "editor")))),
        Some("creation-save") => args.get(1).zip(args.get(2)).ok_or("Which file, and where are its versions?".to_string()).and_then(|(p, h)| stdin().and_then(|t| creation::save(Path::new(p), &t, Path::new(h)))),
        Some("creation-history") => args.get(1).zip(args.get(2)).ok_or("Which file, and where are its versions?".to_string()).and_then(|(p, h)| creation::history(Path::new(p), Path::new(h))),
        Some("creation-restore") => args.get(1).zip(args.get(2)).zip(args.get(3)).ok_or("Which version?".to_string()).and_then(|((p, h), i)| creation::restore(Path::new(p), Path::new(h), i)),
        Some("--version") => Ok(env!("CARGO_PKG_VERSION").to_string()),
        _ => Err("usage: mieru-kit sheet-read <path> [<dir>] | sheet-write <path> <out> | annotate <path> | pptx-deck <path> <dir> | deck-pptx <out> | docx-read <path> <dir> | docx-write <path> <out> | md | md-blocks".into()),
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
