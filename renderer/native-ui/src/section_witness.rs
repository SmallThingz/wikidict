//! Negative evidence only. Scan typed owners in the original Entry, including
//! ones omitted by projection. An unexamined subtree prevents a positive lookup.
use super::{ITEM_LIMIT, SectionIndex, Value};
use super::project::{block_field, entry_field, section_field, span_field};

pub(super) struct Witness { left: usize, stopped: bool }
type Seen = Option<()>;

// Scalars in the known ABI records aren't child owners. Every admitted composite
// is walked explicitly below; an unknown key (even a scalar) isn't evidence.
fn record(v: &Value, known: impl Fn(&str) -> bool, children: &[&str]) -> Seen {
    v.as_object()?.iter().all(|(k, x)| known(k) &&
        (!x.is_object() && !x.is_array() || children.contains(&k.as_str()))).then_some(())
}
fn optional<'a>(v: &'a Value, k: &str) -> Option<&'a Value> {
    v.get(k).filter(|x| !x.is_null())
}
fn id<'a>(v: &'a Value, k: &str) -> Option<&'a str> {
    match v.get(k) { None => Some(""), Some(x) => x.as_str() }
}

fn ordinal(n: &Value, bound: usize) -> Option<usize> {
    usize::try_from(n.as_u64()?).ok().filter(|&i| i < bound)
}

impl Witness {
    pub(super) fn new() -> Self { Self { left: ITEM_LIMIT, stopped: false } }

