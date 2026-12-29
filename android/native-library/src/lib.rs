//! Read-only bridge between the Android library and a worker-owned native reader.
//! Supply the app's actual filesDir and an existing trusted app-private cache
//! directory, **not** a directory selected by a document provider. Discovery
//! never scans for orphan payloads. Preparation is synchronous worker I/O:
//! it returns an unpublished-until-complete, disposable projection, not an install.
//! Hold the result until after the reader closes (native reader places indexes beside blobs).
#![cfg(any(target_os = "android", target_os = "linux"))]

#[cfg(feature = "import-member-index")]
pub mod import_member;

mod inventory;
mod layout;
mod payload;
mod staging;

use staging::{Projection, Stage};

pub use inventory::{Dictionary, EmptyEdition, Inventory};

use rustix::fs::{open, openat, Mode, OFlags};
use std::{
    fs::{self, DirBuilder, File, OpenOptions},
    io::{self, Write},
    os::unix::fs::{DirBuilderExt, OpenOptionsExt},
    path::Path,
};
#[cfg(test)]
use {std::fs::Permissions, tempfile::{Builder, TempDir}};

fn invalid(message: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}

/// Inventory rows are original registrations, not promises that the files
/// still exist. A completed-empty summary has no reader payload. In WAL mode
/// a conflicting connection returns WouldBlock, not an empty or stale list.
/// Use only in the standalone native host, never alongside another SQLite
/// implementation accessing this DB in the same process.
pub fn discover(files_dir: &Path) -> io::Result<Inventory> {
    inventory::read(files_dir)
}

#[derive(Debug)]
pub struct PreparedEdition {
    directory: Projection,
    kind: &'static str,
    heading: String,
}

impl PreparedEdition {
    pub fn root(&self) -> &Path { self.directory.root() }
    /// Public ABI kind. "alias" is never a public reader selection.
    pub fn selection_kind(&self) -> &str { self.kind }
    /// Exact header heading, not a language code; empty for feature and neutral selections.
    pub fn selection_heading(&self) -> &str { &self.heading }

    /// Like dropping the projection, but reports any failed cache cleanup.
    pub fn close(self) -> io::Result<()> { self.directory.close() }
}

fn place(directory: &mut Stage, file: File, registered: Option<&Dictionary>) -> io::Result<payload::Header> {
    let root = directory.root();
    let partial = root.join("payload.part");
    let header = payload::stage_bounded(file, &partial, registered, directory.remaining(), directory.held_indexes())?;
    let member = layout::member(header.kind, &header.language)?;
    if header.kind == "language" {
        DirBuilder::new().mode(0o700).create(root.join("languages"))?;
    }
    let destination = root.join(member);
    if destination.try_exists()? {
        return Err(invalid("two registered payloads claim the same reader path"));
    }
    let bytes = fs::metadata(&partial)?.len();
    fs::rename(partial, destination)?;
    directory.account(bytes)?;
    Ok(header)
}

fn finish(stage: Stage, selected: payload::Header) -> io::Result<PreparedEdition> {
    let mut manifest = OpenOptions::new().write(true).create_new(true).mode(0o600)
        .open(stage.root().join("languages.tsv"))?;
    // blob_catalog.Iterator consumes one exact heading per line, not a code/TSV tuple.
    manifest.write_all(b"heading\n")?;
    let heading = if selected.kind == "language" {
        writeln!(manifest, "{}", selected.language)?;
        selected.language
    } else { String::new() };
    manifest.sync_data()?;
    let kind = if selected.kind == "alias" { "language" } else { selected.kind };
    Ok(PreparedEdition { directory: stage.finish()?, kind, heading })
}

