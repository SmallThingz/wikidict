//! Decode only the dict.h result envelopes. Entry itself is opaque semantic
//! JSON; the Zig decoder, not this module, owns the presentation schema.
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
    // Title bytes and their order are authoritative Zig results, not a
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

#[cfg(test)]
mod tests {
    use super::*;

    const PISANY: &[u8] = include_bytes!("../../../desktop/tests/fixtures/bew-pisany/lookup.expected.json");

    #[test]
    fn rejects_wrong_schema_query_cardinality_and_trailing_data() {
        let mut r: Value = serde_json::from_slice(PISANY).unwrap();
        assert!(lookup(PISANY, Some("not pisany"), false).is_err());
        assert!(lookup(PISANY, Some("pisany"), true).is_err());
        let mut extra = PISANY.to_vec();
        extra.extend_from_slice(b"{}");
        assert!(lookup(&extra, None, false).is_err());
        r["schema"] = "dict.languages.v1".into();
        assert!(lookup(&serde_json::to_vec(&r).unwrap(), None, false).is_err());
    }

    #[test]
    fn bound_ignores_brackets_and_escaped_quotes_in_strings() {
        assert_eq!(depth(br#"{"x":["[\\" , "\"}]"]}"#).unwrap(), 2);
        let mut nested = vec![b'['; MAX_JSON_DEPTH];
        nested.extend(vec![b']'; MAX_JSON_DEPTH]);
        assert_eq!(depth(&nested).unwrap(), MAX_JSON_DEPTH);
        nested.insert(0, b'[');
        nested.push(b']');
        assert!(matches!(depth(&nested), Err(Error::InvalidResponse(_))));
    }

    // Envelope-only stress fixtures (not recorded production entries).
    fn depth_envelope(entry: &str) -> String {
        format!(r#"{{"schema":"dict.results.v1","operation":"lookup","match_mode":"exact-utf8","query":"depth","kind":"supplemental","language":null,"record_count":1,"total_matches":1,"offset":0,"has_more":false,"matches":[],"entries":[{entry}]}}"#)
    }

    #[test]
    fn deep_lookup_limits_apply_to_parse_error_and_consumer_drop() {
        let make = |n| depth_envelope(&format!(
            r#"{{"title":"depth","extra":{}null{}}}"#, "[".repeat(n), "]".repeat(n)
        ));
        // Three containers precede extra: response, entries array, entry object.
        let mut largest = make(MAX_JSON_DEPTH - 3);
        let p = lookup(largest.as_bytes(), Some("depth"), false).unwrap().unwrap();
        std::thread::Builder::new().stack_size(256 * 1024).spawn(move || drop(p))
            .unwrap().join().unwrap();
        largest.push_str("{}");
        assert!(lookup(largest.as_bytes(), None, false).is_err());
        assert!(matches!(lookup(make(MAX_JSON_DEPTH - 2).as_bytes(), None, false),
            Err(Error::InvalidResponse("JSON nesting exceeds reader limit"))));
    }

    #[test]
    fn deep_mixed_table_contract_is_not_flattened() {
        // Mirrors the decoder's 32-table mixed cell fixture in
        // renderer/src/format/presentation_codec.zig (DeepTableCodecTest).
        // Construct test JSON as text to avoid recursively serializing test setup.
        let mut table = String::from(r##"{"rows":[{"cells":[{"spans":[{"kind":"link","text":"DEEP","target":"Destination","target_fragment":"sense","bold":true,"foreground":"#123456"}]}]}]}"##);
        for i in (0..31).rev() {
            let field = if i % 2 == 0 {
                format!(r#""blocks":[{{"kind":"table","table":{table}}}]"#)
            } else {
                format!(r#""nested_table":{table}"#)
            };
            table = format!(r#"{{"rows":[{{"cells":[{{{field}}}]}}]}}"#);
        }
        let response = depth_envelope(&format!(r#"{{"title":"depth","references":[{{"number":1,"group_number":1,"blocks":[{{"kind":"table","table":{table}}}]}}]}}"#));
        let p = lookup(response.as_bytes(), Some("depth"), false).unwrap().unwrap();
        let mut current = p.entry().pointer("/references/0/blocks/0/table").unwrap();
        for i in 0..31 {
            let cell = &current["rows"][0]["cells"][0];
            current = if i % 2 == 0 { &cell["blocks"][0]["table"] } else { &cell["nested_table"] };
        }
        let span = &current["rows"][0]["cells"][0]["spans"][0];
        assert_eq!(span["text"], "DEEP");
        assert_eq!(span["target"], "Destination");
        assert_eq!(span["target_fragment"], "sense");
        assert_eq!(span["bold"], true);
        assert_eq!(span["foreground"], "#123456");
    }
}
