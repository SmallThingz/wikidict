//! Borrowed presentation for a direct language record with ordinary meaning sections.
//! A projection, **not** a mount capability or a routing exception. The stock Article
//! path remains strict. A client needs native inline links inside *and outside*
//! disclosure summaries, heading/list semantics and flow typography to consume this.
use serde_json::Value;
use std::{collections::HashSet, fmt};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Reject { Outside, Invalid(&'static str), Unsupported(&'static str) }
impl fmt::Display for Reject {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result { write!(f, "{self:?}") }
}
impl std::error::Error for Reject {}
use Reject::{Invalid, Unsupported};
type Check<T> = Result<T, Reject>;

/// Original selection identity; not proof of dictionary membership or a dispatch grant.
#[derive(Debug)]
pub struct Source<'a> {
    pub edition: &'a str, pub dictionary: &'a str, pub context: &'a str, pub raw_key: &'a str,
}
#[derive(Debug)]
pub struct DirectLexical<'a> {
    pub source: Source<'a>, pub title: &'a str, pub language: &'a str,
    /// Collection metadata, not an inferred shaping language for body or heading runs.
    pub language_code: &'a str, pub sections: Vec<Section<'a>>,
}
#[derive(Debug)]
pub enum Section<'a> {
    /// Nonempty language-owner block list, all stock-invisible, no destinations.
    /// Already represented by the language eyebrow; do not draw an Overview control.
    Omitted { section: usize, blocks: usize },
    Meaning(Meaning<'a>),
}
/// Each instance is a separate initially-open disclosure. Its summary owns *one*
/// authored heading, named by title. Summary links do not toggle the disclosure.
#[derive(Debug)]
pub struct Meaning<'a> {
    pub section: usize, pub title: &'a str, pub level: u8, pub anchor: &'a str,
    pub anchor_fallback: &'a str, pub heading: Flow<'a>, pub body: Vec<Body<'a>>,
}
#[derive(Debug)]
pub enum Body<'a> {
    Paragraph(Flow<'a>),
    /// Native ordered list with one list item per sense. Do not add a second text marker.
    Ordered(Vec<Sense<'a>>),
}
#[derive(Debug)]
pub struct Sense<'a> { pub number: i32, pub content: Flow<'a> }
/// All runs share one inline flow, never separate widget rows.
#[derive(Debug)]
pub struct Flow<'a> { pub block: usize, pub runs: Vec<Inline<'a>> }
/// Local to this returned record. The backend must bind an occurrence to its own
/// live publication and native input event; equality of these coordinates is not authority.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash)]
pub struct Occurrence { pub section: usize, pub block: usize, pub run: usize }
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum InlineKind<'a> {
    Text,
    /// Authored line break. Not an ASCII space or a separately selectable widget.
    Break,
    /// Original internal destination, absent target_fragment. Not a summary toggle.
    Link { target: &'a str },
}
#[derive(Debug)]
pub struct Inline<'a> {
    pub occurrence: Occurrence, pub kind: InlineKind<'a>, pub text: &'a str, pub bold: bool,
    /// Relative to the containing summary or body, not the entry title, pixels or the UI locale.
    pub context_scale: Option<f64>,
    /// Original admitted class token, not authority to invent CSS or a style mapping.
    pub classes: &'a str,
}

