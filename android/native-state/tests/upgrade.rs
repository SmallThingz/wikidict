use std::{
    env, fs, io,
    path::PathBuf,
    sync::atomic::{AtomicUsize, Ordering},
};

use serde_json::{Value, json};
use wikidict_native_state::StateStore;

// Format fixtures derived from LearningPersistence, LibraryStore and
// RendererDeviceTest.coldLearningPersistenceKeepsAllBookmarksAndExplicitHistoryLimit.
const LEARNING: &str = "dict.learning.v1.xml";
const BACKUP: &str = "dict.learning.v1.xml.bak";
const LEGACY: &str = include_str!("fixtures/learning.xml");
const LIBRARY: &str = include_str!("fixtures/library.xml");
const NATIVE: &str = "wikidict-state-v1.json";

struct Sandbox(PathBuf);

impl Sandbox {
    fn new() -> io::Result<Self> {
        static NEXT: AtomicUsize = AtomicUsize::new(0);
        loop {
            let id = NEXT.fetch_add(1, Ordering::Relaxed);
            let path = env::temp_dir().join(format!("wikidict-upgrade-{}-{id}", std::process::id()));
            match fs::create_dir(&path) {
                Ok(()) => {
                    let app = Self(path);
                    fs::create_dir(app.files())?;
                    fs::create_dir(app.prefs())?;
                    return Ok(app);
                }
                Err(e) if e.kind() == io::ErrorKind::AlreadyExists => continue,
                Err(e) => return Err(e),
            }
        }
    }

    fn files(&self) -> PathBuf { self.0.join("files") }
    fn prefs(&self) -> PathBuf { self.0.join("shared_prefs") }
    fn target(&self) -> PathBuf { self.files().join(NATIVE) }
    fn open(&self) -> io::Result<StateStore> { StateStore::open(&self.files(), &self.prefs()) }
}

impl Drop for Sandbox {
    fn drop(&mut self) { let _ = fs::remove_dir_all(&self.0); }
}

// Expand the Kotlin test's data, not the Rust store's serialization. All titles are
// identical; neither a title lookup nor an edition-only key can pass this oracle.
fn cold_input() -> (String, Vec<Value>) {
    let words: Vec<_> = (0..1025).map(|i| {
        let edition = if i % 2 == 0 { "enwiktionary-20261001" } else { "frwiktionary-20261001" };
        let dict = format!("aliases-{edition}");
        let owner = format!("english-{edition}");
        let record = format!("1\tword-{i}");
        json!({
            "key": format!("{dict}\0{owner}\0{record}"), "title": "слово", "language": "English",
            "kind": "language", "clue": format!("معنى {i}"), "savedAt": i + 10,
            "lastViewed": i + 20, "views": i + 1, "dictionary": dict, "recordKey": record,
            "contextDictionary": owner, "edition": edition
        })
    }).collect();
    let score_key = words.last().unwrap()["key"].as_str().unwrap();
    let state = json!({
        "history": &words[..3], "bookmarks": &words,
        "study": { (score_key): {"right": 2, "wrong": 1, "last": 42} },
        "settings": {
            "darkMode": "system", "historyEnabled": true, "historyLimit": 3, "quizLength": 10,
            "randomPool": "all", "collapsePronunciation": true, "collapseEtymology": true,
            "collapseOtherSections": true, "collapseDetails": true,
            "allowImages": false, "allowAudio": false, "mediaCacheMb": 100
        }
    });
    let text = state.to_string().replace('&', "&amp;").replace('<', "&lt;").replace('"', "&quot;");
    (format!("<map><string name=\"state\">{text}</string></map>"), words)
}