/// Prepare the selected original dictionary, its explicitly scoped alias
/// overlay, and the same-edition feature targets the ABI can follow. Never
/// copy unrelated languages or associate unscoped imports. A scoped alias
/// with language owners requires choosing an owner, not guessing one.
pub fn prepare_installed(files_dir: &Path, private_cache_dir: &Path, id: &str) -> io::Result<PreparedEdition> {
    let inventory = discover(files_dir)?;
    let rows = &inventory.dictionaries;
    let selected = rows.iter().find(|row| row.id == id)
        .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "dictionary is not registered"))?;
    let in_scope = |row: &Dictionary| !selected.edition.is_empty() && row.edition == selected.edition;
    if selected.kind == "alias" && rows.iter().any(|r| in_scope(r) && r.kind == "language") {
        return Err(io::Error::new(io::ErrorKind::InvalidInput,
            "select a dictionary in this edition to open its redirect overlay"));
    }
    let dir_flags = OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC;
    let files = open(files_dir, dir_flags, Mode::empty())?;
    let blobs = openat(files, "dictionaries", dir_flags, Mode::empty())?;
    let registered_file = |row: &Dictionary| -> io::Result<File> {
        if !layout::valid_id(&row.id, &row.edition) {
            return Err(invalid("invalid dictionary registration ID or acquisition scope"));
        }
        let name = format!("{}.wikblb", row.id);
        Ok(File::from(openat(&blobs, name.as_str(),
            OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::CLOEXEC | OFlags::NONBLOCK, Mode::empty())?))
    };
    let context = |row: &Dictionary, e: io::Error| io::Error::new(
        e.kind(), format!("open registered {} {}: {e}", row.kind, row.id));
    let file = registered_file(selected).map_err(|e| context(selected, e))?;
    let mut stage = Stage::new(private_cache_dir)?;
    let header = place(&mut stage, file, Some(selected)).map_err(|e| context(selected, e))?;
    if rows.iter().any(|row| in_scope(row) && row.kind == "alias") {
        for row in rows.iter().filter(|r| in_scope(r) && r.id != id && r.kind != "language") {
            // The core displays the compiled redirect when its optional
            // cross-kind target is missing. Do not hide other I/O failures.
            let file = match registered_file(row) {
                Err(e) if e.kind() == io::ErrorKind::NotFound && row.kind != "alias" => continue,
                result => result.map_err(|e| context(row, e))?,
            };
            place(&mut stage, file, Some(row)).map_err(|e| context(row, e))?;
        }
    }
    finish(stage, header)
}

/// Prepare a single explicitly selected read-only regular descriptor at offset zero.
/// Pipes and sockets are unsupported. Regular provider-backed reads are synchronous.
/// A release display name is checked against the header; it cannot prove provenance, grant path
/// access or imply that adjacent files also belong to this selection. This
/// does not register it in the legacy DB or promise full record validation:
/// select/read with the official reader before presenting content.
pub fn prepare_selected(file: File, display_name: &str, private_cache_dir: &Path) -> io::Result<PreparedEdition> {
    let mut stage = Stage::new(private_cache_dir)?;
    let header = place(&mut stage, file, None)?;
    if let Some((_, stem)) = layout::release_member(display_name) {
        let member = layout::member(header.kind, &header.language)?;
        if member.file_stem().and_then(|s| s.to_str()) != Some(stem) {
            return Err(invalid("release filename does not match the compiled header"));
        }
    }
    finish(stage, header)
}

#[cfg(test)]
pub(crate) fn test_dir() -> TempDir {
    use std::os::unix::fs::{MetadataExt, PermissionsExt};
    let crate_dir = Path::new(env!("CARGO_MANIFEST_DIR"));
    assert_eq!(crate_dir.canonicalize().unwrap(), crate_dir);
    let tmp = crate_dir.join(".tmp");
    if let Err(e) = DirBuilder::new().mode(0o700).create(&tmp) {
        assert_eq!(e.kind(), io::ErrorKind::AlreadyExists);
    }
    let meta = fs::symlink_metadata(&tmp).unwrap();
    assert!(meta.is_dir() && meta.mode() & 0o022 == 0);
    assert_eq!(meta.uid(), rustix::process::geteuid().as_raw());
    assert_eq!(tmp.canonicalize().unwrap(), tmp);
    Builder::new().prefix("fixture-").permissions(Permissions::from_mode(0o700))
        .tempdir_in(tmp).unwrap()
}
