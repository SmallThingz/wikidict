//! Strict projection of a returned, unfollowed language-key DAL1 alias.
//! Input is the original decoded Worker record and the hit that caused its read,
//! never a request title substituted for the result. Does not resolve a target.
use crate::Link;
use serde_json::Value;
use std::fmt;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AliasError {
    Invalid(&'static str),
    Unsupported(&'static str),
}
impl fmt::Display for AliasError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Invalid(k) => write!(f, "Invalid decoded alias: {k}"),
            Self::Unsupported(k) => write!(f, "Unsupported alias: {k}"),
        }
    }
}
impl std::error::Error for AliasError {}

type Check<T> = Result<T, AliasError>;
use AliasError::{Invalid, Unsupported};

fn shape(v: &Value, keys: &[&str], name: &'static str) -> Check<()> {
    let obj = v.as_object().ok_or(Invalid(name))?;
    if keys.iter().any(|k| !obj.contains_key(*k)) { return Err(Invalid(name)); }
    // All required keys are present. Any other owner is outside this profile.
    if obj.len() != keys.len() { return Err(Unsupported(name)); }
    Ok(())
}
fn string<'a>(v: &'a Value, key: &'static str) -> Check<&'a str> {
    v.get(key).and_then(Value::as_str).filter(|s| !s.contains('\0')).ok_or(Invalid(key))
}
fn nullable<'a>(v: &'a Value, key: &'static str) -> Check<Option<&'a str>> {
    match v.get(key) {
        Some(Value::Null) => Ok(None),
        _ => string(v, key).map(Some),
    }
}
fn flag(v: &Value, key: &'static str) -> Check<bool> {
    v.get(key).and_then(Value::as_bool).ok_or(Invalid(key))
}
fn empty_list(v: &Value, k: &'static str) -> Check<()> {
    if v.get(k).and_then(Value::as_array).ok_or(Invalid(k))?.is_empty() { Ok(()) }
    else { Err(Unsupported(k)) }
}
fn simple_title(s: &str) -> bool {
    // No fragments, namespaces, underscores (legacy lookup rewrites them),
    // controls or ambiguous invisible marks in this deliberately small profile.
    s.len() <= 255 && s.as_bytes().first().is_some_and(u8::is_ascii_alphanumeric)
        && s.as_bytes().last().is_some_and(u8::is_ascii_alphanumeric)
        && s.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b' '))
}
fn edition(s: &str) -> bool {
    s.strip_suffix("wiktionary").is_some_and(|p| !p.is_empty() &&
        p.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b, b'_' | b'-')))
}

#[derive(Debug)]
pub struct UnfollowedAlias {
    title: Box<str>,
    // By construction the original link label, target and announcement target agree.
    target: Box<str>,
}

impl UnfollowedAlias {
    /// Ok(None) is *outside*, never a signal to retry a rejected candidate.
    /// This checks consistency with the caller's original hit. The Worker,
    /// not this projection, authenticates byte offsets and edition membership.
    pub fn from_returned(entry: &Value, hit: &Value) -> Check<Option<Self>> {
        if string(entry, "kind")? != "alias" { return Ok(None); }
        let red = entry.get("redirect").ok_or(Invalid("redirect"))?;
        if flag(red, "followed")? { return Ok(None); }

        shape(entry, &["kind","language","language_code","title","presentation_version","display_title",
            "sections","preamble_spans","organization","references","media","alias","redirect","source_edition",
            "source_title","navigation_context"], "entry fields")?;
        if string(entry,"presentation_version")? != "DPR2" || nullable(entry,"language")?.is_some()
            || !string(entry,"language_code")?.is_empty() { return Err(Unsupported("presentation")); }
        for k in ["display_title","sections","references","media"] { empty_list(entry,k)?; }
        let org = &entry["organization"];
        shape(org,&["lexemes","other_sections"],"organization")?;
        empty_list(org,"lexemes")?; empty_list(org,"other_sections")?;

        let alias = &entry["alias"];
        shape(alias,&["xml_target","target_title","fragment"],"alias fields")?;
        shape(red,&["source_title","target_title","fragment","followed"],"redirect fields")?;
        let title = string(entry,"title")?;
        let target = string(alias,"target_title")?;
        if string(entry,"source_title")? != title || string(red,"source_title")? != title
            || string(red,"target_title")? != target || string(red,"fragment")? != string(alias,"fragment")?
        { return Err(Invalid("conflicting alias identity")); }
        if !simple_title(title) || !simple_title(target) || target == title ||
            !string(alias,"fragment")?.is_empty() || string(alias,"xml_target")? != target {
            return Err(Unsupported("alias destination"));
        }

        let runs = entry["preamble_spans"].as_array().ok_or(Invalid("preamble_spans"))?;
        let [run] = runs.as_slice() else { return Err(Unsupported("preamble occurrence count")); };
        if string(run,"kind")? != "link" { return Err(Unsupported("preamble owner")); }
        shape(run,&["kind","role","text","target","trail","language","classes","direction",
            "explanation","foreground","background","bold","italic","code","small","superscript",
            "subscript","strike","underline"],"link fields")?;
        if string(run,"target")? != target { return Err(Invalid("conflicting authored link")); }
        if string(run,"text")? != target || string(run,"role")? != "normal"
            || nullable(run,"foreground")?.is_some() || nullable(run,"background")?.is_some() {
            return Err(Unsupported("link presentation"));
        }
        for key in ["trail","language","classes","direction","explanation"] {
            if !string(run,key)?.is_empty() { return Err(Unsupported(key)); }
        }
        for key in ["bold","italic","code","small","superscript","subscript","strike","underline"] {
            if flag(run,key)? { return Err(Unsupported(key)); }
        }

        // A missing selection is not independently attested by navigation_context.
        if hit.is_null() { return Err(Unsupported("missing original hit")); }
        let context = string(hit,"context")?;
        let dictionary = string(hit,"dictionary")?;
        let publication = nullable(entry,"source_edition")?.ok_or(Unsupported("unknown publication"))?;
        if !edition(publication) || nullable(hit,"source_edition")? != Some(publication)
            || string(hit,"kind")? != "language" || nullable(hit,"language")?.is_none_or(str::is_empty)
            || context.is_empty() || dictionary.is_empty() || dictionary == context
            || string(entry,"navigation_context")? != context || string(hit,"title")? != title
            || string(hit,"raw_key")?.strip_prefix("1\t") != Some(title) {
            return Err(Unsupported("original hit does not own this alias"));
        }
        Ok(Some(Self { title: title.into(), target: target.into() }))
    }

    pub fn title(&self) -> &str { &self.title }
    pub fn eyebrow(&self) -> &'static str { "alias" }
    pub fn announcement(&self) -> String { format!("Redirect to {}", self.target) }
    pub fn summary(&self) -> &'static str { "About this entry" }
    pub fn starts_expanded(&self) -> bool { true }
    pub fn target(&self) -> &str { &self.target }
    pub fn link_label(&self) -> &str { &self.target }
    /// Content only, not event authority. Host must resolve the actual retained
    /// inline anchor in the still-current, expanded, visible document.
    pub fn link(&self) -> Link<'_> { Link::Internal { target: &self.target, fragment: None } }
}
