//! Walk only the presentation owners this slice can actually display. Never
//! mine unknown/nested records for strings that look like links or captions.
use super::*;
use crate::media::AudioCatalog;

mod width_container;

type Result<T> = std::result::Result<T, RenderError>;

fn required<'a>(v: &'a Value, k: &'static str) -> Result<&'a str> {
    opt_str(v, k)?.ok_or(RenderError::Invalid(k))
}
fn array<'a>(v: &'a Value, k: &'static str, needed: bool) -> Result<&'a [Value]> {
    match v.get(k) {
        Some(Value::Array(a)) if a.len() <= ITEM_LIMIT => Ok(a),
        Some(Value::Array(_)) => Err(RenderError::ItemLimit),
        None if !needed => Ok(&[]),
        _ => Err(RenderError::Invalid(k)),
    }
}
fn byte(v: &Value, key: &'static str) -> Result<u8> {
    match v.get(key) {
        None => Ok(0),
        Some(x) => x.as_u64().and_then(|n| u8::try_from(n).ok()).ok_or(RenderError::Invalid(key)),
    }
}
fn present(v: &Value, k: &str) -> bool { v.get(k).is_some_and(|v| !v.is_null()) }
fn unknown(v: &Value, known: impl Fn(&str) -> bool) -> Result<bool> {
    Ok(v.as_object().ok_or(RenderError::Invalid("expected an object"))?
        .keys().any(|k| !known(k)))
}
fn charge(remaining: &mut usize, n: usize) -> Result<()> {
    *remaining = remaining.checked_sub(n).ok_or(RenderError::ItemLimit)?;
    Ok(())
}

// Match the rich first-heading companion, not an arbitrary later heading
// with the same title. Ordinary heading blocks and mismatched levels remain.
fn companion(s: &Value, b: &Value) -> bool {
    let Some(title) = s["title"].as_str().filter(|t| !t.is_empty()) else { return false };
    if b["kind"] != "heading" || b["level"] != s["level"] || present(b, "text_align")
        || present(b, "flow") || present(b, "figure") { return false; }
    if s.get("heading_content_destination").and_then(Value::as_str).is_some_and(|t| !t.is_empty())
        || b["inline_destinations"].as_array().is_some_and(|a| !a.is_empty()) { return true; }
    let Some(spans) = b["spans"].as_array() else { return false };
    if spans.iter().any(|r| r["kind"] == "line_break" && r["trail"].as_str().is_some_and(|t| !t.is_empty())) {
        return false;
    }
    let rich = b["depth"].as_u64().unwrap_or(0) > 0 || spans.iter().any(|r|
        r["kind"] == "link" || r["kind"] == "external_link" || present(r, "image") || present(r, "tooltip")
        || ["classes","direction","language","explanation"].iter().any(|k| r[k].as_str().is_some_and(|t| !t.is_empty()))
        || ["bold","italic","code","small","superscript","subscript","strike","underline"].iter().any(|k| r[k] == true)
        || ["font_scale","foreground","background"].iter().any(|k| present(r,k))
        || r["role"].as_str().is_some_and(|t| t != "normal"));
    if !rich { return false; }
    let edge = |c: &char| matches!(*c, ' ' | '\t' | '\r' | '\n' | '\u{a0}');
    let mut chars = spans.iter().flat_map(|r| {
        let text = if r["kind"] == "line_break" { "\n" } else { r["text"].as_str().unwrap_or("") };
        text.chars().chain(r["trail"].as_str().unwrap_or("").chars())
    }).skip_while(edge);
    title.chars().all(|c| Some(c) == chars.next()) && chars.all(|c| edge(&c))
}

pub(super) fn entry_field(k: &str) -> bool { matches!(k, "title" | "display_title" | "kind" | "language" | "language_code" | "sections" |
    "preamble_spans" | "references" | "media" | "organization" | "redirect" | "alias" | "presentation_version" |
    "presentation_features" | "body_adjoining" | "body_typography" | "source_edition" | "source_title" | "navigation_context") }
