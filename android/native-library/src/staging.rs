//! Temporary projections can outlive process death (TempDir::drop is not run).
//! Only inspect this private namespace. A per-session directory lock is held
//! through reader close, while the namespace lock serializes reclamation and
//! space admission during preparation; a busy opener may retry.
use crate::invalid;
use rustix::fs::{open, openat, Mode, OFlags};
use std::{
    fs::{self, DirBuilder, File, OpenOptions, Permissions},
    io::{self, Read, Write},
    os::unix::fs::{DirBuilderExt, FileExt, MetadataExt, OpenOptionsExt, PermissionsExt},
    path::{Path, PathBuf},
};
use tempfile::Builder;

const SESSION: &str = "session-";
const TAG: &str = ".owner";
const MAGIC: &[u8] = b"WikiDict temporary reader projection v1\n";

#[derive(Debug)]
pub(crate) struct Projection {
    path: PathBuf,
    root: PathBuf,
    _lease: File,
    cleaned: bool,
}

fn missing_ok(result: io::Result<()>) -> io::Result<()> {
    match result {
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(()),
        r => r,
    }
}

// Keep the marker until the last potentially large file/index is gone. This
// order matters when a process is killed *during* close or orphan reclamation.
fn cleanup(path: &Path) -> io::Result<()> {
    missing_ok(fs::remove_dir_all(path.join("edition")))?;
    missing_ok(fs::remove_file(path.join(TAG)))?;
    missing_ok(fs::remove_dir(path))
}

impl Projection {
    pub(crate) fn root(&self) -> &Path { &self.root }
    pub(crate) fn close(mut self) -> io::Result<()> {
        cleanup(&self.path)?;
        self.cleaned = true;
        Ok(())
    }
}

impl Drop for Projection {
    fn drop(&mut self) {
        if !self.cleaned { let _ = cleanup(&self.path); }
    }
}

pub(crate) struct Stage {
    projection: Projection,
    admission: File,
    tag: File,
    live_indexes: u64,
    remaining: u64,
    index_budget: u64,
}

fn directory(path: &Path) -> io::Result<File> {
    Ok(File::from(open(path,
        OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
        Mode::empty())?))
}

fn reclaim(namespace: &Path) -> io::Result<u64> {
    let mut live_indexes = 0u64;
    for entry in fs::read_dir(namespace)? {
        let entry = entry?;
        let name = entry.file_name();
        if !name.to_str().is_some_and(|n| n.strip_prefix(SESSION).is_some_and(|s|
            s.len() == 12 && s.bytes().all(|b| b.is_ascii_alphanumeric()))) {
            continue;
        }
        let path = entry.path();
        match entry.file_type() {
            Ok(t) if t.is_dir() => {}
            Err(e) if e.kind() != io::ErrorKind::NotFound => return Err(e),
            _ => continue,
        }
        let lease = match directory(&path) {
            Err(e) if e.kind() == io::ErrorKind::NotFound => continue,
            r => r?,
        };
        let active = match lease.try_lock() {
            Err(fs::TryLockError::WouldBlock) => true,
            Err(e) => return Err(e.into()),
            Ok(()) => false,
        };
        // A crash before tagging can't leave input bytes. Do not sweep by
        // prefix alone or follow links. The marker contains the index budget
        // this reader might still consume after the admission lock is released.
        let mut tag = match openat(&lease, TAG,
            OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::CLOEXEC | OFlags::NONBLOCK, Mode::empty()) {
            Ok(fd) => File::from(fd),
            Err(rustix::io::Errno::NOENT | rustix::io::Errno::LOOP) => continue,
            Err(e) => return Err(e.into()),
        };
        let m = tag.metadata()?;
        if !m.is_file() || m.len() != (MAGIC.len() + 8) as u64 { continue; }
        let mut bytes = [0; MAGIC.len() + 8];
        tag.read_exact(&mut bytes)?;
        if !bytes.starts_with(MAGIC) { continue; }
        if active {
            let budget = u64::from_le_bytes(bytes[MAGIC.len()..].try_into().unwrap());
            live_indexes = live_indexes.saturating_add(budget);
        } else {
            cleanup(&path)?;
        }
    }
    Ok(live_indexes)
}

