use std::{
    fs, io,
    path::{Path, PathBuf},
    process, thread,
};

#[cfg(target_os = "linux")]
#[path = "support/host_binding.rs"]
mod host_binding;

use serde_json::{json, Value};
use wikidict_native_reader::{Error, Kind, Presentation, Reader, SearchPage};

fn checkout() -> &'static Path {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .parent().unwrap()
        .parent().unwrap()
}

// Selection can create index sidecars. Copy only fixture inputs, never a cache.
struct Edition(PathBuf);

impl Edition {
    fn new() -> Self {
        let scratch = checkout().canonicalize().unwrap().join(".tmp");
        fs::create_dir_all(&scratch).unwrap();
        assert_eq!(scratch.canonicalize().unwrap(), scratch);
        for slot in 0..128 {
            let path = scratch.join(format!("native-reader-édition-{}-{slot}", process::id()));
            match fs::create_dir(&path) {
                Ok(()) => return Self(path),
                Err(e) if e.kind() == io::ErrorKind::AlreadyExists => continue,
                Err(e) => panic!("create {}: {e}", path.display()),
            }
        }
        panic!("could not reserve a private edition directory");
    }

    fn copy(&self, fixture: &str, member: &str) {
        let src = checkout().join("desktop/tests/fixtures").join(fixture).join(member);
        let dst = self.0.join(member);
        fs::create_dir_all(dst.parent().unwrap()).unwrap();
        fs::copy(src, dst).unwrap();
    }

    fn bew_pisany() -> Self {
        let edition = Self::new();
        edition.copy("bew-pisany", "languages.tsv");
        edition.copy(
            "bew-pisany",
            "languages/8370565179f520e7911be82a20f5e9817c307a83d330332c53b040f077991f94.wikblb",
        );
        edition
    }

    fn on_worker<T, F>(self, operation: F) -> T
    where
        T: Send + 'static,
        F: FnOnce(&Path) -> Result<T, Error> + Send + 'static,
    {
        thread::spawn(move || {
            #[cfg(target_os = "linux")]
            host_binding::verify();
            // The closure's local Reader drops before we remove its backing files.
            let result = operation(&self.0).expect("read private edition");
            drop(self);
            result
        })
        .join()
        .expect("reader worker panicked")
    }
}

impl Drop for Edition {
    fn drop(&mut self) {
        if let Err(e) = fs::remove_dir_all(&self.0) {
            if !thread::panicking() {
                panic!("remove {}: {e}", self.0.display());
            }
            eprintln!("remove {}: {e}", self.0.display());
        }
    }
}

#[test]
fn original_presentation_survives_failed_switch_and_worker_close() {
    let (hit, random): (Presentation, Presentation) = Edition::bew_pisany().on_worker(|root| {
        let mut reader = Reader::open(root)?;
        assert_eq!(reader.languages()?, ["Pol"]);
        reader.select("Pol", Kind::Language)?;
        let stats = reader.stats()?;
        assert_eq!(stats.kind, Kind::Language);
        assert_eq!(stats.language.as_deref(), Some("Pol"));
        assert_eq!(stats.records, 1);
        assert_page(&reader.search("", 1, 0)?, &["pisany"], 1, 0, false);
        assert_page(&reader.search("", 1, usize::MAX)?, &[], 1, usize::MAX, false);
        let hit = reader.lookup("pisany")?.expect("Pol headword");
        assert!(reader.lookup("pis")?.is_none());
        assert!(reader.lookup("Pisany")?.is_none());
        assert!(reader.lookup("").is_err());
        assert!(reader.select("pl", Kind::Language).is_err()); // code, not heading
        let random = reader.random()?.expect("previous selection still active");
        Ok((hit, random))
    });

    let expected: Value = serde_json::from_slice(include_bytes!(
        "../../../desktop/tests/fixtures/bew-pisany/lookup.expected.json"
    ))
    .unwrap();
    assert_eq!(hit.title(), "pisany");
    assert_eq!(hit.entry(), &expected["entries"][0]);
    assert_eq!(random.entry(), hit.entry());
    let table = hit.entry().pointer("/sections/1/blocks/5/table").unwrap();
    assert_eq!(table["caption"][0]["text"], "Pemblèngkokan ");
    assert_eq!(table["caption"][1]["italic"], true);
    assert_eq!(table["caption_disclosure"], json!({
        "initially_collapsed": true, "expand_label": "Tèmprakin", "collapse_label": "Gulung"
    }));
    let cell = &table["rows"][7]["cells"][5];
    assert_eq!(cell["colspan"], 2);
    assert_eq!(cell["rowspan"], 1);
    assert_eq!(cell["spans"][0]["text"], "pisanych");
}

#[test]
fn one_byte_limit_rejects_both_hit_and_allocated_miss() {
    Edition::bew_pisany().on_worker(|root| {
        let mut reader = Reader::open_with_limit(root, 1)?;
        reader.select("Pol", Kind::Language)?;
        // Same keys as the uncapped lookup test: DICT_NOT_FOUND owns JSON, too.
        for query in ["pisany", "Pisany"] {
            match reader.lookup(query) {
                Err(Error::ResponseTooLarge { bytes, limit: 1 }) if bytes > 1 => {}
                other => panic!("expected an oversized lookup reply for {query:?}, got {other:?}"),
            }
        }
        Ok(())
    });
}

fn assert_page(page: &SearchPage, titles: &[&str], total: usize, offset: usize, more: bool) {
    assert_eq!(page.titles.as_slice(), titles);
    assert_eq!((page.total_matches, page.offset, page.has_more), (total, offset, more));
}

#[test]
fn neutral_aliases_preserve_exact_prefix_pages_and_one_hop_provenance() {
    let edition = Edition::new();
    edition.copy("alias-cases", "aliases.wikblb");
    fs::write(edition.0.join("languages.tsv"), b"heading\n").unwrap();
    let (first, second, hit) = edition.on_worker(|root| {
        let mut reader = Reader::open(root)?;
        assert!(reader.languages()?.is_empty());
        reader.select("", Kind::Language)?;
        let first = reader.search("Loop", 1, 0)?;
        let second = reader.search("Loop", 1, 1)?;
        assert_page(&reader.search("Loop", 1, 19)?, &[], 2, 19, false);
        assert_page(&reader.search("loop", 1, 0)?, &[], 0, 0, false);
        assert!(reader.search("Loop", 0, 0).is_err());
        assert!(reader.search("Loop", 1001, 0).is_err());
        Ok((first, second, reader.lookup("Loop A")?.expect("alias exists")))
    });
    assert_page(&first, &["Loop A"], 2, 0, true);
    assert_page(&second, &["Loop B"], 2, 1, false);
    assert_eq!(hit.query(), "Loop A");
    assert_eq!(hit.selection_kind(), Kind::Language);
    assert_eq!(hit.selection_language(), None);
    assert_eq!(hit.title(), "Loop B");
    assert_eq!(hit.entry()["kind"], "alias");
    assert_eq!(hit.entry().get("language"), Some(&Value::Null));
    assert_eq!(hit.entry()["redirect"], json!({
        "source_title": "Loop A", "target_title": "Loop B", "fragment": "", "followed": true
    }));
    assert_eq!(hit.entry()["alias"]["target_title"], "cat");
}
