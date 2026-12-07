//! Section ownership in the projected article; no platform scroll or focus receipt.
use native_ui::{IRect, dsl::{ActionId, Content}};
use serde_json::{Value, json};
use std::ops::Range;
use wikidict_native_ui::{Article, Limitation, Link, SectionDestination, SectionResolution, ViewOptions};

const LI: &str = include_str!("../../../compiler/src/encoder/li-medisch-reader.json");
const BEW: &str = include_str!("../../../desktop/tests/fixtures/bew-pisany/lookup.expected.json");

fn entry(capture: &str) -> Value {
    let mut lookup: Value = serde_json::from_str(capture).unwrap();
    lookup["entries"][0].take()
}

type Row = (String, Option<ActionId>);

fn view(a: &Article, rows: Range<usize>) -> Vec<Row> {
    let opts = ViewOptions { first_row: rows.start, ..Default::default() };
    let bounds = IRect::from_xywh(17, 23, 640, i32::try_from(rows.len()).unwrap() * opts.row_height);
    assert_eq!(a.visible_rows(bounds, opts), rows);
    a.with_view(bounds, opts, |root| {
        let Content::Frame { children } = root.content else { panic!("missing article frame") };
        assert_eq!(children.len(), rows.len());
        children.iter().map(|row| match &row.content {
            Content::Text { text } => ((*text).to_owned(), None),
            Content::Button { label, action, enabled: true, .. } => ((*label).to_owned(), Some(*action)),
            other => panic!("unexpected article row {other:?}"),
        }).collect()
    })
}

fn found(r: SectionResolution<'_>) -> SectionDestination<'_> {
    let SectionResolution::Found(d) = r else { panic!("no supported section owner: {r:?}") };
    assert!(d.first_row() < d.end_row(), "empty heading range");
    d
}

fn geometry(d: SectionDestination<'_>) -> (usize, Range<usize>, u8) {
    (d.section(), d.first_row()..d.end_row(), d.level())
}

fn local<'a>(a: &'a Article, link: Link<'_>) -> SectionDestination<'a> {
    found(a.local_section_destination(link).expect("expected a same-record fragment"))
}

fn internal(target: &str) -> Link<'_> {
    Link::Internal { target, fragment: None }
}

#[test]
fn medisch_two_source_occurrences_lead_to_one_empty_section_not_its_next_body() {
    let input = entry(LI);
    assert_eq!(input["sections"][2]["blocks"].as_array().unwrap().len(), 0);
    let a = Article::from_entry(&input).unwrap();
    let rows = view(&a, 0..a.row_count());
    let heading = rows.iter().position(|(s, id)| s == "Bieveugelik naamwaord" && id.is_none()).unwrap();
    assert_eq!(rows[heading + 1].0, "Lemma");
    let expected = (2, heading..heading + 1, 3);
    for key in ["Bieveugelik_naamwaord", "Bieveugelik naamwaord"] {
        let d = found(a.section_destination(key));
        assert_eq!(d.id(), "Bieveugelik_naamwaord");
        assert_eq!(geometry(d), expected);
    }

    // Adjacent Buttons, not a reconstructed "[↑]" action. No normalization of
    // the stored href is allowed merely because destination lookup accepts spaces.
    let buttons: Vec<_> = rows.iter().enumerate().filter_map(|(i, (s, id))|
        matches!(s.as_str(), "[↑" | "]").then_some((i, s.as_str(), *id))
    ).collect();
    let [(i, "[↑", Some(first)), (j, "]", Some(second))] = buttons.as_slice()
        else { panic!("missing original outgoing occurrences: {buttons:?}") };
    assert_eq!(*j, *i + 1);
    assert_ne!(first, second);
    for &id in [first, second] {
        let link = a.action(id).unwrap();
        assert_eq!(link, internal("#Bieveugelik naamwaord"));
        let d = local(&a, link);
        assert!(d.belongs_to(&a));
        assert_eq!(d.id(), "Bieveugelik_naamwaord");
        assert_eq!(geometry(d), expected);
        assert_eq!(view(&a, d.first_row()..d.end_row()), [("Bieveugelik naamwaord".to_owned(), None)]);
    }
    assert_eq!(geometry(local(&a, Link::Internal { target: "", fragment: Some("Bieveugelik naamwaord") })), expected);
    assert!(matches!(a.section_destination("Unclassified"), SectionResolution::Missing)); // title, no ID

    let inflections: Vec<_> = rows.iter().enumerate()
        .filter(|(_, (s, id))| s == "Verbuging" && id.is_none()).map(|(i, _)| i).collect();
    let [one, two] = inflections.as_slice() else { panic!("expected both Verbuging headings") };
    for (section, key, index) in [(4, "Verbuging", *one), (7, "Verbuging_2", *two)] {
        let d = found(a.section_destination(key));
        assert_eq!(d.id(), key);
        assert_eq!(geometry(d), (section, index..index + 1, 4));
        assert_eq!(rows[index + 1], (ViewOptions::default().unsupported_label.to_owned(), None));
    }
    assert!(a.limitations().contains(&Limitation::Table));
    assert!(a.limitations().contains(&Limitation::Destination));
}