impl Stage {
    pub(crate) fn new(cache: &Path) -> io::Result<Self> {
        let owner = rustix::process::geteuid().as_raw();
        if !cache.is_absolute() || cache.components().any(|c| c == std::path::Component::ParentDir) {
            return Err(invalid("expected an absolute app-private cache path"));
        }
        let cache_meta = directory(cache)?.metadata()?;
        if cache_meta.uid() != owner || cache_meta.mode() & 0o002 != 0 {
            return Err(invalid("expected app-owned cache directory"));
        }
        let namespace = cache.canonicalize()?.join("wikidict-reader-v1");
        match DirBuilder::new().mode(0o700).create(&namespace) {
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {}
            r => r?,
        }
        let admission = directory(&namespace)?;
        let meta = admission.metadata()?;
        if meta.uid() != owner || meta.mode() & 0o077 != 0 {
            return Err(invalid("reader staging namespace is not private"));
        }
        admission.try_lock()?;
        let live_indexes = reclaim(&namespace)?;
        let dir = Builder::new().prefix(SESSION).rand_bytes(12)
            .permissions(Permissions::from_mode(0o700)).tempdir_in(namespace)?;
        let lease = directory(dir.path())?;
        lease.try_lock()?;
        let mut tag = OpenOptions::new().write(true).create_new(true).mode(0o600)
            .open(dir.path().join(TAG))?;
        tag.write_all(MAGIC)?;
        tag.write_all(&0u64.to_le_bytes())?;
        let root = dir.path().join("edition");
        DirBuilder::new().mode(0o700).create(&root)?;
        Ok(Self {
            projection: Projection { path: dir.keep(), root, _lease: lease, cleaned: false },
            admission, tag, live_indexes, remaining: 32 << 30, index_budget: 0,
        })
    }

    pub(crate) fn root(&self) -> &Path { self.projection.root() }
    pub(crate) fn remaining(&self) -> u64 { self.remaining }
    pub(crate) fn held_indexes(&self) -> u64 { self.live_indexes.saturating_add(self.index_budget) }
    pub(crate) fn account(&mut self, logical: u64) -> io::Result<()> {
        self.remaining = self.remaining.checked_sub(logical)
            .ok_or_else(|| invalid("projection exceeds staging limit"))?;
        // Even a zero-body record occupies >=3 envelope bytes; native reader saves
        // 16 bytes per row plus title/header bytes, capped to 128 MiB of
        // rows/titles and 1 MiB of header. Allow cache framing/alignment.
        let stat = rustix::fs::fstatvfs(&self.admission)?;
        let block = stat.f_bsize.max(stat.f_frsize).max(4096);
        let bound = (logical.saturating_mul(8).saturating_add(128)).min(130 << 20);
        // Round the future index to blocks; allow directory/temporary entry
        // allocations too. Already-written member and directory blocks are
        // charged by fstatvfs. Never treat a tiny index as costing zero blocks.
        self.index_budget += (bound.div_ceil(block) + 2) * block;
        self.check_space(stat.f_bavail.saturating_mul(stat.f_frsize))
    }

    fn check_space(&self, free: u64) -> io::Result<()> {
        if free < self.held_indexes().saturating_add(32 << 20) {
            return Err(io::Error::new(io::ErrorKind::StorageFull, "insufficient room for reader indexes"));
        }
        Ok(())
    }
    pub(crate) fn finish(self) -> io::Result<Projection> {
        // The manifest and all members exist before this last admission check.
        let stat = rustix::fs::fstatvfs(&self.admission)?;
        self.check_space(stat.f_bavail.saturating_mul(stat.f_frsize))?;
        self.tag.write_all_at(&self.index_budget.to_le_bytes(), MAGIC.len() as u64)?;
        Ok(self.projection)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stale_reader_reaped_but_active_and_unrelated_directories_preserved() {
        let cache = crate::test_dir();
        let first = Stage::new(cache.path()).unwrap();
        let namespace = first.root().parent().unwrap().parent().unwrap().to_owned();
        // A live preparation excludes a concurrent allocation. Once handed to
        // the reader it remains usable while its successor is being prepared.
        assert!(matches!(Stage::new(cache.path()), Err(ref e) if e.kind() == io::ErrorKind::WouldBlock));
        let mut first = first;
        first.account(4096).unwrap();
        let index = first.held_indexes();
        let active = first.finish().unwrap();
        let abandoned = Stage::new(cache.path()).unwrap();
        assert_eq!(abandoned.held_indexes(), index);
        let mut abandoned = abandoned.finish().unwrap();
        // Simulate process death without a second process or destructive test.
        let abandoned_path = abandoned.path.clone();
        abandoned.cleaned = true; // Skip Drop cleanup; the kernel releases the lease.
        drop(abandoned);
        let unrelated = namespace.join("session-123456789abc");
        fs::create_dir(&unrelated).unwrap();
        fs::write(unrelated.join(TAG), b"another owner").unwrap();

        let next = Stage::new(cache.path()).unwrap();
        assert!(!abandoned_path.exists());
        assert!(active.root().is_dir());
        assert_eq!(fs::read(unrelated.join(TAG)).unwrap(), b"another owner");
        next.finish().unwrap().close().unwrap();
        active.close().unwrap();
    }
}