#[test]
fn backup_import_keeps_all_scoped_bookmarks_across_first_user_edit() -> io::Result<()> {
    let app = Sandbox::new()?;
    let (backup, words) = cold_input();
    let prefs = app.prefs();
    fs::write(prefs.join(LEARNING), LEGACY)?;
    fs::write(prefs.join(BACKUP), &backup)?;
    fs::write(prefs.join("library.xml"), b"<map/>")?;
    fs::write(prefs.join("library.xml.bak"), LIBRARY)?;
    let unchanged = || -> io::Result<()> {
        assert_eq!(fs::read(prefs.join(LEARNING))?, LEGACY.as_bytes());
        assert_eq!(fs::read(prefs.join(BACKUP))?, backup.as_bytes());
        assert_eq!(fs::read(prefs.join("library.xml"))?, b"<map/>");
        assert_eq!(fs::read(prefs.join("library.xml.bak"))?, LIBRARY.as_bytes());
        Ok(())
    };

    let opened = app.open()?;
    let before = opened.state().clone();
    assert!(!app.target().try_exists()?);
    // In this initially empty files directory only the writer lock is permitted.
    assert_eq!(fs::read_dir(app.files())?.collect::<io::Result<Vec<_>>>()?.len(), 1);
    unchanged()?;
    drop(opened);

    let learning = &before.learning;
    assert_eq!(learning.settings.history_limit, 3);
    assert_eq!(learning.settings.dark_mode, "system");
    // Compare every field and the order, including the 1,025th item's metadata.
    assert_eq!(learning.bookmarks.len(), words.len());
    for (i, (actual, wanted)) in learning.bookmarks.iter().zip(words).enumerate() {
        for (field, got) in [
            ("key", Some(actual.key.as_str())), ("title", Some(actual.title.as_str())),
            ("kind", Some(actual.kind.as_str())), ("clue", Some(actual.clue.as_str())),
            ("language", actual.language.as_deref()), ("edition", actual.edition.as_deref()),
            ("dictionary", actual.dictionary.as_deref()), ("recordKey", actual.record_key.as_deref()),
            ("contextDictionary", actual.context_dictionary.as_deref()),
        ] {
            assert_eq!(got, wanted[field].as_str(), "bookmark {i}: {field}");
        }
        assert_eq!((actual.saved_at, actual.last_viewed, actual.views),
                   (i as i64 + 10, i as i64 + 20, i as i32 + 1));
    }
    assert_eq!(learning.history.as_slice(), &learning.bookmarks[..3]);
    let key = concat!("aliases-enwiktionary-20261001\0english-enwiktionary-20261001\0", "1\tword-1024");
    assert_eq!(learning.study.len(), 1);
    let stat = &learning.study[key];
    assert_eq!((stat.right, stat.wrong, stat.last), (2, 1, 42));
    assert_eq!(before.library.sources, Some(vec!["https://example.invalid/catalogue?a=1&b=2".into()]));
    let last = before.library.last.as_ref().unwrap();
    let word = learning.bookmarks.last().unwrap();
    assert_eq!(last.title.as_deref(), Some(word.title.as_str()));
    assert_eq!(last.language, word.language);
    assert_eq!(last.dictionary, word.dictionary);
    assert_eq!(last.record_key.as_deref(), Some("1\tword-1024"));
    assert_eq!(last.context_dictionary, word.context_dictionary);
    assert_eq!(last.edition, word.edition);
    assert_eq!(last.locator().unwrap(), word.locator().unwrap());
    assert!(before.library.retained_download);

    let mut store = app.open()?;
    assert_eq!(store.state(), &before);
    assert!(!app.target().try_exists()?); // Acquiring the writer lock isn't a migration.
    // User lowers "Remember words". Only this explicit edit publishes a generation.
    store.update(|s| {
        s.learning.settings.history_limit = 2;
        s.learning.history.truncate(2);
        Ok(())
    })?;
    let mut expected = before;
    expected.learning.settings.history_limit = 2;
    expected.learning.history.truncate(2);
    assert_eq!(store.state(), &expected);
    let committed = fs::read(app.target())?;
    let _: Value = serde_json::from_slice(&committed)?;
    drop(store);

    let mut reopened = app.open()?;
    assert_eq!(reopened.state(), &expected);
    assert_eq!(fs::read(app.target())?, committed);
    assert!(reopened.update(|s| {
        s.learning.bookmarks.clear();
        Err(io::Error::other("cancel edit"))
    }).is_err());
    assert_eq!(reopened.state(), &expected);
    assert_eq!(fs::read(app.target())?, committed);
    unchanged()
}

