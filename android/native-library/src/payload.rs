//! Copy one caller-selected descriptor, never its pathname. Zig's storage.zig sniffs
//! XZ by magic but xz.zig dlopens liblzma.so.5. Stage logical bytes for Android's
//! mmap reader; hash the original storage stream, as LibraryStore.install does.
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

#[cfg(test)]
mod tests {
    use super::*;
    use super::super::test_dir;
    use std::os::fd::OwnedFd;

    const WELSH: &[u8] = include_bytes!(
        "../../../renderer/src/frontend/testdata/manx-plain-links/welsh.wikblb.xz"
    );
    const STORED: &str = "2d3da53de557484de90d1ac65ee99b1de4c563be8e69d5483111d5fbdc937cae";
    const RAW: &str = "09b67a82c4cc4411d5a1a8585856e5ac72585db3f1dc85f065e137c16b1dd822";

    const VIETNAMESE: &[u8] = include_bytes!(
        "../../../renderer/src/frontend/testdata/manx-plain-links/vietnamese.wikblb"
    );
    const ALIASES: &[u8] = include_bytes!(
        "../../../renderer/src/frontend/testdata/manx-plain-links/aliases.wikblb"
    );

    #[test]
    fn mmap_bounds_raw_and_decoded_bytes_at_the_last_mappable_page() {
        let ilp32 = i32::MAX as u64;
        for (page, cap) in [(4096, 2_147_479_552), (16384, 2_147_467_264)] {
            let limit = mmap_logical_limit(32 << 30, ilp32, page).unwrap();
            assert_eq!(limit, cap);
            // Raw preflight. The next byte needs an unmappable page.
            assert_eq!(logical_end(0, cap, limit).unwrap(), cap);
            assert_eq!(logical_end(0, cap + 1, limit).unwrap_err().kind(), io::ErrorKind::InvalidData);
            // Decoded output accounting includes the header, not just the body.
            let header = logical_end(0, 16, limit).unwrap();
            assert_eq!(logical_end(header, cap - header, limit).unwrap(), cap);
            assert!(logical_end(header, cap - header + 1, limit).is_err());
            assert!(logical_end(cap, 1, limit).is_err());
        }
    }

    #[test]
    fn mmap_limit_preserves_exact_byte_budgets_and_rejects_invalid_counts() {
        let limit = mmap_logical_limit(4097, i32::MAX as u64, 16384).unwrap();
        assert_eq!(limit, 4097);
        assert_eq!(logical_end(0, 4097, limit).unwrap(), 4097);
        assert!(logical_end(0, 4098, limit).is_err());
        assert!(logical_end(0, 16, mmap_logical_limit(15, i32::MAX as u64, 4096).unwrap()).is_err());
        assert_eq!(mmap_logical_limit(32 << 30, i64::MAX as u64, 16384).unwrap(), 32 << 30);
        assert!(logical_end(u64::MAX, 1, u64::MAX).is_err());
        for invalid_page in [0, 4095, u64::MAX] {
            assert!(mmap_logical_limit(4097, i64::MAX as u64, invalid_page).is_err());
        }
    }

    fn stage(file: File, scratch: &Path, expected: Option<&Dictionary>) -> io::Result<Header> {
        stage_bounded(file, scratch, expected, LIMITS.logical, 0)
    }

    fn grant(dir: &Path, bytes: &[u8]) -> File {
        let mut source = tempfile::NamedTempFile::new_in(dir).unwrap();
        source.write_all(bytes).unwrap();
        let file = File::open(source.path()).unwrap();
        source.close().unwrap(); // Anonymous, read-only file at offset zero.
        file
    }

    fn registered() -> Dictionary {
        let edition = "gvwiktionary-20260901";
        Dictionary {
            id: format!("{STORED}-{edition}"), edition: edition.into(),
            kind: "language".into(), language: "Welsh".into(), code: "cy".into(),
            bytes: 2984, count: 62,
        }
    }

