//! Opt-in projection of a single ordinary language section with a paragraph
//! body. Emits the actual native-ui expandable section, not ARIA or DOM markup.
//! A plain retained Frame mount is NOT a disclosure-capable backend.
mod state;
pub use state::{DisclosureState, Generation, Proposal};
use super::{Article, Link, Limitation, RenderError, RowKind, ViewOptions, reserve_actions};
use native_ui::{IRect, ISize, dsl::{ActionId, ButtonLabelLayout, Content, ExpandableSettingsSection,
    ExpandableSettingsSlot, Node}, layout::{LayoutDirection, MeasureSpec, MeasureSpecs}};
use serde_json::Value;
use std::ops::Range;

#[derive(Debug, Eq, PartialEq)]
pub enum Error { Render(RenderError), Loss(Limitation), UnsupportedSection, WrongOwner, StaleProposal, InvalidLabel, Layout }

#[derive(Debug, Eq, PartialEq)]
pub enum SectionAction<'a> { Toggle, Link(Link<'a>) }

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum MeasurePart { Toggle, BodyRow(usize) }

pub struct DisclosureArticle {
    article: Article,
    body: Range<usize>,
    owner: ActionId,
    heading_row: usize,
}

// Reject an invisible paragraph rather than allocating an actionable summary or
// extra body slot for it. No trimming/reconstruction of admitted span contents.
fn ordinary_paragraph(block: &Value) -> bool {
    let ink = |s: &str| s.chars().any(|c| !c.is_whitespace() && c != '\u{feff}');
    block["kind"] == "paragraph" && block["spans"].as_array().is_some_and(|runs| {
        runs.iter().all(|r| matches!(r["kind"].as_str(),Some("text" | "link" | "external_link"))) &&
        runs.iter().any(|r| r["text"].as_str().is_some_and(ink) || r["trail"].as_str().is_some_and(ink))
    })
}

impl DisclosureArticle {
    /// Only a true, nonempty language-level section equal to the selected entry
    /// language becomes an Overview. No inference from edition, display text or IDs.
    pub fn from_entry(entry: &Value, collapse_other_sections: bool) -> Result<(Self, DisclosureState), Error> {
        let invalid = Error::UnsupportedSection;
        let Some(language) = entry["language"].as_str().filter(|s| !s.trim().is_empty()) else { return Err(invalid) };
        let Some([s]) = entry["sections"].as_array().map(Vec::as_slice) else { return Err(invalid) };
        if entry["kind"] != "language" || s["level"] != 2 || s["title"] != language
            || language.starts_with("Pronunciation") || language.starts_with("Etymology")
            || language.eq_ignore_ascii_case("prononciacion")
            || entry["display_title"].as_array().is_none_or(|a| !a.is_empty())
            || entry["preamble_spans"].as_array().is_none_or(|a| !a.is_empty())
            || entry["organization"]["lexemes"].as_array().is_none_or(|a| !a.is_empty())
            || entry["organization"]["other_sections"].as_array().map(Vec::as_slice)
                .is_none_or(|a| a.len() != 1 || a[0] != 0)
            || s["blocks"].as_array().is_none_or(|bs| bs.is_empty() || !bs.iter().all(ordinary_paragraph))
        { return Err(invalid); }
        let mut ranges = None;
        let article = Article::build(entry, Some(&mut |i, head, body| { if i == 0 { ranges = Some((head,body)); } }))
            .map_err(Error::Render)?;
        if let Some(&why) = article.limitations().first() { return Err(Error::Loss(why)); }
        let Some((head, body)) = ranges else { return Err(invalid) };
        if head.len() != 1 || article.rows[head.start].text != language || body.is_empty() || !article.rows[body.clone()].iter().all(|r|
            matches!(r.kind, RowKind::Text | RowKind::Link(_))) { return Err(invalid); }
        let owner = ActionId(reserve_actions(1).map_err(Error::Render)?);
        Ok((Self { article, body, owner, heading_row: head.start },
            DisclosureState::new(owner, !collapse_other_sections)))
    }
    /// Article chrome still owns the language eyebrow and the *one* real title.
    pub fn title(&self) -> &str { &self.article.rows[0].text }
    pub fn language(&self) -> &str { &self.article.rows[self.heading_row].text }

