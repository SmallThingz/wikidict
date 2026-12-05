#![cfg(any(target_os = "android", target_os = "linux"))]

use std::{
    collections::{BTreeMap, BTreeSet},
    fs::{self, DirBuilder, File, OpenOptions, Permissions},
    io::{self, Write},
    os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt},
    path::{Path, PathBuf},
};

use rusqlite::{params, Connection};
use sha2::{Digest, Sha256};
use tempfile::{Builder, TempDir};
use wikidict_native_library::{discover, prepare_installed, prepare_selected, PreparedEdition};

#[cfg(all(feature = "reader-fixture", target_os = "linux"))]
#[path = "../../../renderer/native-reader/tests/support/host_binding.rs"]
mod host_binding;

// Only the embedded bytes are copied. Neither SQLite nor the selection APIs
// receive a path or descriptor into the checked-in corpus.
struct Member {
    stored: &'static [u8],
    language: &'static str,
    code: &'static str,
    kind: &'static str,
    count: i64,
}

const EDITION: &str = "chrwiktionary-20261001";
const CHR: Member = Member {
    stored: include_bytes!("../../../desktop/web/testdata/chr-redirect/a63b467cfe34b2b81bf4eda43f46823b638c6a991826756b803c86bb22eea3cf.wikblb.xz"),
    language: "ᎩᎵᏏ", code: "en", kind: "language", count: 69,
};
const ALIAS: Member = Member {
    stored: include_bytes!("../../../desktop/web/testdata/chr-redirect/aliases.wikblb.xz"),
    language: "alias", code: "", kind: "alias", count: 51,
};
const AF_ALIAS: Member = Member {
    stored: include_bytes!("../../app/src/androidTest/assets/af-aliases.wikblb.xz"),
    language: "alias", code: "", kind: "alias", count: 88,
};
const POL: Member = Member {
    stored: include_bytes!("../../../desktop/tests/fixtures/bew-pisany/languages/8370565179f520e7911be82a20f5e9817c307a83d330332c53b040f077991f94.wikblb"),
    language: "Pol", code: "pl", kind: "language", count: 1,
};
const BABUA: &[u8] = include_bytes!("../../app/src/androidTest/assets/babua/original.wikblb.xz");

fn sha(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}

impl Member {
    fn id(&self, edition: &str) -> String {
        let hash = sha(self.stored);
        if edition.is_empty() { hash } else { format!("{hash}-{edition}") }
    }
}

// LibraryDatabase.onCreate + finishSchema + createEmptyEditionSchema (v4).
// Selection needs the registrations, not a second implementation of the words indexer.
const SCHEMA: &str = "
    CREATE TABLE dictionaries(id TEXT PRIMARY KEY,language TEXT,code TEXT,kind TEXT,count INTEGER,bytes INTEGER,edition TEXT NOT NULL DEFAULT '');
    CREATE TABLE words(dictionary TEXT,title TEXT,normalized TEXT,payload INTEGER,length INTEGER,record_key TEXT NOT NULL,source_kind TEXT NOT NULL);
    CREATE INDEX word_lookup ON words(normalized,title);
    CREATE INDEX word_dictionary ON words(dictionary);
    CREATE UNIQUE INDEX scoped_dictionary ON dictionaries(edition,kind,language) WHERE edition<>'';
    CREATE INDEX word_record ON words(dictionary,record_key);
    CREATE VIEW word_choices AS
        SELECT w.dictionary,w.title,w.normalized,w.payload,w.length,w.record_key,d.kind,d.language,d.edition,
               NULL AS context_dictionary,w.rowid AS wordid
          FROM words w JOIN dictionaries d ON d.id=w.dictionary WHERE d.kind<>'alias'
        UNION ALL
        SELECT w.dictionary,w.title,w.normalized,w.payload,w.length,w.record_key,w.source_kind,
               CASE WHEN w.source_kind='language' THEN COALESCE(c.language,'') ELSE w.source_kind END,
               d.edition,c.id,w.rowid
          FROM words w JOIN dictionaries d ON d.id=w.dictionary
          LEFT JOIN dictionaries c ON d.edition<>'' AND c.edition=d.edition AND c.kind=w.source_kind
         WHERE d.kind='alias';
    CREATE TABLE empty_editions(edition TEXT PRIMARY KEY NOT NULL,source_pages INTEGER NOT NULL,source_uri TEXT NOT NULL,marker_sha256 TEXT NOT NULL,catalog_sha256 TEXT NOT NULL);
    PRAGMA user_version=4;
";

