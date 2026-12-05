use super::*;
use native_ui::{
    IRect,
    dsl::{ActionId, ButtonLabelLayout, Content, Node, ParagraphAlignment, ParagraphBaseDirection,
        ParagraphDeclaration, ParagraphStyleKey},
    layout::LayoutDirection,
};
use smallthingz_native_ui::reader_actions::arrange;
use std::ops::Range;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum TextMode {
    /// Portable plain labels and actionable buttons.
    #[default]
    Widgets,
    /// Only for hosts that can mount Paragraph. Links remain buttons.
    Paragraphs,
}

#[derive(Clone, Copy, Debug)]
pub struct ViewOptions<'a> {
    pub first_row: usize,
    pub mode: TextMode,
    pub body_px: f32,
    pub heading_px: f32,
    /// Full-width slot budget in layout pixels, not a font measurement.
    /// The host must measure and reject overflow; fitting the slot alone says
    /// nothing about whether all of a long label's glyphs will fit.
    pub row_height: i32,
    pub family: &'a str,
    /// The enclosing layout's start edge when the run does not specify an edge.
    /// This does not force the base direction of its Unicode text.
    pub layout_direction: LayoutDirection,
    pub unsupported_label: &'a str,
}

impl Default for ViewOptions<'_> {
    fn default() -> Self {
        Self { first_row: 0, mode: TextMode::Widgets, body_px: 16.0, heading_px: 24.0,
            row_height: 48, family: "serif", layout_direction: LayoutDirection::LeftToRight,
            unsupported_label: "Unsupported content" }
    }
}

fn positive(px: f32, fallback: f32) -> f32 {
    if px.is_finite() && px > 0.0 { px } else { fallback }
}

fn usable(value: &str) -> bool {
    !value.trim().is_empty() && !value.contains('\0')
}

impl ViewOptions<'_> {
    fn slot_height(self) -> i32 {
        if self.row_height > 0 { self.row_height } else { Self::default().row_height }
    }
}

impl Article {
    /// End-exclusive page of complete allocated slots. If not even one fits,
    /// keep the current position; the host must provide more space to advance.
    pub fn visible_rows(&self, bounds: IRect, options: ViewOptions<'_>) -> Range<usize> {
        let start = options.first_row.min(self.rows.len());
        if bounds.is_empty() { return start..start; }
        let height = bounds.bottom.saturating_sub(bounds.top);
        let capacity = (height / options.slot_height()) as usize;
        start..start.saturating_add(capacity).min(self.rows.len())
    }

    /// Resolve an activation against this mounted page, without rebuilding its nodes.
    /// Delayed input from another article or from a row no longer visible is inert.
    pub fn visible_action(&self, id: ActionId, bounds: IRect, options: ViewOptions<'_>) -> Option<Link<'_>> {
        let link = self.action(id)?;
        self.rows[self.visible_rows(bounds, options)].iter()
            .any(|r| r.kind == RowKind::Link(id.0))
            .then_some(link)
    }

    /// The frame borrows only for the callback. Its children are in logical
    /// article order and their bounds are relative to the frame, not the window.
    pub fn with_view<R>(&self, bounds: IRect, options: ViewOptions<'_>, f: impl FnOnce(Node<'_>) -> R) -> R {
        self.with_row_nodes(bounds, options, |children| f(Node {
            bounds, background: None, content: Content::Frame { children: &children },
        }))
    }

