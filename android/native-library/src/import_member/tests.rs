use std::{fs::File, io::{self, Seek, SeekFrom, Write}};
use tempfile::{NamedTempFile, TempDir};
use super::{index_selected, IndexedMember};
use crate::test_dir as sandbox;

const BASE: &str = "ba118bf7fc9c1aedc1edb28a0aa86e0b43b681f222af6616e13c43be87815b06.wikblb";
const EN: &[u8] = include_bytes!("../../../../desktop/tests/fixtures/abbreviation-interop/languages/ba118bf7fc9c1aedc1edb28a0aa86e0b43b681f222af6616e13c43be87815b06.wikblb");
const GR: &[u8] = include_bytes!("../../../app/src/test/resources/el-p855/3b81a88bf526758f0074132bdedb756657b23301a626b0dfdf6258a154913ee8.wikblb");
const GR_NAME: &str = "elwiktionary-20261001-3b81a88bf526758f0074132bdedb756657b23301a626b0dfdf6258a154913ee8.wikblb";

fn grant(dir: &TempDir, bytes: &[u8]) -> File {
    let mut file = NamedTempFile::new_in(dir.path()).unwrap();
    file.write_all(bytes).unwrap();
    let fd = File::open(file.path()).unwrap();
    file.close().unwrap(); // No provider pathname to reopen.
    fd
}
fn failure(r: io::Result<IndexedMember>) -> io::Error { r.err().expect("must not return a candidate") }

#[test]
fn real_greek_release_preserves_heading_identity_not_code_and_proposes_exact_word_row() {
    let dir = sandbox();
    let m = index_selected(grant(&dir, GR), GR_NAME).unwrap();
    let d = m.proposed_dictionary();
    assert_eq!(d.id, "def554892d541c98b58f51e6c64de548a0da00ff49b70649d7849311e708f266-elwiktionary-20261001");
    assert_eq!((d.language.as_str(), d.code.as_str(), d.edition.as_str()), ("Αγγλικά", "en", "elwiktionary-20261001"));
    assert_eq!((d.kind.as_str(), d.count, d.bytes), ("language", 1, 3041));
    assert_eq!(m.storage_bytes(), GR);
    let word = m.words().next().unwrap();
    assert_eq!(word.dictionary, d.id.as_str());
    assert_eq!((word.title, word.normalized.as_ref(), word.payload, word.length, word.record_key, word.source_kind),
        ("Wiktionary", "wiktionary", 40, 3001, "Wiktionary", "language"));
    assert_eq!(dir.path().read_dir().unwrap().count(), 0);
}

#[test]
fn two_complete_writer_records_no_unscoped_association_or_duplicate_install_claim() {
    let dir = sandbox();
    let m = index_selected(grant(&dir, EN), BASE).unwrap();
    assert_eq!(m.storage_bytes(), EN);
    let d = m.proposed_dictionary();
    assert_eq!((d.language.as_str(), d.code.as_str(), d.edition.as_str(), d.count, d.bytes),
        ("English", "en", "", 2, 1052));
    assert_eq!(d.id, "aa63a97f00aa71aa1f171c24902dffdea264b98b17b2ba6c50f6ce48e9f43d30");
    let mut rows = m.words();
    for (title, folded, offset, len) in [
        ("Acupuncture abbreviation sample", "acupuncture abbreviation sample", 54, 715),
        ("Legacy format abbreviation control", "legacy format abbreviation control", 806, 246),
    ] {
        let w = rows.next().unwrap();
        assert_eq!((w.dictionary, w.title, w.normalized.as_ref(), w.payload, w.length, w.record_key, w.source_kind),
            (d.id.as_str(), title, folded, offset, len, title, "language"));
    }
    assert!(rows.next().is_none());
    let repeat = index_selected(grant(&dir, EN), "local-copy.wikblb").unwrap();
    assert_eq!(repeat.proposed_dictionary(), d); // Only the proposed identity repeats.
    let scoped = index_selected(grant(&dir, EN), &format!("abbrinteropwiktionary-20261001-{BASE}")).unwrap();
    assert_eq!(scoped.proposed_dictionary().id, format!("{}-abbrinteropwiktionary-20261001", d.id));

    // Another genuine member can propose the same (edition,kind,heading) slot
    // with a different storage ID. It is not a replay or permission to replace.
    let other = include_bytes!("../../../../desktop/tests/fixtures/fragment-cases/ba118bf7fc9c1aedc1edb28a0aa86e0b43b681f222af6616e13c43be87815b06.wikblb");
    let second = index_selected(grant(&dir, other), &format!("abbrinteropwiktionary-20261001-{BASE}")).unwrap();
    let (a, b) = (scoped.proposed_dictionary(), second.proposed_dictionary());
    assert_eq!((&a.edition, &a.kind, &a.language), (&b.edition, &b.kind, &b.language));
    assert_ne!(a.id, b.id);
}

