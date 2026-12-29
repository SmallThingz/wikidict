use native_ui::{
    dsl::{ActionId, ButtonLabelLayout, Content},
    IRect,
};
use serde_json::Value;
use wikidict_native_ui::{Article, Link, ViewOptions};
use wikidict_web_native_ui::{article_from_decoded, row_window, BridgeError};

#[derive(Debug, PartialEq, Eq)]
enum Visible {
    Text(String),
    Link(String, ActionId),
}

fn page(article: &Article, bounds: IRect, first_row: usize) -> Vec<Visible> {
    let options = ViewOptions { first_row, ..ViewOptions::default() };
    article.with_view(bounds, options, |root| {
        assert_eq!(root.bounds, bounds);
        let Content::Frame { children } = root.content else {
            panic!("expected an article frame");
        };
        let mut previous_bottom = 0;
        children.iter().map(|child| {
            let IRect { left, top, right, bottom } = child.bounds;
            assert!(0 <= left && left < right && right <= bounds.width());
            assert!(previous_bottom <= top && top < bottom && bottom <= bounds.height());
            assert!(bottom - top >= options.row_height, "partial slot in article frame");
            previous_bottom = bottom;
            match &child.content {
                Content::Text { text } => Visible::Text((*text).into()),
                Content::Button { label, action, enabled, label_layout } => {
                    assert_eq!(*label_layout, ButtonLabelLayout::PlatformDefault);
                    assert!(*enabled, "a visible fixture link must be actionable");
                    Visible::Link((*label).into(), *action)
                }
                other => panic!("unexpected node on the Web Text/Button path: {other:?}"),
            }
        }).collect()
    })
}

fn decoded() -> Value {
    serde_json::from_str(include_str!("supplemental-ecole.json")).expect("indexed Web decode entry")
}

#[test]
fn indexed_web_entry_reaches_visible_native_tree_and_pages_without_skips() {
    let article = article_from_decoded(&decoded()).expect("plain supplemental entry is supported");
    let bounds = IRect::new(0, 0, 800, 600);
    let all = row_window(&article, bounds, 0).unwrap();
    assert_eq!(all, 0..3);
    assert_eq!(all.end, article.row_count());
    let full_page = page(&article, bounds, 0);
    assert_eq!(
        full_page,
        [
            Visible::Text("Annexe:école".into()),
            Visible::Text("Supplemental".into()),
            Visible::Text("Annexe:école".into()),
        ],
    );

    let row_height = ViewOptions::default().row_height;
    // A full row plus a trailing partial slot must not consume a second row.
    let clipped = IRect::new(0, 0, 800, 2 * row_height - 1);
    let mut next = 0;
    let mut paged = Vec::new();
    while next < all.end {
        let shown = row_window(&article, clipped, next).unwrap();
        assert_eq!(shown, next..next + 1);
        let visible = page(&article, clipped, next);
        assert_eq!(visible.len(), 1, "clipping hid or leaked a paged row");
        paged.extend(visible);
        next = shown.end;
    }
    assert_eq!(paged, full_page);
    assert!(row_window(&article, clipped, all.end).is_err());
    let unrenderable = IRect::new(0, 0, 800, 1);
    assert!(matches!(
        row_window(&article, unrenderable, 0),
        Err(BridgeError::InvalidPage(_))
    ));
    assert!(page(&article, unrenderable, 0).is_empty());
    assert!(row_window(&article, IRect::new(0, 0, 800, 0), 0).is_err());
}

#[test]
fn indexed_rich_entry_cannot_turn_into_plain_text_or_an_empty_success() {
    // This shared snapshot is also compared against the indexed Web decoder.
    // The numbered definition mixes text and a link and carries a lexical index.
    let rich: Value = serde_json::from_str(include_str!("legacy-abbreviation.json")).unwrap();
    assert_eq!(rich["title"], "Legacy format abbreviation control");
    assert!(matches!(
        article_from_decoded(&rich),
        Err(BridgeError::Unsupported(_))
    ));
}

