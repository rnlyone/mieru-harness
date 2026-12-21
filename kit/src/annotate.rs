//! `mieru-kit annotate <path>`: comments made on a preview, turned into a review draft.
//!
//! Notes come on stdin as JSON {out, notes:[{page, quote, comment}]}; `page` is the page of
//! the preview (1-based), which is all the preview knows. Each note is placed back in the
//! file it came from: the slide of a deck, the heading and paragraph of a Word document,
//! the cell of a sheet, else the page. The draft is Markdown, written to `out`; the answer
//! is JSON {path, notes:[{location, quote, comment}]}.

use std::fs::File;
use std::io::Read;
use std::path::Path;

use calamine::{open_workbook_auto, Data, Reader};
use quick_xml::events::Event;
use serde::Deserialize;
use serde_json::json;

#[derive(Deserialize)]
struct Input {
    out: String,
    #[serde(default)]
    notes: Vec<Note>,
}

#[derive(Deserialize, Clone)]
struct Note {
    #[serde(default)]
    page: usize,
    #[serde(default)]
    quote: String,
    #[serde(default)]
    comment: String,
    /// Where it is, when the preview knows exactly (a sheet's cell).
    #[serde(default)]
    location: String,
}

/// Lower case with every run of whitespace made one space: text read back from a PDF
/// breaks lines where the document did not.
fn norm(s: &str) -> String {
    s.split_whitespace().collect::<Vec<_>>().join(" ").to_lowercase()
}

/// Whether `quote` is in `text`: whole, else its first or last 40 characters (a selection
/// across a page break or a hyphenated line still finds its place).
fn contains(text: &str, quote: &str) -> bool {
    let (t, q) = (norm(text), norm(quote));
    if q.is_empty() {
        return false;
    }
    if t.contains(&q) {
        return true;
    }
    let chars: Vec<char> = q.chars().collect();
    if chars.len() < 24 {
        return false;
    }
    let head: String = chars.iter().take(40).collect();
    let tail: String = chars.iter().rev().take(40).collect::<Vec<_>>().into_iter().rev().collect();
    t.contains(head.trim()) || t.contains(tail.trim())
}

fn zip_text(path: &Path, name: &str) -> Option<String> {
    let mut z = zip::ZipArchive::new(File::open(path).ok()?).ok()?;
    let mut f = z.by_name(name).ok()?;
    let mut s = String::new();
    f.read_to_string(&mut s).ok()?;
    Some(s)
}

// -- Word ------------------------------------------------------------------------------

struct Para {
    text: String,
    heading: Option<String>,
}

/// The paragraphs of word/document.xml, each with the heading it falls under.
fn docx_paragraphs(path: &Path) -> Vec<Para> {
    let Some(xml) = zip_text(path, "word/document.xml") else { return vec![] };
    let mut r = quick_xml::Reader::from_str(&xml);
    let mut out = vec![];
    let (mut text, mut style, mut in_text) = (String::new(), String::new(), false);
    let mut heading: Option<String> = None;
    loop {
        match r.read_event() {
            Ok(Event::Start(e)) | Ok(Event::Empty(e)) => match e.name().as_ref() {
                b"w:p" => {
                    text.clear();
                    style.clear();
                }
                b"w:t" => in_text = true,
                b"w:tab" => text.push(' '),
                b"w:pStyle" => {
                    for a in e.attributes().flatten() {
                        if a.key.as_ref() == b"w:val" {
                            style = String::from_utf8_lossy(&a.value).to_string();
                        }
                    }
                }
                _ => {}
            },
            Ok(Event::Text(t)) if in_text => text.push_str(&t.unescape().unwrap_or_default()),
            Ok(Event::End(e)) => match e.name().as_ref() {
                b"w:t" => in_text = false,
                b"w:p" => {
                    let s = style.to_lowercase();
                    let t = text.trim().to_string();
                    if (s.starts_with("heading") || s == "title") && !t.is_empty() {
                        heading = Some(t.clone());
                    }
                    if !t.is_empty() {
                        out.push(Para { text: t, heading: heading.clone() });
                    }
                }
                _ => {}
            },
            Ok(Event::Eof) | Err(_) => break,
            _ => {}
        }
    }
    out
}

fn docx_place(paras: &[Para], n: &Note) -> Option<String> {
    let i = paras.iter().position(|p| contains(&p.text, &n.quote))?;
    let p = &paras[i];
    Some(match &p.heading {
        Some(h) if h != &p.text => format!("Section \"{}\", paragraph {}", h, i + 1),
        _ => format!("Paragraph {}", i + 1),
    })
}

// -- PowerPoint ------------------------------------------------------------------------

/// The text of each slide (ppt/slides/slideN.xml), in slide order.
fn pptx_slides(path: &Path) -> Vec<String> {
    let mut out = vec![];
    for i in 1.. {
        let Some(xml) = zip_text(path, &format!("ppt/slides/slide{i}.xml")) else { break };
        let mut r = quick_xml::Reader::from_str(&xml);
        let (mut text, mut in_text) = (String::new(), false);
        loop {
            match r.read_event() {
                Ok(Event::Start(e)) if e.name().as_ref() == b"a:t" => in_text = true,
                Ok(Event::End(e)) if e.name().as_ref() == b"a:t" => in_text = false,
                Ok(Event::End(e)) if e.name().as_ref() == b"a:p" => text.push('\n'),
                Ok(Event::Text(t)) if in_text => text.push_str(&t.unescape().unwrap_or_default()),
                Ok(Event::Eof) | Err(_) => break,
                _ => {}
            }
        }
        out.push(text);
        if i > 2000 {
            break;
        }
    }
    out
}

