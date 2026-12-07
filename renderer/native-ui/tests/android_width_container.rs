// Original retained installed-reader capture; no fixture extraction or Reader is run here.
use native_ui::{IRect,dsl::{ActionId,Content}};
use serde_json::{Value,json};
use wikidict_native_ui::{Article,Link,Limitation,SectionResolution,ViewOptions};

fn pt() -> Value {
    let raw=include_str!("../../../desktop/tests/fixtures/vi-barracuda-pt-installed-decoder.json");
    assert_eq!(raw.len(),75835);
    let envelope:Value=serde_json::from_str(raw).unwrap();
    assert_eq!(envelope["operation"],"lookup");
    assert_eq!(envelope["entries"][0]["language_code"],"pt");
    envelope["entries"][0].clone()
}
const IPA:&str="Wiktionary:IPA";
const NOTE:&str="Phụ lục:Cách phát âm tiếng Bồ Đào Nha";
const BR:&str="https://vi.wikipedia.org/wiki/Ti%E1%BA%BFng_B%E1%BB%93_%C4%90%C3%A0o_Nha_Brasil";
const RIO:&str="https://vi.wikipedia.org/wiki/Carioca#Ph%C6%B0%C6%A1ng_ng%E1%BB%AF_x%C3%A3_h%E1%BB%99i";
const OMIT:&str="Unsupported content";
type Row<'a>=(String,Option<(ActionId,Link<'a>)>);
fn rows(a:&Article) -> Vec<Row<'_>> {
    let area=IRect::new(0,0,480,48000);
    a.with_view(area,ViewOptions::default(),|n|{
        let Content::Frame{children}=n.content else {panic!("not the actual Article frame")};
        assert_eq!(children.len(),a.row_count());
        children.iter().map(|n| match n.content {
            Content::Button{label,action,enabled:true,..}=>(label.to_owned(),Some((action,a.visible_action(action,area,Default::default()).unwrap()))),
            Content::Text{text}=>(text.to_owned(),None),
            _=>panic!("unexpected row"),
        }).collect()
    })
}
fn opaque(e:&Value)->Value {
    let mut e=e.clone();
    e["sections"][2]["blocks"][1]["container"]["style"]["outside_profile"]=json!(true);
    e
}
fn start(r:&[Row<'_>])->usize {
    r.iter().position(|(t,d)| t=="-udɐ" && d.is_some_and(|(_,l)|
        l==Link::Internal{target:"Vần:Tiếng Bồ Đào Nha/udɐ",fragment:None})).unwrap()+1
}
fn same(a:&[Row<'_>],b:&[Row<'_>]) {
    assert_eq!(a.len(),b.len());
    for ((ta,da),(tb,db)) in a.iter().zip(b) {
        assert_eq!(ta,tb);assert_eq!(da.map(|p|p.1),db.map(|p|p.1));
    }
}
#[test]
fn actual_width_owner_exposes_only_its_ordered_source_occurrences() {
    let e=pt();
    let reading=Article::from_android_entry(&e).unwrap();
    let refused=Article::from_android_entry(&opaque(&e)).unwrap();
    let (r,old)=(rows(&reading),rows(&refused));
    let i=start(&old);assert_eq!(start(&r),i);
    assert!(old[i].0==OMIT && old[i].1.is_none());
    let end=r.len()-(old.len()-i-1);
    same(&r[..i],&old[..i]);same(&r[end..],&old[i+1..]);
    // The TOP-LEVEL following list has its own pair. Not one of the nested three.
    let extra:Vec<_>=r[end..].iter().filter_map(|(_,d)|d.map(|x|x.1))
        .filter(|l| matches!(l,Link::Internal{target:IPA|NOTE,fragment:None})).collect();
    assert_eq!(extra,[Link::Internal{target:IPA,fragment:None},Link::Internal{target:NOTE,fragment:None}]);
    let inner=&r[i..end];
    let expected_body=concat!("\u{a0}","• (Brasil) IPA(ghi chú): /ba.ʁaˈku.dɐ/ [ba.haˈku.dɐ]",
        "• (Rio de Janeiro) IPA(ghi chú): /ba.ʁaˈku.dɐ/ [ba.χaˈku.dɐ]",
        "• (Miền Nam Brasil) IPA(ghi chú): /ba.ʁaˈku.da/ [ba.haˈku.da]");
    assert_eq!(inner.iter().map(|row|row.0.as_str()).collect::<String>(),expected_body);
    let ipa=("IPA",Link::Internal{target:IPA,fragment:None});
    let note=("ghi chú",Link::Internal{target:NOTE,fragment:None});
    let expected=[("Brasil",Link::External{target:BR}),ipa,note,("Rio de Janeiro",Link::External{target:RIO}),ipa,note,ipa,note];
    let actual:Vec<_>=inner.iter().filter_map(|(s,d)|d.map(|(_,link)|(s.as_str(),link))).collect();
    assert_eq!(actual,expected);
    let ids:Vec<_>=inner.iter().enumerate().filter_map(|(off,(_,d))|d.map(|(id,_)|(i+off,id))).collect();
    let one=IRect::from_xywh(7,12,480,95); // exactly one complete 48px slot
    for (k,&(at,id)) in ids.iter().enumerate() {
        let page=ViewOptions{first_row:at,..Default::default()};
        assert_eq!(reading.visible_action(id,one,page),Some(expected[k].1));
        for &(other,stale) in &ids {if other!=at {assert!(reading.visible_action(stale,one,page).is_none());}}
        assert!(refused.action(id).is_none());
    }
    let fresh=Article::from_android_entry(&e).unwrap();
    assert!(ids.iter().all(|&(_,old)|fresh.action(old).is_none()));
    for limitation in [Limitation::Container,Limitation::BlockLayout,Limitation::Organization] {
        assert!(reading.limitations().contains(&limitation));
    }
    assert_eq!(reading.section_destination("Cách_phát_âm_2"),SectionResolution::Unsupported);
    // Compare each other constructor with ITS OWN same-mode control.
    for build in [Article::from_entry,Article::from_entry_with_android_definition_marks] {
        let a=build(&e).unwrap();let b=build(&opaque(&e)).unwrap();
        same(&rows(&a),&rows(&b));
    }
}
#[test]
fn any_late_fault_keeps_the_whole_container_opaque_and_the_outside_pair() {
    let base=pt();
    for fault in 0..22 {
        let mut e=base.clone();
        let c=&mut e["sections"][2]["blocks"][1]["container"];
        let last=&mut c["blocks"][3];
        let ss=last["spans"].as_array_mut().unwrap();
        // The failing span follows several real internal links. The positive
        // outside pair and the other language/body rows must remain unchanged.
        let s=ss.last_mut().unwrap();
        match fault {
            0=>s["text"]=json!("x\u{0}y"),
            1=>s["unknown_owner"]=json!({"id":"hidden"}),
            2=>s["font_scale"]=json!(0),
            3=>s["classes"]=json!("display-none"),
            4=>s["target_fragment"]=json!(""),
            5=>*s=json!({"kind":"link","text":"\u{3164}","target":"title"}),
            6..=8=>{let target=["File:Test.ogg","iMaGe:Test","Special:Booksources/9780000000000"][fault-6];
                *s=json!({"kind":"link","text":"go","target":target});}
            9..=11=>{let target=["https://example.org/<bad>","https://example.org?<bad>/x","https://x#a/b#c"][fault-9];
                *s=json!({"kind":"external_link","text":"go","target":target});}
            12=>*s=json!({"kind":"link","text":"go","target":"word#sense"}),
            13=>last["anchor"]=json!("sense"),
            14=>last["container"]=json!({"blocks":[]}),
            15=>last["spans"]=Value::Null,
            16=>c["style"]["max_width"]["length"]["unit"]=json!("px"),
            17=>c["style"]["display"]=json!("hidden"),
            18=>e["organization"]["unknown_owner"]=json!({"id":"sense"}),
            19=>e["organization"]["lexemes"][0]["definitions"][0]["form"]=json!({"target":"sense"}),
            20=>last["spans"]=json!(vec![json!({"kind":"text","text":"x"});257]),
            _=>e["sections"][2]["blocks"][1]["anchor_fallback"]=json!("sense"),
        }
        let a=Article::from_android_entry(&e).unwrap();
        let b=Article::from_android_entry(&opaque(&e)).unwrap();
        let (r,want)=(rows(&a),rows(&b)); same(&r,&want);
        let i=start(&r); assert!(r[i].0==OMIT && r[i].1.is_none(),"fault {fault}");
        assert_eq!(r[i+1..].iter().filter(|(s,d)| s=="IPA" && d.is_some()).count(),1);
        assert!(a.limitations().contains(&Limitation::Container));
    }
}
