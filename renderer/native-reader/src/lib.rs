//! Thread-confined client of the official WikiDict native reader reader (dict.h ABI 10).
//!
//! Create, use and drop a `Reader` **inside the app's I/O worker**. Opening,
//! selecting and reading are synchronous. The root must be an app-controlled,
//! immutable prepared edition directory; keep its owner alive until drop. native reader
//! may write derived indexes in .dict-cache beside its inputs. Opening a handle
//! does not select or validate a dictionary. Only Rust-owned data crosses back
//! to the UI. The caller associates each reply with its selection/request ID.

mod ffi;
mod response;

use std::{
    error, fmt, path::Path, ptr::{self, NonNull}, slice,
};

use serde::Deserialize;
use serde_json::Value;

/// Client-side cap on the serialized response admitted for Rust decoding.
/// This is not a bound on the preceding native reader allocation or the size of a JSON DOM.
pub const DEFAULT_MAX_RESPONSE_BYTES: usize = 64 * 1024 * 1024;
const TEXT_LIMIT: usize = 4096;

#[derive(Debug)]
pub enum Error {
    Abi { expected: u32, actual: u32 },
    InvalidInput(&'static str),
    Native { operation: &'static str, status: i32, detail: String },
    ResponseTooLarge { bytes: usize, limit: usize },
    InvalidResponse(&'static str),
    Json(serde_json::Error),
    Io { operation: &'static str, source: std::io::Error },
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Abi { expected, actual } => write!(f, "dictffi ABI {actual}; expected {expected}"),
            Self::InvalidInput(s) => write!(f, "invalid reader input: {s}"),
            Self::Native { operation, status, detail } => {
                write!(f, "dictffi {operation} failed (status {status})")?;
                if !detail.is_empty() { write!(f, ": {detail}")?; }
                Ok(())
            }
            Self::ResponseTooLarge { bytes, limit } => write!(f, "dictffi response is {bytes} bytes; limit is {limit}"),
            Self::InvalidResponse(s) => write!(f, "invalid dictffi response: {s}"),
            Self::Io { operation, source } => write!(f, "{operation}: {source}"),
            Self::Json(e) => write!(f, "invalid dictffi JSON: {e}"),
        }
    }
}

impl error::Error for Error {
    fn source(&self) -> Option<&(dyn error::Error + 'static)> {
        match self { Self::Json(e) => Some(e), Self::Io { source, .. } => Some(source), _ => None }
    }
}

impl From<serde_json::Error> for Error {
    fn from(e: serde_json::Error) -> Self { Self::Json(e) }
}

/// Public selections only. The internal "alias" collection is overlaid by native reader.
#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq)]
#[serde(rename_all = "snake_case")]
pub enum Kind { Language, Thesaurus, Citations, Reconstruction, Rhymes, SignGloss, Supplemental }

impl Kind {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Language => "language", Self::Thesaurus => "thesaurus",
            Self::Citations => "citations", Self::Reconstruction => "reconstruction",
            Self::Rhymes => "rhymes", Self::SignGloss => "sign_gloss",
            Self::Supplemental => "supplemental",
        }
    }
}

/// Complete decoded presentation from the original entries[0]. No flattening,
/// link resolution, text reconstruction or defaulting of absent presentation fields.
/// This is semantic JSON, not a byte-for-byte copy of object-key order or spelling.
pub struct Presentation {
    entry: Value,
    deep: bool,
    query: String,
    selection_kind: Kind,
    selection_language: Option<String>,
}

impl fmt::Debug for Presentation {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Presentation")
            .field("query", &self.query)
            .field("title", &self.title())
            .field("selection_kind", &self.selection_kind)
            .field("selection_language", &self.selection_language)
            .finish_non_exhaustive()
    }
}

impl Drop for Presentation {
    fn drop(&mut self) {
        if self.deep { response::drop_deep(self.entry.take()); }
    }
}

impl Presentation {
    /// Input to the native renderer. Valid after all later reader calls and close.
    pub fn entry(&self) -> &Value { &self.entry }
    /// Displayed canonical record title; may differ from the lookup key on a redirect.
    pub fn title(&self) -> &str { self.entry["title"].as_str().expect("validated entry title") }
    /// Original lookup key, including for random selections. Not an installed-record ID.
    pub fn query(&self) -> &str { &self.query }
    pub fn selection_kind(&self) -> Kind { self.selection_kind }
    pub fn selection_language(&self) -> Option<&str> { self.selection_language.as_deref() }
}