#[test]
fn older_rows_keep_their_original_key_and_missing_owner() -> io::Result<()> {
    let app = Sandbox::new()?;
    fs::write(app.prefs().join(LEARNING), LEGACY)?;
    let library = r#"<map><set name="sources"/><string name="lastTitle">слово</string><string name="lastLanguage">English</string></map>"#;
    fs::write(app.prefs().join("library.xml"), library)?;
    let mut store = StateStore::open_android(&app.files())?;
    let state = store.state();
    assert!(state.learning.history.is_empty());
    assert!(!state.learning.settings.history_enabled);
    assert_eq!(state.learning.settings.history_limit, 3);
    assert_eq!(state.learning.settings.random_pool, "bookmarks");
    assert_eq!(state.learning.bookmarks.len(), 2);
    let word = &state.learning.bookmarks[0];
    assert_eq!(word.key, "language\0English\0слово");
    assert_eq!(word.clue, r"<old> & literal \u0000");
    assert_eq!(word.saved_at, 9_007_199_254_740_993);
    assert!(word.dictionary.is_none() && word.record_key.is_none());
    assert!(word.context_dictionary.is_none() && word.edition.is_none());
    assert_eq!(word.locator(), None);
    // A transitional unscoped row can carry an origin AND the same old key.
    // Neither the row nor the study score acquires a new key on import.
    let other = &state.learning.bookmarks[1];
    assert_eq!(other.key, word.key);
    assert_eq!(other.dictionary.as_deref(), Some("raw"));
    assert_eq!(other.record_key.as_deref(), Some("слово"));
    let original = other.locator().unwrap();
    let mut variant = other.clone();
    variant.edition = Some("enwiktionary-20261001".into());
    assert_ne!(original, variant.locator().unwrap()); // Same dictionary, record and context.
    variant.edition = other.edition.clone();
    variant.context_dictionary = Some("other-owner".into());
    assert_ne!(original, variant.locator().unwrap()); // Same dictionary, record and edition.
    assert_eq!(state.learning.study.len(), 1);
    assert_eq!(state.learning.study[&word.key].last, 42);
    assert_eq!(state.library.sources, Some(Vec::new()));
    let last = state.library.last.as_ref().unwrap();
    assert_eq!(last.title.as_deref(), Some("слово"));
    assert!(last.dictionary.is_none() && last.record_key.is_none() && last.edition.is_none());
    assert_eq!(last.locator(), None);
    assert!(!app.target().try_exists()?);
    let mut expected = state.clone();
    expected.learning.settings.history_enabled = true;
    store.update(|s| { s.learning.settings.history_enabled = true; Ok(()) })?;
    drop(store);
    assert_eq!(app.open()?.state(), &expected); // Same-key rows survive native serialization too.

    // A second sandbox, not a way to access the first one's installed package data.
    let isolated = Sandbox::new()?;
    let clean = StateStore::open_android(&isolated.files())?;
    assert!(clean.state().learning.bookmarks.is_empty());
    assert!(clean.state().library.last.is_none() && clean.state().library.sources.is_none());
    assert!(!isolated.target().try_exists()?);
    Ok(())
}

#[test]
fn same_sandbox_excludes_a_second_writer_until_drop() -> io::Result<()> {
    let app = Sandbox::new()?;
    let first = app.open()?;
    let second = StateStore::open_android(&app.files());
    assert_eq!(second.err().map(|e| e.kind()), Some(io::ErrorKind::WouldBlock));
    drop(first);
    let _next = app.open()?;
    assert!(!app.target().try_exists()?);
    Ok(())
}