fn write_copy(path: &Path, bytes: &[u8]) {
    let mut file = OpenOptions::new().write(true).create_new(true).mode(0o640).open(path).unwrap();
    file.write_all(bytes).unwrap();
    // Make an accidental chmod to the staging mode observable under any umask.
    file.set_permissions(Permissions::from_mode(0o640)).unwrap();
}

fn private_dir(path: &Path) {
    DirBuilder::new().mode(0o700).create(path).unwrap();
}

struct App {
    root: TempDir,
    files: PathBuf,
    cache: PathBuf,
}

impl App {
    fn new() -> Self {
        let crate_dir = Path::new(env!("CARGO_MANIFEST_DIR"));
        // Check ancestors *before* creating even .tmp. mkdir is non-recursive
        // and exclusive; an existing .tmp (including a dangling link) is not followed.
        assert_eq!(crate_dir.canonicalize().unwrap(), crate_dir);
        let tmp = crate_dir.join(".tmp");
        if let Err(e) = DirBuilder::new().mode(0o700).create(&tmp) {
            assert_eq!(e.kind(), io::ErrorKind::AlreadyExists, "mkdir {}: {e}", tmp.display());
        }
        let meta = fs::symlink_metadata(&tmp).unwrap();
        assert!(meta.is_dir() && meta.permissions().mode() & 0o022 == 0);
        assert_eq!(tmp.canonicalize().unwrap(), tmp);
        let root = Builder::new().prefix("selection-").permissions(Permissions::from_mode(0o700))
            .tempdir_in(&tmp).unwrap();
        assert_eq!(root.path().canonicalize().unwrap(), root.path());
        assert_eq!(fs::metadata(root.path()).unwrap().permissions().mode() & 0o7777, 0o700);
        let files = root.path().join("files");
        let cache = root.path().join("cache");
        private_dir(&files);
        private_dir(&files.join("dictionaries"));
        private_dir(&cache);
        write_copy(&cache.join("other-download.wikblb.xz"), BABUA);
        Self { root, files, cache }
    }

    fn payload(&self, id: &str) -> PathBuf {
        self.files.join("dictionaries").join(format!("{id}.wikblb"))
    }

    fn register(&self, rows: &[(&Member, &str)]) {
        let dir = self.root.path().join("databases");
        private_dir(&dir);
        let db = Connection::open(dir.join("library.db")).unwrap();
        db.execute_batch(SCHEMA).unwrap();
        for &(member, edition) in rows {
            let id = member.id(edition);
            write_copy(&self.payload(&id), member.stored);
            db.execute("INSERT INTO dictionaries VALUES (?,?,?,?,?,?,?)", params![
                id, member.language, member.code, member.kind, member.count, member.stored.len() as i64, edition,
            ]).unwrap();
        }
        db.close().unwrap();
    }
}

// A content AND permission snapshot, including the closed DB, orphan/provider
// files and anything left behind in cache. Never traverse a symbolic link.
type Snapshot = BTreeMap<PathBuf, (u32, String)>;

fn files_under(root: &Path) -> Snapshot {
    fn walk(dir: &Path, root: &Path, files: &mut Snapshot) {
        for entry in fs::read_dir(dir).unwrap() {
            let path = entry.unwrap().path();
            let meta = fs::symlink_metadata(&path).unwrap();
            if meta.is_dir() {
                walk(&path, root, files);
            } else {
                assert!(meta.is_file(), "unexpected non-file: {}", path.display());
                files.insert(path.strip_prefix(root).unwrap().into(),
                    (meta.permissions().mode() & 0o7777, sha(&fs::read(&path).unwrap())));
            }
        }
    }
    let mut files = BTreeMap::new();
    walk(root, root, &mut files);
    files
}

// Expected digests are of the original *logical* WIKBLB08 members, not XZ
// storage or record bodies. Check every member, not just a plausible header.
fn check_projection(
    edition: PreparedEdition, app: &App, before: &Snapshot, heading: &str, members: &[(&str, &str)],
) {
    let root = edition.root().to_owned();
    assert_eq!(root.canonicalize().unwrap(), root);
    assert!(root != app.cache && root.starts_with(&app.cache));
    assert_eq!(edition.selection_kind(), "language");
    assert_eq!(edition.selection_heading(), heading);
    let stage = root.strip_prefix(app.root.path()).unwrap();
    let mut live = files_under(app.root.path());
    let mut take_digest = |name: &str| {
        live.remove(&stage.join(name)).unwrap_or_else(|| panic!("missing {name}")).1
    };
    let manifest = if heading.is_empty() { "heading\n".into() } else { format!("heading\n{heading}\n") };
    assert_eq!(take_digest("languages.tsv"), sha(manifest.as_bytes()));
    for &(path, expected) in members {
        assert_eq!(take_digest(path), expected, "{path}");
    }
    // The lease/budget tag belongs beside the projection, never in the reader
    // catalog. Other cache files and the source inventory remain untouched.
    assert_eq!(live.remove(&stage.parent().unwrap().join(".owner")).map(|v| v.0), Some(0o600));
    assert_eq!(&live, before, "unexpected staged member or changed source");
    drop(edition);
    assert!(!root.try_exists().unwrap(), "derived root survived drop");
    assert_eq!(&files_under(app.root.path()), before);
}

