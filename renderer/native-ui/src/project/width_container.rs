//! Admit a whole, one-level source owner or leave its old omission intact.
//! No subtree interpretation of unknown JSON. This certificate never issues IDs.
use super::{ordinary_web_target, Value};

fn spend(left: &mut usize, n: usize) -> Option<()> {
    if n > *left { *left = 0; return None; }
    *left -= n;
    Some(())
}

// Test the fixed-size record before visiting any keys (or any child arrays).
fn record(v: &Value, max: usize, field: impl Fn(&str,&Value) -> bool) -> bool {
    v.as_object().is_some_and(|m| m.len() <= max && m.iter().all(|(k,v)| field(k,v)))
}

fn length(v: &Value, unit: &str) -> Option<f64> {
    if v.as_object()?.len() != 1 { return None; }
    let l = v.get("length")?.as_object()?;
    if l.len() != 2 || l.get("unit")?.as_str()? != unit { return None; }
    l.get("value")?.as_f64()
}

fn block_shape(b: &Value, outer: bool) -> bool {
    let depth = match b["kind"].as_str() {
        Some("container") if outer => 0,
        Some("paragraph") if !outer => 0,
        Some("list_item") if !outer => match b["depth"].as_u64() {
            Some(n @ 1..=2) => n, _ => return false,
        },
        _ => return false,
    };
    let path = match depth { 0 => "", 1 => "*", _ => "**" };
    if depth != 0 && b.get("path").or(b.get("list_path")).and_then(Value::as_str) != Some(path) {return false;}
    record(b, 16, |k,v| match k {
        "kind" | "spans" => true, // required kind above, array checked by caller
        "container" => outer,
        "level" => v.as_u64()==Some(0),
        "depth" => v.as_u64()==Some(depth),
        "list_path" | "path" => v.as_str()==Some(path),
        "number" | "anchor" | "anchor_fallback" => v.as_str()==Some(""),
        "table" | "feature" => v.is_null(),
        _ => false,
    })
}

// No source-page (File/Image/Booksources), fragment, or guessed namespace
// router. These two compiled dictionary namespaces have actual source evidence.
fn dictionary_title(s: &str) -> bool {
    let title = match s.split_once(':') {
        Some(("Wiktionary" | "Phụ lục", t)) if !t.contains(':') => t,
        Some(_) => return false,
        None => s,
    };
    title.chars().next().is_some_and(char::is_alphanumeric)
        && title.trim_end()==title && !title.contains('#') && !title.chars().any(char::is_control)
}

// A sufficient ASCII path/one-fragment subset, not an Android URI parser.
// The ordinary validator separately checks DNS/port and complete percent escapes.
fn web(s: &str) -> bool {
    let Some(rest) = s.strip_prefix("https://") else {return false;};
    let Some((authority,path)) = rest.split_once('/') else {return false;};
    if authority.contains(['?','#']) {return false;}
    path.bytes().all(|b| b.is_ascii_alphanumeric() || b"-._~/%#".contains(&b))
        && path.split_once('#').is_none_or(|(_,f)| !f.is_empty() && !f.contains('#'))
        && ordinary_web_target(s)
}

fn span(s: &Value, work: &mut usize) -> Option<()> {
    let m = s.as_object()?;
    if m.len() > 24 {return None;}
    let text = m.get("text")?.as_str()?;
    let target = match m.get("target") { Some(v) => v.as_str()?, None => "" };
    if text.len() > 4096 || target.len() > 4096 {return None;}
    spend(work,text.len()+target.len())?;
    if text.is_empty() || text.contains('\0') {return None;}
    let kind = s["kind"].as_str()?;
    match kind {
        "text" if target.is_empty() => {}
        "link" | "external_link" if text.bytes().any(|b| b.is_ascii_alphanumeric())
            && !text.chars().any(char::is_control) => {
            if kind == "link" {
                // No named/local fragment, split or legacy, in this new scope.
                if !dictionary_title(target) {return None;}
            } else if !web(target) {return None;}
        }
        _ => return None,
    }
    m.iter().all(|(k,v)| match k.as_str() {
        "kind" | "text" | "target" => true,
        "language" | "direction" | "trail" | "explanation" => v.as_str()==Some(""),
        "foreground" | "background" | "tooltip" => v.is_null(),
        "classes" => matches!(v.as_str(),Some("" | "IPA" | "ib-brac qualifier-brac" | "ib-content qualifier-content" | "ib-content qualifier-content extiw"))
            || (v.as_str()==Some("vsToggleElement") && kind=="text" && text=="\u{a0}"),
        "role" => matches!(v.as_str(),Some("normal" | "pronunciation" | "label")),
        "bold" | "italic" | "superscript" => v.is_boolean(),
        "code" | "small" | "subscript" | "strike" | "underline" => v.as_bool()==Some(false),
        "font_scale" => v.as_f64().is_some_and(|n| (0.5..=4.0).contains(&n)),
        "font_scale_basis" => v.as_str()==Some("normal_body") && s.get("font_scale").is_some(),
        _ => false, // includes target_fragment (even empty), paints, hidden/typed owners
    }).then_some(())
}

pub(super) fn children<'a>(b: &'a Value, work: &mut usize) -> Option<&'a [Value]> {
    spend(work,1)?;
    if !block_shape(b,true) || !b.get("spans")?.as_array()?.is_empty() {return None;}
    let c = b.get("container")?;
    if c.as_object()?.len()!=2 {return None;}
    let style = c.get("style")?;
    if style.as_object()?.len()!=2 {return None;}
    let em = length(style.get("width")?,"em")?;
    if !(1.0..=256.0).contains(&em) || length(style.get("max_width")?,"percent")? != 100.0 {return None;}
    let children = c.get("blocks")?.as_array()?;
    if children.is_empty() || children.len()>32 {return None;}
    spend(work,children.len())?;
    let mut remaining = 256usize;
    for child in children {
        if !block_shape(child,false) {return None;}
        let ss = child.get("spans")?.as_array()?;
        if ss.is_empty() {return None;}
        remaining = remaining.checked_sub(ss.len())?;
        spend(work,ss.len())?;
        for s in ss {span(s,work)?;}
    }
    Some(children)
}
