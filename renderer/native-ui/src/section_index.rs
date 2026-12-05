//! Lookup of authored destinations in one projected entry. Nothing here activates a link,
//! changes a page, or identifies an installed widget.
use super::{Article, Link};
use std::{fmt, ops::Range, ptr, sync::OnceLock};

/// The matched stored ID and the logical heading rows, not the extent of the section's body.
/// Equality compares source owners: aliases of one section in the *same article* compare equal.
#[derive(Clone, Copy)]
pub struct SectionDestination<'a> {
    id: &'a str,
    section: usize,
    first_row: usize,
    end_row: usize,
    level: u8,
    owner: &'a Article,
}

impl<'a> SectionDestination<'a> {
    /// Matched authored spelling, including after a fallback lookup.
    pub fn id(&self) -> &'a str { self.id }
    pub fn section(&self) -> usize { self.section }
    pub fn first_row(&self) -> usize { self.first_row }
    /// Exclusive end of the heading rows.
    pub fn end_row(&self) -> usize { self.end_row }
    pub fn level(&self) -> u8 { self.level }

    /// Source identity only. Generation, visibility and action authority belong to the host.
    pub fn belongs_to(&self, article: &Article) -> bool { ptr::eq(self.owner, article) }
}

impl PartialEq for SectionDestination<'_> {
    fn eq(&self, other: &Self) -> bool { self.section == other.section && self.belongs_to(other.owner) }
}
impl Eq for SectionDestination<'_> {}

impl fmt::Debug for SectionDestination<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("SectionDestination").field("id", &self.id).field("section", &self.section)
            .field("first_row", &self.first_row).field("end_row", &self.end_row)
            .field("level", &self.level).finish_non_exhaustive()
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SectionResolution<'a> {
    Found(SectionDestination<'a>),
    Missing,
    Ambiguous,
    Unsupported,
}

// Row/section ordinals are bounded by the projector's 2^20 item ceiling. An empty range
// records a distinct section owner without claiming any navigable heading.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Heading { section: u32, first: u32, end: u32, level: u8 }

#[derive(Clone, Copy, Debug)]
enum Ordinary {
    None, // exact-only ID
    Blocked, // one unsupported ordinary owner
    Section(Heading),
    Multiple,
}

#[derive(Debug)]
struct Entry {
    id: Box<str>,
    ordinary: Ordinary,
    exact_collision: bool,
}

impl Entry {
    // Same spelling. Sections have an ordinal; each block_id registration represents a
    // distinct owner. Count collisions separately in the exact and ordinary namespaces.
    fn merge(&mut self, other: &Self) {
        let same_section = matches!((self.ordinary, other.ordinary),
            (Ordinary::Section(a), Ordinary::Section(b)) if a.section == b.section);
        self.exact_collision |= other.exact_collision || !same_section;
        self.ordinary = match (self.ordinary, other.ordinary) {
            (Ordinary::None, x) | (x, Ordinary::None) => x,
            (Ordinary::Section(a), Ordinary::Section(b)) if same_section => {
                // Inconsistent heading metadata for one owner is not a second owner.
                Ordinary::Section(if a == b { a } else { Heading { first: 0, end: 0, level: 0, ..a } })
            }
            _ => Ordinary::Multiple,
        };
    }
}

#[derive(Default, Debug)]
pub(super) struct SectionIndex {
    entries: Vec<Entry>,
    note_numbers: Vec<u64>,
    // Built only for consumers of heading bindings; the stock view never needs it.
    heading_order: OnceLock<HeadingOrder>,
    incomplete: bool,
}

#[derive(Debug)]
struct HeadingOrder { ids: Vec<u32>, all: bool }

impl Entry {
    fn heading(&self) -> Option<Heading> {
        match self.ordinary {
            Ordinary::Section(h) if !self.exact_collision && h.first < h.end => Some(h),
            _ => None,
        }
    }
}

impl SectionIndex {
    fn order(&self) -> &HeadingOrder {
        self.heading_order.get_or_init(|| {
            if self.incomplete { return HeadingOrder { ids: Vec::new(), all: false }; }
            let mut ids: Vec<_> = self.entries.iter().enumerate()
                .filter_map(|(i,e)| e.heading().map(|_| i as u32)).collect();
            let all = !ids.is_empty() && ids.len() == self.entries.len() && self.note_numbers.is_empty();
            let heading = |i: u32| self.entries[i as usize].heading().unwrap();
            // Pick a deterministic stored spelling for aliases of the same logical section.
            ids.sort_unstable_by_key(|&i| (heading(i).first, i));
            ids.dedup_by_key(|i| heading(*i).section);
            HeadingOrder { ids, all }
        })
    }

    pub(super) fn add_section(&mut self, id: &str, section: usize, heading: Option<Range<usize>>, level: u8) {
        if id.is_empty() { return; }
        let rows = heading.filter(|r| r.start < r.end).unwrap_or(0..0);
        debug_assert!(section <= super::ITEM_LIMIT && rows.end <= super::ITEM_LIMIT);
        let h = Heading { section: section as u32, first: rows.start as u32, end: rows.end as u32, level };
        self.entries.push(Entry { id: id.into(), ordinary: Ordinary::Section(h), exact_collision: false });
    }