    #[test]
    fn installed_xz_authenticates_storage_but_places_independent_raw_bytes() {
        let dir = test_dir();
        // LibraryStore uses this suffix for compressed *and* uncompressed members.
        let source = dir.path().join("installed.wikblb");
        fs::write(&source, WELSH).unwrap();
        let scratch = dir.path().join("payload.part");
        let header = stage(File::open(&source).unwrap(), &scratch, Some(&registered())).unwrap();
        assert_eq!((header.kind, header.language.as_str()), ("language", "Welsh"));
        assert_eq!(fs::metadata(&scratch).unwrap().mode() & 0o777, 0o600);
        assert_eq!(fs::read(&source).unwrap(), WELSH);
        fs::remove_file(source).unwrap();
        let logical = fs::read(scratch).unwrap();
        assert_eq!(logical.len(), 32058);
        assert_eq!(format!("{:x}", Sha256::digest(logical)), RAW);
    }

    #[test]
    fn rejects_wrong_id_scope_size_and_metadata_without_leaving_a_partial() {
        let dir = test_dir();
        let src = dir.path().join("source");
        fs::write(&src, WELSH).unwrap();
        let out = dir.path().join("out");
        for row in [
            Dictionary { id: RAW.into(), edition: String::new(), ..registered() },
            Dictionary { edition: String::new(), ..registered() },
            Dictionary { bytes: 32058, ..registered() },
            Dictionary { kind: "thesaurus".into(), ..registered() },
            Dictionary { language: "Cymraeg".into(), ..registered() },
            Dictionary { code: String::new(), ..registered() },
        ] {
            assert!(stage(File::open(&src).unwrap(), &out, Some(&row)).is_err());
            assert!(!out.exists());
        }
        assert_eq!(fs::read(src).unwrap(), WELSH);
    }

    #[test]
    fn authenticates_the_last_storage_byte_of_an_unscoped_raw_file() {
        let dir = test_dir();
        let mut raw = VIETNAMESE.to_vec();
        let row = Dictionary {
            kind: "language".into(), language: "Vietnamese".into(), code: "vi".into(),
            id: format!("{:x}", Sha256::digest(&raw)), edition: String::new(),
            bytes: raw.len() as u64, count: 10,
        };
        let src = dir.path().join("raw");
        let out = dir.path().join("out");
        fs::write(&src, &raw).unwrap();
        stage(File::open(&src).unwrap(), &out, Some(&row)).unwrap();
        assert_eq!(fs::read(&out).unwrap(), raw);
        fs::remove_file(&out).unwrap();
        *raw.last_mut().unwrap() ^= 1;
        fs::write(&src, raw).unwrap();
        assert!(stage(File::open(&src).unwrap(), &out, Some(&row)).is_err());
        assert!(!out.exists());
    }

    #[test]
    fn rejects_streams_before_read_and_writable_regular_grants() {
        let dir = test_dir();
        let out = dir.path().join("out");
        let (reader, writer) = io::pipe().unwrap();
        drop(writer); // Even a regression that tries a read must not hang the suite.
        let file = File::from(OwnedFd::from(reader));
        assert_eq!(stage(file, &out, None).unwrap_err().kind(), io::ErrorKind::Unsupported);
        let mut rw = tempfile::tempfile_in(dir.path()).unwrap();
        rw.write_all(ALIASES).unwrap();
        assert_eq!(stage(rw, &out, None).unwrap_err().kind(), io::ErrorKind::InvalidInput);
        assert!(!out.exists());
    }

    #[test]
    fn raw_copy_is_exact_and_will_not_truncate_or_unlink_a_collision() {
        let dir = test_dir();
        let out = dir.path().join("out");
        let original = ALIASES;
        let header = stage(grant(dir.path(), original), &out, None).unwrap();
        assert_eq!((header.kind, header.language.as_str()), ("alias", "alias"));
        let src = dir.path().join("source");
        fs::hard_link(&out, &src).unwrap();
        assert_eq!(stage(File::open(&src).unwrap(), &out, None).unwrap_err().kind(),
                   io::ErrorKind::AlreadyExists);
        assert_eq!(fs::read(&out).unwrap(), original);
        assert_eq!(fs::read(src).unwrap(), original);
    }

