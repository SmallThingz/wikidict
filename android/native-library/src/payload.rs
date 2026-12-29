//! Decode XZ before mapping. Hash the original storage stream.
use crate::{invalid, layout, Dictionary};
use liblzma::{
    bufread::XzDecoder,
    stream::{Stream, CONCATENATED, TELL_UNSUPPORTED_CHECK},
};
use rustix::fs::{fcntl_getfl, OFlags};
use sha2::{Digest, Sha256};
use std::{
    fs::{self, File, OpenOptions},
    io::{self, BufRead, BufReader, Read, Write},
    os::unix::fs::{MetadataExt, OpenOptionsExt},
    path::Path,
};

const XZ: &[u8; 6] = b"\xfd7zXZ\0";
const BUFFER: usize = 64 * 1024;
const KINDS: [&str; 8] = [
    "language", "thesaurus", "citations", "reconstruction",
    "rhymes", "sign_gloss", "supplemental", "alias",
];

#[derive(Clone, Copy)]
struct Limits {
    storage: u64,
    logical: u64,
    decoder_memory: u64,
    reserve: u64,
}

const LIMITS: Limits = Limits {
    storage: 32 << 30,
    logical: 32 << 30,
    decoder_memory: 128 << 20,
    reserve: 32 << 20,
};

#[derive(Debug)]
pub(crate) struct Header {
    pub(crate) kind: &'static str,
    /// Language heading, or the legacy display label for a non-language kind.
    pub(crate) language: String,
}

/// Consume a read-only regular file positioned at the first storage byte. Pipes,
/// sockets and other streaming grants are unsupported: the caller has no way to
/// cancel a blocked read. The descriptor is not sought, reopened, or reconfigured.
///
/// `scratch` must be a new file name in a caller-owned, unpublished private
/// directory (no concurrently replaced path components). On success the caller
/// owns the raw file and its publication. `max_logical` is the remaining byte
/// budget for the whole group, including this member's header. No record/index
/// validation is implied.
pub(crate) fn stage_bounded(
    file: File, scratch: &Path, expected: Option<&Dictionary>, max_logical: u64, held_indexes: u64,
) -> io::Result<Header> {
    let limits = Limits { logical: max_logical.min(LIMITS.logical),
        reserve: LIMITS.reserve.saturating_add(held_indexes), ..LIMITS };
    stage_with(file, scratch, expected, limits)
}

// Hash the same reads that supply the decoder/copy, including the EOF probe.
// Take(limit) alone would silently accept a growing file.
struct Storage {
    file: File,
    hash: Option<Sha256>,
    bytes: u64,
    limit: u64,
}

impl Read for Storage {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let remaining = self.limit - self.bytes;
        let probe = (buf.len() as u64).min(remaining + 1) as usize;
        let n = loop {
            match self.file.read(&mut buf[..probe]) {
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                result => break result?,
            }
        };
        if n as u64 > remaining {
            return Err(invalid("dictionary exceeds physical storage bound"));
        }
        if let Some(hash) = &mut self.hash { hash.update(&buf[..n]); }
        self.bytes += n as u64;
        Ok(n)
    }
}

struct Scratch<'a> {
    path: &'a Path,
    file: File,
    keep: bool,
}

impl Drop for Scratch<'_> {
    fn drop(&mut self) {
        if !self.keep {
            let _ = fs::remove_file(self.path);
        }
    }
}

fn free_bytes(file: &File) -> io::Result<u64> {
    let stat = rustix::fs::fstatvfs(file)?;
    Ok(stat.f_bavail.saturating_mul(stat.f_frsize))
}

fn no_space() -> io::Error {
    io::Error::new(io::ErrorKind::StorageFull, "not enough staging space above reserve")
}

// Bionic rounds the complete mmap length up to a runtime page boundary
// before checking PTRDIFF_MAX. Round the ABI ceiling down instead, without
// adding to a possibly maximal length. The group budget is in exact bytes.
fn mmap_logical_limit(budget: u64, ptrdiff_max: u64, page_size: u64) -> io::Result<u64> {
    if !page_size.is_power_of_two() || page_size > ptrdiff_max {
        return Err(io::Error::other("invalid runtime mmap page size"));
    }
    Ok(budget.min(ptrdiff_max & !(page_size - 1)))
}

fn logical_end(written: u64, bytes: u64, limit: u64) -> io::Result<u64> {
    written.checked_add(bytes).filter(|&end| end <= limit)
        .ok_or_else(|| invalid("dictionary exceeds logical size limit"))
}

