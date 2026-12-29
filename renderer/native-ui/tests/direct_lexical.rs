//! Source semantics only: occurrence coordinates identify runs, not mounted actions.
use serde_json::{Value, json};
use wikidict_native_ui::direct_lexical::{Body, DirectLexical, InlineKind, Section};

fn returned() -> (Value, Value) {
    // One complete stock readEntry result and its selected direct hit, chr English:5786.
    let entry = include_str!("fixtures/chr-direct/entry.json");
    let hit = include_str!("fixtures/chr-direct/hit.json");
    (serde_json::from_str(entry).unwrap(), serde_json::from_str(hit).unwrap())
}

#[test]
fn original_abandon_preserves_both_meaning_groups_and_each_authored_run() {
    let (entry, hit) = returned();
    let doc = DirectLexical::from_returned(&entry, &hit).expect("original direct language entry");
    assert_eq!((doc.title, doc.language, doc.language_code), ("abandon", "ᎩᎵᏏ", "en"));
    let [Section::Omitted { .. }, Section::Meaning(first), Section::Meaning(second)] =
        doc.sections.as_slice() else { panic!("expected omitted whitespace section then two meanings") };

    for (i, m, anchor, fallback) in [
        (1, first, "ᎩᎵᏏ_(en)", ".E1.8E.A9.E1.8E.B5.E1.8F.8F_.28en.29"),
        (2, second, "ᎩᎵᏏ_(en)_2", ".E1.8E.A9.E1.8E.B5.E1.8F.8F_.28en.29_2"),
    ] {
        assert_eq!((m.section, m.level, m.anchor, m.anchor_fallback), (i, 1, anchor, fallback));
        assert_eq!(m.heading.block, 0);
        let [link, space, code, br] = m.heading.runs.as_slice()
            else { panic!("expected complete linked heading companion") };
        assert!(matches!(&link.kind, InlineKind::Link { target: "ᎩᎵᏏ" }));
        assert!(matches!(&space.kind, InlineKind::Text));
        assert!(matches!(&code.kind, InlineKind::Text));
        assert!(matches!(&br.kind, InlineKind::Break));
        assert_eq!([link.text, space.text, code.text, br.text], ["ᎩᎵᏏ", " ", "(en)", "\n"]);
        assert_eq!([link.classes, space.classes, code.classes, br.classes],
            ["toccolours", "toccolours", "toccolours", ""]);
        for (n, run) in m.heading.runs.iter().enumerate() {
            let authored = &entry["sections"][i]["blocks"][0]["spans"][n];
            assert_eq!(run.context_scale, authored["font_scale"].as_f64());
            assert!(!run.bold);
            assert_eq!((run.occurrence.section, run.occurrence.block, run.occurrence.run), (i, 0, n));
        }
    }

    // The break-only paragraphs do not become visible body rows. Each section owns its
    // own ordered list starting at one, even though the two link labels are identical.
    let [Body::Paragraph(intro), Body::Ordered(left)] = first.body.as_slice()
        else { panic!("first meaning must keep the introduction before its list") };
    let [Body::Ordered(right)] = second.body.as_slice() else { panic!("expected independent second list") };
    assert_eq!(intro.block, 2);
    let [word] = intro.runs.as_slice() else { panic!("unexpected headword runs") };
    assert!(matches!(&word.kind, InlineKind::Text) && word.bold);
    assert_eq!(word.text, "to abandon");
    assert_eq!((word.occurrence.section, word.occurrence.block, word.occurrence.run), (1, 2, 0));

    for (section, block, senses, target, suffix) in [
        (1, 3, left, "ᏗᏲᎯᏍᏗ", " (di-yo-hi-s-di)"),
        (2, 2, right, "abuse", "."),
    ] {
        let [sense] = senses.as_slice() else { panic!("expected exactly one original sense in each list") };
        assert_eq!((sense.number, sense.content.block), (1, block));
        let [link, inert] = sense.content.runs.as_slice() else { panic!("expected link then inert suffix") };
        let InlineKind::Link { target: actual } = &link.kind else { panic!("lost original link") };
        assert_eq!(*actual, target);
        assert!(matches!(&inert.kind, InlineKind::Text));
        assert_eq!((link.text, inert.text), ("ᏗᏲᎯᏍᏗ", suffix));
        for (run, inline) in sense.content.runs.iter().enumerate() {
            assert_eq!((inline.occurrence.section, inline.occurrence.block, inline.occurrence.run),
                (section, block, run));
            assert!(!inline.bold && inline.context_scale.is_none() && inline.classes.is_empty());
        }
    }
}

#[test]
fn authored_controls_reject_unrepresented_owners_even_in_omitted_content() {
    for (pointer, field, value) in [
        ("/sections/0/blocks/0/spans/0", "future_owner", json!({"content":"not whitespace"})),
        ("/sections/1/blocks/0", "inline_destinations", json!([{"anchor":"not-the-section"}])),
        ("/sections/1/blocks/3", "container", json!({"blocks":[]})),
        ("/sections/2/blocks/2/spans/0", "target_fragment", json!("second-sense")),
    ] {
        let (mut e, hit) = returned();
        e.pointer_mut(pointer).unwrap()[field] = value;
        assert!(DirectLexical::from_returned(&e, &hit).is_err(), "ignored {pointer}/{field}");
    }
}

