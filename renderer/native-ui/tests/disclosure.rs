//! Placed native-ui declarations and receiver state only. No backend is mounted.
use std::cell::{Cell, RefCell};

use native_ui::{
    IRect,
    dsl::{ActionId, ButtonLabelLayout, Content, Node},
    layout::LayoutDirection::RightToLeft,
};
use serde_json::{Value, json};
use wikidict_native_ui::{
    Link,
    disclosure::{DisclosureArticle, DisclosureState, Error, MeasurePart, Proposal, SectionAction},
};

const OVERVIEW: &str = "Dulmar";
const NARROW: IRect = IRect::new(17, 31, 198, 190);
const WIDE: IRect = IRect::new(9, 83, 351, 270);

// Authored, portable original-shape control, not a decoder capture.
fn portable() -> Value {
    json!({"kind":"language","title":"ilmo","language":"Unclassified","presentation_version":"DPR2",
        "display_title":[],"preamble_spans":[],"organization":{"lexemes":[],"other_sections":[0]},
        "sections":[{"title":"Unclassified","level":2,"blocks":[{"kind":"paragraph","spans":[
            {"kind":"link","text":"cunug","target":"cunug","trail":""}]}]}]})
}

fn button(n: &Node<'_>, caption: &str) -> ActionId {
    let Content::Button { label, action, enabled: true, label_layout: ButtonLabelLayout::PlatformDefault }
        = n.content else { panic!("expected enabled platform button: {:?}", n.content) };
    assert_eq!(label, caption);
    action
}

fn cunug() -> Option<SectionAction<'static>> {
    Some(SectionAction::Link(Link::Internal { target: "cunug", fragment: None }))
}

// Inspect the two stock slots and the actual reveal leaves; no inferred flat-row actions.
fn placed(a: &DisclosureArticle, s: &DisclosureState, p: Proposal, bounds: IRect)
    -> (ActionId, Option<ActionId>)
{
    let w = bounds.width();
    let (ht, hr) = if w == NARROW.width() { (23, 47) } else { (19, 29) };
    let mut calls = Vec::new();
    let ids = a.with_section(p, bounds, OVERVIEW, RightToLeft, |q| s.pending(q), |part, n, width| {
        assert_eq!(width, w);
        calls.push((part, button(n, match part {
            MeasurePart::Toggle => OVERVIEW,
            MeasurePart::BodyRow(2) => "cunug",
            _ => panic!("non-body row measured: {part:?}"),
        })));
        Some(if part == MeasurePart::Toggle { ht } else { hr })
    }, |section| {
        let body_h = if p.expanded() { hr } else { 0 };
        assert_eq!(section.bounds, IRect::from_xywh(bounds.left, bounds.top, w, ht + body_h));
        let Content::PassThroughFrame { children: [toggle, reveal] } = section.content
            else { panic!("expected stock placed toggle and reveal") };
        assert_eq!(toggle.bounds, IRect::from_xywh(0, 0, w, ht));
        assert_eq!(reveal.bounds, IRect::from_xywh(0, ht, w, body_h));
        let toggle_id = button(toggle, OVERVIEW);
        let Content::PassThroughFrame { children } = reveal.content else { panic!("opaque reveal") };
        let link = match (p.expanded(), children) {
            (false, []) => None,
            (true, [n]) => {
                assert_eq!(n.bounds, IRect::from_xywh(0, 0, w, hr));
                let id = button(n, "cunug");
                assert_ne!(id, toggle_id);
                Some(id)
            }
            _ => panic!("wrong reveal contents: {children:?}"),
        };
        (toggle_id, link)
    }).unwrap();
    let mut expected = vec![(MeasurePart::Toggle, ids.0)];
    if let Some(link) = ids.1 { expected.push((MeasurePart::BodyRow(2), link)); }
    assert_eq!(calls, expected); // Collapsed rows are retired, not just invisible or unclickable.
    ids
}

