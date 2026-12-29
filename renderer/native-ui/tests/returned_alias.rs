// readEntry(exact("Abandon", Unclassified)) with all three original
// desktop/web/testdata/chr-redirect members. DAL1 payload SHA256
// f9b71dad26ca2bbd208e5c2cc68ade65d396199281090f907bbde1fa1b7b57b5.
// IDs in these two fixture files are opaque per-import IDs, not kind names.
use serde_json::{Value, json};
use wikidict_native_ui::{Article, Limitation, Link, alias::{AliasError, UnfollowedAlias}};

fn original() -> (Value, Value) {
    (serde_json::from_str(include_str!("fixtures/chr-alias/read.json")).unwrap(),
     serde_json::from_str(include_str!("fixtures/chr-alias/hit.json")).unwrap())
}

#[test]
fn real_unclassified_occurrence_preserves_link_and_canonical_title() {
    let (entry, hit) = original();
    assert_eq!(Article::from_entry(&entry).unwrap().limitations(), &[Limitation::Routing]);
    let alias = UnfollowedAlias::from_returned(&entry, &hit).unwrap().unwrap();
    drop((entry, hit)); // no retained serde tree or FFI memory
    assert_eq!((alias.title(), alias.eyebrow(), alias.summary()), ("Abandon","alias","About this entry"));
    assert!(alias.starts_expanded());
    assert_eq!(alias.announcement(), "Redirect to abandon");
    assert_eq!((alias.target(),alias.link_label()), ("abandon","abandon"));
    assert_eq!(alias.link(), Link::Internal {target:"abandon",fragment:None});
}

#[test]
fn follow_flag_not_requested_key_decides_eligibility() {
    let (mut entry, hit) = original();
    entry["redirect"]["followed"] = true.into();
    assert!(UnfollowedAlias::from_returned(&entry, &hit).unwrap().is_none());
    entry["kind"] = "language".into();
    assert!(UnfollowedAlias::from_returned(&entry, &hit).unwrap().is_none());
    entry["kind"] = "alias".into();
    for value in [Value::Null, json!(0), json!("false")] {
        entry["redirect"]["followed"] = value;
        assert!(matches!(UnfollowedAlias::from_returned(&entry,&hit), Err(AliasError::Invalid(_))));
    }
}

#[test]
fn independent_selection_required_including_case_edition_and_context() {
    let (mut entry, hit) = original();
    fn check(e: &Value, h: &Value) -> bool { matches!(UnfollowedAlias::from_returned(e,h), Err(AliasError::Unsupported(_))) }
    assert!(check(&entry, &Value::Null));
    for (key, wrong) in [("context","english"),("dictionary","unclassified"),("kind","alias"),
        ("title","abandon"),("raw_key","Abandon"),("raw_key","1\tabandon"),("source_edition","enwiktionary")] {
        let mut changed = hit.clone();
        changed[key] = wrong.into();
        assert!(check(&entry, &changed), "{key}");
    }
    // Real imports need not have mnemonic IDs.
    let mut imported = hit;
    imported["context"] = "978c9fb3-8ac0-4fb9-9837-212c37dd0081".into();
    imported["dictionary"] = "651f58c8-74ba-4b2c-a772-f293878d590b".into();
    assert!(check(&entry,&imported));
    entry["navigation_context"] = imported["context"].clone();
    assert!(UnfollowedAlias::from_returned(&entry,&imported).unwrap().is_some());
}

#[test]
fn never_fabricates_a_link_from_redirect_metadata() {
    let (entry, hit) = original();
    for (key, wrong) in [("target",json!("Abandon")),("kind",json!("text")),("text",json!("go")),
        ("target_fragment",json!("")),("trail",json!("s")),("bold",json!(true)),
        ("direction",json!("rtl")),("role",json!("annotation")),("unknown",Value::Null)] {
        let mut changed = entry.clone();
        changed["preamble_spans"][0][key] = wrong;
        assert!(UnfollowedAlias::from_returned(&changed,&hit).is_err(), "{key}");
    }
    for runs in [json!([]),json!([entry["preamble_spans"][0],entry["preamble_spans"][0]])] {
        let mut changed = entry.clone();
        changed["preamble_spans"] = runs;
        assert!(UnfollowedAlias::from_returned(&changed,&hit).is_err());
    }
}

#[test]
fn no_hidden_article_owners_or_implicit_fragment_rewrite() {
    let (entry, hit) = original();
    for k in ["sections","references","media","display_title"] {
        let mut v = entry.clone();
        v[k] = json!([{"title":"other"}]);
        assert!(UnfollowedAlias::from_returned(&v,&hit).is_err(), "{k}");
    }
    for path in ["/alias/target_title","/alias/xml_target","/redirect/source_title",
                 "/redirect/target_title","/source_title","/alias/fragment"] {
        let mut v = entry.clone();
        *v.pointer_mut(path).unwrap() = "elsewhere".into();
        assert!(UnfollowedAlias::from_returned(&v,&hit).is_err(), "{path}");
    }
    for target in ["#", "x#y", "File:abandon", "abandon_", " Abandon", "Abandon"] {
        let mut v = entry.clone();
        for path in ["/alias/target_title","/alias/xml_target","/redirect/target_title",
                     "/preamble_spans/0/text","/preamble_spans/0/target"] {
            *v.pointer_mut(path).unwrap() = target.into();
        }
        assert!(UnfollowedAlias::from_returned(&v,&hit).is_err(), "{target}");
    }
}
