//! Read Android's SharedPreferences without recovering, rewriting or clearing them.
use super::{bad, LastSelection, Learning, LegacyStamp, Library, State};
use roxmltree::{Document, Node, ParsingOptions};
use serde::de::{Deserialize, DeserializeSeed, Deserializer, MapAccess, SeqAccess, Visitor};
use sha2::{Digest, Sha256};
use std::{
    borrow::Cow,
    fmt, fs,
    io::{self, Read},
    path::{Path, PathBuf},
};

const LEARNING: &str = "dict.learning.v1.xml";
const LIBRARY: &str = "library.xml";
const LIMIT: usize = 64 << 20;

fn metadata(path: &Path) -> io::Result<Option<fs::Metadata>> {
    match fs::symlink_metadata(path) {
        Ok(m) => Ok(Some(m)),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e),
    }
}

fn check_dir(dir: &Path) -> io::Result<()> {
    if metadata(dir)?.is_some_and(|m| !m.is_dir()) {
        return Err(bad("shared_prefs is not a real directory"));
    }
    Ok(())
}

fn changed() -> io::Error {
    io::Error::other("SharedPreferences changed while reading")
}

fn same_file(a: &fs::Metadata, b: &fs::Metadata) -> bool {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        if (a.dev(), a.ino(), a.ctime(), a.ctime_nsec()) != (b.dev(), b.ino(), b.ctime(), b.ctime_nsec()) {
            return false;
        }
    }
    a.is_file() && b.is_file() && a.len() == b.len() && a.modified().ok() == b.modified().ok()
}

fn scan(dir: &Path, name: &str, mut capture: Option<&mut Vec<u8>>) -> io::Result<Option<[u8; 32]>> {
    // Strip trailing "/" and "/." so symlink_metadata inspects the directory link itself.
    let directory: PathBuf = dir.components().collect();
    let dir = directory.as_path();
    check_dir(dir)?;
    // Android restores .bak ahead of its primary. Observe that choice; never do the restore.
    let backup = dir.join(format!("{name}.bak"));
    let primary = dir.join(name);
    let (path, selected) = if let Some(m) = metadata(&backup)? {
        (&backup, m)
    } else if let Some(m) = metadata(&primary)? {
        (&primary, m)
    } else {
        // The writer may have renamed primary to backup between our two observations.
        if metadata(&backup)?.is_some() {
            return Err(changed());
        }
        check_dir(dir)?;
        return Ok(None);
    };

    if !selected.is_file() || selected.len() > LIMIT as u64 {
        return Err(bad("invalid or oversized SharedPreferences file"));
    }
    let mut file = fs::File::open(path)?;
    if !same_file(&selected, &file.metadata()?) {
        return Err(changed());
    }
    let len = selected.len() as usize;
    if let Some(bytes) = &mut capture {
        bytes.try_reserve_exact(len).map_err(bad)?;
    }
    let mut hash = Sha256::new();
    let mut buf = [0; 32 * 1024];
    let mut size = 0;
    loop {
        let n = match file.read(&mut buf) {
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            other => other?,
        };
        if n == 0 {
            break;
        }
        size += n;
        if size > len {
            return Err(changed());
        }
        hash.update(&buf[..n]);
        if let Some(bytes) = &mut capture {
            bytes.extend_from_slice(&buf[..n]);
        }
    }
    if size != len || !metadata(path)?.is_some_and(|m| same_file(&selected, &m))
        || (path == &primary && metadata(&backup)?.is_some())
    {
        return Err(changed());
    }
    check_dir(dir)?;
    Ok(Some(hash.finalize().into()))
}

pub(crate) fn stamp(dir: &Path) -> io::Result<LegacyStamp> {
    Ok(LegacyStamp {
        learning: scan(dir, LEARNING, None)?,
        library: scan(dir, LIBRARY, None)?,
    })
}

fn tag(node: Node<'_, '_>, name: &str, attrs: usize) -> io::Result<()> {
    let tag = node.tag_name();
    if !node.is_element() || tag.namespace().is_some() || tag.name() != name
        || node.attributes().len() != attrs || node.attributes().any(|a| a.namespace().is_some())
    {
        return Err(bad(format_args!("invalid SharedPreferences <{name}>")));
    }
    Ok(())
}

