//! The acquisition scope in AliasDecoder.kt and the paths in blob_catalog.zig.
//! A hash of *stored bytes* identifies an install; a hash of the exact *heading*
//! names a language file in the reader. They are not interchangeable.
use sha2::{Digest, Sha256};
use std::{io, path::PathBuf};

fn digest(s: &str) -> bool {
    s.len() == 64 && s.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

fn scope(s: &str) -> bool {
    let Some((project, date)) = s.rsplit_once('-') else { return false };
    let Some(prefix) = project.strip_suffix("wiktionary") else { return false };
    if prefix.is_empty()
        || !prefix.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b, b'_' | b'-'))
        || date.len() != 8 || !date.bytes().all(|b| b.is_ascii_digit())
    {
        return false;
    }
    // BASIC_ISO_DATE, not simply eight digits.
    let year: u16 = date[..4].parse().unwrap();
    let month: u8 = date[4..6].parse().unwrap();
    let day: u8 = date[6..].parse().unwrap();
    let last = match month {
        2 if year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) => 29,
        2 => 28,
        4 | 6 | 9 | 11 => 30,
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        _ => 0,
    };
    (1..=last).contains(&day)
}

pub(crate) fn valid_id(id: &str, edition: &str) -> bool {
    match id.split_once('-') {
        None => edition.is_empty() && digest(id),
        Some((hash, suffix)) => digest(hash) && suffix == edition && scope(suffix),
    }
}

pub(crate) fn member(kind: &str, language: &str) -> io::Result<PathBuf> {
    if kind == "language" {
        if language.contains(['\0', '\n']) || language.trim().is_empty() {
            return Err(super::invalid("unrepresentable reader manifest heading"));
        }
        // dict_select bounds UTF-8 input to 4096 bytes.
        if language.len() > 4096 {
            return Err(io::Error::new(io::ErrorKind::Unsupported, "heading exceeds reader ABI limit"));
        }
        let name = format!("{:x}.wikblb", Sha256::digest(language.as_bytes()));
        return Ok(PathBuf::from("languages").join(name));
    }
    Ok(PathBuf::from(match kind {
        "thesaurus" => "thesaurus.wikblb",
        "citations" => "citations.wikblb",
        "reconstruction" => "reconstruction.wikblb",
        "rhymes" => "rhymes.wikblb",
        "sign_gloss" => "sign-gloss.wikblb",
        "supplemental" => "supplemental.wikblb",
        "alias" => "aliases.wikblb",
        _ => return Err(super::invalid("unknown registered dictionary kind")),
    }))
}

/// Recognize exactly the legacy release filename, including the hyphen in sign-gloss.
/// Unrecognized file names remain unscoped (in particular arbitrary SAF display names).
pub(crate) fn release_member(name: &str) -> Option<(&str, &str)> {
    let stem = name.strip_suffix(".xz").unwrap_or(name).strip_suffix(".wikblb")?;
    let suffix = if stem.ends_with("-sign-gloss") { "sign-gloss" } else { stem.rsplit_once('-')?.1 };
    if !digest(suffix) && !matches!(suffix, "aliases" | "supplemental" | "thesaurus" |
        "citations" | "reconstruction" | "rhymes" | "sign-gloss")
    {
        return None;
    }
    let edition = stem.strip_suffix(suffix)?.strip_suffix('-')?;
    scope(edition).then_some((edition, suffix))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scope_is_not_a_language_guess_or_a_path() {
        assert_eq!(release_member("zh-min-nanwiktionary-20000229-sign-gloss.wikblb.xz"),
            Some(("zh-min-nanwiktionary-20000229", "sign-gloss")));
        for name in ["aliases.wikblb", "../enwiktionary-20000229-aliases.wikblb",
            "enwiktionary-19000229-aliases.wikblb", "enwiktionary-20261301-aliases.wikblb"] {
            assert_eq!(release_member(name), None);
        }
        let hash = "a".repeat(64);
        assert!(valid_id(&hash, ""));
        assert!(!valid_id(&hash, "enwiktionary-20000229"));
        assert!(!valid_id(&format!("{hash}-../x"), "../x"));
    }
}