#[test]
fn changed_legacy_input_preserves_both_sides() -> io::Result<()> {
    let app = Sandbox::new()?;
    let source = app.prefs().join(BACKUP);
    fs::write(&source, LEGACY)?;
    let mut store = app.open()?;
    let changed = LEGACY.replace(r#""historyLimit":3"#, r#""historyLimit":9"#);
    assert_ne!(changed, LEGACY);
    fs::write(&source, &changed)?;
    assert!(store.update(|s| { s.learning.settings.quiz_length = 17; Ok(()) }).is_err());
    assert_eq!(store.state().learning.settings.quiz_length, 10);
    assert_eq!(fs::read(&source)?, changed.as_bytes());
    assert!(!app.target().try_exists()?);
    drop(store);
    let mut fresh = app.open()?;
    assert_eq!(fresh.state().learning.settings.history_limit, 9);
    assert_eq!(fresh.state().learning.settings.quiz_length, 10);
    fresh.update(|s| {
        s.learning.settings.quiz_length = 12;
        Ok(())
    })?;
    let prior_target = fs::read(app.target())?;
    let rewritten = format!("{changed}\n"); // New legacy bytes, even with identical values.
    fs::write(&source, &rewritten)?;
    assert!(fresh.update(|s| {
        s.learning.settings.dark_mode = "light".into();
        Ok(())
    }).is_err());
    assert_eq!(fresh.state().learning.settings.dark_mode, "system");
    drop(fresh);
    assert!(app.open().is_err());
    assert_eq!(fs::read(app.target())?, prior_target);
    assert_eq!(fs::read(source)?, rewritten.as_bytes());
    Ok(())
}

#[test]
fn malformed_backup_is_not_treated_as_absent() -> io::Result<()> {
    let app = Sandbox::new()?;
    fs::write(app.prefs().join(LEARNING), LEGACY)?;
    fs::write(app.prefs().join(BACKUP), b"<map>")?;
    assert!(app.open().is_err());
    assert!(!app.target().try_exists()?);
    assert_eq!(fs::read(app.prefs().join(BACKUP))?, b"<map>");
    assert_eq!(fs::read(app.prefs().join(LEARNING))?, LEGACY.as_bytes());
    Ok(())
}

#[test]
fn corrupt_native_file_is_not_replaced_by_valid_legacy_state() -> io::Result<()> {
    let app = Sandbox::new()?;
    fs::write(app.prefs().join(LEARNING), LEGACY)?;
    let truncated = br#"{"version":"#;
    fs::write(app.target(), truncated)?;
    assert!(app.open().is_err());
    assert_eq!(fs::read(app.target())?, truncated);
    assert_eq!(fs::read(app.prefs().join(LEARNING))?, LEGACY.as_bytes());
    Ok(())
}

#[test]
fn missing_collection_in_otherwise_valid_snapshot_is_not_an_empty_list() -> io::Result<()> {
    let app = Sandbox::new()?;
    fs::write(app.prefs().join(LEARNING), LEGACY)?;
    let mut store = app.open()?;
    store.update(|s| { s.learning.settings.quiz_length = 11; Ok(()) })?;
    // Reject the same half-identity on edit that we reject on import.
    assert!(store.update(|s| {
        s.library.last = Some(wikidict_native_state::LastSelection {
            dictionary: Some("raw".into()), ..Default::default()
        });
        Ok(())
    }).is_err());
    drop(store);

    // Keep the outer frame and digest; remove only the collection from its JSON body.
    let text = fs::read_to_string(app.target())?;
    let start = text.find("\"bookmarks\":[").unwrap();
    let end = start + text[start..].find("],\"study\":").unwrap() + 2;
    let damaged = format!("{}{}", &text[..start], &text[end..]);
    let _: Value = serde_json::from_str(&damaged)?;
    fs::write(app.target(), &damaged)?;
    assert!(app.open().is_err());
    assert_eq!(fs::read(app.target())?, damaged.as_bytes());
    assert_eq!(fs::read(app.prefs().join(LEARNING))?, LEGACY.as_bytes());
    Ok(())
}