#[test]
fn pisany_section_and_companion_aliases_own_the_complete_heading_range() {
    let a = Article::from_entry(&entry(BEW)).unwrap();
    let rows = view(&a, 0..a.row_count());
    let pl = rows.iter().position(|(s, id)| s == "pl" && id.is_some()).unwrap();
    let after = rows.iter().position(|(s, _)| s == "pi‧sa‧ny").unwrap();
    let expected = (1, pl - 3..after, 3);
    // Both section[1] and its first heading block carry these spellings.
    let canonical = found(a.section_destination("pisany_[pl]"));
    for (query, id) in [("pisany_[pl]", "pisany_[pl]"), ("pisany_.5Bpl.5D", "pisany_.5Bpl.5D"),
                        ("pisany [pl]", "pisany_[pl]")] {
        let d = found(a.section_destination(query));
        assert!(d.belongs_to(&a));
        assert_eq!(d.id(), id);
        assert_eq!(d, canonical, "aliases did not coalesce to one source owner");
        assert_eq!(geometry(d), expected);
        let heading = view(&a, d.first_row()..d.end_row());
        let parts: Vec<_> = heading.iter().map(|(s, id)| (s.as_str(), *id)).collect();
        assert_eq!(parts, [("pisany", None), (" ", None), ("[", None), ("pl", rows[pl].1), ("]", None)]);
    }
    // A separately parsed identical entry has the same geometry but not the same source owner.
    let replacement = Article::from_entry(&entry(BEW)).unwrap();
    let fresh = found(replacement.section_destination("pisany_[pl]"));
    assert_eq!(geometry(fresh), geometry(canonical));
    assert_eq!(fresh.id(), canonical.id());
    assert!(fresh.belongs_to(&replacement) && !canonical.belongs_to(&replacement) && !fresh.belongs_to(&a));
    assert_ne!(canonical, fresh);
    assert_eq!(replacement.action(rows[pl].1.unwrap()), None);
    assert!(matches!(a.section_destination("pisany"), SectionResolution::Missing)); // display title only
    for (label, target) in [("pl", "pl:pisany"), ("pisać", "pisać#Basa Pol")] {
        let id = rows.iter().find(|(s, _)| s == label).unwrap().1.unwrap();
        let link = a.action(id).unwrap();
        assert_eq!(link, internal(target));
        assert!(a.local_section_destination(link).is_none());
    }
    assert!(a.limitations().contains(&Limitation::Table));
}

