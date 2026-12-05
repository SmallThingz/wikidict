//! Read and index a single, explicitly selected raw language member on its I/O worker.
//! The result owns the *same* bytes that furnished the hash, extents and validated records.
//! This module does not open a database, create a file, follow aliases or publish anything.
mod validator;
#[cfg(test)]
mod tests;
use crate::{invalid, layout, Dictionary};
use rustix::fs::{fcntl_getfl, OFlags};
use sha2::{Digest, Sha256};
use std::{
    borrow::Cow, fs::File, io::{self, Seek}, os::unix::fs::{FileExt, MetadataExt},
};

const MAX_BYTES: usize = 1 << 20;
const MAX_WORDS: usize = 4096;
// The validator accepts longer titles than dict_lookup_json and Reader::lookup.
const MAX_LOOKUP_TITLE: usize = 4096;

fn unsupported(reason: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::Unsupported, reason)
}

// Positions are within the immutable, <=1 MiB storage allocation (raw == logical).
struct Extent { title: u32, end_title: u32, payload: u32, end_payload: u32 }

/// A proposed dictionary and word index, NOT a registered edition or evidence of a free slot.
/// Before any commit the installer must check the supported legacy decoder profile,
/// backing bytes, duplicates, scoped owners and alias-source collisions in one exclusive
/// file/SQLite transaction protocol. Indexing two grants is not a group commit.
#[must_use]
pub struct IndexedMember {
    bytes: Vec<u8>,
    row: Dictionary,
    index: Vec<Extent>,
}

/// Proposed legacy words tuple, in LibraryDatabase column order. For a language
/// member the record key is the original title, never the folded search key.
pub struct WordRow<'a> {
    pub dictionary: &'a str,
    pub title: &'a str,
    pub normalized: Cow<'a, str>,
    pub payload: u64,
    pub length: u32,
    pub record_key: &'a str,
    pub source_kind: &'static str,
}

impl IndexedMember {
    pub fn storage_bytes(&self) -> &[u8] { &self.bytes }
    pub fn proposed_dictionary(&self) -> &Dictionary { &self.row }
    pub fn words(&self) -> impl ExactSizeIterator<Item = WordRow<'_>> {
        self.index.iter().map(|e| {
            let title = std::str::from_utf8(&self.bytes[e.title as usize..e.end_title as usize])
                .expect("immutable indexed ASCII title");
            let normalized = if title.bytes().any(|b| b.is_ascii_uppercase()) {
                Cow::Owned(title.to_ascii_lowercase())
            } else { Cow::Borrowed(title) };
            WordRow { dictionary: &self.row.id, title, normalized, payload: e.payload.into(),
                length: e.end_payload - e.payload, record_key: title, source_kind: "language" }
        })
    }
}

// Check the granted open file, not a name the provider could rebind. Positional reads
// also prevent a duplicate descriptor's moving cursor from splicing two ranges.
fn snapshot(mut file: File) -> io::Result<Vec<u8>> {
    let before = file.metadata()?;
    if !before.is_file() {
        return Err(unsupported("a seekable regular dictionary grant is required"));
    }
    if (fcntl_getfl(&file)? & OFlags::ACCMODE) != OFlags::RDONLY || file.stream_position()? != 0 {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "expected read-only grant at offset zero"));
    }
    if before.len() > MAX_BYTES as u64 { return Err(unsupported("raw member exceeds 1 MiB profile")); }
    let n = before.len() as usize;
    if n < 9 { return Err(invalid("truncated WIKBLB08 header")); }
    let mut bytes = Vec::new();
    bytes.try_reserve_exact(n).map_err(|e| io::Error::new(io::ErrorKind::OutOfMemory, e))?;
    bytes.resize(n, 0);
    file.read_exact_at(&mut bytes, 0)?;
    loop {
        match file.read_at(&mut [0], n as u64) {
            Ok(0) => break,
            Ok(_) => return Err(invalid("grant grew during read")),
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(e),
        }
    }
    let after = file.metadata()?;
    let stamp = |m: &std::fs::Metadata| (m.len(), m.mtime(), m.mtime_nsec(), m.ctime(), m.ctime_nsec());
    if stamp(&before) != stamp(&after) { return Err(invalid("grant changed during read")); }
    Ok(bytes)
}

fn nul<'a>(data: &'a [u8], pos: &mut usize) -> io::Result<&'a str> {
    let rest = &data[*pos..];
    // CountingInput.nul permits at most 65535 bytes before the terminator.
    let n = rest[..rest.len().min(65536)].iter().position(|&b| b == 0)
        .ok_or_else(|| invalid("unterminated or oversized member field"))?;
    let value = std::str::from_utf8(&rest[..n]).map_err(|_| invalid("invalid UTF-8 in member"))?;
    *pos += n + 1;
    Ok(value)
}

