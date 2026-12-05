//! Opt-in projection of one decoded Web entry. Callers validate the package in
//! the Web reader first. This bridge neither decodes wire data nor implements
//! article rendering or navigation. An accepted projection is not pixel parity.
//! The wasm dock is separate; the Web application remains the route owner.

use native_ui::IRect;
use serde_json::Value;
use std::{fmt, ops::Range};
use wikidict_native_ui::{Article, Limitation, RenderError, ViewOptions};

#[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
mod shell;
#[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
mod web;
#[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
mod search_results;
#[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
mod word_lists;
#[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
mod cards;
#[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
mod challenges;
#[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
mod dictionaries;
#[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
mod catalogue;
#[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
mod settings;
#[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
mod settings_slider;
#[cfg(any(test, all(target_arch = "wasm32", target_os = "unknown")))]
mod settings_scale;

#[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
pub use shell::{MainNavigation, mount_main_navigation};

#[derive(Debug)]
pub enum BridgeError {
    /// A required Web entry field is missing or has the wrong JSON type.
    InvalidField(&'static str),
    Render(RenderError),
    /// The shared projection would lose semantics. Do not mount its partial view.
    Unsupported(Limitation),
    InvalidPage(&'static str),
}

impl fmt::Display for BridgeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidField(key) => write!(f, "Invalid decoded entry field: {key}"),
            Self::Render(error) => fmt::Display::fmt(error, f),
            Self::Unsupported(reason) => write!(f, "Unsupported decoded entry: {reason:?}"),
            Self::InvalidPage(message) => f.write_str(message),
        }
    }
}

impl std::error::Error for BridgeError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Render(error) => Some(error),
            _ => None,
        }
    }
}

/// Takes the entry itself from `blob.js` / `readEntry`, not a results envelope.
/// Web metadata is flattened on the entry. Do not synthesize a native schema:
/// the shared renderer owns field interpretation, row order and action IDs.
pub fn article_from_decoded(entry: &Value) -> Result<Article, BridgeError> {
    for key in ["title", "kind", "language_code", "presentation_version"] {
        if entry.get(key).and_then(Value::as_str).is_none() {
            return Err(BridgeError::InvalidField(key));
        }
    }
    if !matches!(entry.get("language"), Some(Value::Null | Value::String(_))) {
        return Err(BridgeError::InvalidField("language"));
    }
    for key in ["display_title", "preamble_spans", "sections", "references", "media"] {
        if entry.get(key).and_then(Value::as_array).is_none() {
            return Err(BridgeError::InvalidField(key));
        }
    }
    if entry.get("organization").and_then(Value::as_object).is_none() {
        return Err(BridgeError::InvalidField("organization"));
    }

    let article = Article::from_entry(entry).map_err(BridgeError::Render)?;
    if let Some(&reason) = article.limitations().first() {
        return Err(BridgeError::Unsupported(reason));
    }
    Ok(article)
}

/// Nonempty, end-exclusive range of complete row slots for the default widget view. The
/// host must render with the same bounds and options, and check actual overflow.
pub fn row_window(
    article: &Article,
    bounds: IRect,
    first_row: usize,
) -> Result<Range<usize>, BridgeError> {
    let options = ViewOptions {
        first_row,
        ..ViewOptions::default()
    };
    // Validate before passing bounds to backends that use signed subtraction.
    if !matches!(bounds.right.checked_sub(bounds.left), Some(1..)) {
        return Err(BridgeError::InvalidPage("Invalid article viewport width"));
    }
    if !matches!(bounds.bottom.checked_sub(bounds.top), Some(1..)) {
        return Err(BridgeError::InvalidPage("Invalid article viewport height"));
    }
    let count = article.row_count();
    if first_row >= count {
        return Err(BridgeError::InvalidPage("First row is outside the article"));
    }
    let rows = article.visible_rows(bounds, options);
    if rows.start != first_row || rows.end > count || rows.is_empty() {
        return Err(BridgeError::InvalidPage(
            "Viewport cannot show the requested full row slots",
        ));
    }
    Ok(rows)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_positive_but_unrepresentable_extents() {
        let entry = serde_json::from_str(include_str!("../tests/supplemental-ecole.json")).unwrap();
        let article = article_from_decoded(&entry).unwrap();
        for bounds in [
            IRect::new(i32::MIN, 0, 0, 100),
            IRect::new(0, -1, 100, i32::MAX),
        ] {
            assert!(matches!(
                row_window(&article, bounds, 0),
                Err(BridgeError::InvalidPage(_))
            ));
        }
    }
}