fn stage_with(
    file: File, scratch: &Path, expected: Option<&Dictionary>, limits: Limits,
) -> io::Result<Header> {
    let before = file.metadata()?;
    if !before.is_file() {
        return Err(io::Error::new(io::ErrorKind::Unsupported, "a regular file grant is required"));
    }
    if (fcntl_getfl(&file)? & OFlags::ACCMODE) != OFlags::RDONLY {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "a read-only dictionary grant is required"));
    }
    let size = before.len();
    if !(9..=limits.storage).contains(&size) {
        return Err(invalid("dictionary storage size out of range"));
    }
    if expected.is_some_and(|r| size != r.bytes || !layout::valid_id(&r.id, &r.edition)) {
        return Err(invalid("registered dictionary ID or physical size mismatch"));
    }
    let mut storage = Storage {
        file, hash: expected.map(|_| Sha256::new()), bytes: 0, limit: size,
    };
    let mut prefix = [0; 6];
    storage.read_exact(&mut prefix)?;
    let compressed = &prefix == XZ;
    let limits = Limits {
        logical: mmap_logical_limit(limits.logical, isize::MAX as u64, rustix::param::page_size() as u64)?,
        ..limits
    };
    // Raw size is known now. XZ storage length is not its mmap length.
    logical_end(0, if compressed { 9 } else { size }, limits.logical)?;
    let input = prefix.as_slice().chain(&mut storage);
    // The guard is armed only after exclusive creation; never unlink a collision.
    let mut out = Scratch {
        path: scratch,
        file: OpenOptions::new().write(true).create_new(true).mode(0o600).open(scratch)?,
        keep: false,
    };
    let space = free_bytes(&out.file)?.saturating_sub(limits.reserve);
    if space < 9 || (!compressed && size > space) {
        return Err(no_space());
    }
    let header = if compressed {
        // CONCATENATED requires real EOF (validates the last footer and padding,
        // rejects junk, and does not ignore a second stream after the first).
        let stream = Stream::new_stream_decoder(limits.decoder_memory, CONCATENATED | TELL_UNSUPPORTED_CHECK)?;
        let decoder = XzDecoder::new_stream(BufReader::with_capacity(BUFFER, input), stream);
        copy_logical(decoder, &mut out.file, expected, limits, space)?
    } else {
        copy_logical(input, &mut out.file, expected, limits, space)?
    };
    let after = storage.file.metadata()?;
    if storage.bytes != size || after.len() != size || before.mtime() != after.mtime()
        || before.mtime_nsec() != after.mtime_nsec() || before.ctime() != after.ctime()
        || before.ctime_nsec() != after.ctime_nsec()
    {
        return Err(invalid("dictionary changed while staging or descriptor was not at start"));
    }
    // valid_id above checked the entire suffix and its binding to edition.
    if let (Some(row), Some(hash)) = (expected, storage.hash) {
        let digest = format!("{:x}", hash.finalize());
        if row.id.as_bytes().get(..64) != Some(digest.as_bytes()) {
            return Err(invalid("dictionary storage SHA-256 does not match installed ID"));
        }
    }
    out.file.sync_data()?; // Surface delayed allocation/write errors before publication.
    if free_bytes(&out.file)? < limits.reserve {
        return Err(no_space());
    }
    out.keep = true;
    Ok(header)
}

fn nul_field<'a>(
    input: &mut impl BufRead, header: &'a mut Vec<u8>, max: u64,
) -> io::Result<&'a str> {
    let start = header.len();
    let n = input.take(max + 1).read_until(0, header)?;
    if n == 0 || header.last() != Some(&0) {
        return Err(invalid("unterminated or oversized dictionary metadata"));
    }
    std::str::from_utf8(&header[start..header.len() - 1])
        .map_err(|_| invalid("invalid UTF-8 in dictionary metadata"))
}

fn copy_logical(
    input: impl Read, output: &mut File, expected: Option<&Dictionary>, limits: Limits,
    initial_space: u64,
) -> io::Result<Header> {
    let mut input = BufReader::with_capacity(BUFFER, input);
    let mut header = vec![0; 9];
    input.read_exact(&mut header)?;
    if &header[..8] != b"WIKBLB08" {
        return Err(invalid("invalid WIKBLB08 magic"));
    }
    let kind = *KINDS.get(header[8].wrapping_sub(1) as usize)
        .ok_or_else(|| invalid("unknown WIKBLB08 kind"))?;
    let code = if kind == "language" {
        nul_field(&mut input, &mut header, 65535)? // CountingInput.nul
    } else { "" };
    if expected.is_some_and(|r| r.kind != kind || r.code != code) {
        return Err(invalid("registered kind or code differs from compiled header"));
    }
    let language = if kind == "language" {
        let heading = nul_field(&mut input, &mut header, 4096)?; // dict_select ABI
        if heading.trim().is_empty() || heading.contains('\n') {
            return Err(invalid("invalid reader manifest heading"));
        }
        heading.to_owned()
    } else {
        kind.replace('_', " ")
    };
    if expected.is_some_and(|r| r.language != language) {
        return Err(invalid("registered language differs from compiled header"));
    }

    // The reader mmaps this raw file. Check the output bound before each write;
    // periodically resample this mount's unprivileged free blocks as it fills.
    const WINDOW: u64 = 8 << 20;
    let mut credit = initial_space.min(WINDOW);
    let mut written = 0u64;
    let mut append = |chunk: &[u8]| -> io::Result<()> {
        let n = chunk.len() as u64;
        let end = logical_end(written, n, limits.logical)?;
        if n > initial_space - written {
            return Err(no_space());
        }
        if n > credit {
            credit = free_bytes(output)?.saturating_sub(limits.reserve).min(WINDOW);
            if n > credit {
                return Err(no_space());
            }
        }
        output.write_all(chunk)?;
        written = end;
        credit -= n;
        Ok(())
    };
    append(&header)?;
    loop {
        let chunk = input.fill_buf()?;
        let n = chunk.len();
        if n == 0 { break; }
        append(chunk)?;
        input.consume(n);
    }
    if kind == "language" && written == header.len() as u64 {
        return Err(invalid("language dictionary has no entries"));
    }
    Ok(Header { kind, language })
}