#[test]
fn scoped_alias_and_unscoped_import_are_isolated() {
    let app = App::new();
    let rows = [(&CHR, EDITION), (&ALIAS, EDITION), (&POL, ""), (&AF_ALIAS, "")];
    app.register(&rows);
    // Valid content-addressed filename and original bytes, but no registration.
    let orphan = sha(BABUA);
    write_copy(&app.payload(&orphan), BABUA);
    let before = files_under(app.root.path());
    let inventory = discover(&app.files).unwrap();
    assert_eq!(inventory.dictionaries.len(), rows.len());
    let ids: BTreeSet<_> = inventory.dictionaries.into_iter().map(|r| r.id).collect();
    assert_eq!(ids, rows.iter().map(|(m, scope)| m.id(scope)).collect::<BTreeSet<_>>());
    assert_eq!(prepare_installed(&app.files, &app.cache, &orphan).unwrap_err().kind(), io::ErrorKind::NotFound);
    assert_eq!(files_under(app.root.path()), before);

    let scoped = prepare_installed(&app.files, &app.cache, &CHR.id(EDITION)).unwrap();
    check_projection(scoped, &app, &before, CHR.language, &[
        ("languages/a63b467cfe34b2b81bf4eda43f46823b638c6a991826756b803c86bb22eea3cf.wikblb",
         "9320b72864f0ff3b0e64b95c53268592af2b31f37fdb7341e9d4d1c7a8855e4f"),
        ("aliases.wikblb", "e2e5cc8e081faeb0106bc98bf664c44e32e145d31a786b18f8e69d5fd1aa1165"),
    ]);
    // An empty edition is not a shared scope, even for two unscoped imports.
    let single = prepare_installed(&app.files, &app.cache, &POL.id("")).unwrap();
    check_projection(single, &app, &before, POL.language, &[
        ("languages/8370565179f520e7911be82a20f5e9817c307a83d330332c53b040f077991f94.wikblb",
         "f837afb12a46307490464f8604acd56b68f8c81b6bb35c9e67c18de7a517f2e7"),
    ]);
    let neutral = prepare_installed(&app.files, &app.cache, &AF_ALIAS.id("")).unwrap();
    check_projection(neutral, &app, &before, "", &[
        ("aliases.wikblb", "2ee8d9f53417471e11addf7218690cf614593a510f48dc300f9e042ff8f9294d"),
    ]);
}

#[test]
fn missing_registered_payloads_do_not_publish_a_partial_edition() {
    let app = App::new();
    app.register(&[(&CHR, EDITION), (&ALIAS, EDITION), (&POL, "")]);
    fs::remove_file(app.payload(&ALIAS.id(EDITION))).unwrap();
    fs::remove_file(app.payload(&POL.id(""))).unwrap();
    let before = files_under(app.root.path());
    let inventory = discover(&app.files).unwrap();
    for missing in [POL.id(""), ALIAS.id(EDITION)] {
        assert!(inventory.dictionaries.iter().any(|d| d.id == missing));
    }
    // Missing selection; then a valid selection with a missing scoped overlay.
    for id in [POL.id(""), CHR.id(EDITION)] {
        let error = prepare_installed(&app.files, &app.cache, &id).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::NotFound, "{id}: {error}");
        assert_eq!(files_under(app.root.path()), before);
    }
}

#[test]
fn fresh_descriptor_stages_original_xz_without_installing_it() {
    let app = App::new();
    let document = app.root.path().join("provider-document");
    write_copy(&document, BABUA);
    let before = files_under(app.root.path());
    let selected = prepare_selected(File::open(&document).unwrap(), "original.wikblb.xz", &app.cache).unwrap();
    check_projection(selected, &app, &before, "Buginese", &[
        ("languages/4d6a1cf309620cff1c35f8ead59c7d239da05306687a568fed6961449eb5822f.wikblb",
         "97eddc4383befd0a7a3de58302a4084d4d57b8193f73ff7e2f93d6f88644bb47"),
    ]);

    // A genuine shard under a conflicting release name: fail after inspecting
    // the payload, without inventing a corrupt stream or leaving staging files.
    let error = prepare_selected(File::open(&document).unwrap(),
        "chrwiktionary-20261001-aliases.wikblb.xz", &app.cache).unwrap_err();
    assert_eq!(error.kind(), io::ErrorKind::InvalidData);
    assert_eq!(files_under(app.root.path()), before);
}