pub(super) fn section_field(k: &str) -> bool { matches!(k, "title" | "level" | "anchor" | "anchor_fallback" | "heading_content_destination" | "heading_style" | "blocks") }
pub(super) fn block_field(k: &str) -> bool { matches!(k, "kind" | "level" | "depth" | "spans" | "path" | "list_path" | "number" | "feature" | "table" |
    "anchor" | "anchor_fallback" | "style" | "text_align" | "figure" | "flow" | "container" | "description_body" | "rule_style" |
    "column_break_inside" | "inline_destinations") }
pub(super) fn span_field(k: &str) -> bool { matches!(k, "kind" | "text" | "target" | "target_fragment" | "trail" | "language" | "classes" | "direction" |
    "explanation" | "tooltip" | "foreground" | "background" | "font_scale" | "font_scale_basis" | "font_features" | "font_family" |
    "link_paint" | "inline_style" | "image" | "ruby" | "inline_padding_group" | "inline_action_group" | "inline_box_group" |
    "audio_control" | "inputbox_create" | "clipped_absolute" | "bold" | "italic" | "code" | "small" | "superscript" | "subscript" |
    "strike" | "underline" | "role") }

// Narrow absolute HTTP(S) subset. Return a request, never open a URI.
// Network-path links need a source-edition policy; unsupported forms stay inert.
fn ordinary_web_target(target: &str) -> bool {
    let Some((scheme, rest)) = target.split_once("://") else { return false };
    if !scheme.eq_ignore_ascii_case("https") && !scheme.eq_ignore_ascii_case("http") { return false; }
    if target.chars().any(|c| c.is_whitespace() || c.is_control() || c == '\\') { return false; }
    if target.as_bytes().iter().enumerate().any(|(i,&c)| c == b'%' && !target.as_bytes().get(i+1..i+3)
        .is_some_and(|s| s.iter().all(u8::is_ascii_hexdigit))) { return false; }
    let authority = rest.split(['/', '?', '#']).next().unwrap_or("");
    let (host,port) = authority.split_once(':').map_or((authority,None), |(h,p)| (h,Some(p)));
    host.len() <= 253 && host.split('.').all(|label| !label.is_empty() && label.len() <= 63
        && !label.starts_with('-') && !label.ends_with('-')
        && label.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-'))
        && port.is_none_or(|p| !p.is_empty() && p.bytes().all(|b| b.is_ascii_digit()) && p.parse::<u16>().is_ok())
}

// The caller already processed the block. Certify the original source, not
// merely its flattened bytes: an inert-looking row may still own paint or an ID.
fn plain_break_paragraph(b: &Value) -> bool {
    if b["kind"] != "paragraph" { return false; }
    let span = |s: &Value, kind: &str, text: &str| {
        s["kind"] == kind && s["text"] == text && s.as_object().is_some_and(|m| m.iter().all(|(k,v)| match k.as_str() {
            "kind" | "text" => true,
            "role" => v.as_str() == Some("normal"),
            "target" | "trail" | "language" | "classes" | "direction" | "explanation" => v.as_str() == Some(""),
            "foreground" | "background" => v.is_null(),
            "bold" | "italic" | "code" | "small" | "superscript" | "subscript" | "strike" | "underline" => v.as_bool() == Some(false),
            _ => false,
        }))
    };
    let plain = match b["spans"].as_array().map(Vec::as_slice) {
        Some([br]) => span(br, "line_break", "\n"),
        Some([sp, br]) => span(sp, "text", " ") && span(br, "line_break", "\n"),
        _ => false,
    };
    plain && ordinary_paragraph_fields(b)
}

// Only the block's own fields. Body runs remain the responsibility of spans().
fn ordinary_paragraph_fields(b: &Value) -> bool {
    b.as_object().is_some_and(|m| m.iter().all(|(k,v)| match k.as_str() {
        "kind" | "spans" => true,
        "level" | "depth" => v.as_u64() == Some(0),
        "path" | "list_path" | "number" | "anchor" | "anchor_fallback" => v.as_str() == Some(""),
        _ => false,
    }))
}

// Removed rows do not refund the ordinary projector's push budget. Keep
// this ceiling only during construction, not in each published Article.
struct Projection<'a> { out: &'a mut Article, row_limit: usize }

