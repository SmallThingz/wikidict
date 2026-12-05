use native_ui::{dsl::{ActionId, ButtonLabelLayout, Content, Node}, IRect};
use serde_json::Value;
use wikidict_native_ui::{Article, Limitation, Link, ViewOptions};

const AKAN: &str = include_str!("../../src/frontend/testdata/mg207-ti-akan-results.json");
const MANAGER: &str = include_str!("../../src/frontend/testdata/pl144-manager-results.json");
const FULL: IRect = IRect::new(0, 0, 640, 8192);

fn entry(capture: &str) -> Value {
    let mut envelope: Value = serde_json::from_str(capture).unwrap();
    envelope["entries"][0].take()
}

type Leaf = (String, Option<ActionId>);

fn page(article: &Article, bounds: IRect, options: ViewOptions<'_>) -> Vec<Leaf> {
    article.with_view(bounds, options, |node: Node<'_>| {
        assert_eq!(node.bounds, bounds);
        let Content::Frame { children } = node.content else { panic!("expected article frame") };
        let mut bottom = 0;
        children.iter().map(|row| {
            let r = row.bounds; // Relative to the frame, even when the frame is offset.
            assert!(!r.is_empty() && 0 <= r.left && bottom <= r.top);
            assert!(r.right <= bounds.width() && r.bottom <= bounds.height());
            bottom = r.bottom;
            match &row.content {
                Content::Text { text } => ((*text).to_owned(), None),
                Content::Button { label, action, enabled: true, label_layout } => {
                    assert_eq!(*label_layout, ButtonLabelLayout::PlatformDefault);
                    ((*label).to_owned(), Some(*action))
                }
                other => panic!("unexpected baseline row: {other:?}"),
            }
        }).collect()
    })
}

fn button(rows: &[Leaf], label: &str) -> ActionId {
    rows.iter().filter(|(s, _)| s == label).find_map(|(_, id)| *id)
        .unwrap_or_else(|| panic!("missing Button {label:?}"))
}

#[test]
fn captured_rich_heading_owns_its_link_without_a_duplicate_section_label() {
    let a = Article::from_entry(&entry(include_str!(
        "../../../desktop/tests/fixtures/bew-pisany/lookup.expected.json"
    ))).unwrap();
    let rows = page(&a, FULL, ViewOptions::default());
    assert_eq!(rows.iter().filter(|(s, _)| s == "Basa Pol").count(), 1);
    assert!(!rows.iter().any(|(s, _)| s == "pisany [pl]"));
    assert_eq!(a.action(button(&rows, "pl")), Some(Link::Internal { target: "pl:pisany", fragment: None }));
    assert!(rows.iter().any(|(s, id)| s == "pi‧sa‧ny" && id.is_none()));
    assert!(a.limitations().contains(&Limitation::Typography));
}

#[test]
fn akan_definition_preserves_reading_order_and_link_identity() {
    let mut e = entry(AKAN);
    // Change only fragment presence on two captured links, not their captions or targets.
    let spans = &mut e["sections"][3]["blocks"][2]["spans"];
    spans[1]["target_fragment"] = Value::Null;
    spans[3]["target_fragment"] = Value::String(String::new());
    let a = Article::from_entry(&e).unwrap();
    let rows = page(&a, FULL, ViewOptions::default());
    let i = rows.iter().position(|(s, id)| id.is_none() && s.trim_end().ends_with("lohany amin'ny")).unwrap();
    let [(left, Some(first)), (middle, None), (right, Some(second))] = &rows[i + 1..i + 4] else {
        panic!("expected Button, Text, Button after the definition prefix")
    };
    assert_eq!((left.as_str(), middle.trim(), right.as_str()), ("ampahany", "amin'ny", "vatana"));
    assert_eq!(a.action(*first), Some(Link::Internal { target: "ampahany", fragment: None }));
    assert_eq!(a.action(*second), Some(Link::Internal { target: "vatana", fragment: Some("") }));

    // The same visible word occurs as inert headword text and as a citation button.
    assert!(rows.iter().any(|(s, id)| s == "ti" && id.is_none()));
    assert_eq!(a.action(button(&rows, "ti")), Some(Link::External { target: "https://en.wiktionary.org/wiki/ti" }));
}

#[test]
fn manager_reports_unsupported_tables_without_minting_cell_actions() {
    let e = entry(MANAGER);
    assert_eq!(e["sections"][0]["blocks"][0]["table"]["rows"][0]["cells"][1]["spans"][0]["target"], "Portal:Jidysz");
    let a = Article::from_entry(&e).unwrap();
    assert!(a.limitations().contains(&Limitation::Table));
    let opts = ViewOptions { unsupported_label: "omitted table", ..Default::default() };
    let rows = page(&a, FULL, opts);
    let sections: Vec<_> = rows.iter().filter(|(_, id)| id.is_none())
        .map(|(s, _)| s.as_str())
        .filter(|s| matches!(*s, "struktura" | "tłumaczenia interfejsu") || *s == opts.unsupported_label)
        .collect();
    assert_eq!(sections, ["struktura", opts.unsupported_label, "tłumaczenia interfejsu", opts.unsupported_label]);
    assert!(!rows.iter().filter_map(|(_, id)| *id).any(|id|
        matches!(a.action(id), Some(Link::Internal { target: "Portal:Jidysz", .. }))));
    let label = "Portal:Jidysz/pl/mainpage"; // Ordinary paragraph after the second table.
    assert_eq!(a.action(button(&rows, label)), Some(Link::Internal { target: label, fragment: None }));
}

#[test]
fn offset_pages_contain_only_complete_row_slots() {
    let a = Article::from_entry(&entry(AKAN)).unwrap();
    let all = page(&a, FULL, ViewOptions::default());
    assert_eq!(all.len(), a.row_count());
    assert_eq!(ViewOptions::default().row_height, 48);
    let bounds = IRect::from_xywh(47, 131, 640, 97); // Two slots and a one-pixel remainder.
    for first_row in (0..all.len()).step_by(2) {
        let options = ViewOptions { first_row, ..Default::default() };
        let expected = first_row..(first_row + 2).min(all.len());
        assert_eq!(a.visible_rows(bounds, options), expected);
        assert_eq!(page(&a, bounds, options), all[expected]);
    }
    for row_height in [48, 0, -1] {
        let options = ViewOptions { first_row: 2, row_height, ..Default::default() };
        let tiny = IRect::from_xywh(47, 131, 640, 1);
        assert_eq!(a.visible_rows(tiny, options), 2..2);
        assert!(page(&a, tiny, options).is_empty());
        assert_eq!(a.visible_rows(bounds, options), 2..4);
    }
}
