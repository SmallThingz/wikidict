mod learning;
mod sections;
use std::{fmt::Write, slice, str};
type Result<T> = std::result::Result<T, ()>;
struct Input<'a>(&'a [u8]);
impl<'a> Input<'a> {
    fn take(&mut self, n: usize) -> Result<&'a [u8]> {
        let v = self.0.get(..n).ok_or(())?;
        self.0 = &self.0[n..];
        Ok(v)
    }
    fn byte(&mut self) -> Result<u8> {
        Ok(self.take(1)?[0])
    }
    fn word(&mut self) -> Result<usize> {
        Ok(u32::from_le_bytes(self.take(4)?.try_into().unwrap()) as usize)
    }
    fn zero(&mut self, n: usize) -> Result<()> {
        if self.take(n)?.iter().any(|&v| v != 0) {
            return Err(());
        }
        Ok(())
    }
    fn text(&mut self, c: bool) -> Result<&'a str> {
        let n = if c {
            self.0.iter().position(|&b| b == 0).ok_or(())?
        } else {
            self.word()?
        };
        if n > 32 << 20 {
            return Err(());
        }
        let s = str::from_utf8(self.take(n)?).map_err(|_| ())?;
        if c {
            self.zero(1)?
        }
        Ok(s)
    }
}
struct Line<'a> {
    tag: u8,
    text: &'a str,
    links: Vec<(&'a str, &'a str)>,
}
const LABELS: [&str; 11] = [
    "Etymology",
    "Pronunciation",
    "Headword",
    "Synonyms",
    "Antonyms",
    "Usage notes",
    "Related terms",
    "Derived terms",
    "Translations",
    "Forms",
    "References",
];
fn quote(out: &mut String, s: &str) {
    out.push('"');
    let mut start = 0;
    for (i, b) in s.bytes().enumerate() {
        if b >= 32 && b != 34 && b != 92 {
            continue;
        }
        out.push_str(&s[start..i]);
        match b {
            34 => out.push_str("\\\""),
            92 => out.push_str("\\\\"),
            _ => {
                let _ = write!(out, "\\u{b:04x}");
            }
        }
        start = i + 1;
    }
    out.push_str(&s[start..]);
    out.push('"');
}
fn span(out: &mut String, text: &str, target: &str) {
    if out.ends_with('}') {
        out.push(',')
    }
    out.push_str("{\"text\":");
    quote(out, text);
    if !target.is_empty() {
        out.push_str(",\"target\":");
        quote(out, target)
    }
    out.push('}');
}
// Kaikki stores link labels, not offsets. Han, kana and Southeast Asian
// scripts can abut another word without an intervening space.
fn joined(left: &str, right: &str) -> bool {
    let Some(a) = left.chars().next_back() else {
        return false;
    };
    let Some(b) = right.chars().next() else {
        return false;
    };
    if matches!(b, '\u{0300}'..='\u{036f}' | '\u{fe00}'..='\u{fe0f}' | '\u{200d}')
        || a == '\u{200d}'
    {
        return true;
    }
    let contiguous = |c: char| {
        matches!(c,
        '\u{0e00}'..='\u{0eff}' | '\u{1000}'..='\u{109f}' | '\u{1780}'..='\u{17ff}' |
        '\u{3040}'..='\u{30ff}' | '\u{3400}'..='\u{9fff}' | '\u{20000}'..='\u{323af}')
    };
    a.is_alphanumeric() && b.is_alphanumeric() && !contiguous(a) && !contiguous(b)
}
fn term(out: &mut String, word: &str) {
    // Keep the complete qualifier visible, but outside the linked word.
    let (key, qualifier) = word
        .rsplit_once(" (")
        .filter(|(key, tail)| !key.is_empty() && tail.ends_with(')'))
        .map_or((word, ""), |(key, _)| (key, &word[key.len()..]));
    span(out, key, key);
    if !qualifier.is_empty() {
        span(out, qualifier, "")
    }
}
fn spans(out: &mut String, line: &Line) {
    let text = line.text;
    if line.tag == 4 && text.is_empty() {
        for (i, &(label, target)) in line.links.iter().enumerate() {
            if i != 0 {
                span(out, ", ", "")
            }
            span(out, label, target)
        }
        return;
    }
    if line.tag == 1 {
        if let Some(word) = text.strip_prefix("See ").filter(|w| !w.is_empty()) {
            span(out, "See ", "");
            span(out, word, word);
            return;
        }
    }
    if matches!(line.tag, 7 | 8) {
        let words = text
            .strip_prefix("Synonyms: ")
            .or_else(|| text.strip_prefix("Antonyms: "))
            .unwrap_or(text);
        for (i, word) in words.split(", ").enumerate() {
            if i != 0 {
                span(out, ", ", "")
            }
            term(out, word)
        }
        return;
    }
    // Other relations have one record per word. Commas belong to the
    // word or its qualifiers, not to a second target.
    if matches!(line.tag, 10..=12) {
        let word = if let Some((lang, word)) = text.split_once(": ") {
            span(out, &text[..lang.len() + 2], "");
            word
        } else {
            text
        };
        term(out, word);
        return;
    }
    let mut ranges = Vec::new();
    for &(label, key) in &line.links {
        for (p, _) in text.match_indices(label).take(64) {
            let end = p + label.len();
            if joined(&text[..p], label) || joined(label, &text[end..]) {
                continue;
            }
            ranges.push((p, std::cmp::Reverse(end), key));
        }
    }
    ranges.sort_unstable();
    let mut pos = 0;
    for (p, std::cmp::Reverse(end), key) in ranges {
        if p < pos {
            continue;
        }
        if p > pos {
            span(out, &text[pos..p], "")
        }
        span(out, &text[p..end], key);
        pos = end;
    }
    if pos < text.len() || pos == 0 {
        span(out, &text[pos..], "")
    }
}
fn section(out: &mut String, title: &str, lines: &[Line], tag: u8) {
    if out.ends_with('}') {
        out.push(',')
    }
    out.push_str(if tag == 0 {
        "{\"level\":3,\"title\":"
    } else {
        "{\"level\":4,\"title\":"
    });
    quote(out, title);
    out.push_str(",\"blocks\":[");
    let mut number = 0;
    for l in lines
        .iter()
        .filter(|x| if tag == 0 { x.tag < 4 } else { x.tag == tag })
    {
        if out.ends_with('}') {
            out.push(',')
        }
        let kind = match l.tag {
            2 => "definition",
            3 => "example",
            _ => "paragraph",
        };
        let _ = write!(out, "{{\"tag\":{},\"kind\":\"{kind}\",", l.tag);
        if l.tag == 2 {
            number += 1;
            let _ = write!(out, "\"number\":\"{number}\",");
        }
        out.push_str("\"spans\":[");
        spans(out, l);
        out.push_str("]}");
    }
    out.push_str("]}");
}
fn render(data: &[u8], out: &mut String) -> Result<()> {
    let mut r = Input(data);
    let compact = match r.take(4)? {
        b"KAI1" => true,
        b"DPR2" => false,
        _ => return Err(()),
    };
    let mut remaining = if compact {
        0
    } else {
        r.zero(4)?;
        r.word()?
    };
    let mut budget = 1_000_000usize;
    out.push('[');
    while !r.0.is_empty() && (compact || remaining > 0) {
        budget = budget.checked_sub(1).ok_or(())?;
        if !compact {
            remaining -= 1;
            if r.byte()? != 3 {
                return Err(());
            }
        }
        let title = r.text(compact)?;
        if title.is_empty() {
            return Err(());
        }
        let mut count = if compact { 0 } else { r.word()? };
        let mut lines: Vec<Line> = vec![];
        let mut mask = 0u32;
        while compact || count > 0 {
            let mut tag = r.byte()?;
            if compact && tag == 0 {
                break;
            }
            budget = budget.checked_sub(1).ok_or(())?;
            if !compact {
                count -= 1;
                r.take(2)?;
                if !matches!(tag, 0 | 2 | 3) || r.word()? != 1 {
                    return Err(());
                }
                r.zero(3)?;
            }
            let text = r.text(compact)?;
            if !compact {
                r.zero(21)?;
                r.text(false)?;
                r.text(false)?;
                r.zero(1)?;
                if tag == 0 {
                    tag = if text.starts_with("Synonyms:") {
                        7
                    } else if text.starts_with("Antonyms:") {
                        8
                    } else if text.contains(" /") || text.starts_with('/') || text.starts_with('[')
                    {
                        5
                    } else if text.starts_with("See ") {
                        1
                    } else if text.contains('•') {
                        6
                    } else {
                        4
                    };
                }
            }
            if tag == 15 {
                let (label, target) = text.split_once('\t').ok_or(())?;
                let key = target.split('#').next().unwrap_or(target);
                if label.is_empty() || key.is_empty() {
                    continue;
                }
                // Some source editions only supply etymology links.
                if lines.is_empty() {
                    lines.push(Line {
                        tag: 4,
                        text: "",
                        links: vec![],
                    });
                    mask |= 1 << 4;
                }
                let links = &mut lines.last_mut().unwrap().links;
                if links.len() >= 8192 {
                    return Err(());
                }
                links.push((label, key));
                continue;
            }
            if tag > 15 {
                tag = 16;
            }
            mask |= 1u32 << tag;
            lines.push(Line {
                tag,
                text,
                links: vec![],
            });
        }
        let heading = if title.trim().is_empty()
            || title.eq_ignore_ascii_case("unknown")
            || title.eq_ignore_ascii_case("unclassified")
            || (title == "Entry" && !lines.iter().any(|line| line.tag == 1))
        {
            "Other"
        } else {
            title
        };
        section(out, heading, &lines, 0);
        for (i, label) in LABELS.iter().enumerate() {
            let tag = (i + 4) as u8;
            if mask & (1u32 << tag) != 0 {
                section(out, label, &lines, tag)
            }
        }
        if mask & (1 << 16) != 0 {
            section(out, "Other", &lines, 16);
        }
        if out.len() > 256 << 20 {
            return Err(());
        }
    }
    if !compact {
        r.zero(20)?
    }
    if out.len() < 2 || remaining != 0 || !r.0.is_empty() {
        return Err(());
    }
    out.push(']');
    Ok(())
}
#[no_mangle]
pub unsafe extern "C" fn wd_render(data: *const u8, n: usize, len: *mut usize) -> *mut u8 {
    if data.is_null() || len.is_null() || n > 64 << 20 {
        return std::ptr::null_mut();
    }
    let mut out = String::with_capacity(n);
    if render(slice::from_raw_parts(data, n), &mut out).is_err() {
        return std::ptr::null_mut();
    }
    *len = out.len();
    Box::into_raw(out.into_bytes().into_boxed_slice()) as *mut u8
}
#[no_mangle]
pub unsafe extern "C" fn wd_free(data: *mut u8, n: usize) {
    if !data.is_null() {
        drop(Box::from_raw(std::ptr::slice_from_raw_parts_mut(data, n)))
    }
}
