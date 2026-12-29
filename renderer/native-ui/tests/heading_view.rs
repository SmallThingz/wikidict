//! Logical heading bindings in the actual callback tree, not focus or mount receipts.
use native_ui::{IRect, dsl::{ActionId, Content, Node}};
use serde_json::{Value, json};
use std::ptr;
use wikidict_native_ui::{Article, Limitation, Link, SectionDestination, SectionResolution, TextMode, ViewOptions};

const LI: &str = include_str!("../../../compiler/src/encoder/li-medisch-reader.json");
const BEW: &str = include_str!("../../../desktop/tests/fixtures/bew-pisany/lookup.expected.json");
const WIDTH: i32 = 317;
const SLOT: i32 = 31;

fn entry(capture: &str) -> Value {
    let mut lookup: Value = serde_json::from_str(capture).unwrap();
    lookup["entries"][0].take()
}

fn found<'a>(a: &'a Article, id: &str) -> SectionDestination<'a> {
    let SectionResolution::Found(d) = a.section_destination(id) else { panic!("missing {id}") };
    d
}

fn page(first_row: usize, count: usize) -> (IRect, ViewOptions<'static>) {
    // Neither the window origin nor a partial last slot belongs in a child's bounds.
    (IRect::from_xywh(19, 37, WIDTH, count as i32 * SLOT + SLOT - 1),
     ViewOptions { first_row, row_height: SLOT, ..Default::default() })
}

fn children<'a>(n: &Node<'a>) -> &'a [Node<'a>] {
    let Content::Frame { children } = &n.content else { panic!("expected a frame") };
    *children
}

fn leaf<'a>(n: &Node<'a>) -> (&'a str, Option<ActionId>) {
    match &n.content {
        Content::Text { text } => (*text, None),
        Content::Button { label, action, enabled: true, .. } => (*label, Some(*action)),
        other => panic!("not an ordinary widget leaf: {other:?}"),
    }
}

fn flat(a: &Article, bounds: IRect, opts: ViewOptions<'_>) -> Vec<(IRect, String, Option<ActionId>)> {
    a.with_view(bounds, opts, |root| children(&root).iter().map(|n| {
        let (text, id) = leaf(n);
        (n.bounds, text.to_owned(), id)
    }).collect())
}

#[test]
fn li_empty_section_binds_its_actual_title_and_preserves_both_outgoing_actions() {
    let input = entry(LI);
    assert!(input["sections"][2]["blocks"].as_array().unwrap().is_empty());
    let a = Article::from_entry(&input).unwrap();
    let d = found(&a, "Bieveugelik naamwaord");
    assert_eq!((d.section(), d.level(), d.id()), (2, 3, "Bieveugelik_naamwaord"));
    assert_eq!(d.end_row(), d.first_row() + 1);
    assert!(a.has_only_section_destinations());
    assert!(a.limitations().contains(&Limitation::Table)); // Section coverage is not table support.

    let (bounds, opts) = page(0, a.row_count());
    let baseline = flat(&a, bounds, opts);
    a.with_heading_view(bounds, opts, |root, bindings| {
        assert_eq!(root.bounds, bounds);
        let nodes = children(root);
        let mut owners = bindings.iter().filter(|b| b.destination == d);
        let b = owners.next().unwrap();
        assert!(owners.next().is_none() && b.destination.belongs_to(&a));
        assert!(nodes.iter().any(|n| ptr::eq(n, b.node)));
        let &[(row, part)] = b.parts else { panic!("expected a single title leaf") };
        assert_eq!(row, d.first_row());
        assert!(ptr::eq(part, b.node));
        assert_eq!(b.node.bounds, baseline[row].0);
        assert_eq!(leaf(part), ("Bieveugelik naamwaord", None));

        let outgoing: Vec<_> = nodes.iter().filter_map(|n| match &n.content {
            Content::Button { label, action, enabled: true, .. } if matches!(*label, "[↑" | "]") =>
                Some((*label, *action, n.bounds)),
            _ => None,
        }).collect();
        let [("[↑", first, _), ("]", second, _)] = outgoing.as_slice() else { panic!("lost split ↑ occurrence") };
        assert_ne!(first, second);
        for (label, id, rect) in outgoing {
            assert!(baseline.iter().any(|(r, s, old)| *r == rect && s == label && *old == Some(id)));
            let link = a.visible_action(id, bounds, opts).unwrap();
            assert_eq!(link, Link::Internal { target: "#Bieveugelik naamwaord", fragment: None });
            assert_eq!(a.local_section_destination(link), Some(SectionResolution::Found(d)));
        }
    });
}

