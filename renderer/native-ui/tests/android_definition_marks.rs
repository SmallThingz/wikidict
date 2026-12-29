use native_ui::{dsl::{ActionId, Content}, IRect};
use serde_json::{Value, json};
use wikidict_native_ui::{Article, Limitation, Link, ViewOptions};

const PAGE: IRect = IRect::new(0, 0, 480, 4096);

fn rows(a: &Article) -> Vec<(IRect, String, Option<ActionId>)> {
    a.with_view(PAGE, ViewOptions::default(), |root| {
        let Content::Frame { children } = root.content else { panic!("article frame") };
        assert_eq!(children.len(), a.row_count());
        children.iter().map(|n| match n.content {
            Content::Text { text } => (n.bounds, text.to_owned(), None),
            Content::Button { label, action, enabled: true, .. } => (n.bounds, label.to_owned(), Some(action)),
            _ => panic!("unexpected ordinary declaration"),
        }).collect()
    })
}

#[test]
fn two_authored_cherokee_senses_keep_their_own_marks_and_link_occurrences() {
    let e: Value = serde_json::from_str(include_str!("fixtures/chr-direct/entry.json")).unwrap();
    let old = Article::from_entry(&e).unwrap();
    let new = Article::from_entry_with_android_definition_marks(&e).unwrap();
    assert!(new.limitations().contains(&Limitation::BlockLayout));
    assert_eq!(new.limitations(), old.limitations());
    let before = rows(&old);
    let after = rows(&new);
    assert_eq!(before.len(), after.len());
    let mut links = vec![];
    let mut marks = vec![];
    for (i, ((a, text, id), (b, shown, current))) in before.iter().zip(&after).enumerate() {
        assert_eq!(a, b);
        if id.is_none() && text == "1. " {
            marks.push(i);
            assert_eq!(shown, "01");
        } else { assert_eq!(text, shown); }
        match (*id, *current) {
            (None, None) => (),
            (Some(id), Some(current)) => {
                let link = new.visible_action(current, PAGE, ViewOptions::default()).unwrap();
                assert_eq!(old.action(id), Some(link));
                assert!(!links.iter().any(|&(_, seen, _)| seen == current));
                links.push((i, current, link));
            }
            _ => panic!("row changed action ownership"),
        }
    }
    assert_eq!(marks.len(), 2);
    assert_eq!(links.len(), 4);
    for ((i, _, link), (label, target)) in links.iter().zip([
        ("ᎩᎵᏏ", "ᎩᎵᏏ"), ("ᏗᏲᎯᏍᏗ", "ᏗᏲᎯᏍᏗ"),
        ("ᎩᎵᏏ", "ᎩᎵᏏ"), ("ᏗᏲᎯᏍᏗ", "abuse"),
    ]) {
        assert_eq!(after[*i].1, label);
        assert_eq!(*link, Link::Internal { target, fragment: None });
    }
    for ((i, link), suffix) in marks.into_iter().zip([links[1].0, links[3].0])
        .zip([" (di-yo-hi-s-di)", "."]) {
        assert_eq!(link, i + 1);
        assert_eq!(after[i + 2].1, suffix);
        assert!(after[i + 2].2.is_none());
    }
}

#[test]
fn marks_preserve_authored_text_and_never_relabel_an_ordered_item_or_literal() {
    let block = |kind: &str, number: &str, text: &str| json!({
        "kind":kind, "number":number, "spans":[{"kind":"text","text":text}]
    });
    let e = json!({"title":"t","sections":[{"title":"","blocks":[
        block("definition","7","sense"), block("definition","10"," ten"),
        block("definition","02.003","nested"), block("definition","1..2","other"),
        block("definition","","empty"), block("list_item","7","item"),
        block("paragraph","","7. literal"),
        {"kind":"definition","number":"4","spans":[
            {"kind":"link","text":"body","target":"dest","target_fragment":"","trail":"s"}]}
    ]}]});
    let old = Article::from_entry(&e).unwrap();
    let new = Article::from_entry_with_android_definition_marks(&e).unwrap();
    let raw = rows(&old);
    let marked = rows(&new);
    let labels = |v: &[(IRect, String, Option<ActionId>)]| v.iter().map(|r| r.1.clone()).collect::<Vec<_>>();
    assert_eq!(labels(&raw), ["t","7. sense","10.  ten","02.003. nested","1..2. other",
        "• empty","7. item","7. literal","4. ","body","s"]);
    assert_eq!(labels(&marked), ["t","07 sense","10  ten","02.003 nested","1..2. other",
        "• empty","7. item","7. literal","04","body","s"]);
    assert_eq!(new.action(marked[9].2.unwrap()), Some(Link::Internal { target:"dest", fragment:Some("") }));
    assert!(marked[8].2.is_none() && marked[10].2.is_none());
}
