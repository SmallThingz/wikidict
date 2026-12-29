//! Decode only the dict.h result envelopes. Entry itself is opaque semantic
//! JSON; the native reader decoder, not this module, owns the presentation schema.
use super::{Error, Kind, Presentation, SearchPage, Stats};
use serde::Deserialize;
use serde_json::Value;

#[derive(Deserialize)]
struct Hit { title: String }

#[derive(Deserialize)]
struct Results<'a> {
    schema: &'a str,
    operation: &'a str,
    match_mode: &'a str,
    query: String,
    kind: Kind,
    #[serde(deserialize_with = "Deserialize::deserialize")]
    language: Option<String>,
    record_count: usize,
    total_matches: usize,
    offset: usize,
    has_more: bool,
    matches: Vec<Hit>,
    entries: Vec<Value>,
}

fn schema(actual: &str, expected: &'static str) -> Result<(), Error> {
    if actual == expected { Ok(()) } else { Err(Error::InvalidResponse(expected)) }
}

pub(super) fn languages(bytes: &[u8]) -> Result<Vec<String>, Error> {
    #[derive(Deserialize)]
    struct Catalog<'a> { schema: &'a str, languages: Vec<String> }
    let r: Catalog = serde_json::from_slice(bytes)?;
    schema(r.schema, "dict.languages.v1")?;
    Ok(r.languages)
}

pub(super) fn stats(bytes: &[u8]) -> Result<Stats, Error> {
    #[derive(Deserialize)]
    struct Usage<'a> { schema: &'a str, #[serde(flatten)] stats: Stats }
    let r: Usage = serde_json::from_slice(bytes)?;
    schema(r.schema, "dict.stats.v1")?;
    Ok(r.stats)
}

pub(super) fn search(bytes: &[u8], query: &str, limit: usize, offset: usize) -> Result<SearchPage, Error> {
    let r: Results = serde_json::from_slice(bytes)?;
    schema(r.schema, "dict.results.v1")?;
    let remaining = r.total_matches.saturating_sub(offset);
    if r.operation != "search" || r.match_mode != "exact-utf8-prefix" || r.query != query
        || r.offset != offset || !r.entries.is_empty() || r.total_matches > r.record_count
        || r.matches.len() != remaining.min(limit) || r.has_more != (remaining > limit)
    {
        return Err(Error::InvalidResponse("inconsistent exact-prefix search page"));
    }
    // Title bytes and their order are authoritative native reader results, not a
    // second Rust collation or storage index.
    Ok(SearchPage {
        titles: r.matches.into_iter().map(|hit| hit.title).collect(),
        total_matches: r.total_matches, offset, has_more: r.has_more,
    })
}

// The ABI's 32 levels of nested tables can exceed serde_json's ordinary
// recursion limit (row/cell arrays are separate JSON containers). For these
// uncommon deep replies, bound depth *before* raising the parser limit, and
// give recursive parsing/error cleanup its own explicitly sized scoped stack.
const MAX_JSON_DEPTH: usize = 512;

fn depth(bytes: &[u8]) -> Result<usize, Error> {
    let (mut n, mut peak) = (0usize, 0usize);
    let (mut string, mut escaped) = (false, false);
    for &b in bytes {
        if string {
            if escaped { escaped = false; }
            else if b == b'\\' { escaped = true; }
            else if b == b'"' { string = false; }
        } else {
            match b {
                b'"' => string = true,
                b'[' | b'{' => {
                    n += 1;
                    if n > MAX_JSON_DEPTH { return Err(Error::InvalidResponse("JSON nesting exceeds reader limit")); }
                    peak = peak.max(n);
                }
                b']' | b'}' => n = n.checked_sub(1).ok_or(Error::InvalidResponse("unbalanced JSON"))?,
                _ => {}
            }
        }
    }
    // serde_json checks syntax, including matching delimiter kinds.
    if n != 0 || string { return Err(Error::InvalidResponse("incomplete JSON")); }
    Ok(peak)
}

pub(super) fn lookup(bytes: &[u8], query: Option<&str>, missing: bool) -> Result<Option<Presentation>, Error> {
    // Common case needs no second scan, helper thread or unbounded parser.
    match serde_json::from_slice(bytes) {
        Ok(r) => finish_lookup(r, query, missing, false),
        Err(e) if e.is_syntax() && depth(bytes)? >= 127 => {
            std::thread::scope(|s| {
                let task = std::thread::Builder::new().stack_size(8 * 1024 * 1024)
                    .spawn_scoped(s, || {
                        let mut de = serde_json::Deserializer::from_slice(bytes);
                        de.disable_recursion_limit();
                        let r = Results::deserialize(&mut de)?;
                        de.end()?;
                        finish_lookup(r, query, missing, true)
                    })
                    .map_err(|source| Error::Io { operation: "start deep JSON worker", source })?;
                task.join().map_err(|_| Error::InvalidResponse("deep JSON decoder panicked"))?
            })
        }
        Err(e) => Err(e.into()),
    }
}

fn finish_lookup(mut r: Results<'_>, query: Option<&str>, missing: bool, deep: bool)
    -> Result<Option<Presentation>, Error>
{
    schema(r.schema, "dict.results.v1")?;
    let count = if missing { 0 } else { 1 };
    if r.operation != "lookup" || r.match_mode != "exact-utf8"
        || query.is_some_and(|q| q != r.query) || r.query.is_empty()
        || r.total_matches != count || r.total_matches > r.record_count
        || r.entries.len() != count || !r.matches.is_empty() || r.offset != 0 || r.has_more
    {
        return Err(Error::InvalidResponse("inconsistent exact lookup result"));
    }
    let Some(entry) = r.entries.pop() else { return Ok(None) };
    if entry.get("title").and_then(Value::as_str).is_none_or(str::is_empty) {
        return Err(Error::InvalidResponse("entry has no title"));
    }
    Ok(Some(Presentation { entry, query: r.query, selection_kind: r.kind,
        selection_language: r.language, deep }))
}

// Drop a deep DOM on any recipient thread without recursive Value destruction.
// Only iterators on the current branch are kept (no second copy of a wide tree).
pub(super) fn drop_deep(root: Value) {
    enum Children { Array(std::vec::IntoIter<Value>), Object(serde_json::map::IntoIter) }
    let mut stack = Vec::new();
    let mut value = root;
    loop {
        match value {
            Value::Array(a) => stack.push(Children::Array(a.into_iter())),
            Value::Object(o) => stack.push(Children::Object(o.into_iter())),
            _ => {}
        }
        loop {
            let child = match stack.last_mut() {
                None => return,
                Some(Children::Array(i)) => i.next(),
                Some(Children::Object(i)) => i.next().map(|(_, v)| v),
            };
            if let Some(v) = child { value = v; break; }
            stack.pop();
        }
    }
}
