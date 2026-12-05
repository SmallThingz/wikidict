use serde_json::Value;
use std::collections::HashMap;

const MEDIA: &str = "wikidict-media";
const OWNER: &str = "wikidict-media-file-";
const MAX_STRING: usize = 32 << 20; // presentation_codec.max_string_bytes
// Both tokens and at least one separator must fit in the compiled classes string.
const MAX_FILE: usize = (MAX_STRING - MEDIA.len() - 1 - OWNER.len()) / 2;

/// Borrowed filenames; true only for a sole audio owner. Never index captions.
pub(super) struct AudioCatalog<'a>(HashMap<&'a str, bool>);

fn catalog_file(item: &Value) -> Option<&str> {
    item["file"].as_str().filter(|s| !s.is_empty() && s.len() <= MAX_FILE)
}

impl<'a> AudioCatalog<'a> {
    pub(super) fn new(media: &'a [Value]) -> Self {
        let mut owners = HashMap::new();
        // Never truncate a catalog: a later duplicate invalidates an earlier owner.
        if media.len() > super::ITEM_LIMIT { return Self(owners); }
        for item in media {
            if item["kind"].as_str() == Some("audio") && let Some(file) = catalog_file(item) {
                owners.entry(file).and_modify(|unique| *unique = false).or_insert(true);
            }
        }
        // Account for mixed-kind duplicates without storing non-audio filenames.
        if !owners.is_empty() {
            for item in media {
                if item["kind"].as_str() != Some("audio") && let Some(file) = catalog_file(item) {
                    owners.remove(file);
                }
            }
        }
        Self(owners)
    }

    /// The legacy transport predicate, not a general File: link or explicit audio control.
    pub(super) fn owns(&self, span: &Value) -> bool {
        if self.0.is_empty() || span["kind"].as_str() != Some("link") { return false; }
        let Some(file) = span["target"].as_str().and_then(|s| s.strip_prefix("File:")) else { return false };
        if file.is_empty() || file.len() > MAX_FILE || span["text"].as_str() != Some(file) { return false; }
        if ["explanation", "trail"].iter().any(|&k| !span[k].is_null() && span[k].as_str() != Some(""))
            || ["audio_control", "image", "target_fragment", "ruby", "inline_padding_group",
                "inline_action_group", "inline_box_group", "clipped_absolute", "link_paint"]
                .iter().any(|&k| !span[k].is_null()) { return false; }
        let Some(classes) = span["classes"].as_str().filter(|s| s.len() <= MAX_STRING) else { return false };
        // The five HTML separators only. A vertical tab remains in its token and fails.
        let mut tokens = classes.split_ascii_whitespace();
        let owner = match (tokens.next(), tokens.next(), tokens.next()) {
            (Some(MEDIA), Some(s), None) | (Some(s), Some(MEDIA), None) => s,
            _ => return false,
        };
        let Some(hex) = owner.strip_prefix(OWNER) else { return false };
        if hex.len() != 2 * file.len() || self.0.get(file) != Some(&true) { return false; }
        const DIGITS: &[u8; 16] = b"0123456789abcdef";
        hex.as_bytes().chunks_exact(2).zip(file.bytes()).all(|(pair, b)|
            pair[0] == DIGITS[(b >> 4) as usize] && pair[1] == DIGITS[(b & 15) as usize])
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn only_a_unique_audio_file_and_its_exact_plain_link_match() {
        let audio = json!({"file":"語.ogg", "kind":"audio"});
        let catalog = AudioCatalog::new(std::slice::from_ref(&audio));
        let span = json!({"kind":"link", "text":"語.ogg", "target":"File:語.ogg",
            "classes":"wikidict-media-file-e8aa9e2e6f6767\u{c}wikidict-media"});
        assert!(catalog.owns(&span));
        for (field, value) in [
            ("classes", json!("wikidict-media")),
            ("classes", json!("wikidict-media\u{b}wikidict-media-file-e8aa9e2e6f6767")),
            ("classes", json!("wikidict-media wikidict-media-file-e8aA9e2e6f6767")),
            ("classes", json!("wikidict-media wikidict-media-file-e8aa9f2e6f6767")),
            ("target_fragment", json!("")), ("trail", json!("s")),
            ("audio_control", json!({"presentation":"transport"})),
        ] {
            let mut ordinary = span.clone();
            ordinary[field] = value;
            assert!(!catalog.owns(&ordinary), "{field}");
        }
        for other in [audio.clone(), json!({"file":"語.ogg", "kind":"image"})] {
            assert!(!AudioCatalog::new(&[other.clone(), audio.clone()]).owns(&span));
            assert!(!AudioCatalog::new(&[audio.clone(), other]).owns(&span));
        }
    }
}