#[test]
fn unsupported_block_layout_is_not_silently_flattened() {
    let mut rich = decoded();
    // Isolate one semantic difference on an otherwise supported entry.
    rich["presentation_version"] = Value::from("DPRE");
    rich["sections"][0]["blocks"][0]["text_align"] = Value::from("right");
    assert!(matches!(
        article_from_decoded(&rich),
        Err(BridgeError::Unsupported(_))
    ));
}

#[test]
fn malformed_web_entry_is_not_an_unsupported_entry_or_an_empty_article() {
    let mut malformed = decoded();
    malformed["sections"][0]["blocks"][0]["spans"] = Value::Bool(false);
    assert!(matches!(
        article_from_decoded(&malformed),
        Err(error) if !matches!(error, BridgeError::Unsupported(_))
    ));

    let mut invalid_metadata = decoded();
    invalid_metadata["presentation_version"] = Value::Null;
    assert!(matches!(
        article_from_decoded(&invalid_metadata),
        Err(BridgeError::InvalidField("presentation_version"))
    ));
}

#[test]
fn ordinary_link_variations_are_enabled_and_resolve_to_distinct_destinations() {
    // Controlled variations of the neutral decoder span, not captured worker
    // output. Keep the rest of the indexed entry unchanged.
    let mut linked = decoded();
    linked["presentation_version"] = Value::from("DPRF");
    let blocks = linked["sections"][0]["blocks"].as_array_mut().unwrap();
    let mut internal_block = blocks[0].clone();
    let mut external_block = blocks[0].clone();
    let mut internal = internal_block["spans"][0].clone();
    internal["kind"] = Value::from("link");
    internal["text"] = Value::from("Related entry");
    internal["target"] = Value::from("école");
    internal["target_fragment"] = Value::from("French");
    let mut external = internal.clone();
    external.as_object_mut().unwrap().remove("target_fragment");
    external["kind"] = Value::from("external_link");
    external["text"] = Value::from("Source");
    external["target"] = Value::from("https://example.org/source");
    // One standalone link per paragraph: mixing runs would require inline layout.
    internal_block["spans"] = Value::Array(vec![internal]);
    external_block["spans"] = Value::Array(vec![external]);
    blocks.extend([internal_block, external_block]);

    let article = article_from_decoded(&linked).expect("ordinary links must remain actionable");
    let painted = page(&article, IRect::new(0, 0, 800, 600), 0);
    let links: Vec<_> = painted
        .iter()
        .enumerate()
        .filter_map(|(row, node)| match node {
            Visible::Link(label, action) => Some((row, label.as_str(), *action)),
            Visible::Text(_) => None,
        })
        .collect();
    let [(first_row, internal_label, internal_id), (next_row, external_label, external_id)] = links.as_slice() else {
        panic!("expected exactly two visible link buttons: {painted:?}");
    };
    assert_eq!((*internal_label, *external_label), ("Related entry", "Source"));
    assert_ne!(internal_id, external_id);
    assert_eq!(*next_row, *first_row + 1);
    let options = ViewOptions { first_row: *first_row, ..ViewOptions::default() };
    // Exactly one complete row: the next link lacks one pixel of its slot.
    let bounds = IRect::new(0, 0, 800, 2 * options.row_height - 1);
    assert_eq!(page(&article, bounds, options.first_row).as_slice(), &painted[*first_row..*next_row]);
    assert!(article.visible_action(*external_id, bounds, options).is_none());
    assert!(matches!(
        article.visible_action(*internal_id, bounds, options),
        Some(Link::Internal { target: "école", fragment: Some("French") })
    ));
    assert!(matches!(
        article.action(*external_id),
        Some(Link::External { target: "https://example.org/source" })
    ));
    assert!(article.action(ActionId(u32::MAX)).is_none());
}