#[test]
fn exact_fallback_precedes_normalized_primary_and_collisions_are_not_first_wins() {
    // Authored variations, not material from either captured entry.
    let a = Article::from_entry(&json!({"title":"my","sections":[
        {"title":"First owner","level":2,"anchor":"A_B","anchor_fallback":"Same_ID","blocks":[]},
        {"title":"Exact owner","level":3,"anchor":"Same_ID","anchor_fallback":"A B","blocks":[]},
        {"title":"Last owner","level":2,"anchor":"Gaelg","blocks":[]}
    ]})).unwrap();
    for (key, section, label) in [("A B", 1, "Exact owner"), ("A_B", 0, "First owner")] {
        let (index, range, _) = geometry(found(a.section_destination(key)));
        assert_eq!(index, section);
        assert_eq!(view(&a, range), [(label.to_owned(), None)]);
    }
    for key in ["Same_ID", "Same ID"] {
        assert!(matches!(a.section_destination(key), SectionResolution::Ambiguous));
        assert!(matches!(a.local_section_destination(Link::Internal { target: "", fragment: Some(key) }),
            Some(SectionResolution::Ambiguous)));
    }
    for key in ["First owner", "#Gaelg", "gaelg", "A%20B"] {
        assert!(matches!(a.section_destination(key), SectionResolution::Missing), "{key}");
    }
    // Named records must return to edition/navigation policy, even the same title:
    // “my#Gaelg” can change language records without changing the word.
    assert_eq!(local(&a, internal("#Gaelg")).section(), 2);
    for link in [internal("my#Gaelg"), Link::Internal { target: "my", fragment: Some("Gaelg") },
                 Link::Internal { target: "#Gaelg", fragment: Some("") }, internal("#"),
                 Link::External { target: "https://example.org/#Gaelg" }] {
        assert!(a.local_section_destination(link).is_none());
    }
}

#[test]
fn invisible_companion_cannot_lend_its_anchor_to_the_following_body_row() {
    // Controlled mutation: preserve both section/block IDs and every caption,
    // but give the entire companion zero size. It now produces no heading rows.
    let mut input = entry(BEW);
    for run in input["sections"][1]["blocks"][0]["spans"].as_array_mut().unwrap() {
        run["font_scale"] = json!(0.0);
    }
    let a = Article::from_entry(&input).unwrap();
    let rows = view(&a, 0..a.row_count());
    assert!(rows.iter().any(|(s, _)| s == "pi‧sa‧ny"));
    assert!(!rows.iter().any(|(s, id)| s == "pl" && id.is_some()));
    for key in ["pisany_[pl]", "pisany_.5Bpl.5D"] {
        assert!(matches!(a.section_destination(key), SectionResolution::Unsupported));
        assert!(matches!(a.local_section_destination(Link::Internal { target: "", fragment: Some(key) }),
            Some(SectionResolution::Unsupported)));
    }
}

#[test]
fn exact_only_inline_witness_is_not_an_ordinary_section_alias() {
    // Adversarial source: one exact-only inline ID collides with a different
    // section's ordinary ID. The other inline ID has no section owner at all.
    let e = json!({"title":"sample","sections":[
        {"title":"AB","level":2,"anchor":"AB","blocks":[{"kind":"heading","level":2,"anchor":"AB",
            "spans":[{"kind":"text","text":"A"},{"kind":"text","text":"B"}],
            "inline_destinations":[{"id":"Only_Inline","before_run":0},{"id":"Same_ID","before_run":1}]}]},
        {"title":"Ordinary heading","level":3,"anchor":"Same_ID","blocks":[]}
    ]});
    let a = Article::from_entry(&e).unwrap();
    assert!(matches!(a.section_destination("Only_Inline"), SectionResolution::Unsupported));
    assert!(matches!(a.section_destination("Only Inline"), SectionResolution::Missing));
    assert!(matches!(a.section_destination("Same_ID"), SectionResolution::Ambiguous));
    let d = found(a.section_destination("Same ID")); // only ordinary owners participate on this pass
    assert_eq!((d.id(), d.section()), ("Same_ID", 1));
    assert_eq!(view(&a, d.first_row()..d.end_row()), [("Ordinary heading".to_owned(), None)]);
}

#[test]
fn a_table_cell_can_block_a_destination_but_never_supply_a_focus_owner() {
    let mut input = entry(LI);
    let table = &mut input["sections"][4]["blocks"].as_array_mut().unwrap().iter_mut()
        .find(|b| b["kind"] == "table").unwrap()["table"];
    let cell = &mut table["rows"][0]["cells"][0];
    cell["spans"] = json!([]);
    cell["blocks"] = json!([
        {"kind":"paragraph","anchor":"Bieveugelik naamwaord","spans":[]}
    ]);
    let a = Article::from_entry(&input).unwrap();
    assert_eq!(a.section_destination("Bieveugelik naamwaord"), SectionResolution::Unsupported);
    assert_eq!(found(a.section_destination("Bieveugelik_naamwaord")).section(), 2);
    // A future, unexamined owner can hide an exact collision; even a known
    // ordinary match is then insufficient evidence. Never scan it for strings.
    input["sections"][4]["blocks"][0]["future_owner"] = json!({"id":"unrelated"});
    let unknown = Article::from_entry(&input).unwrap();
    assert_eq!(unknown.section_destination("Bieveugelik_naamwaord"), SectionResolution::Unsupported);
}

