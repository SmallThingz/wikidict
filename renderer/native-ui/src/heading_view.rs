//! Actual declarations for the complete authored headings on a single page.
use super::{Article, SectionDestination, ViewOptions};
use native_ui::{IRect, dsl::{Content, Node}};

/// Borrows exactly the declarations passed to the callback. Not a mount or focus receipt.
pub struct HeadingBinding<'a, 'tree> {
    pub destination: SectionDestination<'a>,
    pub node: &'a Node<'tree>,
    pub parts: &'a [(usize, &'a Node<'tree>)],
}

impl Article {
    /// Like with_view, but a complete multi-row heading or single heading button is
    /// enclosed by its own frame. A partial heading keeps its rows and has no binding.
    pub fn with_heading_view<R>(&self, bounds: IRect, options: ViewOptions<'_>,
        f: impl FnOnce(&Node<'_>, &[HeadingBinding<'_, '_>]) -> R) -> R {
        let page = self.visible_rows(bounds, options);
        self.with_row_nodes(bounds, options, |rows| {
            let mut headings = self.headings_on(page.clone()).peekable();
            if headings.peek().is_none() {
                return f(&Node { bounds, background: None, content: Content::Frame { children: &rows } }, &[]);
            }
            let mut children = Vec::with_capacity(rows.len());
            let mut rows = rows.into_iter();
            let mut grouped = Vec::new();
            let mut groups = Vec::new();
            let mut anchors = Vec::new();
            let mut cursor = page.start;
            for d in headings {
                children.extend(rows.by_ref().take(d.first_row() - cursor));
                let first = rows.next().expect("complete source heading");
                let extra = d.end_row() - d.first_row() - 1;
                let slot = children.len();
                anchors.push((slot, d));
                if extra == 0 && !matches!(first.content, Content::Button { .. }) {
                    children.push(first);
                } else {
                    let start = grouped.len();
                    let mut frame = first.bounds;
                    // Row nodes are full-width, ordered vertical slots in page-local coordinates.
                    for mut n in std::iter::once(first).chain(rows.by_ref().take(extra)) {
                        frame.bottom = n.bounds.bottom;
                        n.bounds = IRect::new(n.bounds.left - frame.left, n.bounds.top - frame.top,
                            n.bounds.right - frame.left, n.bounds.bottom - frame.top);
                        grouped.push(n);
                    }
                    groups.push((slot, start..grouped.len()));
                    children.push(Node { bounds: frame, background: None, content: Content::Frame { children: &[] } });
                }
                cursor = d.end_row();
            }
            children.extend(rows);
            for (slot, range) in groups { children[slot].content = Content::Frame { children: &grouped[range] }; }

            // Take addresses only after children and grouped have reached their final locations.
            let mut parts = Vec::new();
            for &(slot,d) in &anchors {
                let n = &children[slot];
                let leaves = match n.content {
                    Content::Frame { children } => children,
                    _ => std::slice::from_ref(n),
                };
                parts.extend((d.first_row()..d.end_row()).zip(leaves));
            }
            let mut parts = parts.as_slice();
            let bindings: Vec<_> = anchors.into_iter().map(|(slot,d)| {
                let (these, rest) = parts.split_at(d.end_row() - d.first_row());
                parts = rest;
                HeadingBinding { destination: d, node: &children[slot], parts: these }
            }).collect();
            f(&Node { bounds, background: None, content: Content::Frame { children: &children } }, &bindings)
        })
    }
}