fn elements(node: Node<'_, '_>, mut visit: impl FnMut(Node<'_, '_>) -> io::Result<()>) -> io::Result<()> {
    for child in node.children() {
        if child.is_element() {
            visit(child)?;
        } else if child.is_text() && !child.text().unwrap_or("").bytes().all(|c| matches!(c, b' ' | b'\t' | b'\n' | b'\r')) {
            return Err(bad("unexpected text in SharedPreferences container"));
        }
    }
    Ok(())
}

fn prefs(bytes: &[u8], scope: &[&str], mut visit: impl FnMut(&str, Node<'_, '_>) -> io::Result<()>) -> io::Result<()> {
    let doc = Document::parse_with_options(std::str::from_utf8(bytes).map_err(bad)?, ParsingOptions {
        allow_dtd: false, nodes_limit: 1_000_000, ..Default::default()
    }).map_err(bad)?;
    let root = doc.root_element();
    tag(root, "map", 0)?;
    let mut seen = 0u32;
    elements(root, |node| {
        let key = node.attribute("name").ok_or_else(|| bad("unnamed SharedPreferences entry"))?;
        let index = scope.iter().position(|&s| s == key)
            .ok_or_else(|| bad("unsupported entry in legacy SharedPreferences map"))?;
        let bit = 1 << index;
        if seen & bit != 0 {
            return Err(bad(format_args!("duplicate SharedPreferences entry: {key}")));
        }
        seen |= bit;
        visit(key, node)
    })
}

fn string<'a>(node: Node<'a, '_>, named: bool) -> io::Result<Cow<'a, str>> {
    tag(node, "string", usize::from(named))?;
    let mut text = None::<Cow<'a, str>>;
    for child in node.children() {
        if child.is_element() {
            return Err(bad("nested element in SharedPreferences string"));
        }
        if let Some(s) = child.text().filter(|_| child.is_text()) {
            match &mut text {
                None => text = Some(Cow::Borrowed(s)),
                Some(value) => value.to_mut().push_str(s),
            }
        }
    }
    Ok(text.unwrap_or(Cow::Borrowed("")))
}

// JSON's Serde decoder accepts positional arrays for Rust structs. The legacy writer
// uses JSONObject instead. Route struct visits through deserialize_map, including
// values inside study maps and word lists. The model still owns field/duplicate checks.
struct Strict<T>(T);

impl<'de, S: DeserializeSeed<'de>> DeserializeSeed<'de> for Strict<S> {
    type Value = S::Value;
    fn deserialize<D: Deserializer<'de>>(self, d: D) -> Result<Self::Value, D::Error> {
        self.0.deserialize(Strict(d))
    }
}

impl<'de, M: MapAccess<'de>> MapAccess<'de> for Strict<M> {
    type Error = M::Error;
    fn next_key_seed<K: DeserializeSeed<'de>>(&mut self, key: K) -> Result<Option<K::Value>, M::Error> {
        self.0.next_key_seed(key)
    }
    fn next_value_seed<V: DeserializeSeed<'de>>(&mut self, value: V) -> Result<V::Value, M::Error> {
        self.0.next_value_seed(Strict(value))
    }
    fn size_hint(&self) -> Option<usize> { self.0.size_hint() }
}

impl<'de, A: SeqAccess<'de>> SeqAccess<'de> for Strict<A> {
    type Error = A::Error;
    fn next_element_seed<S: DeserializeSeed<'de>>(&mut self, seed: S) -> Result<Option<S::Value>, A::Error> {
        self.0.next_element_seed(Strict(seed))
    }
    fn size_hint(&self) -> Option<usize> { self.0.size_hint() }
}

struct ObjectOnly<V>(V);

impl<'de, V: Visitor<'de>> Visitor<'de> for ObjectOnly<V> {
    type Value = V::Value;
    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("a JSON object")
    }
    fn visit_map<M: MapAccess<'de>>(self, map: M) -> Result<V::Value, M::Error> {
        self.0.visit_map(Strict(map))
    }
}

impl<'de, V: Visitor<'de>> Visitor<'de> for Strict<V> {
    type Value = V::Value;
    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result { self.0.expecting(f) }
    fn visit_seq<A: SeqAccess<'de>>(self, seq: A) -> Result<V::Value, A::Error> {
        self.0.visit_seq(Strict(seq))
    }
    fn visit_some<D: Deserializer<'de>>(self, d: D) -> Result<V::Value, D::Error> {
        self.0.visit_some(Strict(d))
    }
    fn visit_none<E: serde::de::Error>(self) -> Result<V::Value, E> { self.0.visit_none() }
}