fn pptx_place(slides: &[String], n: &Note) -> String {
    // The preview has a page per slide; the quote decides when it is found elsewhere.
    let i = slides.iter().position(|s| contains(s, &n.quote)).unwrap_or(n.page.max(1) - 1);
    let title = slides.get(i).and_then(|s| s.lines().map(str::trim).find(|l| !l.is_empty())).unwrap_or("");
    if title.is_empty() { format!("Slide {}", i + 1) } else { format!("Slide {} \"{}\"", i + 1, title) }
}

// -- sheets ----------------------------------------------------------------------------

fn column(mut c: usize) -> String {
    let mut s = String::new();
    c += 1;
    while c > 0 {
        let r = (c - 1) % 26;
        s.insert(0, (b'A' + r as u8) as char);
        c = (c - 1) / 26;
    }
    s
}

/// Every non-empty cell as (Sheet!A1, text).
fn sheet_cells(path: &Path) -> Vec<(String, String)> {
    let Ok(mut book) = open_workbook_auto(path) else { return vec![] };
    let mut out = vec![];
    for name in book.sheet_names().to_owned() {
        let Ok(range) = book.worksheet_range(&name) else { continue };
        let (r0, c0) = range.start().unwrap_or((0, 0));
        for (r, row) in range.rows().enumerate() {
            for (c, v) in row.iter().enumerate() {
                let t = match v {
                    Data::Empty => continue,
                    Data::String(s) => s.clone(),
                    other => other.to_string(),
                };
                out.push((format!("{}!{}{}", name, column(c0 as usize + c), r0 as usize + r + 1), t));
            }
            if out.len() > 200_000 {
                return out;
            }
        }
    }
    out
}

fn sheet_place(cells: &[(String, String)], n: &Note) -> Option<String> {
    let q = norm(&n.quote);
    // The cell holding the quote, or the first cell the quote holds (a selection across cells).
    cells
        .iter()
        .find(|(_, t)| contains(t, &n.quote))
        .or_else(|| cells.iter().find(|(_, t)| norm(t).len() >= 3 && q.contains(&norm(t))))
        .map(|(a, _)| format!("Cell {a}"))
}

// -- the draft -------------------------------------------------------------------------

pub fn annotate(path: &Path, input: &str) -> Result<String, String> {
    let input: Input = serde_json::from_str(input).map_err(|e| format!("Notes are not valid JSON: {e}"))?;
    if input.notes.is_empty() {
        return Err("There are no comments to draft.".into());
    }
    let ext = path.extension().and_then(|e| e.to_str()).unwrap_or("").to_ascii_lowercase();
    let paras = if ext == "docx" { docx_paragraphs(path) } else { vec![] };
    let slides = if ext == "pptx" { pptx_slides(path) } else { vec![] };
    let cells = if ["xlsx", "xlsm", "xls", "xlsb", "ods"].contains(&ext.as_str()) { sheet_cells(path) } else { vec![] };

    let name = path.file_name().and_then(|n| n.to_str()).unwrap_or("the file");
    let mut md = format!(
        "# Review notes: {name}\n\nFile: `{}`\n\nComments made on this file in the preview. Use them to revise it: each one says where it applies, \
         the text it is about, and what to change.\n",
        path.display()
    );
    let mut placed = vec![];
    for (i, n) in input.notes.iter().enumerate() {
        let page = format!("Page {}", n.page.max(1));
        let location = if !n.location.trim().is_empty() { n.location.trim().to_string() } else { match ext.as_str() {
            "pptx" => pptx_place(&slides, n),
            "docx" => docx_place(&paras, n).map(|p| format!("{p} (page {})", n.page.max(1))).unwrap_or(page),
            "xlsx" | "xlsm" | "xls" | "xlsb" | "ods" => sheet_place(&cells, n).unwrap_or(page),
            _ => page,
        } };
        md.push_str(&format!("\n## {}. {}\n\n", i + 1, location));
        let quote = n.quote.trim();
        if !quote.is_empty() {
            for line in quote.lines() {
                md.push_str(&format!("> {}\n", line.trim()));
            }
            md.push('\n');
        }
        md.push_str(if n.comment.trim().is_empty() { "(No comment: revisit this part.)" } else { n.comment.trim() });
        md.push('\n');
        placed.push(json!({"location": location, "quote": quote, "comment": n.comment.trim()}));
    }
    if let Some(dir) = Path::new(&input.out).parent() {
        std::fs::create_dir_all(dir).map_err(|e| format!("Cannot make {}: {e}", dir.display()))?;
    }
    std::fs::write(&input.out, md).map_err(|e| format!("Cannot write {}: {e}", input.out))?;
    Ok(json!({"path": input.out, "notes": placed}).to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn finds_quotes_across_line_breaks() {
        assert!(contains("The quick brown\nfox jumps", "quick brown fox"));
        assert!(!contains("abc", ""));
        assert_eq!(column(0), "A");
        assert_eq!(column(27), "AB");
    }
}
