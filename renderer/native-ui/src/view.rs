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