#[test]
fn semantic_refusal_on_second_complete_record_is_not_a_length_or_identity_check() {
    let dir = sandbox();
    let mut late = EN.to_vec();
    assert_eq!(&late[806..814], b"DPR2\0\0\0\0");
    late[810..814].fill(0xff); // Impossible display-span count, same valid framing/size/generation.
    let e = failure(index_selected(grant(&dir, &late), BASE));
    assert_eq!(e.kind(), io::ErrorKind::InvalidData, "{e}");
    assert!(e.to_string().contains("dict_validate_record") && e.to_string().contains("InvalidPresentation"), "{e}");
    assert_eq!(dir.path().read_dir().unwrap().count(), 0);
}

#[test]
fn strict_order_varint_and_eof_are_independent_of_semantic_validation() {
    let dir = sandbox();
    let repeated = [&EN[..769], &EN[20..769]].concat(); // Repeat first complete record.
    let overlong = [&EN[..53], &[EN[53] | 0x80, 0], &EN[54..]].concat();
    for b in [&repeated[..], &overlong[..], &EN[..EN.len()-1], &[EN, b"extra"].concat()[..]] {
        assert_eq!(failure(index_selected(grant(&dir, b), BASE)).kind(), io::ErrorKind::InvalidData);
    }
    assert_eq!(failure(index_selected(grant(&dir, GR), &format!("elwiktionary-20261001-{BASE}"))).kind(),
        io::ErrorKind::InvalidData);
}

#[test]
fn real_arabic_dpr2_member_requires_a_compatible_fold_provider() {
    // Published two-record excerpt. Neither Arabic title changes under fold;
    // this checks exact admission/identity, not an expanding mapping.
    let dir = sandbox();
    let ar = include_bytes!("../../../app/src/androidTest/assets/arabic-visual.wikblb");
    let result = index_selected(grant(&dir, ar),
        "arwiktionary-20261001-d274159863057eb5c633116c3b54e4f8659167f0b73fabbee256e881fa1ac8c8.wikblb");
    #[cfg(all(target_os = "android", feature = "android-icu-fold"))]
    {
        let item = result.unwrap();
        assert_eq!(item.storage_bytes(), ar);
        assert_eq!(item.proposed_dictionary().id,
            "e88272c938178f2a74a9c5ab0f96608bb6cb56d3524f27ae98d25c16545a016e-arwiktionary-20261001");
        let mut rows = item.words();
        for (key, pos, size) in [("-هُم", 37, 2978), ("آ", 3020, 1422)] {
            let w = rows.next().unwrap();
            assert_eq!((w.title, w.record_key, w.normalized.as_ref(), w.payload, w.length),
                (key, key, key, pos, size));
            assert_eq!(w.title.as_ptr(), w.normalized.as_ptr());
        }
        assert!(rows.next().is_none());
    }
    #[cfg(not(all(target_os = "android", feature = "android-icu-fold")))]
    {
        let e = failure(result);
        assert_eq!(e.kind(), io::ErrorKind::Unsupported);
        assert!(e.to_string().contains("non-ASCII titles"), "{e}");
    }
}

#[test]
fn refuse_alias_compressed_and_uncovered_generation_without_fallback() {
    let dir = sandbox();
    let alias = include_bytes!("../../../app/src/androidTest/assets/compiled-aliases.wikblb");
    let xz = include_bytes!("../../../app/src/androidTest/assets/af-aliases.wikblb.xz");
    let dpry = include_bytes!("../../../app/src/test/resources/el-p855/52f8216fe10899751d449506a7789ca765511b2758e293ca699106844a6b786e.wikblb");
    for (bytes, name) in [(alias.as_slice(), "aliases.wikblb"), (xz.as_slice(), BASE),
        (dpry.as_slice(), "52f8216fe10899751d449506a7789ca765511b2758e293ca699106844a6b786e.wikblb")] {
        assert_eq!(failure(index_selected(grant(&dir, bytes), name)).kind(), io::ErrorKind::Unsupported);
    }
}

#[test]
fn reject_wrong_fd_and_missing_name_before_returning_any_index() {
    let dir = sandbox();
    let mut rw = tempfile::tempfile_in(dir.path()).unwrap();
    rw.write_all(EN).unwrap();
    rw.rewind().unwrap();
    assert_eq!(failure(index_selected(rw, BASE)).kind(), io::ErrorKind::InvalidInput);
    let mut offset = grant(&dir, EN);
    offset.seek(SeekFrom::Start(1)).unwrap();
    assert_eq!(failure(index_selected(offset, BASE)).kind(), io::ErrorKind::InvalidInput);
    assert_eq!(failure(index_selected(grant(&dir, EN), "")).kind(), io::ErrorKind::InvalidInput);
    assert_eq!(failure(index_selected(grant(&dir, EN), &format!("enwiktionary-20260231-{BASE}"))).kind(),
        io::ErrorKind::Unsupported);
    let huge = NamedTempFile::new_in(dir.path()).unwrap();
    huge.as_file().set_len((1 << 20) + 1).unwrap();
    assert_eq!(failure(index_selected(File::open(huge.path()).unwrap(), BASE)).kind(), io::ErrorKind::Unsupported);
}

