use super::{failure, grant, index_selected, sandbox, GR, GR_NAME};
use std::io;
use wikidict_native_reader::{Kind, Reader};

#[test]
fn validated_member_then_exact_selected_greek_lookup() {
    let dir = sandbox();
    // Same member/header/key/generation/length as the accepted Greek control.
    // Refusal must come from semantic validation, not a hash or filename check.
    let mut invalid = GR.to_vec();
    assert_eq!(&invalid[40..48], b"DPRH\0\0\0\0");
    invalid[44..48].fill(0xff); // impossible display-span count
    let e = failure(index_selected(grant(&dir, &invalid), GR_NAME));
    assert_eq!(e.kind(), io::ErrorKind::InvalidData, "{e}");
    assert!(e.to_string().contains("dict_validate_record") && e.to_string().contains("InvalidPresentation"), "{e}");

    let indexed = index_selected(grant(&dir, GR), GR_NAME).unwrap();
    let d = indexed.proposed_dictionary();
    assert_eq!(d.id, "def554892d541c98b58f51e6c64de548a0da00ff49b70649d7849311e708f266-elwiktionary-20261001");
    assert_eq!(indexed.storage_bytes(), GR);
    assert_eq!(indexed.words().len(), 1);
    let w = indexed.words().next().unwrap();
    assert_eq!((w.record_key, w.payload, w.length), ("Wiktionary", 40, 3001));
    // Only the already-indexed owned snapshot supplies this disposable projection.
    let prepared = crate::prepare_selected(grant(&dir, indexed.storage_bytes()), GR_NAME, dir.path()).unwrap();
    assert_eq!((prepared.selection_kind(), prepared.selection_heading()), ("language", "Αγγλικά"));
    let root = prepared.root().to_owned();
    assert!(root.starts_with(dir.path()) && root != dir.path());
    let mut reader = Reader::open(&root).unwrap();
    reader.select(prepared.selection_heading(), Kind::Language).unwrap();
    let hit = reader.lookup(w.record_key).unwrap().expect("exact indexed key must be readable");
    assert_eq!((hit.query(), hit.title()), (w.record_key, "Wiktionary"));
    assert_eq!(hit.entry()["language_code"], "en");
    drop(reader);
    prepared.close().unwrap();
    assert!(!root.try_exists().unwrap());
}