impl Article {
    pub(super) fn project(&mut self, entry: &Value, sections: Option<&mut SectionRows<'_>>, reading: Reading) -> Result<()> {
        Projection { out: self, row_limit: ITEM_LIMIT }.entry(entry, sections, reading, ITEM_LIMIT)
    }
}

impl std::ops::Deref for Projection<'_> {
    type Target = Article;
    fn deref(&self) -> &Article { self.out }
}
impl std::ops::DerefMut for Projection<'_> {
    fn deref_mut(&mut self) -> &mut Article { self.out }
}

impl Projection<'_> {
    fn push(&mut self, text: &str, kind: RowKind, style: usize, level: u8) -> Result<()> {
        if self.rows.len() >= self.row_limit { return Err(RenderError::ItemLimit); }
        self.rows.push(Row { text: text.to_owned(), kind, style, level });
        Ok(())
    }
    fn omission(&mut self, why: Limitation) -> Result<()> {
        self.note(why);
        self.push("", RowKind::Omission, 0, 0)
    }
    fn text(&mut self, start: usize, text: &str, style: usize, level: u8) -> Result<()> {
        if text.is_empty() { return Ok(()); }
        if self.rows.len() > start && let Some(prev) = self.rows.last_mut()
            && prev.kind == RowKind::Text && prev.style == style && prev.level == level {
            prev.text.push_str(text);
            return Ok(());
        }
        self.push(text, RowKind::Text, style, level)
    }
    fn entry(&mut self, entry: &Value,
        mut section_rows: Option<&mut SectionRows<'_>>, reading: Reading, mut budget: usize) -> Result<()> {
        let title = required(entry,"title")?;
        if title.is_empty() { return Err(RenderError::Invalid("title")); }
        let sections = array(entry,"sections",true)?;
        charge(&mut budget, sections.len())?;
        let version = opt_str(entry, "presentation_version")?;
        if version.is_some_and(|v| !matches!(v.as_bytes(),
            [b'D', b'P', b'R', b'2'..=b'9' | b'A'..=b'V' | b'Y' | b'Z' | b'a'..=b'e']))
            || (present(entry, "presentation_features") && version != Some("DPRb"))
        {
            // An unknown declaration cannot grant action authority.
            self.push(title, RowKind::Text, 0, 1)?;
            return self.omission(Limitation::Capability);
        }
        if version == Some("DPRb") { self.note(Limitation::Capability); }
        let mut witness = section_witness::Witness::new();
        let entry_witness = witness.entry(&mut self.section_index, entry);
        let media = array(entry, "media", false)?;
        charge(&mut budget, media.len())?;
        let catalog = AudioCatalog::new(media);
        if unknown(entry,entry_field)? { self.omission(Limitation::UnknownField)?; }
        if let Some(org) = entry.get("organization") {
            let order = array(org,"other_sections",false)?;
            if unknown(org,|k| matches!(k, "lexemes" | "other_sections"))? || !array(org,"lexemes",false)?.is_empty()
                || order.iter().enumerate().any(|(i,n)| n.as_u64() != Some(i as u64)) {
                self.note(Limitation::Organization);
            }
        }
        let display = array(entry,"display_title",false)?;
        if display.is_empty() { self.push(title,RowKind::Text,0,1)?; }
        else { self.spans(display,1,"",&mut budget,&catalog)?; }
        if present(entry,"alias") || present(entry,"redirect") { self.omission(Limitation::Routing)?; }
        if present(entry,"body_adjoining") { self.note(Limitation::BlockLayout); }
        if present(entry,"body_typography") { self.note(Limitation::Typography); }
        self.spans(array(entry,"preamble_spans",false)?,0,"",&mut budget,&catalog)?;
        // Body-adjoining, unknown entry/organization and routing already
        // report losses above. Don't compact reference/media layouts.
        let compact = reading == Reading::Android && self.limitations.is_empty() && media.is_empty()
            && entry.get("references").is_none_or(|v| v.as_array().is_some_and(Vec::is_empty));
        let overview_language = if compact { entry["language"].as_str() } else { None };
        // Separate from compact: a legacy organization is not an owner of inline
        // clicks. Keep its original loss/index witness, including on refusal.
        let width_owners = reading == Reading::Android && entry_witness && media.is_empty()
            && entry.get("references").is_none_or(|v| v.as_array().is_some_and(Vec::is_empty))
            && !present(entry,"body_adjoining") && !present(entry,"body_typography")
            && !self.limitations.iter().any(|l| matches!(l,Limitation::UnknownField | Limitation::Capability | Limitation::Routing));
        let mut width_work = ITEM_LIMIT; // also bounds scans of ultimately rejected owners
        for (ordinal, section) in sections.iter().enumerate() {
            let title = required(section,"title")?;
            let level = byte(section,"level")?;
            let blocks = array(section,"blocks",true)?;
            charge(&mut budget,blocks.len())?;
            let unknown_section = unknown(section,section_field)?;
            if unknown_section { self.omission(Limitation::UnknownField)?; }
            let styled_heading = present(section,"heading_style");
            if styled_heading { self.note(Limitation::BlockLayout); }
            let primary = string(section,"anchor")?;
            let fallback = string(section,"anchor_fallback")?;
            let content = string(section,"heading_content_destination")?;
            if !primary.is_empty() || !fallback.is_empty() || !content.is_empty() { self.note(Limitation::Destination); }
            let folded = blocks.first().is_some_and(|b| companion(section,b));
            let first_row = self.rows.len();
            if !title.is_empty() && !folded {
                // A sufficient visibility witness in the ORIGINAL section, even
                // if the first paragraph later compacts away. Not a contents ID.
                let overview = overview_language == Some(title) && !unknown_section && !styled_heading
                    && primary.is_empty() && fallback.is_empty() && content.is_empty()
                    && title.chars().next().is_some_and(char::is_alphanumeric)
                    && blocks.first().is_some_and(|b| b["kind"] == "paragraph" && ordinary_paragraph_fields(b));
                self.push(if overview { "Overview" } else { title },RowKind::Text,0,level)?;
            }
            let mut end_row = self.rows.len();
            // A projected companion can own several rows, including a link *inside*
            // the heading. Never turn that child (or the section's body) into its owner.
            self.section_index.block_id(content, false);
            // Folding does not prove navigability. Shared spellings on a folded pair
            // do not establish two distinct owners; block-only spellings still veto a hit.
            let same_ids = if folded {
                let a = string(&blocks[0],"anchor")?;
                let f = string(&blocks[0],"anchor_fallback")?;
                if a != primary && a != fallback { self.section_index.block_id(a,true); }
                if f != a && f != primary && f != fallback { self.section_index.block_id(f,true); }
                a == primary && f == fallback
            } else { false };
            // Only the supported linked companion can supply a positive heading range.
            let linked_heading = folded && blocks[0]["spans"].as_array().is_some_and(|rs| rs.iter().any(|r|
                matches!(r["kind"].as_str(),Some("link" | "external_link"))
                && r["text"].as_str().is_some_and(|s| !s.trim().is_empty())
                && (r["target"].as_str().is_some_and(|s| !s.is_empty())
                    || (r["kind"] == "link" && r["target_fragment"].as_str().is_some_and(|s| !s.is_empty())))));
            let ordinary_companion = same_ids && linked_heading && content.is_empty()
                && !blocks[0]["inline_destinations"].as_array().is_some_and(|ds| !ds.is_empty());
            // A later styled heading can own the first untitled level-zero prefix.
            // Retain that prefix without walking other sections to decide.
            let compact_body = compact && !unknown_section && !styled_heading && content.is_empty()
                && !(ordinal == 0 && level == 0 && title.is_empty());
            for (i,b) in blocks.iter().enumerate() {
                let companion = i == 0 && folded;
                witness.block(&mut self.section_index, b, companion);
                let start = self.rows.len();
                if width_owners && !unknown_section && !styled_heading && content.is_empty()
                    && b["kind"] == "container" && let Some(children) = width_container::children(b,&mut width_work)
                {
                    // Source-order fallback, not the stock width/indent layout. The
                    // original witness above still saw the container, NOT its leaves.
                    self.note(Limitation::Container);
                    self.note(Limitation::BlockLayout);
                    charge(&mut budget,children.len())?;
                    for child in children { self.block(child,&mut budget,&catalog,false,true)?; }
                } else {
                    self.block(b,&mut budget,&catalog,i == 0 && !content.is_empty(),reading != Reading::Ordinary)?;
                }
                if compact_body && !companion
                    && let [row] = &self.rows[start..]
                    && row.kind == RowKind::Text && row.style == 0 && row.level == 0
                    && matches!(row.text.as_str(), "\n" | " \n") && plain_break_paragraph(b)
                {
                    self.rows.truncate(start);
                    self.row_limit -= 1;
                }
                if companion { end_row = self.rows.len(); }
            }
            if let Some(observe) = &mut section_rows {
                observe(ordinal, first_row..end_row, end_row..self.rows.len());
            }
            // Only plain compiled section destinations have a logical target here.
            // The row range is source evidence, never a mounted heading/focus receipt.
            if !primary.is_empty() || !fallback.is_empty() {
                let heading = (first_row < end_row && level > 0 && level <= 6
                    && (!folded || ordinary_companion)
                    && self.rows[first_row..end_row].iter().flat_map(|r| r.text.bytes()).eq(title.bytes())
                    && content.is_empty() && !present(section,"heading_style")
                    && self.rows[first_row..end_row].iter().all(|r| r.level == level
                        && matches!(r.kind,RowKind::Text | RowKind::Link(_))))
                    .then_some(first_row..end_row);
                self.section_index.add_section(primary,ordinal,heading.clone(),level);
                if fallback != primary { self.section_index.add_section(fallback,ordinal,heading,level); }
            }
        }
        if !array(entry,"references",false)?.is_empty() { self.omission(Limitation::References)?; }
        if !media.is_empty() { self.omission(Limitation::Media)?; }
        Ok(())
    }
    fn block(&mut self, b: &Value, budget: &mut usize, catalog: &AudioCatalog<'_>, content_heading: bool, android_marks: bool) -> Result<()> {
        let kind = required(b,"kind")?;
        let p = opt_str(b,"path")?;
        let q = opt_str(b,"list_path")?;
        if matches!((p,q), (Some(a),Some(b)) if a != b) { return Err(RenderError::Invalid("list_path")); }
        if unknown(b,block_field)? { return self.omission(Limitation::UnknownField); }
        for (key,why) in [("table",Limitation::Table),("figure",Limitation::Figure),("flow",Limitation::Flow),
            ("container",Limitation::Container),("description_body",Limitation::Container),("feature",Limitation::Feature)] {
            if present(b,key) { return self.omission(why); }
        }
        if !string(b,"anchor")?.is_empty() || !string(b,"anchor_fallback")?.is_empty()
            || !array(b,"inline_destinations",false)?.is_empty() { self.note(Limitation::Destination); }
        if matches!(kind, "definition"|"example"|"quotation"|"list_item"|"list_detail"|"indent"|"term")
            || ["style","text_align","column_break_inside","rule_style"].iter().any(|k| present(b,k))
            || byte(b,"depth")? != 0 || !p.or(q).unwrap_or("").is_empty() { self.note(Limitation::BlockLayout); }
        let level = if kind == "heading" { byte(b,"level")? } else { 0 };
        let number = string(b,"number")?;
        // Keep the compiled label, including leading zeroes. No ordinal inference.
        let sense_mark = android_marks && kind == "definition" && number.split('.')
            .all(|part| !part.is_empty() && part.bytes().all(|b| b.is_ascii_digit()));
        let prefix;
        let marker = match kind {
            "blank" => return self.push("",RowKind::Blank,0,0),
            "definition" if sense_mark => { prefix = format!("{number:0>2} "); &prefix }
            "definition" | "list_item" if !number.is_empty() => { prefix = format!("{number}. "); &prefix }
            "definition" | "list_item" => "• ",
            "example" | "quotation" => "│ ",
            "list_detail" => "↳ ",
            "heading" | "paragraph" | "term" | "indent" => "",
            "table" => return self.omission(Limitation::Table),
            "container" => return self.omission(Limitation::Container),
            "rule" | "preformatted" => return self.omission(Limitation::BlockLayout),
            _ => return self.omission(Limitation::UnknownField),
        };
        let mut spans = array(b,"spans",true)?;
        if content_heading {
            // The final break in this *specific* validated heading is the
            // closing DIV boundary, not authored inline content.
            let (end, body) = spans.split_last().ok_or(RenderError::Invalid("heading_content_destination"))?;
            if kind != "heading" || end["kind"] != "line_break" || end["text"] != "\n"
                || !string(end,"target")?.is_empty() || !string(end,"trail")?.is_empty() {
                return Err(RenderError::Invalid("heading_content_destination"));
            }
            spans = body;
        }
        let start = self.rows.len();
        self.spans(spans,level,marker,budget,catalog)?;
        // The stock label has no trailing space. Keep one presentation separator
        // only if spans actually coalesced body text into this same marker row.
        if sense_mark && self.rows[start].text.len() == marker.len() {
            self.rows[start].text.truncate(marker.len() - 1);
        }
        Ok(())
    }
    fn spans(&mut self, ss: &[Value], level: u8, marker: &str, budget: &mut usize, catalog: &AudioCatalog<'_>) -> Result<()> {
        charge(budget,ss.len())?;
        let start = self.rows.len();
        self.text(start,marker,0,level)?;
        for s in ss {
            if unknown(s,span_field)? { self.omission(Limitation::UnknownField)?; continue; }
            if ["image","audio_control","inputbox_create","ruby","inline_padding_group","inline_action_group",
                "inline_box_group","clipped_absolute"].iter().any(|k| present(s,k)) {
                self.omission(Limitation::RichInline)?; continue;
            }
            if catalog.owns(s) {
                self.omission(Limitation::Media)?;
                continue;
            }
            let style = self.span_style(s)?;
            let kind = required(s,"kind")?;
            let text = required(s,"text")?;
            let target = string(s,"target")?;
            let fragment = opt_str(s,"target_fragment")?;
            let trail = string(s,"trail")?;
            if fragment.is_some() && kind != "link" { return Err(RenderError::Invalid("target_fragment")); }
            if self.styles[style].scale == 0. { continue; }
            match kind {
                // Never synthesize destinations from text, trails, titles, or classes.
                "text" => self.text(start,text,style,level)?,
                "line_break" => {
                    // WebDOM plain Text does not preserve authored hard breaks.
                    self.note(Limitation::InlineFlow);
                    self.text(start,"\n",style,level)?;
                }
                "link" | "external_link" => {
                    let external = kind == "external_link";
                    let usable = if external { ordinary_web_target(target) }
                        else { !target.is_empty() || fragment.is_some_and(|f| !f.is_empty()) };
                    if !usable || text.trim().is_empty() {
                        self.note(if !usable && external { Limitation::ExternalTarget } else { Limitation::LinkLabel });
                        self.text(start,text,style,level)?;
                    } else {
                        let id = self.actions.len() as u32; // bounded by source span/row limit
                        self.push(text,RowKind::Link(id),style,level)?;
                        self.actions.push(Destination { target: target.into(), fragment: fragment.map(Into::into), external });
                    }
                }
                _ => { self.omission(Limitation::UnknownField)?; continue; }
            }
            self.text(start,trail,style,level)?; // Unlinked even immediately after a button.
        }
        if self.rows.len() - start > 1 { self.note(Limitation::InlineFlow); }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn paragraph(spans: Value) -> Article {
        Article::from_entry(&json!({"title":"sample","sections":[{"title":"","level":0,
            "blocks":[{"kind":"paragraph","spans":spans}]}]})).unwrap()
    }

    #[test]
    fn authored_break_is_not_a_strict_plain_text_success() {
        let a = paragraph(json!([{"kind":"text","text":"a"}, {"kind":"line_break","text":""},
            {"kind":"text","text":"b"}]));
        assert_eq!(a.rows.last().unwrap().text, "a\nb");
        assert_eq!(a.limitations(), &[Limitation::InlineFlow]);
    }

    #[test]
    fn unknown_entry_capabilities_never_authorize_links() {
        let e = json!({"presentation_version":"DPR?", "title":"future","sections":[
            {"title":"Section","level":2,"blocks":[{"kind":"paragraph","spans":[
                {"kind":"link","text":"visible","target":"guess"}
            ]}]}]});
        let a = Article::from_entry(&e).unwrap();
        assert!(a.actions.is_empty());
        assert_eq!(a.limitations(), &[Limitation::Capability]);
    }

    #[test]
    fn links_never_borrow_a_trail_or_another_articles_slot() {
        let ss = json!([{"kind":"link","target":"","target_fragment":"","text":"inert"},
            {"kind":"link","target":"a#b","target_fragment":"","text":"go","trail":"s"},
            {"kind":"external_link","target":"javascript:void(0)","text":"blocked"},
            {"kind":"link","target":"","target_fragment":"part","text":"jump"}]);
        let a = paragraph(ss.clone());
        assert_eq!(a.actions.len(), 2);
        let mut rows = a.rows.iter().skip(1);
        assert_eq!(rows.next().unwrap().text, "inert");
        let RowKind::Link(id) = rows.next().unwrap().kind else { panic!("missing link") };
        assert_eq!(a.action(ActionId(id)), Some(Link::Internal { target:"a#b", fragment:Some("") }));
        let inert = rows.next().unwrap();
        assert_eq!(inert.kind, RowKind::Text);
        assert_eq!(inert.text, "sblocked");
        let RowKind::Link(jump) = rows.next().unwrap().kind else { panic!("missing local link") };
        assert_eq!(a.action(ActionId(jump)), Some(Link::Internal { target:"", fragment:Some("part") }));
        let bounds = native_ui::IRect::new(7, 19, 307, 67); // exactly one full slot
        let opts = ViewOptions { first_row: 2, ..Default::default() };
        assert_eq!(a.visible_action(ActionId(id), bounds, opts), a.action(ActionId(id)));
        assert!(a.visible_action(ActionId(jump), bounds, opts).is_none());
        assert!(a.visible_action(ActionId(id), bounds, ViewOptions { first_row: 3, ..opts }).is_none());
        assert!(paragraph(ss).action(ActionId(id)).is_none());
    }

    #[test]
    fn dropping_a_reading_row_does_not_refund_its_push_budget() {
        let entry = json!({"title":"title","sections":[{"level":2,"title":"header","blocks":[
            {"kind":"paragraph","spans":[{"kind":"line_break","text":"\n"}]},
            {"kind":"paragraph","spans":[{"kind":"text","text":"body"}]}]}]});
        let build = |mode, limit| {
            let mut out = Article { rows:vec![], styles:vec![Style::default()], actions:vec![],
                first_id:0, limitations:vec![], section_index:SectionIndex::default() };
            Projection { out:&mut out, row_limit:limit }.entry(&entry, None, mode, ITEM_LIMIT)?;
            Ok(out.row_count())
        };
        for (mode, retained) in [(Reading::DefinitionMarks,4), (Reading::Android,3)] {
            assert_eq!(build(mode, 3), Err(RenderError::ItemLimit));
            assert_eq!(build(mode, 4), Ok(retained));
        }
    }

    #[test]
    fn certified_container_children_use_the_ordinary_item_and_row_limits() {
        let child=json!({"kind":"paragraph","spans":[{"kind":"text","text":"See "},
            {"kind":"link","text":"test","target":"Test"}]});
        let entry=json!({"title":"A","sections":[{"title":"B","level":2,"blocks":[{"kind":"container","spans":[],
            "container":{"style":{"width":{"length":{"unit":"em","value":24}},
                "max_width":{"length":{"unit":"percent","value":100}}},"blocks":[child]}}]}]});
        let build=|mode,budget,row_limit| {
            let mut out=Article {rows:vec![],styles:vec![Style::default()],actions:vec![],
                first_id:0,limitations:vec![],section_index:SectionIndex::default()};
            Projection{out:&mut out,row_limit}.entry(&entry,None,mode,budget)?;
            Ok((out.rows.len(),out.actions.len()))
        };
        // Section + original block + child + both spans = 5 source units.
        assert_eq!(build(Reading::DefinitionMarks,2,3),Ok((3,0)));
        assert_eq!(build(Reading::Android,4,4),Err(RenderError::ItemLimit));
        assert_eq!(build(Reading::Android,5,3),Err(RenderError::ItemLimit));
        assert_eq!(build(Reading::Android,5,4),Ok((4,1)));
    }
}
