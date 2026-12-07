use native_ui::{IRect, dsl::{ActionId, Content}};
use serde_json::{json, Value};
use wikidict_native_ui::{Article, Limitation, Link, RenderError, SectionResolution, ViewOptions,
    disclosure::{DisclosureArticle, Error}};

const PAGE: IRect = IRect::new(0, 0, 480, 4096);

fn page(a: &Article, bounds: IRect, opts: ViewOptions<'_>) -> Vec<(String, Option<ActionId>)> {
    a.with_view(bounds, opts, |root| {
        let Content::Frame { children } = root.content else { panic!("expected article frame") };
        children.iter().map(|n| match n.content {
            Content::Text { text } => (text.to_owned(), None),
            Content::Button { label, action, enabled:true, .. } => (label.to_owned(), Some(action)),
            _ => panic!("unexpected widget"),
        }).collect()
    })
}

#[test]
fn original_cherokee_skips_four_body_slots_not_the_heading_breaks_or_link_trails() {
    let e: Value = serde_json::from_str(include_str!("fixtures/chr-direct/entry.json")).unwrap();
    let mark = Article::from_entry_with_android_definition_marks(&e).unwrap();
    let reading = Article::from_android_entry(&e).unwrap();
    let before = page(&mark, PAGE, Default::default());
    let after = page(&reading, PAGE, Default::default());
    assert_eq!((before.len(), after.len()), (21, 17));
    assert_eq!(reading.limitations(), mark.limitations());
    assert!(reading.limitations().contains(&Limitation::InlineFlow));
    let mut kept = after.iter();
    for (i, (s, id)) in before.iter().enumerate() {
        if matches!(i, 2 | 7 | 12 | 17) {
            assert_eq!(s, if i == 2 || i == 12 { " \n" } else { "\n" });
            assert!(id.is_none());
        } else {
            let (shown, live) = kept.next().unwrap();
            if i == 1 {
                assert_eq!(s, "ᎩᎵᏏ");
                assert_eq!(shown, "Overview");
                assert!(id.is_none() && live.is_none());
            } else { assert_eq!(shown, s); }
            assert_eq!(id.map(|a| mark.action(a).unwrap()), live.map(|a| reading.action(a).unwrap()));
        }
    }
    assert!(kept.next().is_none());
    assert_eq!(after.iter().map(|r| r.0.as_str()).collect::<Vec<_>>(),
        ["abandon", "Overview", "ᎩᎵᏏ", " ", "(en)", "\n", "to abandon", "01", "ᏗᏲᎯᏍᏗ",
         " (di-yo-hi-s-di)", "ᎩᎵᏏ", " ", "(en)", "\n", "01", "ᏗᏲᎯᏍᏗ", "."]);
    let links: Vec<_> = after.iter().filter_map(|r| r.1).collect();
    assert_eq!(links.len(), 4);
    for (i, target) in ["ᎩᎵᏏ", "ᏗᏲᎯᏍᏗ", "ᎩᎵᏏ", "abuse"].into_iter().enumerate() {
        assert!(!links[..i].contains(&links[i]));
        assert_eq!(reading.action(links[i]), Some(Link::Internal { target, fragment:None }));
    }

    // Nine complete slots in the supplied 450px body, not a measured Android view.
    let first = IRect::from_xywh(0, 0, 480, 450);
    assert!(mark.visible_action(before[10].1.unwrap(), first, Default::default()).is_none());
    assert_eq!(reading.visible_action(links[1], first, Default::default()), reading.action(links[1]));

    // One complete slot and a clipped remainder: the second sense, not its
    // equal-labelled sibling, now occupies row 15. No ID transfers on reprojection.
    let bounds = IRect::from_xywh(9, 12, 275, 95);
    let opts = ViewOptions { first_row:15, ..Default::default() };
    assert_eq!(page(&mark, bounds, opts), vec![("(en)".to_owned(), None)]);
    assert_eq!(page(&reading, bounds, opts), vec![("ᏗᏲᎯᏍᏗ".to_owned(), Some(links[3]))]);
    assert_eq!(reading.visible_action(links[3], bounds, opts), reading.action(links[3]));
    assert!(reading.visible_action(links[1], bounds, opts).is_none());
    assert!(reading.visible_action(before[19].1.unwrap(), bounds, opts).is_none());
}

fn plain() -> Value {
    json!({"kind":"paragraph","spans":[{"kind":"text","text":" "},{"kind":"line_break","text":"\n"}]})
}
fn section(title: &str, blocks: Value) -> Value { json!({"level":2,"title":title,"blocks":blocks}) }

