use serde::{Deserialize, Serialize};
use std::{collections::BTreeMap, ops::{Deref, DerefMut}, sync::Arc};

/// A candidate transaction or read-only UI generation shares untouched collections.
/// Only the collection actually edited is copied; the persisted representation is T.
#[derive(Clone, Debug, Default, Deserialize, Eq, PartialEq, Serialize)]
#[serde(transparent)]
pub struct Shared<T>(Arc<T>);

impl<T> From<T> for Shared<T> {
    fn from(value: T) -> Self { Self(Arc::new(value)) }
}
impl<T> Deref for Shared<T> {
    type Target = T;
    fn deref(&self) -> &T { &self.0 }
}
impl<T: Clone> DerefMut for Shared<T> {
    fn deref_mut(&mut self) -> &mut T { Arc::make_mut(&mut self.0) }
}

/// LearningStore's original opaque key is retained, including U+0000. In particular
/// a legacy study key does not acquire an owner just because a matching title exists.
#[derive(Clone, Debug, Deserialize, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SavedWord {
    pub key: String,
    pub title: String,
    pub language: Option<String>,
    #[serde(default = "language_kind")]
    pub kind: String,
    #[serde(default)]
    pub clue: String,
    #[serde(default)]
    pub saved_at: i64,
    #[serde(default)]
    pub last_viewed: i64,
    #[serde(default = "one")]
    pub views: i32,
    pub dictionary: Option<String>,
    pub record_key: Option<String>,
    pub context_dictionary: Option<String>,
    pub edition: Option<String>,
}

fn language_kind() -> String { "language".into() }
fn one() -> i32 { 1 }

/// A stored selection, not a proof that the edition/owner is currently installed.
/// Empty edition is the old *unscoped* namespace, never a wildcard.
#[derive(Clone, Copy, Debug, Hash, PartialEq, Eq)]
pub struct EntryLocator<'a> {
    pub edition: &'a str,
    pub dictionary: &'a str,
    pub context_dictionary: Option<&'a str>,
    pub record_key: &'a str,
}

fn locator<'a>(
    edition: Option<&'a str>, dictionary: Option<&'a str>,
    context: Option<&'a str>, record_key: Option<&'a str>,
) -> Option<EntryLocator<'a>> {
    Some(EntryLocator {
        edition: edition.unwrap_or_default(),
        dictionary: dictionary.filter(|s| !s.is_empty())?,
        context_dictionary: context,
        record_key: record_key.filter(|s| !s.is_empty())?,
    })
}

impl SavedWord {
    pub fn locator(&self) -> Option<EntryLocator<'_>> {
        locator(self.edition.as_deref(), self.dictionary.as_deref(),
                self.context_dictionary.as_deref(), self.record_key.as_deref())
    }
}

#[derive(Clone, Copy, Debug, Default, Deserialize, PartialEq, Eq, Serialize)]
#[serde(default, deny_unknown_fields)]
pub struct StudyStat {
    pub right: i32,
    pub wrong: i32,
    pub last: i64,
}

#[derive(Clone, Debug, Deserialize, PartialEq, Eq, Serialize)]
#[serde(default, rename_all = "camelCase", deny_unknown_fields)]
pub struct Settings {
    pub dark_mode: String,
    pub history_enabled: bool,
    pub history_limit: u32,
    pub quiz_length: u32,
    pub random_pool: String,
    pub collapse_pronunciation: bool,
    pub collapse_etymology: bool,
    pub collapse_other_sections: bool,
    pub collapse_details: bool,
    pub allow_images: bool,
    pub allow_audio: bool,
    pub media_cache_mb: u32,
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            dark_mode: "system".into(), history_enabled: true, history_limit: 100,
            quiz_length: 10, random_pool: "all".into(), collapse_pronunciation: true,
            collapse_etymology: true, collapse_other_sections: true, collapse_details: true,
            allow_images: false, allow_audio: false, media_cache_mb: 100,
        }
    }
}

impl Settings {
    pub(crate) fn valid(&self) -> bool {
        matches!(self.dark_mode.as_str(), "system" | "dark" | "light")
            && (1..=100_000).contains(&self.history_limit)
            && (3..=50).contains(&self.quiz_length)
            && matches!(self.random_pool.as_str(), "all" | "history" | "bookmarks")
            && self.media_cache_mb <= 4096
    }
}

#[derive(Clone, Debug, Default, Deserialize, PartialEq, Eq, Serialize)]
#[serde(default, deny_unknown_fields)]
pub struct Learning {
    pub history: Shared<Vec<SavedWord>>,
    pub bookmarks: Shared<Vec<SavedWord>>,
    #[serde(deserialize_with = "study_stats")]
    pub study: Shared<BTreeMap<String, StudyStat>>,
    pub settings: Settings,
}

fn study_stats<'de, D: serde::Deserializer<'de>>(d: D) -> Result<Shared<BTreeMap<String, StudyStat>>, D::Error> {
    use serde::de::{Error, MapAccess, Visitor};
    struct Stats;
    impl<'de> Visitor<'de> for Stats {
        type Value = BTreeMap<String, StudyStat>;
        fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
            f.write_str("study statistics keyed by unique original keys")
        }
        fn visit_map<M: MapAccess<'de>>(self, mut m: M) -> Result<Self::Value, M::Error> {
            let mut stats = BTreeMap::new();
            while let Some((k, v)) = m.next_entry()? {
                if stats.insert(k, v).is_some() { return Err(M::Error::custom("duplicate study key")); }
            }
            Ok(stats)
        }
    }
    d.deserialize_map(Stats).map(Shared::from)
}

#[derive(Clone, Debug, Default, Deserialize, PartialEq, Eq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct LastSelection {
    pub title: Option<String>,
    pub language: Option<String>,
    pub dictionary: Option<String>,
    pub record_key: Option<String>,
    pub context_dictionary: Option<String>,
    pub edition: Option<String>,
}

impl LastSelection {
    pub(crate) fn valid(&self) -> bool {
        if self.dictionary.is_none() && self.record_key.is_none() {
            self.context_dictionary.is_none() && self.title.as_ref().is_some_and(|s| !s.is_empty())
        } else {
            self.locator().is_some()
        }
    }

    pub fn locator(&self) -> Option<EntryLocator<'_>> {
        locator(self.edition.as_deref(), self.dictionary.as_deref(),
                self.context_dictionary.as_deref(), self.record_key.as_deref())
    }
}

#[derive(Clone, Debug, Default, Deserialize, PartialEq, Eq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Library {
    /// None: 'sources' was absent (legacy debug/release defaults differ); Some([]): cleared.
    pub sources: Option<Vec<String>>,
    pub last: Option<LastSelection>,
    /// A legacy DownloadManager record is retained in library.xml, NOT resumed by this crate.
    pub retained_download: bool,
}

#[derive(Clone, Debug, Default, Deserialize, PartialEq, Eq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct State {
    pub learning: Learning,
    pub library: Library,
}