fn record_length(data: &[u8], pos: &mut usize) -> io::Result<usize> {
    let mut length = 0;
    // Every extent inside this storage profile fits a canonical three-octet ULEB.
    for shift in [0, 7, 14] {
        let b = *data.get(*pos).ok_or_else(|| invalid("truncated record size"))?;
        *pos += 1;
        length |= usize::from(b & 127) << shift;
        if b < 128 {
            if (shift != 0 && b == 0) || !(4..=(data.len() - *pos)).contains(&length) {
                return Err(invalid("invalid record size"));
            }
            return Ok(length);
        }
    }
    Err(invalid("record size exceeds storage extent"))
}

/// Index only after the worker has explicit consent for this grant and exact provider
/// display name. Recognizes a validated legacy release filename, otherwise a plain local
/// .wikblb name is unscoped. Refuses malformed release-like names. The scope is a local acquisition label, not an origin signature.
/// Supports raw WIKBLB08 language members with DPR2/3/H complete records and printable ASCII
/// titles of at most 4096 bytes only. Caps are 1 MiB and 4096 rows per member, not whole-edition limits.
/// All-or-error; never use an indexed result to report install success.
pub fn index_selected(input: File, display_name: &str) -> io::Result<IndexedMember> {
    if display_name.is_empty() || display_name.len() > 255 || display_name.contains(['/', '\\', '\0']) {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "expected one exact member name"));
    }
    if display_name.ends_with(".xz") {
        return Err(unsupported("compressed import is not supported by this profile"));
    }
    let bytes = snapshot(input)?;
    if bytes.starts_with(b"\xfd7zXZ\0") {
        return Err(unsupported("compressed import is not supported by this profile"));
    }
    if &bytes[..8] != b"WIKBLB08" { return Err(invalid("invalid WIKBLB08 magic")); }
    if bytes[8] != 1 { return Err(unsupported("only language members can be indexed")); }
    let mut pos = 9;
    let code = nul(&bytes, &mut pos)?;
    let heading = nul(&bytes, &mut pos)?;
    // JVM Char.isWhitespace additionally includes these four ASCII separators.
    // Use the conservative union before treating a heading as an owner name.
    if heading.chars().all(|c| c.is_whitespace() || matches!(c, '\u{1c}'..='\u{1f}')) {
        return Err(invalid("blank dictionary language heading"));
    }
    let header = &bytes[..pos];
    let member = layout::member("language", heading)?;
    let edition = match layout::release_member(display_name) {
        Some((scope, stem)) if member.file_stem().and_then(|s| s.to_str()) == Some(stem) => scope,
        Some(_) => return Err(invalid("release member does not match header heading")),
        None if display_name.strip_suffix(".wikblb").is_some_and(|s| !s.is_empty() && !s.contains("wiktionary-")) => "",
        None => return Err(unsupported("unrecognized acquisition name; scope not inferred")),
    };
    let mut validator = validator::Validator::open()?;
    let mut index = Vec::new();
    let mut previous: Option<&str> = None;
    while pos < bytes.len() {
        if index.len() == MAX_WORDS { return Err(unsupported("member exceeds 4096 word profile")); }
        let start = pos;
        let title = nul(&bytes, &mut pos)?;
        if title.len() > MAX_LOOKUP_TITLE {
            return Err(unsupported("record title exceeds native lookup byte limit"));
        }
        if title.is_empty() || previous.is_some_and(|s| title <= s) {
            return Err(invalid("empty, duplicate or unsorted record title"));
        }
        // Android uses UCharacter.foldCase(value,true). Neither Rust lowercase nor
        // the renderer's search lowercase is equivalent for general Unicode.
        if !title.is_ascii() { return Err(unsupported("non-ASCII titles need Android-compatible full case folding")); }
        if title.bytes().any(|b| b.is_ascii_control()) { return Err(unsupported("non-printing ASCII title")); }
        let length = record_length(&bytes, &mut pos)?;
        let end = pos + length;
        let payload = &bytes[pos..end];
        if !matches!(&payload[..4], b"DPR2" | b"DPR3" | b"DPRH") {
            return Err(unsupported("unsupported presentation generation"));
        }
        validator.record(header, title, payload)?;
        index.try_reserve(1).map_err(|e| io::Error::new(io::ErrorKind::OutOfMemory, e))?;
        index.push(Extent { title: start as u32, end_title: (start + title.len()) as u32,
            payload: pos as u32, end_payload: end as u32 });
        previous = Some(title);
        pos = end;
    }
    if index.is_empty() { return Err(invalid("language dictionary has no entries")); }
    let hash = format!("{:x}", Sha256::digest(&bytes));
    let id = if edition.is_empty() { hash } else { format!("{hash}-{edition}") };
    let row = Dictionary { id, language: heading.into(), code: code.into(), kind: "language".into(),
        count: index.len() as u64, bytes: bytes.len() as u64, edition: edition.into() };
    Ok(IndexedMember { bytes, row, index })
}