#[test]
fn source_destination_and_original_section_count_survive_reindexing() {
    let mut e = json!({"title":"t","sections":[section("A",json!([plain()])),section("B",json!([]))]});
    e["sections"][1]["anchor"] = json!("b");
    let check = |a: &Article, expected| {
        let SectionResolution::Found(s) = a.section_destination("b") else { panic!("expected heading") };
        assert!(s.belongs_to(a));
        assert_eq!((s.section(),s.first_row(),s.end_row()), (1,expected,expected+1));
    };
    check(&Article::from_entry(&e).unwrap(), 3);
    check(&Article::from_android_entry(&e).unwrap(), 2);
    // A real block owner cannot disappear just because it has no ink.
    e["sections"][0]["blocks"][0]["anchor"] = json!("b");
    let a = Article::from_android_entry(&e).unwrap();
    assert_eq!(a.row_count(), 4);
    assert_eq!(a.section_destination("b"), SectionResolution::Ambiguous);
    assert!(a.limitations().contains(&Limitation::Destination));
}

#[test]
fn only_the_certified_span_block_and_section_boundary_can_disappear() {
    let entry = |b: Value| json!({"title":"t","sections":[section("A", json!([b]))]});
    let retained = |e: &Value| {
        let old = Article::from_entry(e).unwrap();
        let new = Article::from_android_entry(e).unwrap();
        assert_eq!(new.row_count(), old.row_count());
        assert_eq!(page(&new, PAGE, Default::default()), page(&old, PAGE, Default::default()));
        assert_eq!(new.limitations(), old.limitations());
    };
    for (field, value) in [("classes",json!("wikidict-poem")), ("background",json!("#102030")),
        ("direction",json!("rtl")), ("text",json!("\u{a0}")), ("trail",json!("\u{2067}")),
        ("font_scale",json!(1)), ("target",json!("hidden")), ("future_span",Value::Null)] {
        let mut b = plain();
        b["spans"][0][field] = value;
        retained(&entry(b));
    }
    for (field,value) in [("anchor_fallback",json!("fallback")), ("style",json!({})),
        ("inline_destinations",json!([{"before_run":1,"id":"owned"}])), ("future_block",Value::Null)] {
        let mut b = plain();
        b[field] = value;
        retained(&entry(b));
    }
    for (field,value) in [("body_adjoining",json!("ordinary")), ("media",json!([{"kind":"audio","file":"File:a.ogg"}])),
        ("references",json!([{"kind":"note","number":1}]))] {
        let mut e = entry(plain());
        e[field] = value;
        retained(&e);
    }
    // A styled *later* heading can make the first untitled level-0 prefix
    // authored. Keep both such sections, but still compact the unrelated third.
    let e = json!({"title":"t","sections":[{"level":0,"title":"","blocks":[plain()]},
        {"level":2,"title":"styled","heading_style":{},"blocks":[plain()]}, section("ordinary",json!([plain()]))]});
    let a = Article::from_android_entry(&e).unwrap();
    assert_eq!(page(&a,PAGE,Default::default()).into_iter().map(|r|r.0).collect::<Vec<_>>(),
        ["t"," \n","styled"," \n","ordinary"]);
    for (field,v,why) in [("text",Value::Null,"text"), ("target_fragment",json!("bad"),"target_fragment")] {
        let mut b = plain();
        b["spans"][1][field] = v;
        assert_eq!(Article::from_android_entry(&entry(b)).unwrap_err(), RenderError::Invalid(why));
    }
}

#[test]
fn a_break_only_loss_is_not_repaid_and_disclosure_does_not_gain_admission() {
    let br = json!({"kind":"paragraph","spans":[{"kind":"line_break","text":"\n"}]});
    let link = json!({"kind":"paragraph","spans":[{"kind":"link","text":"go","target":"T"}]});
    let mut e = json!({"kind":"language","title":"sample","language":"L","display_title":[],"preamble_spans":[],
        "organization":{"lexemes":[],"other_sections":[0]},"sections":[section("L",json!([link]))]});
    assert!(DisclosureArticle::from_entry(&e,true).is_ok());
    e["sections"][0]["blocks"].as_array_mut().unwrap().insert(0,br);
    let old = Article::from_entry(&e).unwrap();
    let a = Article::from_android_entry(&e).unwrap();
    assert_eq!((old.row_count(), a.row_count()), (4, 3));
    assert_eq!(a.limitations(), &[Limitation::InlineFlow]);
    assert!(matches!(DisclosureArticle::from_entry(&e,true), Err(Error::UnsupportedSection)));
}