impl<'de, D: Deserializer<'de>> Deserializer<'de> for Strict<D> {
    type Error = D::Error;
    fn deserialize_struct<V: Visitor<'de>>(
        self, _: &'static str, _: &'static [&'static str], visitor: V,
    ) -> Result<V::Value, D::Error> {
        self.deserialize_map(visitor)
    }
    fn deserialize_map<V: Visitor<'de>>(self, visitor: V) -> Result<V::Value, D::Error> {
        self.0.deserialize_map(ObjectOnly(visitor))
    }
    fn deserialize_seq<V: Visitor<'de>>(self, visitor: V) -> Result<V::Value, D::Error> {
        self.0.deserialize_seq(Strict(visitor))
    }
    fn deserialize_option<V: Visitor<'de>>(self, visitor: V) -> Result<V::Value, D::Error> {
        self.0.deserialize_option(Strict(visitor))
    }
    fn deserialize_any<V: Visitor<'de>>(self, visitor: V) -> Result<V::Value, D::Error> {
        self.0.deserialize_any(visitor)
    }
    serde::forward_to_deserialize_any! {
        bool i8 i16 i32 i64 i128 u8 u16 u32 u64 u128 f32 f64 char str string bytes byte_buf
        unit unit_struct newtype_struct tuple tuple_struct enum identifier ignored_any
    }
}

fn learning(bytes: &[u8]) -> io::Result<Learning> {
    let mut learning = None;
    prefs(bytes, &["state"], |_, node| {
        let json = string(node, true)?;
        let mut decoder = serde_json::Deserializer::from_str(&json);
        learning = Some(Learning::deserialize(Strict(&mut decoder)).map_err(bad)?);
        decoder.end().map_err(bad)?;
        Ok(())
    })?;
    Ok(learning.unwrap_or_default())
}

fn library(bytes: &[u8]) -> io::Result<Library> {
    let mut lib = Library::default();
    let mut download_id = None;
    let mut download_metadata = false;
    const KEYS: &[&str] = &[
        "sources", "lastTitle", "lastLanguage", "lastDictionary", "lastRecordKey",
        "lastContextDictionary", "lastEdition", "downloadId", "downloadUrl",
        "downloadLabel", "downloadBytes", "downloadHash",
    ];
    prefs(bytes, KEYS, |key, node| {
        match key {
            "sources" => {
                tag(node, "set", 1)?;
                let mut sources = Vec::new();
                elements(node, |child| {
                    sources.push(string(child, false)?.into_owned());
                    Ok(())
                })?;
                lib.sources = Some(sources);
            }
            "downloadId" | "downloadBytes" => {
                tag(node, "long", 2)?;
                elements(node, |_| Err(bad("unexpected element in long preference")))?;
                let value = node.attribute("value").ok_or_else(|| bad("long preference without value"))?
                    .parse::<i64>().map_err(bad)?;
                if key == "downloadId" {
                    download_id = Some(value);
                } else {
                    download_metadata = true;
                }
            }
            "downloadUrl" | "downloadLabel" | "downloadHash" => {
                string(node, true)?;
                download_metadata = true;
            }
            _ => {
                let last = lib.last.get_or_insert_with(LastSelection::default);
                let slot = match key {
                    "lastTitle" => &mut last.title,
                    "lastLanguage" => &mut last.language,
                    "lastDictionary" => &mut last.dictionary,
                    "lastRecordKey" => &mut last.record_key,
                    "lastContextDictionary" => &mut last.context_dictionary,
                    "lastEdition" => &mut last.edition,
                    _ => return Err(bad("unexpected library preference")),
                };
                *slot = Some(string(node, true)?.into_owned());
            }
        }
        Ok(())
    })?;
    // The legacy UI uses id >= 0 for retained ownership. Detached metadata is
    // not a new download and is not safe to report as the empty state either.
    lib.retained_download = match download_id {
        Some(id) if id >= 0 => true,
        None | Some(-1) if !download_metadata => false,
        _ => return Err(bad("incomplete legacy download record; original preferences retained")),
    };
    Ok(lib)
}

fn decode<T: Default>(
    dir: &Path, name: &str, parse: fn(&[u8]) -> io::Result<T>,
) -> io::Result<(T, Option<[u8; 32]>)> {
    let mut bytes = Vec::new();
    let digest = scan(dir, name, Some(&mut bytes))?;
    let value = if digest.is_some() { parse(&bytes)? } else { T::default() };
    Ok((value, digest))
}