#[test]
fn generated_citations_do_not_compete_with_authored_destinations() {
    use SectionResolution::{Missing, Unsupported};
    let a = Article::from_entry(&json!({"title":"Notes","sections":[
        {"title":"First","level":2,"anchor":"reference-1","blocks":[]},
        {"title":"Second","level":3,"anchor":"citation-reference-1","blocks":[]}
    ],"references":[{"kind":"note","number":1,"group_number":1,"spans":[]},
                    {"kind":"note","number":2,"group_number":2,"spans":[]}]})).unwrap();
    let d = found(a.section_destination("reference-1"));
    assert_eq!((d.section(),d.id()), (0,"reference-1"));
    assert_eq!(found(a.section_destination("citation-reference-1")).section(), 1);
    assert_eq!(a.section_destination("citation-citation-reference-1"), Unsupported);
    assert_eq!(a.section_destination("reference-2"), Unsupported);
    assert_eq!(a.section_destination("reference-01"), Missing);
    assert_eq!(a.section_destination("reference-3"), Missing);
    assert!(a.limitations().contains(&Limitation::References));
}

#[test]
fn folded_nonlink_companion_does_not_create_a_second_owner() {
    let mut e = entry(BEW);
    let a = Article::from_entry(&e).unwrap();
    // Section 0 and its styled first heading carry the same primary. This is a
    // single unsupported owner, unlike the linked companion of section 1.
    for key in ["Basa_Pol", "Basa Pol"] {
        assert_eq!(a.section_destination(key), SectionResolution::Unsupported);
    }
    e["sections"][0]["blocks"][0]["anchor_fallback"] = json!("Block_only");
    let mismatched = Article::from_entry(&e).unwrap();
    for key in ["Basa_Pol", "Block_only", "Block only"] {
        assert_eq!(mismatched.section_destination(key), SectionResolution::Unsupported);
    }
    e["sections"].as_array_mut().unwrap().push(json!({
        "title":"Another owner","level":2,"anchor":"Block_only","anchor_fallback":"Basa_Pol","blocks":[]
    }));
    let duplicated = Article::from_entry(&e).unwrap();
    for key in ["Basa_Pol", "Block_only"] {
        assert_eq!(duplicated.section_destination(key), SectionResolution::Ambiguous);
    }
}

// Organization fields and bounds of the two DPR5 semantic-anchor-navigation QA
// records. This is an authored Article input, not a lookup or a copy of either
// entry: only the measured index values, section order and noun block counts
// are reproduced. No inferred heading, widget, or lexeme becomes a destination.
fn legacy_index_input(source: bool) -> Value {
    let lexeme = |section: usize, count: usize| {
        let senses: Vec<_> = (1..=count).map(|block| json!({
            "block":block, "parent":null, "examples":[], "quotations":[], "notes":[], "form":null
        })).collect();
        json!({"language":"English","kind":"Noun","section":section,"etymology":null,
            "definitions":senses,"introduction":[0],"other_blocks":[],"related_sections":[]})
    };
    let mut sections = Vec::new();
    let mut section = |title: &str, anchor: &str, fallback: &str, count: usize| {
        let blocks: Vec<_> = (0..count).map(|i| json!({
            "kind":if i==0 {"paragraph"} else {"definition"},
            "spans":[{"kind":"text","text":"body"}]
        })).collect();
        sections.push(json!({"level":3,"title":title,"anchor":anchor,"anchor_fallback":fallback,"blocks":blocks}));
    };
    let n = if source {44} else {37};
    section("English","English","",0);
    section("Noun","Noun","",n+1);
    section("Noun","Noun_2","",3);
    let others = if source {
        section("ä","ä",".C3.A4",2); section(".C3.A4",".C3.A4_2","",2); section("ä","ä_2",".C3.A4_3",2);
        vec![0,3,4,5]
    } else {
        section("Etymology 2","Etymology_2","",1); section("Usage notes","Usage_notes","",1);
        vec![0,3,4]
    };
    json!({"title":if source {"Anchor source"} else {"Anchor destination"}, "sections":sections,
        "organization":{"lexemes":[lexeme(1,n),lexeme(2,2)],"other_sections":others}})
}