#[test]
fn authored_controls_reject_reordered_duplicated_or_unaccounted_source_sections() {
    for order in [json!([0,2,1]), json!([0,1,1]), json!([0,1,2,2]), json!([0,2]), json!([1,2])] {
        let (mut e, hit) = returned();
        e["organization"]["other_sections"] = order;
        assert!(DirectLexical::from_returned(&e, &hit).is_err(), "accepted {}", e["organization"]);
    }
}

#[test]
fn authored_controls_reject_mismatched_companions_followed_routes_and_wrong_hits() {
    for field in ["anchor", "anchor_fallback"] {
        let (mut e, hit) = returned();
        // Same visible heading and valid spelling, but it belongs to the *other* section.
        let other = e["sections"][1][field].clone();
        e["sections"][2]["blocks"][0][field] = other;
        assert!(DirectLexical::from_returned(&e, &hit).is_err(), "ignored companion {field}");
    }

    let (mut e, hit) = returned();
    e["redirect"] = json!({"source_title":"Abandon","target_title":"abandon","fragment":"","followed":true});
    assert!(DirectLexical::from_returned(&e, &hit).is_err(), "followed entry accepted as direct");

    for (field, different) in [
        ("raw_key", "Abandon"), ("title", "Abandon"), ("language", "English"),
        ("kind", "alias"), ("source_edition", "enwiktionary"),
        ("context", "other-selection"), ("dictionary", "other-owner"),
    ] {
        let (e, mut hit) = returned();
        hit[field] = json!(different);
        assert!(DirectLexical::from_returned(&e, &hit).is_err(), "ignored hit.{field}");
    }
}

#[test]
fn authored_em_space_companion_matches_title_but_cannot_keep_its_accessible_name() {
    let (mut e, hit) = returned();
    let section = &mut e["sections"][1];
    // Prefix the label and the title identically. Leave the actual href and both anchors alone.
    section["title"] = json!("\u{2003}ᎩᎵᏏ (en)");
    section["blocks"][0]["spans"][0]["text"] = json!("\u{2003}ᎩᎵᏏ");
    let label: String = section["blocks"][0]["spans"].as_array().unwrap().iter()
        .map(|run| run["text"].as_str().unwrap()).collect();
    let title = section["title"].as_str().unwrap();
    assert_eq!(label.trim_matches([' ', '\t', '\r', '\n', '\u{a0}']), title);
    assert_eq!(title.trim_start_matches('\u{2003}'), "ᎩᎵᏏ (en)");
    assert!(DirectLexical::from_returned(&e, &hit).is_err());
}

#[test]
fn authored_invisible_paragraph_ends_an_ordered_list_without_becoming_a_body_row() {
    for separated in [false, true] {
        let (mut e, hit) = returned();
        let blocks = e["sections"][2]["blocks"].as_array_mut().unwrap();
        let duplicate = blocks[2].clone(); // Same path "#", number "1", label and target.
        if separated {
            blocks.push(blocks[1].clone()); // Genuine neutral paragraph containing only a line break.
        }
        blocks.push(duplicate);
        let doc = DirectLexical::from_returned(&e, &hit).unwrap();
        let Section::Meaning(m) = &doc.sections[2] else { panic!("lost second meaning") };
        let groups: Vec<Vec<_>> = m.body.iter().map(|body| {
            let Body::Ordered(senses) = body else { panic!("invisible separator became a visible row") };
            senses.iter().map(|s| (s.number, s.content.block)).collect()
        }).collect();
        if separated {
            assert_eq!(groups, [vec![(1, 2)], vec![(1, 4)]]);
        } else {
            assert_eq!(groups, [vec![(1, 2), (1, 3)]]);
        }
    }
}

#[test]
fn nonpublishing_offer_is_narrower_than_language_dpra_and_not_an_acceptance_check() {
    let (original, hit) = returned();
    assert!(DirectLexical::is_candidate(&original));
    let mut unknown = original.clone();
    unknown["sections"][2]["blocks"][2]["spans"][0]["tooltip"] = json!("extra semantics");
    assert!(DirectLexical::is_candidate(&unknown));
    assert!(DirectLexical::from_returned(&unknown, &hit).is_err());

    for (key, value) in [
        ("presentation_version", json!("DPR2")),
        ("kind", json!("alias")),
        ("redirect", json!({"followed":true})),
        ("alias", json!({})),
    ] {
        let mut e=original.clone();
        e[key]=value;
        assert!(!DirectLexical::is_candidate(&e));
    }

    let mut e=original.clone();
    e["sections"]=json!([original["sections"][0].clone()]);
    assert!(!DirectLexical::is_candidate(&e)); // ordinary plain source without a meaning
    let mut heading=original["sections"][1].clone();
    heading["blocks"].as_array_mut().unwrap().truncate(1);
    let mut list=original["sections"][2].clone();
    list["blocks"].as_array_mut().unwrap().remove(0);
    e["sections"]=json!([heading,list]);
    assert!(!DirectLexical::is_candidate(&e)); // must not join unrelated owners
}