#[derive(Debug, PartialEq, Eq)]
pub struct SearchPage {
    pub titles: Vec<String>,
    pub total_matches: usize,
    pub offset: usize,
    pub has_more: bool,
}

#[derive(Debug, Deserialize)]
pub struct Stats {
    pub kind: Kind,
    #[serde(deserialize_with = "Deserialize::deserialize")]
    pub language: Option<String>,
    pub records: usize,
    pub index_bytes: usize,
    pub index_heap_bytes: usize,
    pub cache_map_bytes: usize,
}

/// Sole, thread-confined owner of a native reader handle. Never send, share or clone it;
/// open it on the worker rather than opening on the UI thread and transferring.
///
/// ```compile_fail
/// fn assert_send<T: Send>() {}
/// assert_send::<wikidict_native_reader::Reader>();
/// ```
pub struct Reader {
    handle: NonNull<ffi::Handle>,
    max_response_bytes: usize,
}

/// Borrows the owner *exclusively*: close, reselect, and another call cannot
/// race this allocation. Only dict_buffer_free can release a native reader buffer.
struct Reply<'r> {
    owner: &'r mut Reader,
    raw: ffi::Buffer,
    status: i32,
}

impl Drop for Reply<'_> {
    fn drop(&mut self) {
        // SAFETY: initialized with {null, 0}; now the single owner of the output.
        unsafe { ffi::dict_buffer_free(self.owner.handle.as_ptr(), &mut self.raw) }
    }
}

impl Reply<'_> {
    fn bytes(&self) -> Result<&[u8], Error> {
        let limit = self.owner.max_response_bytes;
        let len = self.raw.len;
        if len > limit { return Err(Error::ResponseTooLarge { bytes: len, limit }); }
        if len == 0 { return Ok(&[]); }
        if self.raw.data.is_null() { return Err(Error::InvalidResponse("null data with positive length")); }
        // SAFETY: the ABI owns len initialized bytes until this guard frees them;
        // the configured cap is <= isize::MAX. No other handle calls are possible.
        Ok(unsafe { slice::from_raw_parts(self.raw.data, len) })
    }
}

impl Drop for Reader {
    fn drop(&mut self) {
        // SAFETY: sole owner since successful open; no Reply can outlive this Reader.
        unsafe { ffi::dict_close(self.handle.as_ptr()) }
    }
}

impl Reader {
    pub fn open(root: &Path) -> Result<Self, Error> {
        Self::open_with_limit(root, DEFAULT_MAX_RESPONSE_BYTES)
    }

    /// Override the response limit for this worker without changing the C ABI.
    pub fn open_with_limit(root: &Path, max_response_bytes: usize) -> Result<Self, Error> {
        // native reader copies the path and resolves it later; never retain a relative
        // path whose meaning could change with the process working directory.
        if root.as_os_str().is_empty() { return Err(Error::InvalidInput("empty edition root")); }
        let absolute;
        let root = if root.is_absolute() { root } else {
            absolute = std::path::absolute(root)
                .map_err(|source| Error::Io { operation: "resolve edition root", source })?;
            &absolute
        };
        let root = root.to_str().ok_or(Error::InvalidInput("root must be UTF-8"))?;
        if root.is_empty() || root.len() > TEXT_LIMIT || root.as_bytes().contains(&0) {
            return Err(Error::InvalidInput("root must be 1..=4096 bytes with no NUL"));
        }
        if !(1..=isize::MAX as usize).contains(&max_response_bytes) {
            return Err(Error::InvalidInput("response limit out of range"));
        }
        // SAFETY: stable no-argument ABI probe; no handle or memory passed.
        let actual = unsafe { ffi::dict_abi_version() };
        if actual != ffi::ABI { return Err(Error::Abi { expected: ffi::ABI, actual }); }
        let mut handle = ptr::null_mut();
        // SAFETY: root bytes are live for this call; native reader copies them. ABI returns
        // a sole owned handle on success and sets the output to null on failure.
        let status = unsafe { ffi::dict_open(root.as_ptr().cast(), root.len(), &mut handle) };
        if status != ffi::OK {
            return Err(Error::Native { operation: "open", status, detail: String::new() });
        }
        Ok(Self { handle: NonNull::new(handle).ok_or(Error::InvalidResponse("open returned no handle"))?, max_response_bytes })
    }