    /// Register once per distinct unsupported owner of this ID. Exact-only owners do not
    /// participate when substituting underscores for spaces.
    pub(super) fn block_id(&mut self, id: &str, ordinary: bool) {
        if id.is_empty() { return; }
        self.entries.push(Entry { id: id.into(), exact_collision: false,
            ordinary: if ordinary { Ordinary::Blocked } else { Ordinary::None } });
    }

    // Generated notes are not authored destination owners. Web gives authored IDs
    // priority and prefixes a colliding note's DOM ID with "citation-" until free.
    pub(super) fn note_number(&mut self, n: u64) { self.note_numbers.push(n); }

    fn no_authored_match(&self, fragment: &str) -> SectionResolution<'_> {
        use SectionResolution::{Missing, Unsupported};
        if self.note_numbers.is_empty() { return Missing; }
        let Some(digits) = fragment.trim_start_matches("citation-").strip_prefix("reference-") else {
            return Missing;
        };
        // Defer the generated namespace (including possible displaced spellings)
        // to a note-aware host; do not synthesize a DOM ID, even on an exact hit.
        if !digits.is_empty() && (digits.len() == 1 || !digits.starts_with('0'))
            && digits.bytes().all(|c| c.is_ascii_digit())
            && digits.parse::<u64>().is_ok_and(|n| self.note_numbers.binary_search(&n).is_ok()) {
            Unsupported
        } else { Missing }
    }

    pub(super) fn incomplete(&mut self) { self.incomplete = true; }

    /// Call after the last registration, before exposing the projected article.
    pub(super) fn finish(&mut self) {
        self.note_numbers.sort_unstable();
        self.note_numbers.dedup();
        self.entries.sort_unstable_by(|a, b| a.id.cmp(&b.id));
        self.entries.dedup_by(|later, kept| {
            if later.id != kept.id { return false; }
            kept.merge(later);
            true
        });
        // A heavily repeated ID keeps just its collision state, not a large vacant table.
        if self.entries.len() < self.entries.capacity() / 2 { self.entries.shrink_to_fit(); }
    }
}

impl Article {
    /// Every indexed destination is an unambiguous ordinary section with a source
    /// heading range. False for no destinations or an incomplete census. This does not
    /// waive other limitations, attest to an installed page, or authorize focus.
    pub fn has_only_section_destinations(&self) -> bool { self.section_index.order().all }

    pub(super) fn headings_on(&self, rows: Range<usize>) -> impl Iterator<Item=SectionDestination<'_>> {
        let idx = &self.section_index;
        let ids = &idx.order().ids;
        let entry = |i: u32| &idx.entries[i as usize];
        let start = ids.partition_point(|&i| (entry(i).heading().unwrap().first as usize) < rows.start);
        ids[start..].iter().map(move |&i| {
            let e = entry(i);
            let h = e.heading().unwrap();
            SectionDestination { owner: self, section: h.section as usize, level: h.level,
                first_row: h.first as usize, end_row: h.end as usize, id: &e.id }
        }).take_while(move |d| d.end_row <= rows.end)
    }

    /// Resolve an already isolated fragment. No decoding, trimming, prefix stripping,
    /// title matching, or normalization of stored IDs.
    pub fn section_destination(&self, fragment: &str) -> SectionResolution<'_> {
        use SectionResolution::{Ambiguous, Found, Missing, Unsupported};
        if fragment.is_empty() { return Missing; }
        let index = &self.section_index;
        let entries = &index.entries;
        let entry = match entries.binary_search_by(|e| e.id.as_ref().cmp(fragment)) {
            Ok(i) => {
                if entries[i].exact_collision { return Ambiguous; }
                if index.incomplete { return Unsupported; }
                &entries[i]
            }
            Err(_) => {
                // An unseen exact match would take precedence even over a known ordinary match.
                if index.incomplete { return Unsupported; }
                if !fragment.as_bytes().contains(&b' ') { return index.no_authored_match(fragment); }
                // Compare to the transformed query without allocating a second fragment buffer.
                let normalized = fragment.bytes().map(|b| if b == b' ' { b'_' } else { b });
                match entries.binary_search_by(|e| e.id.bytes().cmp(normalized.clone())) {
                    Ok(i) if !matches!(entries[i].ordinary, Ordinary::None) => &entries[i],
                    _ => return Missing,
                }
            }
        };
        match entry.ordinary {
            Ordinary::Multiple => Ambiguous,
            Ordinary::Section(h) if h.first < h.end && h.end as usize <= self.row_count() =>
                Found(SectionDestination { id: entry.id.as_ref(), section: h.section as usize,
                    first_row: h.first as usize, end_row: h.end as usize, level: h.level, owner: self }),
            _ => Unsupported,
        }
    }

    /// Only a fragment of the current entry. An explicitly split target is a literal title
    /// (even if it starts with '#'); never look up a different entry or reinterpret its title.
    pub fn local_section_destination(&self, link: Link<'_>) -> Option<SectionResolution<'_>> {
        let fragment = match link {
            Link::Internal { target: "", fragment: Some(f) } => f,
            Link::Internal { target, fragment: None } => target.strip_prefix('#')?,
            _ => return None,
        };
        (!fragment.is_empty()).then(|| self.section_destination(fragment))
    }
}