fn check_ilmo(entry: &Value) {
    let (a, mut s) = DisclosureArticle::from_entry(entry, true).unwrap();
    assert_eq!((a.title(), a.language()), ("ilmo", "Unclassified"));
    assert!(!s.expanded());
    assert_eq!(s.current(), None);

    let initial = s.layout().unwrap();
    let (toggle, absent) = placed(&a, &s, initial, NARROW);
    assert_eq!(absent, None);
    let closed = s.installed(initial).unwrap();
    assert_eq!(a.action(&s, closed, toggle), Some(SectionAction::Toggle));

    let open = s.toggle(closed, toggle).unwrap();
    assert!(open.expanded() && !s.expanded());
    assert_eq!(a.action(&s, closed, toggle), None);
    let (same, link) = placed(&a, &s, open, NARROW);
    let link = link.unwrap();
    assert_eq!(same, toggle);
    let g1 = s.installed(open).unwrap();
    assert!(s.expanded());
    assert_eq!(a.action(&s, g1, link), cunug());
    assert!(s.toggle(g1, link).is_none()); // A reading action cannot toggle the section.

    let resize = s.layout().unwrap();
    assert!(resize.expanded() && s.expanded());
    assert_eq!(a.action(&s, g1, link), None);
    assert_eq!(placed(&a, &s, resize, WIDE), (toggle, Some(link)));
    let g2 = s.installed(resize).unwrap();
    assert_ne!(g1, g2);
    assert_eq!(a.action(&s, g1, link), None);
    assert_eq!(a.action(&s, g2, link), cunug());
    assert!(s.toggle(g1, toggle).is_none());

    let hide = s.toggle(g2, toggle).unwrap();
    assert_eq!(placed(&a, &s, hide, WIDE), (toggle, None));
    let g3 = s.installed(hide).unwrap();
    assert!(!s.expanded());
    assert_eq!(a.action(&s, g2, link), None);
    assert_eq!(a.action(&s, g3, link), None);
    assert_eq!(a.action(&s, g3, toggle), Some(SectionAction::Toggle));
}

#[test]
fn portable_ilmo_shape_and_optional_external_read_entry() {
    check_ilmo(&portable());
    // Optional *additional* input, never replaced by the authored control. Coordinator supplies
    // the full stock readEntry result for ilmo from desktop/web/native-ui/tests/ilmo-cunug.wikblb.
    if let Some(path) = std::env::var_os("WIKIDICT_DISCLOSURE_ENTRY") {
        let bytes = std::fs::read(&path).expect("requested readEntry file must be readable");
        let e: Value = serde_json::from_slice(&bytes).expect("requested full readEntry object");
        assert_eq!(e["navigation_context"], "so");
        assert_eq!(e["source_title"], "ilmo");
        assert_eq!(e["sections"][0]["blocks"][0]["spans"][0]["target"], "cunug");
        check_ilmo(&e);
    } else {
        eprintln!("WIKIDICT_DISCLOSURE_ENTRY unset: only the portable control was checked");
    }
}

#[test]
fn failed_resize_cannot_install_a_partial_reveal_or_restore_actions() {
    for row_height in [None, Some(0), Some(WIDE.height())] {
        let (a, mut s) = DisclosureArticle::from_entry(&portable(), false).unwrap();
        let p = s.layout().unwrap();
        let (toggle, link) = placed(&a, &s, p, NARROW);
        let link = link.unwrap();
        let old = s.installed(p).unwrap();
        let resizing = s.layout().unwrap();
        let error = a.with_section(resizing, WIDE, OVERVIEW, RightToLeft, |q| s.pending(q),
            |part, _, _| match part { MeasurePart::Toggle => Some(19), MeasurePart::BodyRow(_) => row_height },
            |_| panic!("partially fitted link must not be offered for installation"));
        assert_eq!(error, Err::<(), _>(Error::Layout));
        assert!(s.toggle_refused_unchanged(resizing).is_none()); // Not a toggle refusal.
        s.failed(resizing);
        assert!(s.installed(resizing).is_none());
        assert!(s.current().is_none());
        assert_eq!(a.action(&s, old, link), None);
        assert!(s.toggle(old, toggle).is_none());
    }
}