    /// Returns the real two-slot section in parent coordinates. The host supplies
    /// the localized summary and measured heights at the given physical width.
    /// Fails rather than clipping a partial actionable row. With Retire, the
    /// collapsed node has no reveal children whatsoever. Never measures hidden links.
    /// The read-only predicate must inspect the actual receiver and its still-pending
    /// proposal with short borrows. The callback may mount/update, not commit state.
    /// Reentry after a backend call can interrupt it; this does not undo DOM effects.
    /// The placed node is passed by value to allow composition as an actual page
    /// child; its borrowed children remain scoped to the callback.
    pub fn with_section<R>(&self, p: Proposal, available: IRect, overview: &str, direction: LayoutDirection,
        still_pending: impl Fn(Proposal) -> bool, mut measure: impl FnMut(MeasurePart, &Node<'_>, i32) -> Option<i32>,
        f: impl FnOnce(Node<'_>) -> R) -> Result<R, Error> {
        if p.generation.owner != self.owner { return Err(Error::WrongOwner); }
        if !still_pending(p) { return Err(Error::StaleProposal); }
        if overview.trim().is_empty() || overview.contains('\0') { return Err(Error::InvalidLabel); }
        const MAX: i32 = 0x00ff_ffff; // ExpandableSettingsSection child measured-size mask
        let width = available.right.checked_sub(available.left).filter(|n| (1..=MAX).contains(n)).ok_or(Error::Layout)?;
        let height = available.bottom.checked_sub(available.top).filter(|&n| n > 0).ok_or(Error::Layout)?;
        let toggle = Node { bounds: IRect::empty(), background: None, content: Content::Button {
            label: overview, action: self.owner, enabled: true, label_layout: ButtonLabelLayout::PlatformDefault } };
        let measured = measure(MeasurePart::Toggle,&toggle,width);
        if !still_pending(p) { return Err(Error::StaleProposal); }
        let ht = measured.filter(|n| (1..=MAX.min(height)).contains(n)).ok_or(Error::Layout)?;
        let rows = if p.expanded() { self.body.len() as i32 } else { 0 };
        self.article.with_row_nodes(IRect::from_xywh(0,0,width,rows), ViewOptions { first_row: self.body.start,
            row_height: 1, layout_direction: direction, ..Default::default() }, |mut nodes| {
            let mut y = 0_i32;
            for (i,n) in nodes.iter_mut().enumerate() {
                let measured = measure(MeasurePart::BodyRow(self.body.start + i),n,width);
                if !still_pending(p) { return Err(Error::StaleProposal); }
                let h = measured.filter(|&n| n > 0).ok_or(Error::Layout)?;
                let bottom = y.checked_add(h).filter(|&n| n <= MAX && n <= height - ht).ok_or(Error::Layout)?;
                n.bounds = IRect::new(0,y,width,bottom);
                y = bottom;
            }
            let reveal = Node { bounds: IRect::empty(), background: None, content: Content::Frame { children: &nodes } };
            let mut section = ExpandableSettingsSection::new(toggle,reveal);
            let specs = MeasureSpecs { width: MeasureSpec::Exactly(width), height: MeasureSpec::Exactly(ht+y) };
            let sizes = section.measure(specs, |slot,_,_| ISize::new(width, match slot {
                ExpandableSettingsSlot::Toggle => ht, ExpandableSettingsSlot::Reveal => y,
            }));
            let assigned = IRect::new(available.left,available.top,available.right,available.top + ht + y);
            if !still_pending(p) { return Err(Error::StaleProposal); }
            let outcome = f(section.place(assigned,sizes,direction));
            if still_pending(p) { Ok(outcome) } else { Err(Error::StaleProposal) }
        })
    }

    /// Call only on the actual current receiver's accepted control/event. The
    /// stamp is captured at ingress, not recovered from a stale event at dispatch.
    pub fn action<'a>(&'a self, state: &DisclosureState, receiver: Generation, id: ActionId) -> Option<SectionAction<'a>> {
        if receiver.owner != self.owner || state.current() != Some(receiver) { return None; }
        if id == self.owner { return Some(SectionAction::Toggle); }
        if !state.expanded() { return None; }
        self.article.rows[self.body.clone()].iter().any(|r| r.kind == RowKind::Link(id.0))
            .then(|| self.article.action(id)).flatten().map(SectionAction::Link)
    }
}