fn keys(v: &Value, required: &[&str], optional: &[&str], what: &'static str) -> Check<()> {
    let map = v.as_object().ok_or(Invalid(what))?;
    if required.iter().any(|k| !map.contains_key(*k)) { return Err(Invalid(what)); }
    if map.keys().any(|k| !required.contains(&k.as_str()) && !optional.contains(&k.as_str())) {
        return Err(Unsupported(what));
    }
    Ok(())
}
fn s<'a>(v: &'a Value, k: &'static str) -> Check<&'a str> {
    v[k].as_str().filter(|s| !s.contains('\0')).ok_or(Invalid(k))
}
fn arr<'a>(v: &'a Value, k: &'static str) -> Check<&'a [Value]> {
    v[k].as_array().map(Vec::as_slice).ok_or(Invalid(k))
}
fn int(v: &Value, k: &'static str) -> Check<u64> { v[k].as_u64().ok_or(Invalid(k)) }
fn only(test: bool, k: &'static str) -> Check<()> {
    if test { Ok(()) } else { Err(Unsupported(k)) }
}
// ECMAScript trim semantics (not Rust is_whitespace; e.g. NEL and BOM differ).
fn space(c: char) -> bool {
    matches!(c, '\u{9}'..='\u{d}'|' '|'\u{a0}'|'\u{1680}'|'\u{2000}'..='\u{200a}'|
        '\u{2028}'|'\u{2029}'|'\u{202f}'|'\u{205f}'|'\u{3000}'|'\u{feff}')
}
fn simple_target(t: &str) -> bool {
    !t.is_empty() && t.trim_matches(space)==t &&
        t.chars().all(|c| c.is_alphanumeric() || matches!(c, ' '|'-'|'\''))
}
fn inline(v: &Value, at: Occurrence) -> Check<Inline<'_>> {
    keys(v,&["kind","role","text","target","trail","language","classes","direction","explanation",
        "foreground","background","bold","italic","code","small","superscript","subscript","strike",
        "underline"], &["font_scale"], "inline owner")?;
    only(s(v,"role")?=="normal" && v["foreground"].is_null() && v["background"].is_null(),"inline style")?;
    for k in ["trail","language","direction","explanation"] { only(s(v,k)?.is_empty(),k)?; }
    for k in ["italic","code","small","superscript","subscript","strike","underline"] {
        only(!v[k].as_bool().ok_or(Invalid(k))?,k)?;
    }
    let classes=s(v,"classes")?;
    only(matches!(classes,""|"toccolours"),"classes")?;
    let context_scale=v.get("font_scale").map(|n| n.as_f64().ok_or(Invalid("font_scale"))).transpose()?;
    only(context_scale.is_none_or(|n| n.is_finite() && (0.25..=4.).contains(&n)),"font scale")?;
    let bold=v["bold"].as_bool().ok_or(Invalid("bold"))?;
    let text=s(v,"text")?;
    let target=s(v,"target")?;
    let kind=match s(v,"kind")? {
        "text" if target.is_empty() && !text.is_empty() && !text.chars().any(char::is_control) => InlineKind::Text,
        "line_break" if text=="\n" && target.is_empty() && classes.is_empty() && !bold && context_scale.is_none() => InlineKind::Break,
        "link" if simple_target(target) && !text.trim_matches(space).is_empty() &&
            !text.chars().any(char::is_control) => InlineKind::Link{target},
        _=>return Err(Unsupported("run kind or content")),
    };
    Ok(Inline{occurrence:at,kind,text,bold,context_scale,classes})
}
fn validate_block(b: &Value) -> Check<()> {
    keys(b,&["kind","depth","level","path","number","anchor","anchor_fallback","spans"],&[],"block owner")
}
// Match the stock article's cumulative presentation item bound without charging a
// record for strings it borrows. Oversize input is not an unsupported UI feature.
fn charge(left: &mut usize, count: usize) -> Check<()> {
    *left = left.checked_sub(count).ok_or(Invalid("presentation item limit"))?;
    Ok(())
}
fn flow<'a>(b:&'a Value, section:usize, block:usize, left:&mut usize) -> Check<Flow<'a>> {
    let values = arr(b, "spans")?;
    charge(left, values.len())?;
    let runs=values.iter().enumerate().map(|(run,v)| inline(v,Occurrence{section,block,run}))
        .collect::<Check<Vec<_>>>()?;
    Ok(Flow{block,runs})
}
fn visible(f:&Flow<'_>) -> bool { f.runs.iter().any(|r| !r.text.trim_matches(space).is_empty()) }
// Do not accept a visible block whose run sequence stock would compact differently.
fn intact(f:&Flow<'_>) -> Check<()> {
    for (i,r) in f.runs.iter().enumerate() {
        if r.kind==InlineKind::Text && r.text.trim_matches(space).is_empty() && r.context_scale.unwrap_or(1.)==1. {
            only(i!=0 && i+1<f.runs.len() && f.runs[i-1].kind!=InlineKind::Break,"edge separator")?;
        }
    }
    Ok(())
}

fn lower_section<'a>(v:&'a Value, index:usize, language:&str,
                     ids:&mut HashSet<&'a str>, left:&mut usize) -> Check<Section<'a>> {
    keys(v,&["level","title","anchor","anchor_fallback","blocks"],&[],"section owner")?;
    let title=s(v,"title")?; let anchor=s(v,"anchor")?; let anchor_fallback=s(v,"anchor_fallback")?;
    let level=u8::try_from(int(v,"level")?).map_err(|_|Invalid("level"))?;
    only((1..=6).contains(&level) && !title.trim_matches(space).is_empty(),"section level/title")?;
    let blocks=arr(v,"blocks")?;
    charge(left, blocks.len())?;
    let mut heading=None; let mut body=Vec::new(); let mut saw_sense=false; let mut in_list=false;
    for (i,b) in blocks.iter().enumerate() {
        validate_block(b)?;
        let kind=s(b,"kind")?; let depth=int(b,"depth")?; let l=int(b,"level")?;
        let path=s(b,"path")?; let number=s(b,"number")?;
        let a=s(b,"anchor")?; let alias=s(b,"anchor_fallback")?;
        let f=flow(b,index,i,left)?;
        if kind=="heading" {
            only(i==0 && depth==0 && l==u64::from(level) && path.is_empty() && number.is_empty()
                && !anchor.is_empty() && (a,alias)==(anchor,anchor_fallback),"heading companion")?;
            only(f.runs.iter().any(|r| matches!(r.kind,InlineKind::Link{..})),"nonrich heading")?;
            intact(&f)?;
            let label:String=f.runs.iter().map(|r|r.text).collect();
            // Companion matching and the accessible heading name use different trim sets.
            // This profile names the heading by its original title, hence cannot admit a
            // title that loses an additional ECMAScript whitespace character in the AX name.
            only(title.trim_matches(space)==title,"heading accessible name")?;
            only(label.trim_matches(|c| matches!(c,' '|'\t'|'\r'|'\n'|'\u{a0}'))==title,"heading label")?;
            heading=Some(f);continue;
        }
        only(a.is_empty() && alias.is_empty() && l==0,"additional destination")?;
        match kind {
            "paragraph" if depth==0 && path.is_empty() && number.is_empty()=>{
                in_list=false;
                if visible(&f) { intact(&f)?; body.push(Body::Paragraph(f)); }
            }
            "definition" if depth==1 && path=="#"=> {
                let n=number.parse::<i32>().map_err(|_|Unsupported("sense ordinal"))?;
                only(n>0 && n.to_string()==number && visible(&f),"ordered sense")?;
                intact(&f)?;
                if !in_list { body.push(Body::Ordered(Vec::new())); }
                let Some(Body::Ordered(list))=body.last_mut() else {return Err(Invalid("list owner"));};
                list.push(Sense{number:n,content:f});in_list=true;saw_sense=true;
            }
            _=>return Err(Unsupported("block kind/layout")),
        }
    }
    if let Some(heading)=heading {
        only(saw_sense,"non-meaning section")?;
        only(ids.insert(anchor),"colliding destination")?;
        if !anchor_fallback.is_empty() && anchor_fallback!=anchor {
            only(ids.insert(anchor_fallback),"colliding destination")?;
        }
        Ok(Section::Meaning(Meaning{section:index,level,title,anchor,anchor_fallback,heading,body}))
    }else{
        only(!blocks.is_empty() && body.is_empty() && level==2 && title==language &&
            anchor.is_empty() && anchor_fallback.is_empty(),"unrepresented section")?;
        Ok(Section::Omitted{section:index,blocks:blocks.len()})
    }
}

impl<'a> DirectLexical<'a> {
    /// Nonpublishing fast offer. No row allocation, action ID, layout, hit or
    /// destination authority. An ordinary DPRA page is not a lexical refusal.
    /// Only inspect a first heading and later top-level definition in the SAME
    /// ordinary section; do not mine tables/children or compare a word to a fixture.
    /// The consumer must still prefer any supported stock projection and then
    /// validate the entire entry and its independently supplied hit.
    pub fn is_candidate(entry: &Value) -> bool {
        if entry["kind"] != "language" || entry["presentation_version"] != "DPRA"
            || !entry["redirect"].is_null() || !entry["alias"].is_null() {
            return false;
        }
        let Some(sections) = entry["sections"].as_array() else { return false };
        let mut left = crate::ITEM_LIMIT;
        if charge(&mut left, sections.len()).is_err() { return false; }
        for section in sections {
            if !section["anchor"].as_str().is_some_and(|a| !a.is_empty()) { continue; }
            let Some(blocks) = section["blocks"].as_array() else { continue };
            if charge(&mut left, blocks.len()).is_err() { return false; }
            let Some((heading, body)) = blocks.split_first() else { continue };
            if heading["kind"] != "heading" { continue; }
            let Some(runs) = heading["spans"].as_array() else { continue };
            if charge(&mut left, runs.len()).is_err() { return false; }
            if runs.iter().any(|s| s["kind"] == "link" && s["target"].as_str().is_some_and(|t| !t.is_empty()))
                && body.iter().any(|b| b["kind"] == "definition" && b["depth"].as_u64() == Some(1) && b["path"] == "#") {
                return true;
            }
        }
        false
    }

    /// Input is the complete decoded direct entry and the unmodified Worker hit, not
    /// a selected run or just a title. A followed alias is explicitly outside.
    pub fn from_returned(entry:&'a Value,hit:&'a Value) -> Check<Self> {
        if s(entry,"kind")? != "language" || entry.get("redirect").is_some_and(|v|!v.is_null()) ||
            entry.get("alias").is_some_and(|v|!v.is_null()) { return Err(Reject::Outside); }
        keys(entry,&["kind","language_code","language","title","presentation_version","display_title","sections",
            "preamble_spans","organization","references","media","source_edition","source_title",
            "navigation_context"],&["alias","redirect"],"entry owner")?;
        only(s(entry,"presentation_version")?=="DPRA","presentation version")?;
        for k in ["display_title","preamble_spans","references","media"] { only(arr(entry,k)?.is_empty(),k)?; }
        let language=s(entry,"language")?; let language_code=s(entry,"language_code")?; let title=s(entry,"title")?;
        let edition=s(entry,"source_edition")?; let context=s(entry,"navigation_context")?;
        keys(hit,&["dictionary","context","raw_key","title","kind","language","source_edition"],&[],"source selection")?;
        let dictionary=s(hit,"dictionary")?;let raw_key=s(hit,"raw_key")?;
        only(!language.trim_matches(space).is_empty() && !language_code.is_empty() && simple_target(title) &&
            s(entry,"source_title")?==title && s(hit,"title")?==title && raw_key==title &&
            !context.is_empty() && dictionary==context && s(hit,"context")?==context && s(hit,"kind")?=="language" &&
            s(hit,"language")?==language && edition.strip_suffix("wiktionary").is_some_and(|code| !code.is_empty() && code.bytes().all(
                |b| b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b,b'-'|b'_'))) &&
            s(hit,"source_edition")?==edition,"original hit")?;
        let org=&entry["organization"];keys(org,&["lexemes","other_sections"],&[],"organization")?;
        let values=arr(entry,"sections")?;let order=arr(org,"other_sections")?;
        let mut left=crate::ITEM_LIMIT;
        charge(&mut left,values.len())?;
        only(arr(org,"lexemes")?.is_empty() && !values.is_empty() && order.len()==values.len() &&
            order.iter().enumerate().all(|(i,v)|v.as_u64()==Some(i as u64)),"nonordinary organization")?;
        let mut ids=HashSet::new();
        let sections=values.iter().enumerate().map(|(i,v)|lower_section(v,i,language,&mut ids,&mut left)).collect::<Check<Vec<_>>>()?;
        only(sections.iter().any(|s|matches!(s,Section::Meaning(_))),"no direct meaning")?;
        Ok(Self{source:Source{edition,dictionary,context,raw_key},title,language,language_code,sections})
    }
}
