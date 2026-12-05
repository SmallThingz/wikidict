use super::*;

// A span borrows the Entry until we actually need a new style in the article.
struct SpanStyle<'a> {
    language: &'a str,
    family: Option<&'a str>,
    direction: ParagraphBaseDirection,
    basis: Basis,
    scale: f32,
}

impl SpanStyle<'_> {
    fn matches(&self, s: &Style) -> bool {
        self.scale == s.scale && self.basis == s.basis && self.direction == s.direction
            && self.language == s.language.as_ref() && self.family == s.family.as_deref()
    }

    fn intern(self, styles: &mut Vec<Style>) -> usize {
        if self.matches(&styles[0]) { return 0; }
        let last = styles.len() - 1;
        if last != 0 && self.matches(&styles[last]) { return last; }
        styles.push(Style {
            language: self.language.into(), family: self.family.map(Into::into),
            direction: self.direction, basis: self.basis, scale: self.scale,
        });
        last + 1
    }
}

#[derive(Default)]
struct Loss { typography: bool, inline: bool, unknown: bool }

// Same named-face boundary as the ABI: generic aliases are not authored named faces.
fn valid_face(name: &str) -> bool {
    if name.is_empty() || name.len() > 128 || name.starts_with(' ') || name.ends_with(' ')
        || !name.bytes().all(|b| (b' '..=b'~').contains(&b) && b != b'[' && b != b']')
    { return false; }
    let mut words = name.split_ascii_whitespace();
    if let (Some(a), Some(b), None) = (words.next(), words.next(), words.next()) {
        if a.eq_ignore_ascii_case("sans") && b.eq_ignore_ascii_case("serif") { return false; }
    }
    !["serif", "sans-serif", "sans", "monospace", "cursive", "fantasy", "system",
        "system-ui", "ui-serif", "ui-sans-serif", "ui-monospace", "ui-rounded", "emoji",
        "math", "fangsong"].iter().any(|alias| name.eq_ignore_ascii_case(alias))
}

fn family<'a>(value: &'a Value, loss: &mut Loss) -> Result<&'a str, RenderError> {
    let invalid = || RenderError::Invalid("font_family");
    // Even a single requested face is not a promise that native Text will use it.
    loss.typography = true;
    if value.as_str() == Some("sans_serif") { return Ok("sans-serif"); }
    let outer = value.as_object().ok_or_else(invalid)?;
    let stack = outer.get("stack").and_then(Value::as_object).ok_or_else(invalid)?;
    let names = stack.get("names").and_then(Value::as_array).ok_or_else(invalid)?;
    if names.len() > 16 { return Err(invalid()); }
    let fallback = match stack.get("fallback").and_then(Value::as_str) {
        Some("serif") => Some("serif"),
        Some("sans_serif") => Some("sans-serif"),
        Some("css_default") => None,
        _ => return Err(invalid()),
    };
    loss.unknown |= outer.len() != 1 || stack.len() != 2;
    let mut primary = None;
    for name in names {
        let name = name.as_str().filter(|s| valid_face(s)).ok_or_else(invalid)?;
        if primary.is_none() { primary = Some(name); }
    }
    // A Paragraph has just one family field. Never concatenate a CSS stack or
    // invent a generic for css_default. The loss above also covers discarded fallbacks.
    primary.or(fallback).ok_or_else(invalid)
}

// ABI string members can be omitted when defaulted; explicit null is only
// permitted for nullable members such as tooltip and foreground.
fn defaulted_str<'a>(span: &'a Value, key: &'static str) -> Result<&'a str, RenderError> {
    match span.get(key) {
        None => Ok(""),
        Some(v) => v.as_str().ok_or(RenderError::Invalid(key)),
    }
}