#[test]
fn refused_collapse_republishes_only_unchanged_state_with_a_fresh_receiver() {
    let (a, mut s) = DisclosureArticle::from_entry(&portable(), false).unwrap();
    let p = s.layout().unwrap();
    let (toggle, link) = placed(&a, &s, p, WIDE);
    let link = link.unwrap();
    let original = s.installed(p).unwrap();
    let hide = s.toggle(original, toggle).unwrap();
    assert_eq!(a.action(&s, original, link), None);
    assert_eq!(placed(&a, &s, hide, WIDE), (toggle, None));
    // Model only the host branch that refused the update and verified unchanged geometry/tree.
    let unchanged = s.toggle_refused_unchanged(hide).unwrap();
    assert_ne!(original, unchanged);
    assert!(s.expanded());
    assert_eq!(a.action(&s, original, link), None);
    assert_eq!(a.action(&s, unchanged, link), cunug());
    assert!(s.installed(hide).is_none());

    let withdrawn = s.toggle(unchanged, toggle).unwrap();
    let replacement = s.layout().unwrap();
    assert!(replacement.expanded());
    s.failed(withdrawn); // Late failure cannot withdraw a newer proposal.
    assert!(s.pending(replacement));
    assert!(s.toggle_refused_unchanged(withdrawn).is_none());
    assert!(s.installed(withdrawn).is_none());
    assert_eq!(a.action(&s, unchanged, link), None);
    assert_eq!(placed(&a, &s, replacement, NARROW), (toggle, Some(link)));
    let current = s.installed(replacement).unwrap();
    assert_eq!(a.action(&s, current, link), cunug());
    let final_hide = s.toggle(current, toggle).unwrap();
    s.dispose();
    assert!(s.toggle_refused_unchanged(final_hide).is_none());
    assert!(s.installed(final_hide).is_none());
    assert!(s.layout().is_none());
    assert_eq!(a.action(&s, current, link), None);
}

#[test]
fn superseded_before_or_during_measurement_never_places_or_installs() {
    let (a, state) = DisclosureArticle::from_entry(&portable(), false).unwrap();
    let s = RefCell::new(state);
    let stale = s.borrow_mut().layout().unwrap();
    let _newer = s.borrow_mut().layout().unwrap();
    let result: Result<(), Error> = a.with_section(stale, WIDE, OVERVIEW, RightToLeft,
        |q| s.borrow().pending(q), |_, _, _| panic!("pre-stale measurement"),
        |_| panic!("pre-stale placement"));
    assert_eq!(result, Err(Error::StaleProposal));

    for stop in [MeasurePart::Toggle, MeasurePart::BodyRow(2)] {
        let p = s.borrow_mut().layout().unwrap();
        let replacement = Cell::new(None);
        let mut seen = Vec::new();
        let result: Result<(), Error> = a.with_section(p, WIDE, OVERVIEW, RightToLeft,
            |q| s.borrow().pending(q), |part, _, _| {
                seen.push(part);
                if part == stop {
                    replacement.set(s.borrow_mut().layout());
                    None // A stale return from the backend isn't a failure of the newer layout.
                } else { Some(19) }
            }, |_| panic!("placement after interrupted measurement"));
        assert_eq!(result, Err(Error::StaleProposal));
        let expected = [MeasurePart::Toggle, MeasurePart::BodyRow(2)];
        assert_eq!(seen.as_slice(), &expected[..if stop == MeasurePart::Toggle { 1 } else { 2 }]);
        assert!(s.borrow_mut().installed(p).is_none());
        assert!(s.borrow().pending(replacement.get().unwrap()));
    }
}

#[test]
fn reentry_inside_placement_withdraws_the_proposal_even_after_callback_returns() {
    let (a, mut s) = DisclosureArticle::from_entry(&portable(), false).unwrap();
    let p = s.layout().unwrap();
    let (toggle, link) = placed(&a, &s, p, WIDE);
    let old = s.installed(p).unwrap();
    let hide = s.toggle(old, toggle).unwrap();
    let s = RefCell::new(s);
    let replacement = Cell::new(None);
    let result = a.with_section(hide, WIDE, OVERVIEW, RightToLeft, |q| s.borrow().pending(q),
        |part, _, _| { assert_eq!(part, MeasurePart::Toggle); Some(19) },
        |section| {
            assert!(s.borrow().pending(hide));
            assert_eq!(section.bounds.height(), 19);
            replacement.set(s.borrow_mut().layout());
            "callback ran" // Returning from placement is not a successful install.
        });
    assert_eq!(result, Err(Error::StaleProposal));
    let resize = replacement.get().expect("placement callback was entered");
    assert!(s.borrow().pending(resize));
    assert!(resize.expanded());
    assert!(s.borrow_mut().installed(hide).is_none());
    assert!(s.borrow_mut().toggle_refused_unchanged(hide).is_none());
    assert_eq!(a.action(&s.borrow(), old, link.unwrap()), None);
}