pub(crate) fn read(shared_prefs_dir: &Path) -> io::Result<(State, LegacyStamp)> {
    let (learning, learning_hash) = decode(shared_prefs_dir, LEARNING, learning)?;
    let (library, library_hash) = decode(shared_prefs_dir, LIBRARY, library)?;
    Ok((State { learning, library }, LegacyStamp { learning: learning_hash, library: library_hash }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_empty_supported_maps_mean_default_state() {
        let empty = b"<map/>";
        assert!(learning(empty).is_ok());
        assert!(library(empty).unwrap().sources.is_none());
        let unknown = br#"<map><string name="other">data</string></map>"#;
        assert!(learning(unknown).is_err());
        assert!(library(unknown).is_err());
        let qualified = br#"<x:map xmlns:x="urn:not-android"/>"#;
        assert!(learning(qualified).is_err());
        assert!(library(qualified).is_err());
        let foreign = br#"<map><x:string xmlns:x="urn:not-android" name="state">{}</x:string></map>"#;
        assert!(learning(foreign).is_err());
    }

    #[test]
    fn download_marker_requires_a_legacy_owner() {
        let id = br#"<map><long name="downloadId" value="4294967301"/></map>"#;
        assert!(library(id).unwrap().retained_download);
        let absent = br#"<map><long name="downloadId" value="-1"/></map>"#;
        assert!(!library(absent).unwrap().retained_download);
        let orphan = br#"<map><string name="downloadLabel">retained evidence</string></map>"#;
        assert!(library(orphan).is_err());
    }

    #[test]
    fn all_learning_objects_are_named_and_unique() {
        for json in [
            "[]", r#"{"history":{}}"#, r#"{"history":[["k","t"]]}"#,
            r#"{"bookmarks":[["k","t"]]}"#, r#"{"settings":[]}"#,
            r#"{"study":[]}"#, r#"{"study":{"k":[1,2,3]}}"#,
            r#"{"study":{"k":{},"\u006b":{}}}"#,
            r#"{"history":[{"key":"a","key":"b","title":"t"}]}"#,
            r#"{"history":[],"history":[]}"#, "{} {}",
        ] {
            let prefs = format!(r#"<map><string name="state">{json}</string></map>"#);
            assert!(learning(prefs.as_bytes()).is_err(), "{json}");
        }
        let json = r#"{"history":[{"key":"x\u0000y","title":"t"}],"study":{"x\u0000y":{"right":2}}}"#;
        let prefs = format!(r#"<map><string name="state">{json}</string></map>"#);
        let data = learning(prefs.as_bytes()).unwrap();
        assert_eq!(data.history[0].key, "x\0y");
        assert_eq!(data.study["x\0y"].right, 2);
    }

    #[cfg(unix)]
    #[test]
    fn preference_directory_must_be_real_or_absent() -> io::Result<()> {
        use std::{os::unix::fs::symlink, sync::atomic::{AtomicUsize, Ordering}};
        static NEXT: AtomicUsize = AtomicUsize::new(0);
        struct Scratch(PathBuf);
        impl Drop for Scratch {
            fn drop(&mut self) { let _ = fs::remove_dir_all(&self.0); }
        }

        let root = loop {
            let name = format!("wikidict-pref-dir-{}-{}", std::process::id(), NEXT.fetch_add(1, Ordering::Relaxed));
            let path = std::env::temp_dir().join(name);
            match fs::create_dir(&path) {
                Ok(()) => break Scratch(path),
                Err(e) if e.kind() == io::ErrorKind::AlreadyExists => continue,
                Err(e) => return Err(e),
            }
        };
        let dir = root.0.join("shared_prefs");
        assert_eq!(stamp(&dir)?.library, None);
        assert!(read(&dir)?.1.learning.is_none());
        let real = root.0.join("other");
        symlink(&real, &dir)?;
        assert!(read(&dir).is_err() && stamp(&dir).is_err());
        fs::create_dir(&real)?;
        assert!(read(&dir).is_err() && stamp(&dir.join(".")).is_err());
        fs::remove_file(&dir)?;
        fs::write(&dir, b"not a directory")?;
        assert!(read(&dir).is_err() && stamp(&dir).is_err());
        Ok(())
    }
}