#[test]
fn legacy_sense_indices_leave_destinations_with_their_authored_sections() {
    let mut source = legacy_index_input(true);
    source["presentation_version"] = json!("DPR5");
    let a = Article::from_entry(&source).unwrap();
    let b = Article::from_entry(&legacy_index_input(false)).unwrap();
    let x = found(a.section_destination("Noun 2"));
    let y = found(b.section_destination("Noun_2"));
    assert_ne!(x, y);
    assert!(x.belongs_to(&a) && y.belongs_to(&b));
    assert_eq!((x.section(),y.section()), (2,2));
    assert_ne!(x.first_row(), y.first_row());
    assert_eq!(view(&b, y.first_row()..y.end_row()), [("Noun".to_owned(), None)]);
    assert_eq!(found(b.section_destination("Usage notes")).section(), 4);
    assert_eq!(a.section_destination("Usage notes"), SectionResolution::Missing);
    for article in [&a,&b] { assert!(article.limitations().contains(&Limitation::Organization)); }

    source["sections"][1]["anchor"] = json!("Noun_2");
    assert_eq!(Article::from_entry(&source).unwrap().section_destination("Noun_2"), SectionResolution::Ambiguous);
}

#[test]
fn legacy_index_metadata_is_not_a_blanket_exemption_from_owner_census() {
    let base = legacy_index_input(false);
    for (ptr, bad) in [
        ("/organization/lexemes/0/section", json!(5)),
        ("/organization/lexemes/0/etymology", json!(-1)),
        ("/organization/lexemes/1/definitions/1/block", json!(3)),
        ("/organization/lexemes/1/definitions/1/parent", json!(1)),
        ("/organization/lexemes/1/definitions/1/form", json!({"relation":"plural","target":"Noun_2","language":"en"})),
        ("/organization/lexemes/1/definitions/0/notes", json!([{"id":"Noun_2"}])),
        ("/organization/lexemes/1/definitions/0/examples", json!([3])),
        ("/organization/lexemes/1/definitions/0/quotations", json!(null)),
        ("/organization/lexemes/1/introduction", json!([1.5])),
        ("/organization/lexemes/1/other_blocks", json!([3])),
        ("/organization/lexemes/1/related_sections", json!([5])),
        ("/organization/other_sections", json!([5])),
    ] {
        let mut e = base.clone();
        *e.pointer_mut(ptr).unwrap() = bad;
        assert_eq!(Article::from_entry(&e).unwrap().section_destination("Noun_2"),
            SectionResolution::Unsupported, "{ptr}");
    }
    for (owner,key) in [
        ("/organization/lexemes/0","other_block_paths"),
        ("/organization/lexemes/0/definitions/0","block_path"),
        ("/organization/lexemes/0/definitions/0","future_owner"),
    ] {
        let mut e = base.clone();
        e.pointer_mut(owner).unwrap()[key] = json!([]);
        assert_eq!(Article::from_entry(&e).unwrap().section_destination("Noun_2"), SectionResolution::Unsupported);
    }
    let mut e = base.clone(); // same key count, but a required field is gone
    let lex = e["organization"]["lexemes"][0].as_object_mut().unwrap();
    let old = lex.remove("related_sections").unwrap();
    lex.insert("upstream_extension".into(), old);
    assert_eq!(Article::from_entry(&e).unwrap().section_destination("Noun_2"), SectionResolution::Unsupported);

    for (key, value) in [("alias",json!({"title":"elsewhere"})), ("redirect",json!({"followed":true})),
                         ("presentation_version",json!("DPRA"))] {
        let mut e = base.clone();
        e[key] = value;
        assert_eq!(Article::from_entry(&e).unwrap().section_destination("Noun_2"), SectionResolution::Unsupported);
    }
}
