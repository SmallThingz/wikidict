//! Private Android learning/library state. Run on one off-UI worker. Nothing in
//! this crate opens an edition, resolves a title, launches an Activity or uses JNI.
mod legacy;
mod model;
mod snapshot;
pub use model::*;

use serde::{Deserialize, Serialize};
use std::{
    fs::{self, File, OpenOptions, TryLockError},
    io::{self, ErrorKind},
    path::{Path, PathBuf},
};

const SNAPSHOT: &str = "wikidict-state-v1.json";
const PENDING: &str = "wikidict-state-v1.json.new";
const LOCK: &str = "wikidict-state.lock";

pub(crate) fn bad(message: impl std::fmt::Display) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message.to_string())
}

#[derive(Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct LegacyStamp {
    learning: Option<[u8; 32]>,
    library: Option<[u8; 32]>,
}

pub struct StateStore {
    files: PathBuf,
    prefs: PathBuf,
    legacy: LegacyStamp,
    state: State,
    uncertain: bool,
    _lock: File,
}

impl StateStore {
    /// Use the current Activity's private getFilesDir(), never a dictionary
    /// root, /sdcard, a guessed package path or another application's data.
    pub fn open_android(files_dir: &Path) -> io::Result<Self> {
        Self::open(files_dir, &files_dir.with_file_name("shared_prefs"))
    }

    /// `files_dir` must already exist. Opening may create the empty advisory
    /// lock file but never writes migration data. Fresh installs get legacy
    /// defaults only if the supported preference files really are absent.
    pub fn open(files_dir: &Path, shared_prefs_dir: &Path) -> io::Result<Self> {
        if !files_dir.is_absolute() || files_dir.file_name().is_none_or(|n| n != "files")
            || shared_prefs_dir != files_dir.with_file_name("shared_prefs")
        {
            return Err(io::Error::new(ErrorKind::InvalidInput, "expected sibling private Android files and shared_prefs paths"));
        }
        if !fs::symlink_metadata(files_dir)?.is_dir() {
            return Err(bad("private files path is not a directory"));
        }
        let lock_path = files_dir.join(LOCK);
        regular_or_absent(&lock_path)?;
        let lock = OpenOptions::new().read(true).write(true).create(true).truncate(false)
            .open(lock_path)?;
        lock.try_lock().map_err(|e| match e {
            TryLockError::WouldBlock => io::Error::new(io::ErrorKind::WouldBlock, "another native state store is open"),
            TryLockError::Error(err) => err,
        })?;
        let path = files_dir.join(SNAPSHOT);
        let (state, legacy) = if regular_or_absent(&path)? {
            let (state, legacy) = snapshot::read(File::open(path)?)?;
            require_baseline(shared_prefs_dir, &legacy)?;
            // Also completes a prior visible rename whose original directory sync failed.
            File::open(files_dir)?.sync_all()?;
            (state, legacy)
        } else {
            legacy::read(shared_prefs_dir)?
        };
        validate(&state)?;
        Ok(Self {
            files: files_dir.to_owned(), prefs: shared_prefs_dir.to_owned(),
            legacy, state, uncertain: false, _lock: lock,
        })
    }

    pub fn state(&self) -> &State { &self.state }

    /// Publish one complete transaction, not a partial series of UI intent
    /// writes. A failed edit, validation, write or rename leaves the previous
    /// generation intact. If directory sync fails *after* rename, expose that
    /// uncertainty, retain the visible generation, and require reopen.
    pub fn update(&mut self, edit: impl FnOnce(&mut State) -> io::Result<()>) -> io::Result<()> {
        if self.uncertain { return Err(io::Error::other("previous state commit uncertain; reopen before editing")); }
        let mut next = self.state.clone();
        edit(&mut next)?;
        validate(&next)?;
        if next.library.retained_download != self.state.library.retained_download {
            return Err(bad("download ownership remains with the legacy app"));
        }
        if next == self.state { return require_baseline(&self.prefs, &self.legacy); }
        let dir = File::open(&self.files)?;
        let pending = self.files.join(PENDING);
        // Fixed, private file, serialized by LOCK; an interrupted process may
        // have left an unpublished prefix. Do not follow/truncate its inode.
        match fs::remove_file(&pending) {
            Ok(()) => (),
            Err(e) if e.kind() == io::ErrorKind::NotFound => (),
            Err(e) => return Err(e),
        }
        let mut file = File::create_new(&pending)?;
        let published = (|| -> io::Result<()> {
            snapshot::write(&mut file, &next, &self.legacy)?;
            file.sync_all()?;
            // Legacy writers don't participate in LOCK. Check the baseline as
            // late as possible; open also checks for a subsequent legacy write.
            require_baseline(&self.prefs, &self.legacy)?;
            fs::rename(&pending, self.files.join(SNAPSHOT))
        })();
        if let Err(e) = published {
            let _ = fs::remove_file(pending);
            return Err(e);
        }
        self.state = next;
        if let Err(e) = dir.sync_all() {
            self.uncertain = true;
            return Err(io::Error::new(e.kind(), format!("state renamed but directory sync failed: {e}")));
        }
        Ok(())
    }
}

// Do not confuse dangling symlinks with fresh installs, or block opening a FIFO.
fn regular_or_absent(path: &Path) -> io::Result<bool> {
    match fs::symlink_metadata(path) {
        Ok(m) if m.is_file() => Ok(true),
        Ok(_) => Err(bad("expected a regular private state file")),
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(false),
        Err(e) => Err(e),
    }
}

fn validate(s: &State) -> io::Result<()> {
    if !s.learning.settings.valid() { return Err(bad("unsupported or out-of-range learning preference")); }
    if s.library.last.as_ref().is_some_and(|last| !last.valid()) {
        return Err(bad("incomplete last-selection identity"));
    }
    if let Some(sources) = &s.library.sources {
        let mut seen = std::collections::HashSet::with_capacity(sources.len());
        if !sources.iter().all(|s| seen.insert(s.as_str())) { return Err(bad("duplicate library source")); }
    }
    Ok(())
}

fn require_baseline(prefs: &Path, expected: &LegacyStamp) -> io::Result<()> {
    if &legacy::stamp(prefs)? != expected {
        return Err(io::Error::new(io::ErrorKind::InvalidData,
            "legacy Android preferences changed; retained both versions, reconciliation required"));
    }
    Ok(())
}