    #[test]
    fn xz_streams_and_padding_are_consumed_to_physical_eof() {
        fn pack(data: &[u8]) -> Vec<u8> {
            let mut xz = liblzma::write::XzEncoder::new(Vec::new(), 1);
            xz.write_all(data).unwrap();
            xz.finish().unwrap()
        }
        let dir = test_dir();
        let out = dir.path().join("out");
        let blob = VIETNAMESE;
        let mut xz = pack(&blob[..4]);
        xz.extend_from_slice(&[0; 4]);
        xz.extend(pack(&blob[4..]));
        xz.extend_from_slice(&[0; 8]);
        let header = stage(grant(dir.path(), &xz), &out, None).unwrap();
        assert_eq!(header.language, "Vietnamese");
        assert_eq!(fs::read(&out).unwrap(), blob);
        fs::remove_file(&out).unwrap();
        let junk = [&xz[..], b"junk"].concat();
        for invalid in [&xz[..xz.len() - 1], &xz[..xz.len() - 9], &junk] {
            assert!(stage(grant(dir.path(), invalid), &out, None).is_err());
            assert!(!out.exists());
        }
    }

    #[test]
    fn physical_logical_decoder_and_space_budgets_fail_closed() {
        let dir = test_dir();
        let out = dir.path().join("out");
        for limits in [
            Limits { storage: WELSH.len() as u64 - 1, ..LIMITS },
            Limits { decoder_memory: 1024, ..LIMITS },
            Limits { reserve: u64::MAX, ..LIMITS },
        ] {
            assert!(stage_with(grant(dir.path(), WELSH), &out, None, limits).is_err());
            assert!(!out.exists());
        }
    }

    #[test]
    fn remaining_group_budget_counts_exact_logical_bytes_for_raw_and_xz() {
        let dir = test_dir();
        let out = dir.path().join("out");
        for (stored, logical, short_stored) in [
            (VIETNAMESE, VIETNAMESE.len() as u64, io::ErrorKind::InvalidData),
            (WELSH, 32058, io::ErrorKind::AlreadyExists),
        ] {
            let stage = |budget| stage_bounded(grant(dir.path(), stored), &out, None, budget, 0);
            // A collision makes the order observable. Raw size is known before
            // create_new; XZ storage length is not the decoded length.
            let sentinel: &[u8] = b"existing scratch";
            fs::write(&out, sentinel).unwrap();
            let held = File::open(&out).unwrap();
            let original = held.metadata().unwrap();
            for (budget, kind) in [
                (stored.len() as u64 - 1, short_stored),
                (logical, io::ErrorKind::AlreadyExists),
            ] {
                assert_eq!(stage(budget).unwrap_err().kind(), kind);
                let after = fs::symlink_metadata(&out).unwrap();
                assert_eq!((after.dev(), after.ino()), (original.dev(), original.ino()));
                assert_eq!(fs::read(&out).unwrap(), sentinel);
            }
            fs::remove_file(&out).unwrap();
            assert_eq!(stage(logical - 1).unwrap_err().kind(), io::ErrorKind::InvalidData);
            assert!(!out.exists());
            stage(logical).unwrap();
            let staged = fs::read(&out).unwrap();
            assert_eq!(staged.len() as u64, logical);
            if stored == VIETNAMESE {
                assert_eq!(staged, VIETNAMESE);
            } else {
                assert_eq!(format!("{:x}", Sha256::digest(&staged)), RAW);
            }
            fs::remove_file(&out).unwrap();
        }
    }

    #[test]
    fn requires_only_a_bounded_valid_header_and_a_nonempty_language_body() {
        let dir = test_dir();
        let out = dir.path().join("out");
        for bad in [
            &b"WIKBLB07\x01"[..], b"WIKBLB08\0", b"WIKBLB08\x09", b"WIKBLB08\x01unterminated",
            b"WIKBLB08\x01en\0no terminator", b"WIKBLB08\x01\xff\0English\0!",
            b"WIKBLB08\x01\0\xff\0!", b"WIKBLB08\x01\0 \0!", b"WIKBLB08\x01\0a\nb\0!",
            b"WIKBLB08\x01en\0English\0",
        ] {
            assert!(stage(grant(dir.path(), bad), &out, None).is_err());
            assert!(!out.exists());
        }
        let src = dir.path().join("long-heading");
        fs::write(&src, [b"WIKBLB08\x01\0".as_slice(), &vec![b'a'; 4097], b"\0!"].concat()).unwrap();
        assert!(stage(File::open(src).unwrap(), &out, None).is_err());
        assert!(!out.exists());
    }
}