#[test]
fn identical_entries_do_not_share_proposals_or_receiver_actions() {
    let e = portable();
    let (a, mut s) = DisclosureArticle::from_entry(&e, false).unwrap();
    let (other, mut t) = DisclosureArticle::from_entry(&e, false).unwrap();
    let p = s.layout().unwrap();
    let q = t.layout().unwrap();
    let result: Result<(), Error> = other.with_section(p, WIDE, OVERVIEW, RightToLeft,
        |v| s.pending(v), |_, _, _| panic!("measured another article"), |_| panic!("wrong owner"));
    assert_eq!(result, Err(Error::WrongOwner));
    let (toggle, link) = placed(&a, &s, p, WIDE);
    let (other_toggle, other_link) = placed(&other, &t, q, WIDE);
    let g = s.installed(p).unwrap();
    let h = t.installed(q).unwrap();
    assert_ne!(toggle, other_toggle);
    assert_ne!(link.unwrap(), other_link.unwrap());
    assert_eq!(a.action(&t, h, link.unwrap()), None);
    assert_eq!(a.action(&s, g, other_link.unwrap()), None);
    assert!(s.toggle(h, toggle).is_none());
    assert!(s.toggle(g, other_toggle).is_none());
}

fn paragraph(text: &str) -> Value {
    json!({"kind":"paragraph","spans":[{"kind":"text","text":text}]})
}

#[test]
fn omitted_blocks_cannot_mint_a_disclosure_or_be_silently_skipped_beside_visible_ink() {
    let mut e = portable();
    let visible = e["sections"][0]["blocks"][0].clone();
    for omitted in [
        paragraph(" \t\n\u{a0}"), paragraph("\u{feff}"), paragraph(""),
        json!({"kind":"paragraph","spans":[]}), json!({"kind":"blank","spans":[]}),
        json!({"kind":"paragraph","spans":[{"kind":"link","target":"cunug","text":"\u{a0}"}]}),
    ] {
        for blocks in [json!([omitted]), json!([omitted, visible]), json!([visible, omitted])] {
            e["sections"][0]["blocks"] = blocks;
            for collapsed in [true, false] {
                assert!(matches!(DisclosureArticle::from_entry(&e, collapsed), Err(Error::UnsupportedSection)),
                    "unexpected disclosure for {:?}, collapsed={collapsed}", e["sections"][0]["blocks"]);
            }
        }
    }
}

#[test]
fn admitted_paragraphs_keep_exact_text_and_separate_measured_row_bounds() {
    let mut e = portable();
    let ink = " \t cunug  \u{a0}\n";
    let link_block = e["sections"][0]["blocks"][0].clone();
    e["sections"][0]["blocks"] = json!([paragraph(ink), link_block]);
    let (a, mut s) = DisclosureArticle::from_entry(&e, false).unwrap();
    let p = s.layout().unwrap();
    let w = WIDE.width();
    let mut seen = Vec::new();
    let link = a.with_section(p, WIDE, OVERVIEW, RightToLeft, |q| s.pending(q),
        |part, _, width| {
            assert_eq!(w, width);
            seen.push(part);
            Some(match part {
                MeasurePart::Toggle => 17, MeasurePart::BodyRow(2) => 33, MeasurePart::BodyRow(3) => 25,
                _ => panic!("unexpected measured row: {part:?}"),
            })
        }, |section| {
            let Content::PassThroughFrame { children: [_, viewport] } = section.content
                else { panic!("expected placed section") };
            assert_eq!(viewport.bounds, IRect::from_xywh(0, 17, w, 58));
            let Content::PassThroughFrame { children: [text, linked] } = viewport.content
                else { panic!("expected distinct text and link body rows") };
            let Content::Text { text: value } = text.content else { panic!("text became actionable") };
            assert_eq!(value.as_bytes(), ink.as_bytes());
            assert_eq!(text.bounds, IRect::from_xywh(0, 0, w, 33));
            assert_eq!(linked.bounds, IRect::from_xywh(0, 33, w, 25));
            button(linked, "cunug")
        }).unwrap();
    assert_eq!(seen, [MeasurePart::Toggle, MeasurePart::BodyRow(2), MeasurePart::BodyRow(3)]);
    let g = s.installed(p).unwrap();
    assert_eq!(a.action(&s, g, link), cunug());
}