    pub(super) fn with_row_nodes<R>(&self, bounds: IRect, options: ViewOptions<'_>,
        f: impl FnOnce(Vec<Node<'_>>) -> R) -> R {
        let rows = &self.rows[self.visible_rows(bounds, options)];
        if rows.is_empty() {
            return f(Vec::new());
        }
        let width = bounds.right.saturating_sub(bounds.left);
        let slot = options.slot_height();
        // arrange's wrap test uses saturating addition. At MAX use the last
        // distinguishable width for the solver; the painted slot is full width.
        let solver_width = width.min(i32::MAX - 1);
        let mut cells = Vec::with_capacity(rows.len() * 2);
        for _ in rows { cells.extend_from_slice(&[solver_width, slot]); }
        arrange(solver_width, slot, false, -1, &mut cells);

        let defaults = ViewOptions::default();
        let omission = if usable(options.unsupported_label) { options.unsupported_label } else { defaults.unsupported_label };
        let mut paragraphs = Vec::new();
        if options.mode == TextMode::Paragraphs {
            let body = positive(options.body_px, defaults.body_px);
            let heading = positive(options.heading_px, defaults.heading_px);
            let fallback = if usable(options.family) { options.family } else { defaults.family };
            for row in rows.iter().filter(|r| matches!(r.kind, RowKind::Text)) {
                let style = &self.styles[row.style];
                let context = if row.level == 0 { body } else { heading };
                let px = match style.basis {
                    Basis::Context => context * style.scale,
                    Basis::NormalBody => body * style.scale,
                    Basis::CssPx => style.scale,
                };
                let family = style.family.as_deref().filter(|s| usable(s)).unwrap_or(fallback);
                let layout = match style.direction {
                    ParagraphBaseDirection::Rtl => LayoutDirection::RightToLeft,
                    ParagraphBaseDirection::Ltr => LayoutDirection::LeftToRight,
                    ParagraphBaseDirection::Auto => options.layout_direction,
                };
                paragraphs.push(ParagraphDeclaration::new(&row.text,
                    ParagraphStyleKey { family, size_px: positive(px, context), language: &style.language },
                    ParagraphAlignment::Start, layout, style.direction));
            }
        }
        let mut paragraphs = paragraphs.iter();
        let children: Vec<_> = rows.iter().zip(cells.chunks_exact(2)).map(|(row, xy)| {
            let content = match row.kind {
                RowKind::Text if options.mode == TextMode::Paragraphs => Content::Paragraph {
                    paragraph: paragraphs.next().expect("one declaration per visible text row"),
                },
                RowKind::Text => Content::Text { text: &row.text },
                RowKind::Link(id) => Content::Button { label: &row.text, action: ActionId(id),
                    enabled: true, label_layout: ButtonLabelLayout::PlatformDefault },
                RowKind::Omission => Content::Text { text: omission },
                RowKind::Blank => Content::Text { text: "" },
            };
            Node { bounds: IRect::from_xywh(xy[0], xy[1], width, slot), background: None, content }
        }).collect();
        f(children)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{Value, json};

    fn entry() -> Value {
        let mut lookup: Value = serde_json::from_str(include_str!(
            "../../src/frontend/testdata/mg207-ti-akan-results.json"
        )).unwrap();
        lookup["entries"][0].take()
    }

    #[test]
    fn only_complete_slots_are_admitted_and_children_are_frame_local() {
        let article = Article::from_entry(&entry()).unwrap();
        let opts = ViewOptions { first_row: 1, row_height: 0, ..Default::default() };
        for (width, height, count) in [(0, 96, 0), (2, 0, 0), (2, 1, 0), (2, 47, 0),
            (2, 48, 1), (2, 95, 1), (2, 96, 2), (i32::MAX, 96, 2)] {
            let left = if width == i32::MAX { 0 } else { 17 };
            let bounds = IRect::from_xywh(left, -13, width, height);
            assert_eq!(article.visible_rows(bounds, opts), 1..1 + count);
            article.with_view(bounds, opts, |root| {
                assert_eq!(root.bounds, bounds);
                let Content::Frame { children } = root.content else { panic!("expected frame") };
                assert_eq!(children.len(), count);
                for (i, child) in children.iter().enumerate() {
                    assert_eq!(child.bounds, IRect::from_xywh(0, i as i32 * 48, width, 48));
                }
            });
        }
    }

    #[test]
    fn rtl_prose_keeps_logical_text_and_both_modes_keep_platform_buttons() {
        // Controlled typography mutation of one ordinary text span. This checks
        // the declaration, not the face chosen by a host or shaped glyph order.
        let mut input = entry();
        let prose = &mut input["sections"][3]["blocks"][2]["spans"][0];
        let logical = "עברית (12) ABC";
        prose["text"] = json!(logical);
        prose["language"] = json!("he");
        prose["direction"] = json!("rtl");
        prose["font_scale"] = json!(19);
        prose["font_scale_basis"] = json!("css_px");
        let article = Article::from_entry(&input).unwrap();
        for mode in [TextMode::Widgets, TextMode::Paragraphs] {
            let opts = ViewOptions { mode, family: "Noto Serif Hebrew", ..Default::default() };
            article.with_view(IRect::new(0, 0, 640, 8192), opts, |root| {
                let Content::Frame { children } = root.content else { panic!("expected frame") };
                let (mut saw_text, mut saw_link) = (false, false);
                for child in children {
                    match &child.content {
                        Content::Paragraph { paragraph } if paragraph.text.contains(logical) => {
                            assert_eq!(mode, TextMode::Paragraphs);
                            assert_eq!(paragraph.base_direction, ParagraphBaseDirection::Rtl);
                            assert_eq!(paragraph.layout_direction, LayoutDirection::RightToLeft);
                            assert_eq!(paragraph.style.language, "he");
                            assert_eq!(paragraph.style.size_px, 19.0);
                            assert_eq!(paragraph.style.family, opts.family);
                            saw_text = true;
                        }
                        Content::Text { text } if text.contains(logical) => {
                            assert_eq!(mode, TextMode::Widgets);
                            saw_text = true;
                        }
                        Content::Button { label, enabled, label_layout, .. } => {
                            assert!(*enabled);
                            assert_eq!(*label_layout, ButtonLabelLayout::PlatformDefault);
                            saw_link |= *label == "ampahany";
                        }
                        _ => {}
                    }
                }
                assert!(saw_text && saw_link);
            });
        }
    }
}