    fn native_error(&self, operation: &'static str, status: i32) -> Error {
        let mut len = 0;
        // SAFETY: our live handle's error text belongs to native reader until the next call.
        let p = unsafe { ffi::dict_last_error(self.handle.as_ptr(), &mut len) };
        let detail = if !p.is_null() && (1..=511).contains(&len) {
            // SAFETY: use the ABI length (not a terminator); copy before release.
            String::from_utf8_lossy(unsafe { slice::from_raw_parts(p.cast::<u8>(), len) }).into_owned()
        } else { String::new() };
        Error::Native { operation, status, detail }
    }

    fn call(&mut self, op: &'static str, allow_miss: bool,
        f: impl FnOnce(*mut ffi::Handle, *mut ffi::Buffer) -> i32,
    ) -> Result<Reply<'_>, Error> {
        let mut reply = Reply { owner: self, raw: ffi::Buffer::EMPTY, status: ffi::OK };
        reply.status = f(reply.owner.handle.as_ptr(), &mut reply.raw);
        if reply.status != ffi::OK && !(allow_miss && reply.status == ffi::NOT_FOUND) {
            return Err(reply.owner.native_error(op, reply.status));
        }
        Ok(reply)
    }

    /// Use a manifest heading (not a language code), or "" for neutral/feature
    /// selection. A failed switch leaves the previous successful selection intact.
    pub fn select(&mut self, language: &str, kind: Kind) -> Result<(), Error> {
        if language.len() > TEXT_LIMIT { return Err(Error::InvalidInput("heading exceeds 4096 bytes")); }
        let k = kind.as_str();
        // SAFETY: the byte slices and handle are live; native reader does not retain them.
        let status = unsafe { ffi::dict_select(self.handle.as_ptr(), language.as_ptr().cast(),
            language.len(), k.as_ptr().cast(), k.len()) };
        if status == ffi::OK { Ok(()) } else { Err(self.native_error("select", status)) }
    }

    pub fn languages(&mut self) -> Result<Vec<String>, Error> {
        let reply = self.call("languages", false, |h, out| unsafe { ffi::dict_languages_json(h, out) })?;
        response::languages(reply.bytes()?)
    }

    /// Literal case-sensitive UTF-8 prefix, including "" for all titles. Offset
    /// skips matches, not absolute record positions. No folding across collections.
    pub fn search(&mut self, query: &str, limit: usize, offset: usize) -> Result<SearchPage, Error> {
        if query.len() > TEXT_LIMIT || !(1..=1000).contains(&limit) {
            return Err(Error::InvalidInput("search requires <=4096 bytes and limit 1..=1000"));
        }
        let reply = self.call("search", false, |h, out| unsafe {
            ffi::dict_search_json(h, query.as_ptr().cast(), query.len(), limit, offset, out)
        })?;
        response::search(reply.bytes()?, query, limit, offset)
    }

    pub fn lookup(&mut self, query: &str) -> Result<Option<Presentation>, Error> {
        if query.is_empty() || query.len() > TEXT_LIMIT {
            return Err(Error::InvalidInput("lookup requires 1..=4096 bytes"));
        }
        let reply = self.call("lookup", true, |h, out| unsafe {
            ffi::dict_lookup_json(h, query.as_ptr().cast(), query.len(), out)
        })?;
        // Even a NOT_FOUND lookup produces an owned, versioned empty envelope.
        response::lookup(reply.bytes()?, Some(query), reply.status == ffi::NOT_FOUND)
    }

    pub fn random(&mut self) -> Result<Option<Presentation>, Error> {
        let reply = self.call("random", true, |h, out| unsafe { ffi::dict_random_json(h, out) })?;
        let bytes = reply.bytes()?;
        // Empty collection: unlike lookup, NOT_FOUND with no JSON allocation.
        if bytes.is_empty() && reply.status == ffi::NOT_FOUND { return Ok(None); }
        response::lookup(bytes, None, reply.status == ffi::NOT_FOUND)
    }

    pub fn stats(&mut self) -> Result<Stats, Error> {
        let reply = self.call("stats", false, |h, out| unsafe { ffi::dict_stats_json(h, out) })?;
        response::stats(reply.bytes()?)
    }
}
