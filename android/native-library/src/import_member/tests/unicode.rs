//! Android API 31+, both the real record validator and the system ICU provider.
//! Derived controls use the original synthetic DPR2 payload, like the Kotlin
//! SearchCaseFoldDeviceTest.dictionary helper. They are not released members.
use super::{failure, grant, index_selected, sandbox};
use std::io;

const BOM: &[u8] = include_bytes!("../../../../app/src/androidTest/assets/bom-identities.wikblb");

fn derived(keys: &[&str]) -> Vec<u8> {
    assert_eq!(&BOM[..23], "WIKBLB08\x01en\0\u{feff}English\0".as_bytes());
    assert_eq!(&BOM[23..36], "\u{feff}word\0kDPR2".as_bytes());
    let mut raw = BOM[..23].to_vec();
    for key in keys {
        raw.extend_from_slice(key.as_bytes());
        raw.push(0);
        raw.extend_from_slice(&BOM[31..]); // unchanged length octet and full payload
    }
    raw
}

#[test]
fn system_default_fold_on_complete_records_preserves_raw_identities() {
    let dir = sandbox();
    let mut oracle = [
        // Legacy SearchCaseFoldDeviceTest expectations, incl final sigma,
        // expansion, a surrogate pair, and a BOM that is part of the key.
        ("ΣΊΣΥΦΟΣ", "σίσυφοσ"), ("σίσυφος", "σίσυφοσ"),
        ("Straße", "strasse"), ("STRASSE", "strasse"),
        ("\u{10400}bc", "\u{10428}bc"), ("\u{feff}ΣΊΣΥΦΟΣ", "\u{feff}σίσυφοσ"),
        ("\u{fb03}xture", "ffixture"), ("Prefix\u{10ffff}", "prefix\u{10ffff}"),
        // Additional default-I (not Turkic) and non-normalization controls.
        ("I", "i"), ("İ", "i\u{307}"), ("ı", "ı"), ("Å", "å"), ("A\u{30a}", "a\u{30a}"),
    ];
    oracle.sort_unstable_by_key(|&(key, _)| key);
    let raw = derived(&oracle.map(|(key, _)| key));
    let item = index_selected(grant(&dir, &raw), "local-copy.wikblb").unwrap();
    assert_eq!(item.storage_bytes(), raw.as_slice());
    assert_eq!(item.words().len(), oracle.len());
    for ((w, again), (key, expected)) in item.words().zip(item.words()).zip(oracle) {
        assert_eq!((w.title, w.record_key, w.normalized.as_ref()), (key, key, expected));
        assert_eq!(w.normalized.as_ptr(), again.normalized.as_ptr());
        let start = w.payload as usize;
        assert_eq!(&raw[start..start + w.length as usize], &BOM[32..]);
    }
}

#[test]
fn lookup_limit_applies_to_original_utf8_not_expanded_search_key() {
    let dir = sandbox();
    let key = "İ".repeat(2048);
    let raw = derived(&[&key]);
    let item = index_selected(grant(&dir, &raw), "local-copy.wikblb").unwrap();
    let w = item.words().next().unwrap();
    assert_eq!((w.title.len(), w.normalized.len()), (4096, 6144));
    assert_eq!(w.normalized.as_ref(), "i\u{307}".repeat(2048));
    let over = derived(&[&(key + "x")]);
    assert_eq!(failure(index_selected(grant(&dir, &over), "local-copy.wikblb")).kind(), io::ErrorKind::Unsupported);
}

#[test]
fn late_invalid_unicode_record_returns_no_index() {
    let dir = sandbox();
    let mut raw = derived(&["I", "Straße"]);
    let start = raw.len() - 107;
    assert_eq!(&raw[start..start+8], b"DPR2\0\0\0\0");
    raw[start+4..start+8].fill(0xff);
    let e = failure(index_selected(grant(&dir, &raw), "local-copy.wikblb"));
    assert_eq!(e.kind(), io::ErrorKind::InvalidData);
    assert!(e.to_string().contains("dict_validate_record") && e.to_string().contains("InvalidPresentation"), "{e}");
}

#[test]
fn single_ligature_fills_the_entire_icu_output_buffer() {
    // One UTF-16 input unit, three output units: no room for a terminator.
    // Use the production index on a re-keyed complete DPR2 record, not a
    // mock ICU status or a claim that this title occurs in the Arabic excerpt.
    let dir = sandbox();
    let key = "\u{fb03}";
    let raw = derived(&[key]);
    let item = index_selected(grant(&dir, &raw), "local-copy.wikblb").unwrap();
    assert_eq!(item.storage_bytes(), raw.as_slice());
    let mut rows = item.words();
    let w = rows.next().unwrap();
    assert_eq!((w.title, w.record_key, w.normalized.as_ref()), (key, key, "ffi"));
    assert_eq!((w.payload, w.length), (28, 107));
    assert_eq!(&raw[28..], &BOM[32..]);
    assert!(rows.next().is_none());
}