#[test]
fn overview_is_a_plain_caption_not_an_entry_title_or_a_fragment_owner() {
    let link = json!({"kind":"paragraph","spans":[{"kind":"link","text":"go","target":"#Overview"}]});
    // Noninitial matching section. Entry title deliberately has the very same spelling.
    let mut e = json!({"title":"L","language":"L","sections":[section("Intro",json!([])),section("L",json!([link]))]});
    let a = Article::from_android_entry(&e).unwrap();
    let rows = page(&a, PAGE, Default::default());
    assert_eq!(rows.iter().map(|r| r.0.as_str()).collect::<Vec<_>>(), ["L","Intro","Overview","go"]);
    assert!(rows[..3].iter().all(|r| r.1.is_none()));
    let id = rows[3].1.unwrap();
    let dest = a.action(id).unwrap();
    assert_eq!(dest, Link::Internal { target:"#Overview", fragment:None });
    assert_eq!(a.local_section_destination(dest), Some(SectionResolution::Missing));
    for plain in [Article::from_entry(&e).unwrap(), Article::from_entry_with_android_definition_marks(&e).unwrap()] {
        let old = page(&plain, PAGE, Default::default());
        assert_eq!(old[2], ("L".to_owned(), None));
        assert_eq!(old.len(), rows.len());
        assert_eq!(plain.action(old[3].1.unwrap()), Some(dest));
        assert_eq!(plain.limitations(), a.limitations());
    }

    // The same fragment can resolve, but only to a different section bearing
    // the actual compiled ID. Its headed row/range is unchanged by renaming.
    e["sections"].as_array_mut().unwrap().push(json!({"title":"L","level":3,"anchor":"Overview","blocks":[]}));
    let next = Article::from_android_entry(&e).unwrap();
    let now = page(&next, PAGE, Default::default());
    assert_eq!(now[2], ("Overview".to_owned(), None));
    assert_eq!(now[4], ("L".to_owned(), None));
    let SectionResolution::Found(owned) = next.local_section_destination(next.action(now[3].1.unwrap()).unwrap()).unwrap()
        else { panic!("expected actual fragment owner") };
    assert_eq!((owned.section(),owned.first_row(),owned.end_row(),owned.level()), (2,4,5,3));
    assert!(owned.belongs_to(&next) && !owned.belongs_to(&a));
    assert!(next.action(id).is_none());
}

#[test]
fn absent_visibility_or_exact_plain_language_owner_does_not_rename_a_row() {
    let entry = |title: &str, blocks: Value| json!({"title":"entry","language":title,"language_code":"L",
        "sections":[section(title,blocks)]});
    let body = json!({"kind":"paragraph","spans":[{"kind":"text","text":"body"}]});
    let raw = |e: &Value, title: &str| {
        let a = Article::from_android_entry(e).unwrap();
        assert_eq!(page(&a, PAGE, Default::default())[1], (title.to_owned(), None));
    };
    for k in ["anchor","anchor_fallback"] {
        let mut e = entry("L",json!([body]));
        e["sections"][0][k] = json!("actual");
        raw(&e,"L");
    }
    for language in [Value::Null, json!("l"), json!("L ")] {
        let mut e = entry("L",json!([body]));
        e["language"] = language;
        raw(&e,"L"); // not the language code, case-folded or trimmed text
    }
    for title in ["\u{00a0}", "\u{2003}", "\u{001c}"] { raw(&entry(title,json!([body])),title); }
    let blank = json!({"kind":"blank","spans":[]});
    for blocks in [json!([]), json!([blank]), json!([blank,body])] {
        raw(&entry("L",blocks),"L"); // don't look ahead or change the old flat visibility
    }
    let mut typed = entry("L",json!([body]));
    typed["sections"][0]["heading_style"] = json!({});
    raw(&typed,"L"); // typed owner is not a plain-caption witness
    typed["sections"][0]["heading_content_destination"] = json!("inside");
    assert_eq!(Article::from_android_entry(&typed).unwrap_err(), RenderError::Invalid("heading_content_destination"));

    // Unanchored rich companion: the title is the actual link declaration.
    let rich = entry("L",json!([{"kind":"heading","level":2,"spans":[
        {"kind":"link","text":"L","target":"different","italic":true}]}]));
    let a = Article::from_android_entry(&rich).unwrap();
    let rows = page(&a, PAGE, Default::default());
    assert_eq!(rows.len(), 2);
    assert_eq!(rows[1].0, "L");
    assert_eq!(a.action(rows[1].1.unwrap()), Some(Link::Internal { target:"different", fragment:None }));
}