fn read_style(span: &Value) -> Result<(SpanStyle<'_>, Loss), RenderError> {
    if !span.is_object() { return Err(RenderError::Invalid("span")); }
    let mut loss = Loss::default();
    let tag = defaulted_str(span, "language")?;
    // ParagraphDeclaration::valid checks subtag syntax, not a BCP 47 registry.
    // The compiled entry may carry other language strings; keep its text readable.
    let language = if tag.split('-').all(|s| !s.is_empty() && s.bytes().all(|b| b.is_ascii_alphanumeric())) {
        tag
    } else { "und" };
    let dir = defaulted_str(span, "direction")?;
    let direction = match dir {
        "" | "auto" => ParagraphBaseDirection::Auto,
        "ltr" => ParagraphBaseDirection::Ltr,
        "rtl" => ParagraphBaseDirection::Rtl,
        _ => return Err(RenderError::Invalid("direction")),
    };
    let number = span.get("font_scale").filter(|v| !v.is_null());
    let basis = match span.get("font_scale_basis") {
        None => Basis::Context,
        Some(v) => match v.as_str() {
            Some("context") => Basis::Context,
            Some("normal_body") if number.is_some() => Basis::NormalBody,
            Some("css_px") if number.is_some() => Basis::CssPx,
            _ => return Err(RenderError::Invalid("font_scale_basis")),
        },
    };
    let scale = match number {
        None => 1.0,
        Some(v) => {
            let n = v.as_f64().ok_or(RenderError::Invalid("font_scale"))?;
            let scale = n as f32;
            if n < 0.0 || !scale.is_finite() || (scale == 0.0 && n != 0.0) {
                return Err(RenderError::Invalid("font_scale"));
            }
            scale // A real zero is intentional: the caller omits the row AND its action.
        }
    };
    let family = span.get("font_family").filter(|v| !v.is_null())
        .map(|v| family(v, &mut loss)).transpose()?;
    loss.typography |= !tag.is_empty() || !dir.is_empty() || scale != 1.0 || basis != Basis::Context;
    if let Some(policy) = opt_str(span, "font_features")? {
        if !matches!(policy, "normal" | "seven_on") { return Err(RenderError::Invalid("font_features")); }
        loss.typography = true;
    }
    for key in ["bold", "italic", "code", "small", "superscript", "subscript", "strike", "underline"] {
        if let Some(value) = span.get(key) {
            loss.inline |= value.as_bool().ok_or(RenderError::Invalid(key))?;
        }
    }
    loss.inline |= !defaulted_str(span, "classes")?.is_empty();
    loss.inline |= !defaulted_str(span, "explanation")?.is_empty();
    loss.inline |= !matches!(defaulted_str(span, "role")?, "" | "normal");
    for key in ["foreground", "background", "tooltip"] {
        if let Some(v) = span.get(key).filter(|v| !v.is_null()) {
            if !v.is_string() { return Err(RenderError::Invalid(key)); }
            loss.inline = true;
        }
    }
    for key in ["inline_style", "link_paint"] {
        if let Some(v) = span.get(key).filter(|v| !v.is_null()) {
            if !v.is_object() { return Err(RenderError::Invalid(key)); }
            loss.inline = true;
        }
    }
    Ok((SpanStyle { language, family, direction, basis, scale }, loss))
}

impl Article {
    pub(super) fn span_style(&mut self, span: &Value) -> Result<usize, RenderError> {
        let (style, loss) = read_style(span)?;
        if loss.typography { self.note(Limitation::Typography); }
        if loss.inline { self.note(Limitation::InlineStyle); }
        if loss.unknown { self.note(Limitation::UnknownField); }
        Ok(style.intern(&mut self.styles))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn neighboring_styles_borrow_until_a_new_slot_is_needed() {
        let mut styles = vec![Style::default()];
        let span = json!({"language":"ar-EG","direction":"rtl","font_scale":18,"font_scale_basis":"css_px",
            "font_family":{"stack":{"names":["First","Second"],"fallback":"serif"}}});
        let (s, loss) = read_style(&span).unwrap();
        assert!(loss.typography);
        assert_eq!(s.family, Some("First"));
        assert!(s.direction == ParagraphBaseDirection::Rtl && s.scale == 18.0 && s.basis == Basis::CssPx);
        assert_eq!(s.intern(&mut styles), 1);
        assert_eq!(read_style(&json!({})).unwrap().0.intern(&mut styles), 0);
        assert_eq!(read_style(&span).unwrap().0.intern(&mut styles), 1);
        assert_eq!(styles.len(), 2);
    }

    #[test]
    fn zero_is_not_missing_and_optional_nulls_are_not_losses() {
        let span = json!({"font_features":null,"font_family":null,"foreground":null,
            "inline_style":null,"tooltip":null,"font_scale":null,"bold":false});
        let (s, loss) = read_style(&span).unwrap();
        assert!(s.matches(&Style::default()) && !loss.inline && !loss.typography && !loss.unknown);
        let span = json!({"font_scale":0,"font_scale_basis":"normal_body"});
        let (s, loss) = read_style(&span).unwrap();
        assert!(s.scale == 0.0 && s.basis == Basis::NormalBody && loss.typography);
    }

    #[test]
    fn reject_wrong_outer_types_even_after_a_loss() {
        for v in [json!({"bold":true,"underline":"yes"}), json!({"font_scale":"0"}),
            json!({"language":4}), json!({"font_scale_basis":"css_px"}), json!({"link_paint":[]})] {
            assert!(read_style(&v).is_err(), "{v}");
        }
    }

    #[test]
    fn unsupported_language_and_paint_do_not_block_text() {
        let span = json!({"text":"صوت","language":"local label","inline_style":{"future_policy":true}});
        let (style, loss) = read_style(&span).unwrap();
        assert_eq!(style.language, "und");
        assert!(loss.typography && loss.inline);
        let span = json!({"language":"project-123456789"});
        assert_eq!(read_style(&span).unwrap().0.language, "project-123456789");
    }
}