#[test]
fn later_changes_to_provider_inode_cannot_change_returned_storage_or_index() {
    let dir = sandbox();
    let mut provider = NamedTempFile::new_in(dir.path()).unwrap();
    provider.write_all(EN).unwrap();
    let item = index_selected(File::open(provider.path()).unwrap(), "my-edition.wikblb").unwrap();
    provider.as_file_mut().set_len(0).unwrap();
    assert_eq!(provider.as_file().metadata().unwrap().len(), 0);
    assert_eq!(item.storage_bytes(), EN);
    assert_eq!(item.words().len(), 2);
}

#[test]
fn reader_lookup_title_byte_limit_is_inclusive() {
    // Re-key a real complete DPR2 record for a boundary control. No invented
    // presentation body; this derived input is not a new corpus specimen.
    let dir = sandbox();
    let suffix = &EN[769 + b"Legacy format abbreviation control".len()..];
    assert_eq!(&suffix[..7], b"\0\xf6\x01DPR2");
    for n in [4096, 4097] {
        let title = "K".repeat(n);
        let raw = [&EN[..20], title.as_bytes(), suffix].concat();
        let result = index_selected(grant(&dir, &raw), BASE);
        if n == 4096 {
            let item = result.unwrap();
            let word = item.words().next().unwrap();
            assert_eq!(item.storage_bytes(), raw.as_slice());
            assert_eq!((word.title, word.payload, word.length), (title.as_str(), 4119, 246));
        } else {
            let e = failure(result);
            assert_eq!(e.kind(), io::ErrorKind::Unsupported);
            assert!(e.to_string().contains("lookup"), "{e}");
        }
    }
}

#[test]
fn blank_jvm_separator_heading_refused_even_without_release_filename() {
    let dir = sandbox();
    let mut input = EN.to_vec();
    assert_eq!(&input[12..19], b"English");
    for heading in [[0x1c; 7], *b" \t\x1c\x1d\x1e\x1f "] {
        input[12..19].copy_from_slice(&heading);
        let e = failure(index_selected(grant(&dir, &input), "local-copy.wikblb"));
        assert_eq!(e.kind(), io::ErrorKind::InvalidData);
        assert!(e.to_string().contains("blank dictionary language heading"), "{e}");
    }
}

#[test]
fn unsupported_real_generation_after_one_valid_record_returns_no_partial_index() {
    let dir = sandbox();
    let other = include_bytes!("../../../app/src/test/resources/el-p855/52f8216fe10899751d449506a7789ca765511b2758e293ca699106844a6b786e.wikblb");
    let header = "WIKBLB08\u{1}de\0Γερμανικά\0".as_bytes();
    let record = other.strip_prefix(header).unwrap();
    assert!(record.starts_with(b"Wiktionary\0") && &other[44..48] == b"DPRY");
    // Derived negative, not a released group: retain the two original framed records.
    let mixed = [&EN[..769], record].concat();
    let e = failure(index_selected(grant(&dir, &mixed), BASE));
    assert_eq!(e.kind(), io::ErrorKind::Unsupported);
    assert!(e.to_string().contains("presentation generation"), "{e}");
    assert_eq!(dir.path().read_dir().unwrap().count(), 0);
}

#[cfg(all(target_os = "linux", feature = "reader-fixture"))]
mod host;

#[test]
fn borrowed_search_keys_are_stable_across_word_iterators() {
    let dir = sandbox();
    let item = index_selected(grant(&dir, EN), BASE).unwrap();
    let a = item.words().next().unwrap();
    let b = item.words().next().unwrap();
    assert_ne!(a.title, a.normalized.as_ref()); // changed ASCII, cached once
    assert!(matches!(a.normalized, std::borrow::Cow::Borrowed(_)));
    assert_eq!(a.normalized.as_ptr(), b.normalized.as_ptr());
    assert_eq!(a.title.as_ptr(), a.record_key.as_ptr());
}

#[test]
fn nonprinting_and_invalid_title_are_not_folded() {
    let dir = sandbox();
    // Re-key the authentic first DPR3 record only, without changing its body.
    let suffix = &EN[20 + b"Acupuncture abbreviation sample".len()..769];
    for (key, kind) in [(&b"bad\x7f"[..], io::ErrorKind::Unsupported),
        ("Σ\u{85}x".as_bytes(), io::ErrorKind::Unsupported), (&b"bad\xff"[..], io::ErrorKind::InvalidData)] {
        let data = [&EN[..20], key, suffix].concat();
        assert_eq!(failure(index_selected(grant(&dir, &data), BASE)).kind(), kind);
    }
}

#[test]
fn changed_key_budget_is_checked_before_ascii_append() {
    let mut pool = "x".repeat(super::MAX_BYTES - 1);
    let mut f = super::fold::Folder::default();
    f.append(&mut pool, "A", true).unwrap();
    assert_eq!(pool.len(), super::MAX_BYTES);
    assert_eq!(f.append(&mut pool, "B", true).unwrap_err().kind(), io::ErrorKind::Unsupported);
    f.append(&mut pool, "c", true).unwrap(); // unchanged raw needs no room
    assert_eq!(pool.len(), super::MAX_BYTES);
}

#[cfg(all(target_os = "android", feature = "android-icu-fold"))]
mod unicode;