#[cfg(all(feature = "reader-fixture", target_os = "linux"))]
#[test]
fn original_scoped_xz_registration_opens_and_follows_one_redirect() {
    use std::{env, os::unix::fs::MetadataExt};
    use wikidict_native_reader::{Kind, Reader};

    // native-reader02/replay.stdout identifies this retained ABI-10 ELF. The
    // shared verifier normally permits an unset environment; this test must not.
    let path = PathBuf::from(env::var_os("WIKIDICT_TEST_DICTFFI").expect("pinned host dictffi required"));
    assert_eq!(path.canonicalize().unwrap(), path, "expected a canonical absolute DSO path");
    let mut file = File::open(&path).unwrap();
    let meta = file.metadata().unwrap();
    assert!(meta.is_file());
    assert_eq!(meta.len(), 7_372_704);
    let mut digest = Sha256::new();
    assert_eq!(io::copy(&mut file, &mut digest).unwrap(), meta.len());
    assert_eq!(format!("{:x}", digest.finalize()),
        "77ebe94a8030d5c143fac382b364a3fcf3376ace2aa8eb56fcf5400a9ee3e337");
    let dev = meta.dev();
    assert_eq!(env::var("WIKIDICT_TEST_DICTFFI_DEVICE").unwrap(),
        format!("{:02x}:{:02x}", rustix::fs::major(dev), rustix::fs::minor(dev)));
    let identity = |m: &fs::Metadata| (m.dev(), m.ino(), m.len(), m.ctime(), m.ctime_nsec());
    host_binding::verify();
    assert_eq!(identity(&fs::metadata(&path).unwrap()), identity(&meta));

    // Complete published storage members, as pinned by cherokee-redirect.test.mjs.
    assert_eq!(sha(CHR.stored), "02bf63c6f22891dd26b69fc71cfec79c8d5bd9dad7c805123d421dd72ddc0171");
    assert_eq!(sha(ALIAS.stored), "bcb8c77ae938fe9c95c4a43f22d259662bdac9ee6263bf89e7b7e3fd35a133e3");
    let app = App::new();
    app.register(&[(&CHR, EDITION), (&ALIAS, EDITION)]);
    let before = files_under(app.root.path());
    let prepared = prepare_installed(&app.files, &app.cache, &CHR.id(EDITION)).unwrap();
    let root = prepared.root();
    assert_eq!(root.canonicalize().unwrap(), root);
    assert!(root.starts_with(&app.cache) && root != app.cache);
    let staged = files_under(root);
    assert_eq!(staged.len(), 3);
    assert_eq!(staged[Path::new("languages.tsv")].1, sha("heading\nᎩᎵᏏ\n".as_bytes()));
    assert_eq!(staged[Path::new("languages/a63b467cfe34b2b81bf4eda43f46823b638c6a991826756b803c86bb22eea3cf.wikblb")].1,
        "9320b72864f0ff3b0e64b95c53268592af2b31f37fdb7341e9d4d1c7a8855e4f");
    assert_eq!(staged[Path::new("aliases.wikblb")].1,
        "e2e5cc8e081faeb0106bc98bf664c44e32e145d31a786b18f8e69d5fd1aa1165");
    let mut reader = Reader::open(prepared.root()).unwrap();
    assert_eq!(reader.languages().unwrap(), [CHR.language]);
    reader.select(prepared.selection_heading(), Kind::Language).unwrap();
    let hit = reader.lookup("Abandon").unwrap().expect("original compiled redirect");
    assert_eq!(hit.title(), "abandon");
    assert_eq!(hit.entry()["language_code"], "en");
    assert_eq!(hit.entry()["redirect"]["source_title"], "Abandon");
    assert_eq!(hit.entry()["redirect"]["target_title"], "abandon");
    assert_eq!(hit.entry()["redirect"]["followed"], true);
    drop(reader);
    prepared.close().unwrap();
    assert_eq!(files_under(app.root.path()), before);
    assert_eq!(identity(&fs::metadata(&path).unwrap()), identity(&meta), "host dictffi changed");
}
