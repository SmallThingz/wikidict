//! A reading view over the reconstructed ABI 10 entry returned by
//! `wikidict_native_reader::Presentation::entry()`. No blob reader, FFI handle,
//! source parser, or second serialization format lives here.
//!
//! Each native button is one stored link occurrence. Mixed inline runs are
//! stacked in source order: not rich text layout. Widgets do not expose
//! per-run typography or heading roles. Paragraphs can declare a single style
//! and direction on capable hosts; they are not accepted by AndroidViews/Qt/GTK.
//! The host owns text measurement, navigation policy, scrolling and localization.
#![forbid(unsafe_code)]

use native_ui::dsl::{ActionId, ParagraphBaseDirection};
use serde_json::Value;
use std::fmt;
use std::sync::atomic::{AtomicU32, Ordering};

pub mod alias;
pub mod direct_lexical;
mod media;
mod project;
pub mod disclosure;
mod heading_view;
pub use heading_view::HeadingBinding;
mod section_index;
mod section_witness;
pub use section_index::{SectionDestination, SectionResolution};
use section_index::SectionIndex;
mod typography;
mod view;
pub use view::{TextMode, ViewOptions};

/// Unsupported source semantics encountered in this projection, not backend certification.
/// A missing content owner also gets a visible, non-interactive omission row.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Limitation {
    UnknownField, Capability, Organization, Routing, References, Media, Table, Container, Figure, Flow,
    Feature, RichInline, BlockLayout, InlineStyle, Typography, InlineFlow,
    Destination, ExternalTarget, LinkLabel,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub enum RenderError {
    Invalid(&'static str),
    ItemLimit,
    ActionIdsExhausted,
}

impl fmt::Display for RenderError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Invalid(field) => write!(f, "invalid dictionary presentation: {field}"),
            Self::ItemLimit => f.write_str("dictionary presentation item limit exceeded"),
            Self::ActionIdsExhausted => f.write_str("renderer action ID space exhausted"),
        }
    }
}
impl std::error::Error for RenderError {}

/// A raw compiled destination. With fragment=None, internal targets keep the
/// legacy title#fragment representation. Some("") is an explicitly stored fragment.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Link<'a> {
    Internal { target: &'a str, fragment: Option<&'a str> },
    External { target: &'a str },
}

#[derive(Debug)]
struct Destination {
    target: Box<str>,
    fragment: Option<Box<str>>,
    external: bool,
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Basis { Context, NormalBody, CssPx }
#[derive(Debug, PartialEq)]
struct Style {
    language: Box<str>,
    family: Option<Box<str>>,
    direction: ParagraphBaseDirection,
    scale: f32,
    basis: Basis,
}
impl Default for Style {
    fn default() -> Self {
        Self { language: "und".into(), family: None, direction: ParagraphBaseDirection::Auto,
            scale: 1.0, basis: Basis::Context }
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum RowKind { Text, Link(u32), Omission, Blank }
#[derive(Debug)]
struct Row { text: String, kind: RowKind, style: usize, level: u8 }

const ACTION_START: u32 = 1 << 31;
static ALLOCATED_ACTIONS: AtomicU32 = AtomicU32::new(0);
const ITEM_LIMIT: usize = 1 << 20; // presentation_types.max_presentation_items

/// Owned display content. The original entry and the C response may be dropped.
/// Do not persist its action IDs; a newly projected article gets fresh ones.
#[derive(Debug)]
pub struct Article {
    rows: Vec<Row>,
    styles: Vec<Style>,
    actions: Vec<Destination>,
    first_id: u32,
    limitations: Vec<Limitation>,
    section_index: SectionIndex,
}

type SectionRows<'a> = dyn FnMut(usize, std::ops::Range<usize>, std::ops::Range<usize>) + 'a;

#[derive(Clone, Copy, PartialEq, Eq)]
enum Reading { Ordinary, DefinitionMarks, Android }

fn reserve_actions(count: u32) -> Result<u32, RenderError> {
    debug_assert!(count > 0);
    let offset = ALLOCATED_ACTIONS.fetch_update(Ordering::Relaxed, Ordering::Relaxed,
        |n| n.checked_add(count).filter(|&end| end <= ACTION_START))
        .map_err(|_| RenderError::ActionIdsExhausted)?;
    Ok(ACTION_START + offset)
}

impl Article {
    /// Takes one ORIGINAL entry (not a response envelope). This is a projection
    /// of already validated content; it does not authenticate a dictionary.
    pub fn from_entry(entry: &Value) -> Result<Self, RenderError> {
        Self::build(entry, None)
    }

    /// Use Android Reader's label spelling for simple numbered definitions in
    /// this flat Article. This does not reproduce its separate marker gutter.
    pub fn from_entry_with_android_definition_marks(entry: &Value) -> Result<Self, RenderError> {
        Self::build_reading(entry, None, Reading::DefinitionMarks)
    }

    /// Android flat reading projection: definition marks and omission of plain,
    /// unowned LF or space + LF paragraph slots. Not intrinsic paragraph layout.
    pub fn from_android_entry(entry: &Value) -> Result<Self, RenderError> {
        Self::build_reading(entry, None, Reading::Android)
    }

    fn build(entry: &Value, sections: Option<&mut SectionRows<'_>>) -> Result<Self, RenderError> {
        Self::build_reading(entry, sections, Reading::Ordinary)
    }

    fn build_reading(entry: &Value, sections: Option<&mut SectionRows<'_>>, reading: Reading) -> Result<Self, RenderError> {
        let mut a = Self { rows: vec![], styles: vec![Style::default()], actions: vec![],
            first_id: 0, limitations: vec![], section_index: SectionIndex::default() };
        a.project(entry, sections, reading)?;
        if a.limitations.iter().any(|l| matches!(l, Limitation::UnknownField | Limitation::Capability | Limitation::Routing)) {
            a.section_index.incomplete();
        }
        a.section_index.finish();
        // Never let a delayed native activation from an old article resolve
        // to another destination at the same ordinal in a replacement article.
        if !a.actions.is_empty() {
            let count = u32::try_from(a.actions.len()).map_err(|_| RenderError::ItemLimit)?;
            a.first_id = reserve_actions(count)?;
            for row in &mut a.rows {
                if let RowKind::Link(id) = &mut row.kind { *id += a.first_id; }
            }
        }
        Ok(a)
    }
    pub fn row_count(&self) -> usize { self.rows.len() }
    pub fn limitations(&self) -> &[Limitation] { &self.limitations }
    pub fn action(&self, id: ActionId) -> Option<Link<'_>> {
        let dest = self.actions.get(id.0.checked_sub(self.first_id)? as usize)?;
        Some(if dest.external { Link::External { target: &dest.target } }
             else { Link::Internal { target: &dest.target, fragment: dest.fragment.as_deref() } })
    }
    fn note(&mut self, why: Limitation) {
        if !self.limitations.contains(&why) { self.limitations.push(why); }
    }
}

// Absent optional members have the same meaning in native and Web projections.
fn opt_str<'a>(v: &'a Value, key: &'static str) -> Result<Option<&'a str>, RenderError> {
    match v.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(s)) if !s.contains('\0') => Ok(Some(s)),
        _ => Err(RenderError::Invalid(key)),
    }
}
fn string<'a>(v: &'a Value, key: &'static str) -> Result<&'a str, RenderError> {
    if v.get(key).is_none() { return Ok(""); }
    opt_str(v, key)?.ok_or(RenderError::Invalid(key))
}