#[test]
fn bew_complete_companion_has_one_owner_and_five_ordered_group_relative_parts() {
    let a = Article::from_entry(&entry(BEW)).unwrap();
    let d = found(&a, "pisany_[pl]");
    assert_eq!(found(&a, "pisany_.5Bpl.5D"), d);
    assert_eq!((d.section(), d.level(), d.end_row() - d.first_row()), (1, 3, 5));
    assert!(!a.has_only_section_destinations()); // Section 0 is a folded, nonlinked styled heading.
    let (bounds, opts) = page(d.first_row() - 1, 7);
    let baseline = flat(&a, bounds, opts);
    a.with_heading_view(bounds, opts, |root, bindings| {
        assert_eq!(root.bounds, bounds);
        let [binding] = bindings else { panic!("expected one owner, not one binding per alias") };
        assert_eq!(binding.destination, d);
        let [before, group, after] = children(root) else { panic!("expected one grouped heading between neighbors") };
        assert_eq!((leaf(before), leaf(after)), (("Basa Pol", None), ("pi‧sa‧ny", None)));
        assert_eq!((before.bounds, after.bounds), (baseline[0].0, baseline[6].0));
        assert!(ptr::eq(binding.node, group));
        assert_eq!(group.bounds, IRect::from_xywh(0, SLOT, WIDTH, 5 * SLOT));
        let actual = children(group);
        assert_eq!((binding.parts.len(), actual.len()), (5, 5));
        for (i, caption) in ["pisany", " ", "[", "pl", "]"].into_iter().enumerate() {
            let (row, part) = binding.parts[i];
            assert_eq!(row, d.first_row() + i);
            assert!(ptr::eq(part, &actual[i]));
            assert_eq!(part.bounds, IRect::from_xywh(0, i as i32 * SLOT, WIDTH, SLOT));
            let (text, id) = leaf(part);
            assert_eq!((text, id), (caption, baseline[1 + i].2));
            if i == 3 {
                assert_eq!(a.visible_action(id.unwrap(), bounds, opts),
                    Some(Link::Internal { target: "pl:pisany", fragment: None }));
            } else {
                assert!(id.is_none());
            }
        }
    });
}

#[test]
fn bew_partial_or_offpage_companion_stays_flat_and_unbound() {
    let a = Article::from_entry(&entry(BEW)).unwrap();
    let d = found(&a, "pisany_[pl]");
    for (first, count) in [(d.first_row(), 4), (d.first_row() + 1, 4), (d.end_row(), 1)] {
        let (bounds, opts) = page(first, count);
        let baseline = flat(&a, bounds, opts);
        a.with_heading_view(bounds, opts, |root, bindings| {
            assert!(bindings.is_empty());
            let nodes = children(root);
            assert_eq!(nodes.len(), count);
            for (n, (rect, text, id)) in nodes.iter().zip(&baseline) {
                assert_eq!(n.bounds, *rect);
                assert_eq!(leaf(n), (text.as_str(), *id));
            }
        });
    }
}

#[test]
fn single_button_companion_keeps_the_source_action_inside_a_dedicated_frame() {
    let e = json!({"title":"control","sections":[{"title":"go","level":3,"anchor":"owner",
        "blocks":[{"kind":"heading","level":3,"anchor":"owner",
            "spans":[{"kind":"link","text":"go","target":"target#raw","target_fragment":""}]}]}]});
    let a = Article::from_entry(&e).unwrap();
    let d = found(&a, "owner");
    let (bounds, opts) = page(d.first_row(), 1);
    let original = flat(&a, bounds, opts)[0].2.unwrap();
    a.with_heading_view(bounds, opts, |root, bindings| {
        let [group] = children(root) else { panic!("expected a dedicated frame") };
        let [button] = children(group) else { panic!("expected the original button") };
        let [b] = bindings else { panic!("expected one binding") };
        let &[(row, part)] = b.parts else { panic!("expected one part") };
        assert_eq!(b.destination, d);
        assert_eq!(row, d.first_row());
        assert!(ptr::eq(b.node, group) && ptr::eq(part, button));
        assert!(!ptr::eq(b.node, part));
        assert_eq!(leaf(button), ("go", Some(original)));
        assert_eq!(a.visible_action(original, bounds, opts), Some(Link::Internal {
            target: "target#raw", fragment: Some(""),
        }));
    });
}

