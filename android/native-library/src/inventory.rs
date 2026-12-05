//! Read the registration tables, not the word index or the payload directory.
//! The caller supplies Context.filesDir in the trusted app sandbox. The legacy
//! helper opens "library.db" with Context.getDatabasePath, a *sibling* of files.
//! Use in the standalone native host: as with any SQLite Unix VFS, never
//! operate two independently linked SQLite lock managers on the same inode
//! in one process. SQLite connections in other processes contend normally.
use rusqlite::{Connection, ErrorCode, OpenFlags, Row, config::DbConfig, limits::Limit};
use std::{
    ffi::OsStr,
    fs, io,
    os::unix::fs::MetadataExt,
    path::{Component, Path},
    time::Duration,
};

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Inventory {
    pub dictionaries: Vec<Dictionary>,
    pub empty_editions: Vec<EmptyEdition>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Dictionary {
    pub id: String,
    pub language: String,
    pub code: String,
    pub kind: String,
    pub edition: String,
    pub count: u64,
    pub bytes: u64,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct EmptyEdition {
    pub edition: String,
    pub source_pages: u64,
    pub source_uri: String,
    pub marker_sha256: String,
    pub catalog_sha256: String,
}

fn invalid(message: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}

fn sql_error(error: rusqlite::Error) -> io::Error {
    use io::ErrorKind::*;
    let kind = match error.sqlite_error_code() {
        Some(ErrorCode::DatabaseBusy | ErrorCode::DatabaseLocked) => WouldBlock,
        Some(ErrorCode::PermissionDenied | ErrorCode::ReadOnly) => PermissionDenied,
        Some(ErrorCode::TooBig) => Unsupported,
        Some(ErrorCode::OutOfMemory) => OutOfMemory,
        Some(ErrorCode::SystemIoFailure | ErrorCode::CannotOpen) => Other,
        _ => InvalidData,
    };
    io::Error::new(kind, error)
}

fn metadata(path: &Path) -> io::Result<Option<fs::Metadata>> {
    match fs::symlink_metadata(path) {
        Ok(m) => Ok(Some(m)),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e),
    }
}

const CELL_LIMIT: i32 = 64 * 1024;
// SQLITE_LIMIT_LENGTH can also cover a *whole* SQLite row. LibraryStore
// accepts two separate 65535-byte UTF-8 metadata fields in a language blob.
const SQL_ROW_LIMIT: i32 = 256 * 1024;
const ROW_LIMIT: usize = 16_384;
const TEXT_BUDGET: usize = 16 * 1024 * 1024;
// WAL recovery uses a streaming checksum pass and a small index per frame.
// Even at the minimum 512-byte page size this caps the index at ~2M entries.
const WAL_LIMIT: u64 = 1 << 30;

struct Budget { rows: usize, bytes: usize }

impl Budget {
    fn strings<const N: usize>(&mut self, row: &Row<'_>, at: [usize; N]) -> io::Result<[String; N]> {
        self.rows = self.rows.checked_sub(1).ok_or_else(|| io::Error::new(io::ErrorKind::Unsupported, "library inventory row limit exceeded"))?;
        let mut fields = [""; N];
        for (field, i) in fields.iter_mut().zip(at) {
            *field = row.get_ref(i).and_then(|v| Ok(v.as_str()?)).map_err(sql_error)?;
            if field.len() > CELL_LIMIT as usize { return Err(io::Error::new(io::ErrorKind::Unsupported, "library inventory field limit exceeded")); }
            self.bytes = self.bytes.checked_sub(field.len())
                .ok_or_else(|| io::Error::new(io::ErrorKind::Unsupported, "library inventory text budget exceeded"))?;
        }
        Ok(fields.map(str::to_owned))
    }
}

fn app_owned(m: &fs::Metadata) -> bool {
    // Android also uses group-writable app directories/fds (the app's own gid).
    m.uid() == rustix::process::geteuid().as_raw() && m.mode() & 0o002 == 0
        && (m.mode() & 0o020 == 0 || m.gid() == rustix::process::getegid().as_raw())
}

fn private_dir(m: &fs::Metadata) -> bool { m.is_dir() && app_owned(m) }

fn regular(m: &fs::Metadata) -> bool { m.is_file() && m.nlink() == 1 && app_owned(m) }

pub(crate) fn read(files_dir: &Path) -> io::Result<Inventory> {
    if !files_dir.is_absolute() || files_dir.file_name() != Some(OsStr::new("files"))
        || files_dir.components().any(|c| c == Component::ParentDir)
    {
        return Err(invalid("expected the app's absolute filesDir"));
    }
    let parent = files_dir.parent().ok_or_else(|| invalid("missing app data directory"))?;
    if !private_dir(&fs::symlink_metadata(parent)?) || !private_dir(&fs::symlink_metadata(files_dir)?) {
        return Err(invalid("expected app-owned files and data directories"));
    }
    // Resolve system aliases (e.g. /data/data). Never follow links below the app root.
    let dir = parent.canonicalize()?.join("databases");
    let Some(m) = metadata(&dir)? else { return Ok(Inventory::default()) };
    if !private_dir(&m) { return Err(invalid("expected an app-owned databases directory")); }
    let path = dir.join("library.db");
    let Some(m) = metadata(&path)? else {
        for name in ["library.db-wal", "library.db-journal", "library.db-shm"] {
            if metadata(&dir.join(name))?.is_some() {
                return Err(invalid("library database missing but sidecars remain"));
            }
        }
        return Ok(Inventory::default());
    };
    if !regular(&m) {
        return Err(invalid("expected a regular app-owned library database"));
    }

    vfs::register()?;
    let flags = OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX
        | OpenFlags::SQLITE_OPEN_PRIVATE_CACHE | OpenFlags::SQLITE_OPEN_NOFOLLOW;
    let mut db = Connection::open_with_flags_and_vfs(path, flags, vfs::NAME).map_err(sql_error)?;
    db.set_limit(Limit::SQLITE_LIMIT_LENGTH, SQL_ROW_LIMIT).map_err(sql_error)?;
    db.set_limit(Limit::SQLITE_LIMIT_SQL_LENGTH, CELL_LIMIT).map_err(sql_error)?;
    db.set_limit(Limit::SQLITE_LIMIT_COLUMN, 64).map_err(sql_error)?;
    db.busy_timeout(Duration::ZERO).map_err(sql_error)?;
    db.set_db_config(DbConfig::SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, true).map_err(sql_error)?;
    // This must precede any schema read. SQLite itself takes the real Unix
    // EXCLUSIVE DB lock before opening the WAL and builds its wal-index on heap.
    let locking: String = db.query_row("PRAGMA locking_mode=EXCLUSIVE", [], |r| r.get(0))
        .map_err(sql_error)?;
    if locking != "exclusive" { return Err(invalid("cannot isolate the library WAL")); }
    db.execute_batch("PRAGMA trusted_schema=OFF; PRAGMA temp_store=MEMORY; PRAGMA query_only=ON;")
        .map_err(sql_error)?;

    let tx = db.transaction().map_err(sql_error)?;
    let version: i64 = tx.query_row("PRAGMA main.user_version", [], |r| r.get(0)).map_err(sql_error)?;
    if !(1..=4).contains(&version) {
        return Err(invalid("unsupported library.db user_version (expected 1 through 4)"));
    }
    // Validate the metadata schema even for an empty table. Never substitute a
    // view (possibly over words), virtual table, or computed column for a registration.
    let dict = "id:TEXT language:TEXT code:TEXT kind:TEXT count:INTEGER bytes:INTEGER";
    schema(&tx, "dictionaries", dict, (version >= 2).then_some("edition:TEXT"))?;
    let mut budget = Budget { rows: ROW_LIMIT, bytes: TEXT_BUDGET };
    let mut inventory = Inventory::default();
    {
        let mut stmt = tx.prepare(if version == 1 {
            "SELECT id,language,code,kind,count,bytes,'' FROM main.dictionaries NOT INDEXED"
        } else {
            "SELECT id,language,code,kind,count,bytes,edition FROM main.dictionaries NOT INDEXED"
        }).map_err(sql_error)?;
        let mut rows = stmt.query([]).map_err(sql_error)?;
        while let Some(r) = rows.next().map_err(sql_error)? {
            let [id, language, code, kind, edition] = budget.strings(r, [0, 1, 2, 3, 6])?;
            inventory.dictionaries.push(Dictionary {
                id, language, code, kind, edition,
                count: r.get(4).map_err(sql_error)?, bytes: r.get(5).map_err(sql_error)?,
            });
        }
    }
    if version == 4 {
        schema(&tx, "empty_editions",
            "edition:TEXT source_pages:INTEGER source_uri:TEXT marker_sha256:TEXT catalog_sha256:TEXT", None)?;
        let mut stmt = tx.prepare("SELECT edition,source_pages,source_uri,marker_sha256,catalog_sha256
                                     FROM main.empty_editions NOT INDEXED").map_err(sql_error)?;
        let mut rows = stmt.query([]).map_err(sql_error)?;
        while let Some(r) = rows.next().map_err(sql_error)? {
            let [edition, source_uri, marker_sha256, catalog_sha256] = budget.strings(r, [0, 2, 3, 4])?;
            inventory.empty_editions.push(EmptyEdition {
                edition, source_uri, marker_sha256, catalog_sha256, source_pages: r.get(1).map_err(sql_error)?,
            });
        }
    }
    tx.commit().map_err(sql_error)?;
    db.close().map_err(|(_, e)| sql_error(e))?;
    // Kotlin orders by language / edition. Sort only the admitted rows, after
    // releasing the DB lock; SQLite need not index or sort unbounded input.
    inventory.dictionaries.sort_by(|a, b| a.language.cmp(&b.language).then_with(|| a.id.cmp(&b.id)));
    inventory.empty_editions.sort_by(|a, b| a.edition.cmp(&b.edition));
    Ok(inventory)
}

fn schema(db: &Connection, table: &str, columns: &str, last: Option<&str>) -> io::Result<()> {
    let physical: bool = db.query_row(
        "SELECT EXISTS(SELECT 1 FROM main.sqlite_schema
                         WHERE name=?1 AND type='table' AND rootpage>0)", [table], |r| r.get(0),
    ).map_err(sql_error)?;
    if !physical { return Err(invalid("missing physical library inventory table")); }
    let mut stmt = db.prepare(match table {
        "dictionaries" => "PRAGMA main.table_xinfo(dictionaries)",
        "empty_editions" => "PRAGMA main.table_xinfo(empty_editions)",
        _ => unreachable!(),
    }).map_err(sql_error)?;
    let mut rows = stmt.query([]).map_err(sql_error)?;
    for (i, field) in columns.split_ascii_whitespace().chain(last).enumerate() {
        let (name, ty) = field.split_once(':').unwrap();
        let row = rows.next().map_err(sql_error)?.ok_or_else(|| invalid("missing inventory column"))?;
        let matches = (|| -> rusqlite::Result<_> {
            Ok(row.get_ref(1)?.as_str()? == name
                && row.get_ref(2)?.as_str()?.eq_ignore_ascii_case(ty)
                && row.get::<_, bool>(3)? == (table == "empty_editions" || name == "edition")
                && row.get::<_, i64>(5)? == i64::from(i == 0)
                && row.get::<_, i64>(6)? == 0)
        })().map_err(sql_error)?;
        if !matches { return Err(invalid("unexpected inventory column definition")); }
    }
    if rows.next().map_err(sql_error)?.is_some() { return Err(invalid("unexpected inventory columns")); }
    Ok(())
}

// SQLITE_OPEN_READONLY alone permits sidecar creation, SHM read-mark writes,
// and even journal deletion. immutable=1 skips locking and can ignore the WAL.
// This version-1 VFS exposes *only* reads and SQLite's own Unix byte-range
// locks. No shadow DB, copied word pages, checkpoint, mmap or SHM operations.
// See https://sqlite.org/wal.html#use_of_wal_without_shared_memory .
mod vfs {
    use super::{io, metadata, regular, Path};
    use rusqlite::ffi::*;
    use std::{
        ffi::{CStr, OsStr, c_char, c_int, c_void},
        mem::{size_of, zeroed},
        os::unix::ffi::OsStrExt,
        ptr,
        sync::OnceLock,
    };

    pub(super) const NAME: &CStr = c"wikidict-inventory-ro";
    type F = sqlite3_file;
    type V = sqlite3_vfs;

    // SQLite allocates szOsFile bytes aligned for 64-bit values. Keep the
    // *unmodified* underlying unixFile immediately after our padded public header.
    #[repr(C, align(8))]
    struct Header {
        file: F,
        lock_readonly: bool,
    }

    unsafe fn child(file: *mut F) -> *mut F {
        unsafe { file.cast::<Header>().add(1).cast() }
    }

    // The Unix callbacks are methods: always pass the VFS instance they
    // belong to, not our wrapper (whose pAppData has a different meaning).
    macro_rules! forward {
        ($f:ident, $method:ident $(, $arg:ident : $ty:ty)*) => {
            unsafe extern "C" fn $f(v: *mut V, $($arg: $ty),*) -> c_int {
                unsafe {
                    let base = (*v).pAppData.cast::<V>();
                    ((*base).$method.unwrap())(base, $($arg),*)
                }
            }
        }
    }
    forward!(full_path, xFullPathname, name: *const c_char, n: c_int, buf: *mut c_char);
    forward!(randomness, xRandomness, n: c_int, buf: *mut c_char);
    forward!(sleep, xSleep, micros: c_int);
    forward!(current_time, xCurrentTime, day: *mut f64);
    forward!(current_time64, xCurrentTimeInt64, millis: *mut i64);

    pub(super) fn register() -> io::Result<()> {
        static RC: OnceLock<c_int> = OnceLock::new();
        // The SQLite registry retains this non-default VFS for process lifetime.
        // Do not copy its mutable linked-list fields from the live Unix VFS.
        let rc = *RC.get_or_init(|| unsafe {
            let base = sqlite3_vfs_find(c"unix".as_ptr());
            if base.is_null() { return SQLITE_NOTFOUND; }
            let vfs = Box::new(V {
                iVersion: 2,
                szOsFile: (*base).szOsFile + size_of::<Header>() as c_int,
                mxPathname: (*base).mxPathname,
                zName: NAME.as_ptr(),
                pAppData: base.cast(),
                xOpen: Some(open),
                xAccess: Some(access),
                xDelete: Some(no_delete),
                xFullPathname: Some(full_path),
                xRandomness: Some(randomness),
                xSleep: Some(sleep),
                xCurrentTime: Some(current_time),
                xCurrentTimeInt64: Some(current_time64),
                ..zeroed()
            });
            let raw = Box::into_raw(vfs);
            let rc = sqlite3_vfs_register(raw, 0);
            if rc != SQLITE_OK { drop(Box::from_raw(raw)); }
            rc
        });
        if rc == SQLITE_OK { Ok(()) } else { Err(io::Error::other("cannot register inventory VFS")) }
    }

    unsafe extern "C" fn open(v: *mut V, name: *const c_char, file: *mut F,
                             flags: c_int, out: *mut c_int) -> c_int {
        unsafe {
            (*file).pMethods = ptr::null();
            (*file.cast::<Header>()).lock_readonly = false;
            if name.is_null() { return SQLITE_CANTOPEN; }
            let path = Path::new(OsStr::from_bytes(CStr::from_ptr(name).to_bytes()));
            let main = flags & SQLITE_OPEN_MAIN_DB != 0 && path.file_name() == Some(OsStr::new("library.db"));
            let wal = flags & SQLITE_OPEN_WAL != 0 && path.file_name() == Some(OsStr::new("library.db-wal"));
            // The pager probes one byte of a PERSIST journal to distinguish
            // cold (zeroed header) from hot. Never grant a recovery open.
            let journal_probe = flags & SQLITE_OPEN_MAIN_JOURNAL != 0
                && flags & (SQLITE_OPEN_READONLY | SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE) == SQLITE_OPEN_READONLY
                && path.file_name() == Some(OsStr::new("library.db-journal"));
            if !(main || wal || journal_probe) { return SQLITE_READONLY; }
            let child = child(file);
            (*child).pMethods = ptr::null();
            match metadata(path) {
                Ok(Some(m)) if regular(&m) => {
                    if wal && m.len() > super::WAL_LIMIT { return SQLITE_TOOBIG; }
                    let base = (*v).pAppData.cast::<V>();
                    let want = if main {
                        // O_RDWR without O_CREAT is solely for fcntl(F_WRLCK).
                        // Using SQLite's Unix handle preserves its same-process
                        // lock bookkeeping and deferred-close rules.
                        SQLITE_OPEN_MAIN_DB | SQLITE_OPEN_READWRITE
                    } else {
                        // A plain read-only child, not unixOpen's WAL-create/
                        // ownership-fixing path. Neither sidecar needs DB locks.
                        SQLITE_OPEN_SUBJOURNAL | SQLITE_OPEN_READONLY
                    };
                    let mut actual = 0;
                    let rc = ((*base).xOpen.unwrap())(base, name, child, want, &mut actual);
                    if rc != SQLITE_OK {
                        if let Some(m) = (*child).pMethods.as_ref() { (m.xClose.unwrap())(child); }
                        return rc;
                    }
                    // The Unix VFS may downgrade an existing read-only DB to
                    // O_RDONLY. Ordinary shared reads remain valid, but a WAL
                    // snapshot cannot take the necessary exclusive DB lock.
                    (*file.cast::<Header>()).lock_readonly = main && actual & SQLITE_OPEN_READONLY != 0;
                }
                // Clean WAL-mode shutdown leaves no -wal. Only SQLite's
                // exclusive DB lock permits this virtual zero-length log.
                Ok(None) if wal => (),
                _ => return SQLITE_CANTOPEN,
            }
            if !out.is_null() { *out = SQLITE_OPEN_READONLY; }
            (*file).pMethods = &METHODS;
            SQLITE_OK
        }
    }

    unsafe extern "C" fn access(_: *mut V, name: *const c_char, how: c_int, out: *mut c_int) -> c_int {
        unsafe {
            *out = 0;
            let bytes = CStr::from_ptr(name).to_bytes();
            match metadata(Path::new(OsStr::from_bytes(bytes))) {
                Ok(None) => SQLITE_OK,
                Ok(Some(m)) if regular(&m) => {
                    *out = c_int::from(how != SQLITE_ACCESS_READWRITE && (how != SQLITE_ACCESS_EXISTS || m.len() != 0));
                    SQLITE_OK
                }
                _ => SQLITE_IOERR_ACCESS,
            }
        }
    }

    // A null child method table denotes ONLY a virtual empty WAL. SQLite
    // locks the main DB, never the WAL file. All pointers/buffers below are
    // supplied by SQLite for the duration of their respective callbacks.
    unsafe extern "C" fn close(f: *mut F) -> c_int {
        unsafe {
            let p = child(f);
            (*f).pMethods = ptr::null();
            match (*p).pMethods.as_ref() { Some(m) => (m.xClose.unwrap())(p), None => SQLITE_OK }
        }
    }
    unsafe extern "C" fn read(f: *mut F, dst: *mut c_void, n: c_int, at: i64) -> c_int {
        unsafe {
            let p = child(f);
            if let Some(m) = (*p).pMethods.as_ref() { return (m.xRead.unwrap())(p, dst, n, at); }
            ptr::write_bytes(dst.cast::<u8>(), 0, n as usize);
            SQLITE_IOERR_SHORT_READ
        }
    }
    unsafe extern "C" fn size(f: *mut F, out: *mut i64) -> c_int {
        unsafe {
            let p = child(f);
            if let Some(m) = (*p).pMethods.as_ref() { return (m.xFileSize.unwrap())(p, out); }
            *out = 0;
            SQLITE_OK
        }
    }
    macro_rules! lock_method {
        ($name:ident, $method:ident, $arg:ty) => {
            unsafe extern "C" fn $name(f: *mut F, arg: $arg) -> c_int {
                unsafe {
                    let p = child(f);
                    match (*p).pMethods.as_ref().and_then(|m| m.$method) {
                        Some(call) => call(p, arg),
                        None => SQLITE_IOERR_LOCK,
                    }
                }
            }
        }
    }
    lock_method!(child_lock, xLock, c_int);
    unsafe extern "C" fn lock(f: *mut F, level: c_int) -> c_int {
        unsafe {
            if level > SQLITE_LOCK_SHARED && (*f.cast::<Header>()).lock_readonly {
                return SQLITE_READONLY;
            }
            child_lock(f, level)
        }
    }
    lock_method!(unlock, xUnlock, c_int);
    lock_method!(reserved, xCheckReservedLock, *mut c_int);

    unsafe extern "C" fn no_write(_: *mut F, _: *const c_void, _: c_int, _: i64) -> c_int { SQLITE_READONLY }
    unsafe extern "C" fn no_truncate(_: *mut F, _: i64) -> c_int { SQLITE_READONLY }
    unsafe extern "C" fn no_sync(_: *mut F, _: c_int) -> c_int { SQLITE_READONLY }
    unsafe extern "C" fn no_delete(_: *mut V, _: *const c_char, _: c_int) -> c_int { SQLITE_READONLY }
    unsafe extern "C" fn no_control(_: *mut F, _: c_int, _: *mut c_void) -> c_int { SQLITE_NOTFOUND }
    unsafe extern "C" fn sector(_: *mut F) -> c_int { 4096 }
    unsafe extern "C" fn characteristics(_: *mut F) -> c_int { 0 }

    static METHODS: sqlite3_io_methods = sqlite3_io_methods {
        iVersion: 1, xClose: Some(close), xRead: Some(read), xWrite: Some(no_write),
        xTruncate: Some(no_truncate), xSync: Some(no_sync), xFileSize: Some(size),
        xLock: Some(lock), xUnlock: Some(unlock), xCheckReservedLock: Some(reserved),
        xFileControl: Some(no_control), xSectorSize: Some(sector), xDeviceCharacteristics: Some(characteristics),
        ..unsafe { zeroed() }
    };
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        collections::BTreeMap,
        ffi::OsString,
        io::Write,
        os::unix::fs::symlink,
        path::PathBuf,
    };
    use tempfile::TempDir;

    // The caller's canonical, private crate/.tmp is the only fixture location.
    struct App(TempDir);
    impl App {
        fn new() -> Self {
            let app = Self(crate::test_dir());
            fs::create_dir(app.files()).unwrap();
            app
        }
        fn files(&self) -> PathBuf { self.0.path().join("files") }
        fn dir(&self) -> PathBuf { self.0.path().join("databases") }
        fn path(&self) -> PathBuf { self.dir().join("library.db") }
        fn read(&self) -> io::Result<Inventory> { read(&self.files()) }

        fn db(&self, version: i64) -> Connection {
            fs::create_dir(self.dir()).unwrap();
            let db = Connection::open(self.path()).unwrap();
            // The metadata columns from LibraryDatabase.onCreate/onUpgrade and
            // EmptyEditionStore. In particular, v1 has no edition column at all.
            db.execute_batch("CREATE TABLE dictionaries(id TEXT PRIMARY KEY,language TEXT,code TEXT,
                                 kind TEXT,count INTEGER,bytes INTEGER);
                              CREATE TABLE words(dictionary TEXT,title TEXT,normalized TEXT,payload INTEGER,length INTEGER);
                              CREATE INDEX word_lookup ON words(normalized,title);
                              CREATE INDEX word_dictionary ON words(dictionary);").unwrap();
            if version >= 2 {
                db.execute_batch("ALTER TABLE dictionaries ADD COLUMN edition TEXT NOT NULL DEFAULT '';
                                  ALTER TABLE words ADD COLUMN record_key TEXT NOT NULL DEFAULT '';
                                  ALTER TABLE words ADD COLUMN source_kind TEXT NOT NULL DEFAULT '';
                                  CREATE UNIQUE INDEX scoped_dictionary ON dictionaries(edition,kind,language) WHERE edition<>'';
                                  CREATE INDEX word_record ON words(dictionary,record_key);").unwrap();
            }
            if version >= 4 {
                db.execute_batch("CREATE TABLE empty_editions(edition TEXT PRIMARY KEY NOT NULL,
                    source_pages INTEGER NOT NULL,source_uri TEXT NOT NULL,marker_sha256 TEXT NOT NULL,
                    catalog_sha256 TEXT NOT NULL)").unwrap();
            }
            db.pragma_update(None, "user_version", version).unwrap();
            db
        }

        // Only on closed, tiny fixture DBs. Do not open/close another descriptor
        // on an inode with a same-process SQLite POSIX lock.
        fn image(&self) -> BTreeMap<OsString, (u32, i64, i64, Vec<u8>)> {
            fs::read_dir(self.dir()).unwrap().map(|entry| {
                let entry = entry.unwrap();
                let m = entry.metadata().unwrap();
                (entry.file_name(), (m.mode(), m.mtime(), m.mtime_nsec(), fs::read(entry.path()).unwrap()))
            }).collect()
        }
    }

    #[test]
    fn fresh_install_does_not_create_any_database_or_directory() {
        let app = App::new();
        assert_eq!(app.read().unwrap(), Inventory::default());
        assert!(!app.dir().exists());
        fs::create_dir(app.dir()).unwrap();
        assert_eq!(app.read().unwrap(), Inventory::default());
        assert!(app.image().is_empty());
        fs::write(app.dir().join("library.db-wal"), b"orphan").unwrap();
        assert!(app.read().is_err());
        assert!(!app.path().exists());
    }

    #[test]
    fn versioned_registrations_are_projected_without_upgrade() {
        for version in 1..=4 {
            let app = App::new();
            let db = app.db(version);
            db.execute_batch("INSERT INTO dictionaries(id,language,code,kind,count,bytes)
                              VALUES('a','Ž','', 'language',1,16),('b','Ā','aa','language',41,5368709121);").unwrap();
            if version > 1 {
                db.execute_batch("UPDATE dictionaries SET edition='aawiktionary-20261001' WHERE id='b'").unwrap();
            }
            drop(db);
            let before = app.image();
            let inventory = app.read().unwrap();
            assert_eq!(inventory.dictionaries.len(), 2);
            assert_eq!(inventory.dictionaries[0], Dictionary {
                id: "b".into(), language: "Ā".into(), code: "aa".into(), kind: "language".into(),
                edition: if version == 1 { "" } else { "aawiktionary-20261001" }.into(),
                count: 41, bytes: 5_368_709_121,
            });
            assert!(inventory.empty_editions.is_empty());
            assert_eq!(app.image(), before);
        }
    }

    #[test]
    fn wal_only_summary_is_read_with_or_without_shm() {
        let app = App::new();
        let db = app.db(4);
        let journal: String = db.query_row("PRAGMA journal_mode=WAL", [], |r| r.get(0)).unwrap();
        assert_eq!(journal, "wal");
        db.set_db_config(DbConfig::SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, true).unwrap();
        let summary = EmptyEdition {
            edition: "aawiktionary-20261001".into(), source_pages: 101, source_uri: "content://tree/%23".into(),
            marker_sha256: "a".repeat(64), catalog_sha256: "b".repeat(64),
        };
        db.execute("INSERT INTO empty_editions VALUES(?1,?2,?3,?4,?5)", rusqlite::params![
            summary.edition, summary.source_pages, summary.source_uri, summary.marker_sha256, summary.catalog_sha256
        ]).unwrap();
        // An idle WAL-mode connection still holds SHARED on the main database.
        assert_eq!(app.read().unwrap_err().kind(), io::ErrorKind::WouldBlock);
        db.close().unwrap();
        let wal = app.dir().join("library.db-wal");
        let shm = app.dir().join("library.db-shm");
        assert!(wal.metadata().unwrap().len() > 32);
        assert!(shm.is_file());
        // A torn tail does not supersede a prior checksum-valid commit.
        fs::OpenOptions::new().append(true).open(wal).unwrap().write_all(b"incomplete frame").unwrap();
        for with_shm in [true, false] {
            if !with_shm { fs::remove_file(&shm).unwrap(); }
            let before = app.image();
            let inventory = app.read().unwrap();
            assert!(inventory.dictionaries.is_empty());
            assert_eq!(inventory.empty_editions.as_slice(), std::slice::from_ref(&summary));
            assert_eq!(app.image(), before);
        }
    }

    #[test]
    fn valid_frames_without_a_final_commit_are_not_visible() {
        let app = App::new();
        let db = app.db(3);
        let _: String = db.query_row("PRAGMA journal_mode=WAL", [], |r| r.get(0)).unwrap();
        db.set_db_config(DbConfig::SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, true).unwrap();
        let wal = app.dir().join("library.db-wal");
        db.execute("INSERT INTO dictionaries VALUES('first','A','a','language',1,1,'')", []).unwrap();
        let committed = wal.metadata().unwrap().len();
        db.execute("INSERT INTO dictionaries VALUES('second','B','b','language',2,2,'')", []).unwrap();
        db.close().unwrap();
        let len = wal.metadata().unwrap().len();
        let page = u32::from_be_bytes(fs::read(&wal).unwrap()[8..12].try_into().unwrap());
        // Both the registration and its primary-key index changed. Keep at
        // least one complete frame of tx2 but tear its final commit frame.
        assert!(len - committed >= 2 * (u64::from(page) + 24));
        fs::OpenOptions::new().write(true).open(wal).unwrap().set_len(len - 1).unwrap();
        let before = app.image();
        let inventory = app.read().unwrap();
        assert_eq!(inventory.dictionaries.len(), 1);
        assert_eq!(inventory.dictionaries[0].id, "first");
        assert_eq!(app.image(), before);
    }

    #[test]
    fn partial_pre_frame_wal_uses_sqlite_recovery_rules() {
        let app = App::new();
        let db = app.db(4);
        let _: String = db.query_row("PRAGMA journal_mode=WAL", [], |r| r.get(0)).unwrap();
        db.execute("INSERT INTO dictionaries VALUES('base','A','a','language',1,1,'')", []).unwrap();
        db.close().unwrap();
        fs::write(app.dir().join("library.db-wal"), [0x37, 0x7f, 0x06]).unwrap();
        let before = app.image();
        assert_eq!(app.read().unwrap().dictionaries[0].id, "base");
        assert_eq!(app.image(), before);
    }

    #[test]
    fn clean_wal_mode_does_not_recreate_sidecars() {
        let app = App::new();
        let db = app.db(2);
        let _: String = db.query_row("PRAGMA journal_mode=WAL", [], |r| r.get(0)).unwrap();
        db.execute("INSERT INTO dictionaries VALUES('w','Welsh','cy','language',1,100,'')", []).unwrap();
        db.close().unwrap();
        let before = app.image();
        assert_eq!(before.len(), 1);
        assert_eq!(app.read().unwrap().dictionaries[0].language, "Welsh");
        assert_eq!(app.image(), before);
    }

    #[test]
    fn reads_cold_persist_journal_without_modifying_it() {
        let app = App::new();
        let db = app.db(4);
        let journal: String = db.query_row("PRAGMA journal_mode=PERSIST", [], |r| r.get(0)).unwrap();
        assert_eq!(journal, "persist");
        db.execute("INSERT INTO dictionaries VALUES('persist','A','a','language',1,1,'')", []).unwrap();
        db.close().unwrap();
        let before = app.image();
        let bytes = &before[OsStr::new("library.db-journal")].3;
        assert!(!bytes.is_empty() && bytes[0] == 0);
        assert_eq!(app.read().unwrap().dictionaries[0].id, "persist");
        assert_eq!(app.image(), before);
    }

    #[test]
    fn refuses_hot_rollback_journal_without_recovering() {
        let app = App::new();
        drop(app.db(4));
        fs::write(app.dir().join("library.db-journal"), [0x55; 512]).unwrap();
        let before = app.image();
        assert!(app.read().is_err());
        assert_eq!(app.image(), before);
    }

    #[test]
    fn bad_version_schema_and_rows_never_become_an_empty_or_partial_inventory() {
        for change in [
            "PRAGMA user_version=5",
            "PRAGMA user_version=0",
            "DROP TABLE empty_editions",
            "ALTER TABLE empty_editions RENAME COLUMN catalog_sha256 TO other",
            "DROP TABLE dictionaries; CREATE VIEW dictionaries AS SELECT * FROM words",
            "INSERT INTO dictionaries VALUES('a','A','a','language',1,1,''),
                                             ('z','Z','z','language',1,-1,'')",
            "INSERT INTO empty_editions VALUES('edition',-1,'tree','m','c')",
            "INSERT INTO dictionaries VALUES('a',NULL,'a','language',1,1,'')",
            "INSERT INTO dictionaries VALUES('a',CAST(x'FF' AS TEXT),'a','language',1,1,'')",
            "INSERT INTO dictionaries VALUES('a',hex(zeroblob(32769)),'a','language',1,1,'')",
        ] {
            let app = App::new();
            let db = app.db(4);
            db.execute_batch(change).unwrap();
            db.close().unwrap();
            let before = app.image();
            assert!(app.read().is_err(), "{change}");
            assert_eq!(app.image(), before);
        }
    }

    #[test]
    fn row_and_text_budgets_are_shared_across_queries() {
        let app = App::new();
        let db = app.db(4);
        db.execute_batch("INSERT INTO dictionaries VALUES('id','é','code','language',1,1,'');
                          INSERT INTO empty_editions VALUES('scope',0,'tree','marker','catalog')").unwrap();
        for mut budget in [Budget { rows: 1, bytes: usize::MAX }, Budget { rows: 2, bytes: 37 }] {
            let mut dict = db.prepare("SELECT id,language,code,kind,edition FROM dictionaries").unwrap();
            let mut rows = dict.query([]).unwrap();
            budget.strings(rows.next().unwrap().unwrap(), [0,1,2,3,4]).unwrap();
            let mut empty = db.prepare("SELECT edition,source_uri,marker_sha256,catalog_sha256 FROM empty_editions").unwrap();
            let mut rows = empty.query([]).unwrap();
            assert!(budget.strings(rows.next().unwrap().unwrap(), [0,1,2,3]).is_err());
        }
    }

    #[test]
    fn combined_registration_count_is_limited_before_sorting() {
        let app = App::new();
        let db = app.db(4);
        db.execute("WITH RECURSIVE ids(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM ids WHERE x<?)
                    INSERT INTO dictionaries SELECT CAST(x AS TEXT),'A','','language',0,0,'' FROM ids",
            [ROW_LIMIT as i64]).unwrap();
        db.execute("INSERT INTO empty_editions VALUES('z',0,'tree','marker','catalog')", []).unwrap();
        db.close().unwrap();
        assert_eq!(app.read().unwrap_err().kind(), io::ErrorKind::Unsupported);
    }

    #[test]
    fn linked_databases_and_wal_are_not_followed() {
        let app = App::new();
        drop(app.db(4));
        let elsewhere = app.0.path().join("outside.db");
        fs::rename(app.path(), &elsewhere).unwrap();
        symlink(&elsewhere, app.path()).unwrap();
        assert!(app.read().is_err());
        fs::remove_file(app.path()).unwrap();
        fs::rename(elsewhere, app.path()).unwrap();
        symlink(app.path(), app.dir().join("library.db-wal")).unwrap();
        assert!(app.read().is_err());
    }
}