    fn items<'a>(&mut self, v: &'a Value, k: &str) -> Option<&'a [Value]> {
        let Some(list) = optional(v, k) else { return Some(&[]); };
        self.list(list)
    }

    fn list<'a>(&mut self, list: &'a Value) -> Option<&'a [Value]> {
        let xs = list.as_array()?;
        self.left = self.left.checked_sub(xs.len())?;
        Some(xs)
    }

    fn indices(&mut self, list: &Value, bound: usize) -> Seen {
        self.list(list)?.iter().all(|n| ordinal(n, bound).is_some()).then_some(())
    }

    // The legacy Lexeme/Sense JSON contains addresses into arrays we already scan.
    // Validate the addresses, not a second copy/order of their content. The writer
    // always emits these 8/6 fields, including nulls. A form or any *_path(s)
    // extension is outside this witness. This does not render lexical organization.
    fn index_lexeme(&mut self, lex: &Value, sections: &[Value]) -> Seen {
        if lex.as_object()?.len() != 8 { return None; }
        lex.get("language")?.as_str()?;
        lex.get("kind")?.as_str()?;
        let section = ordinal(lex.get("section")?, sections.len())?;
        let count = sections[section].get("blocks")?.as_array()?.len();
        let etymology = lex.get("etymology")?;
        if !etymology.is_null() { ordinal(etymology, sections.len())?; }
        self.indices(lex.get("introduction")?, count)?;
        self.indices(lex.get("other_blocks")?, count)?;
        self.indices(lex.get("related_sections")?, sections.len())?;
        for (i, sense) in self.list(lex.get("definitions")?)?.iter().enumerate() {
            if sense.as_object()?.len() != 6 || !sense.get("form")?.is_null() { return None; }
            ordinal(sense.get("block")?, count)?;
            let parent = sense.get("parent")?;
            if !parent.is_null() { ordinal(parent, i)?; }
            for key in ["examples", "quotations", "notes"] { self.indices(sense.get(key)?, count)?; }
        }
        Some(())
    }

    pub(super) fn entry(&mut self, index: &mut SectionIndex, v: &Value) -> bool {
        if !self.stopped && self.entry_owners(index, v).is_none() {
            self.stopped = true;
            index.incomplete();
        }
        !self.stopped // envelope only; later block ownership still has its own veto
    }

    fn entry_owners(&mut self, index: &mut SectionIndex, v: &Value) -> Seen {
        record(v, entry_field, &["sections", "organization", "media", "references", "display_title", "preamble_spans"])?;
        // DPRb is feature-negotiated; this limited census doesn't qualify its extensions.
        if v["presentation_version"] == "DPRb" || optional(v, "presentation_features").is_some() { return None; }
        if let Some(org) = optional(v, "organization") {
            record(org, |k| matches!(k, "lexemes" | "other_sections"), &["lexemes", "other_sections"])?;
            let lexemes = self.items(org, "lexemes")?;
            if lexemes.is_empty() {
                if !self.items(org, "other_sections")?.iter().all(|n| n.as_u64().is_some()) { return None; }
            } else {
                // ABI output may omit the legacy version. Never extend a routing
                // envelope, a negotiated format, or an unrecognized composite.
                if optional(v, "presentation_version").is_some_and(|x| x.as_str() != Some("DPR5"))
                    || optional(v, "alias").is_some() || optional(v, "redirect").is_some() { return None; }
                let sections = v.get("sections")?.as_array()?;
                self.indices(org.get("other_sections")?, sections.len())?;
                for lex in lexemes { self.index_lexeme(lex, sections)?; }
            }
        }
        for section in self.items(v, "sections")? {
            record(section, section_field, &["blocks"])?;
            // The projector supplies the actual top-level blocks and section IDs.
        }
        for m in self.items(v, "media")? {
            record(m, |k| matches!(k, "file" | "kind" | "caption"), &[])?;
            if !matches!(m["kind"].as_str(), Some("image" | "audio")) { return None; }
        }
        self.spans(v, "display_title")?;
        self.spans(v, "preamble_spans")?;
        for r in self.items(v, "references")? {
            record(r, |k| matches!(k, "kind" | "number" | "group_number" | "name" | "group" | "spans" | "blocks"),
                &["spans", "blocks"])?;
            match id(r, "kind")? {
                "" | "note" => index.note_number(r["number"].as_u64()?),
                "fragment" => {}
                _ => return None,
            }
            self.spans(r, "spans")?;
            self.blocks(index, r, "blocks", 0)?;
        }
        Some(())
    }

    // Targets (including #fragment links), titles, class tokens and image files
    // are never identities. New rich owners must be understood or declined.
    fn spans(&mut self, v: &Value, key: &str) -> Seen {
        for s in self.items(v, key)? {
            record(s, span_field, &["image"])?;
            if !matches!(s["kind"].as_str(), Some("text" | "line_break" | "link" | "external_link")) { return None; }
            if let Some(image) = optional(s, "image") {
                record(image, |k| matches!(k, "file" | "width_px" | "height_px" | "alt" | "tooltip" | "border"), &[])?;
            }
        }
        Some(())
    }

    /// Only the folded first heading has its ordinary IDs accounted for by the
    /// projector. Its inline and nested owners must still be examined.
    pub(super) fn block(&mut self, index: &mut SectionIndex, b: &Value, ordinary_ids_accounted_for: bool) {
        if self.stopped { return; }
        if self.left == 0 { self.stopped = true; index.incomplete(); return; }
        self.left -= 1; // nested blocks instead charge through their parent's array
        if self.block_owners(index, b, ordinary_ids_accounted_for, 0).is_none() {
            self.stopped = true;
            index.incomplete();
        }
    }

    fn blocks(&mut self, index: &mut SectionIndex, owner: &Value, key: &str, depth: usize) -> Seen {
        for b in self.items(owner, key)? { self.block_owners(index, b, false, depth)?; }
        Some(())
    }

    fn block_owners(&mut self, index: &mut SectionIndex, b: &Value, companion: bool, depth: usize) -> Seen {
        record(b, block_field, &["spans", "table", "inline_destinations"])?;
        let kind = b["kind"].as_str()?;
        if !matches!(kind, "heading" | "paragraph" | "definition" | "example" | "quotation" | "list_item" |
            "term" | "list_detail" | "indent" | "blank" | "table" | "preformatted" | "rule") { return None; }
        if !companion {
            let a = id(b, "anchor")?;
            let f = id(b, "anchor_fallback")?;
            index.block_id(a, true);
            if f != a { index.block_id(f, true); }
        } else if kind != "heading" { return None; }
        for d in self.items(b, "inline_destinations")? {
            record(d, |k| matches!(k, "id" | "before_run"), &[])?;
            index.block_id(d["id"].as_str()?, false);
        }
        self.spans(b, "spans")?;
        if let Some(t) = optional(b, "table") { self.table(index, t, depth + 1)?; }
        Some(())
    }

    fn table(&mut self, index: &mut SectionIndex, t: &Value, depth: usize) -> Seen {
        if depth > 32 { return None; }
        record(t, |k| matches!(k, "caption" | "caption_blocks" | "rows" | "geometry" | "caption_disclosure"),
            &["caption", "caption_blocks", "rows", "geometry", "caption_disclosure"])?;
        if let Some(g) = optional(t, "geometry") {
            record(g, |k| matches!(k, "border" | "cell_spacing" | "cell_padding" | "width"), &["width"])?;
            if let Some(w) = optional(g, "width") { record(w, |k| matches!(k, "unit" | "value"), &[])?; }
        }
        if let Some(d) = optional(t, "caption_disclosure") {
            record(d, |k| matches!(k, "initially_collapsed" | "expand_label" | "collapse_label"), &[])?;
        }
        self.spans(t, "caption")?;
        self.blocks(index, t, "caption_blocks", depth)?;
        for row in self.items(t, "rows")? {
            record(row, |k| k == "cells", &["cells"])?;
            for c in self.items(row, "cells")? {
                record(c, |k| matches!(k, "header" | "colspan" | "rowspan" | "background" | "spans" | "blocks" | "nested_table"),
                    &["spans", "blocks", "nested_table"])?;
                self.spans(c, "spans")?;
                self.blocks(index, c, "blocks", depth)?;
                if let Some(nested) = optional(c, "nested_table") { self.table(index, nested, depth + 1)?; }
            }
        }
        Some(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn legacy_indices_spend_the_same_budget_as_the_section_scan() {
        let entry = json!({"sections":[{"blocks":[{},{}]}],"organization":{"other_sections":[0],"lexemes":[{
            "language":"English","kind":"Noun","section":0,"etymology":null,"introduction":[0],
            "other_blocks":[],"related_sections":[],"definitions":[
                {"block":1,"parent":null,"examples":[0],"quotations":[],"notes":[],"form":null}
            ]
        }]}});
        // One lexeme, other-section index, intro index, sense, example index,
        // and section. At five the later section scan must not see a fresh budget.
        for (left, ok) in [(5,false),(6,true)] {
            let mut w = Witness { left, stopped:false };
            assert_eq!(w.entry_owners(&mut SectionIndex::default(), &entry).is_some(), ok);
        }
    }
}