#[test]
fn section_only_coverage_rejects_zero_unknown_extra_note_and_colliding_owners() {
    fn check(input: &Value, only: bool, expected: &[usize]) {
        let a = Article::from_entry(input).unwrap();
        assert_eq!(a.has_only_section_destinations(), only);
        let (bounds, opts) = page(0, a.row_count());
        a.with_heading_view(bounds, opts, |_, bindings| {
            let owners: Vec<_> = bindings.iter().map(|b| b.destination.section()).collect();
            assert_eq!(owners.as_slice(), expected);
        });
    }

    let zero = json!({"title":"no IDs","sections":[{"title":"Title only","level":2,"blocks":[]}]});
    check(&zero, false, &[]);

    let known = json!({"title":"control","sections":[{"title":"One","level":2,
        "anchor":"known","anchor_fallback":"alias","blocks":[]}]});
    check(&known, true, &[0]); // Two spellings, one proved owner.
    let mut unknown = known.clone();
    unknown["unexamined_owner"] = json!({"id":"known"});
    check(&unknown, false, &[]); // The census cannot exclude a collision.

    let mut extra = known.clone();
    extra["sections"][0]["blocks"] = json!([{"kind":"definition","anchor":"sense:_Q1",
        "depth":1,"list_path":"#","number":"1","spans":[{"kind":"text","text":"definition"}]}]);
    check(&extra, false, &[0]); // A distinct non-section destination remains unsupported.

    let mut note = known.clone();
    note["references"] = json!([{"kind":"note","number":1,"group_number":1,"spans":[]}]);
    check(&note, false, &[0]); // Generated note destinations are not ordinary section IDs.

    let mut duplicate = known;
    duplicate["sections"].as_array_mut().unwrap().push(json!({
        "title":"Two","level":3,"anchor":"known","blocks":[]}));
    // The unambiguous "alias" still binds section 0; the colliding "known" cannot
    // certify either section, nor can the surviving alias certify the entire entry.
    check(&duplicate, false, &[0]);
}

#[test]
fn paragraph_leaf_identity_is_page_local_but_destination_coverage_is_article_wide() {
    let original = entry(LI);
    let heading_row = found(&Article::from_entry(&original).unwrap(), "Bieveugelik_naamwaord").first_row();
    let (bounds, opts) = page(heading_row, 1);
    let opts = ViewOptions { mode: TextMode::Paragraphs, heading_px: 27.0, ..opts };

    // These changes are all below the one-row page. A known non-section owner
    // defeats article-wide coverage but does not revoke this heading. An unseen
    // owner could collide with it, so an incomplete census must revoke the binding.
    let mut blocked = original.clone();
    let definition = &mut blocked["sections"][6]["blocks"][1];
    definition["depth"] = json!(1);
    definition["anchor"] = json!("sense:_Q1");
    let mut note = original.clone();
    note["references"] = json!([{"kind":"note","number":1,"group_number":1,"spans":[]}]);
    let mut incomplete = original;
    incomplete["sections"][4]["blocks"][0]["table"]["unexamined_owner"] = json!({"id":"Bieveugelik_naamwaord"});

    for (input, unsupported_id, keep) in [
        (blocked, "sense:_Q1", true), (note, "reference-1", true), (incomplete, "Bieveugelik_naamwaord", false),
    ] {
        let a = Article::from_entry(&input).unwrap();
        assert!(!a.has_only_section_destinations());
        assert_eq!(a.section_destination(unsupported_id), SectionResolution::Unsupported);
        a.with_heading_view(bounds, opts, |root, bindings| {
            let [actual] = children(root) else { panic!("expected only the visible heading") };
            let Content::Paragraph { paragraph } = &actual.content else { panic!("not a Paragraphs-mode leaf") };
            assert_eq!(paragraph.text, "Bieveugelik naamwaord");
            assert_eq!(paragraph.style.size_px, 27.0);
            if keep {
                let [b] = bindings else { panic!("off-page owner hid a known heading") };
                assert_eq!(b.destination, found(&a, "Bieveugelik_naamwaord"));
                let &[(row, part)] = b.parts else { panic!("expected one paragraph part") };
                assert_eq!(row, heading_row);
                assert!(ptr::eq(actual, b.node) && ptr::eq(actual, part));
            } else {
                assert!(bindings.is_empty(), "an incomplete witness granted a binding");
            }
        });
    }
}
