//! Normal Web search presentation. The import worker owns hit order and identity.
use js_sys::{Array, Error, Reflect};
use native_ui::{
    IRect,
    dsl::{ActionId, ButtonLabelLayout, Content, Node, TextField},
    web_dom::{MountedDom, MountedTextField, WebDomTarget},
};
use wasm_bindgen::prelude::*;
use web_sys::{Event, HtmlElement};

fn browser_error(error: impl std::fmt::Display) -> JsValue {
    Error::new(&error.to_string()).into()
}

#[wasm_bindgen]
pub struct SearchQuery {
    field: MountedTextField,
    heading: web_sys::Element,
}

impl Drop for SearchQuery {
    fn drop(&mut self) { self.heading.remove(); }
}

#[wasm_bindgen(js_name = mountSearchQuery)]
pub fn mount_search_query(host: &HtmlElement) -> Result<SearchQuery, JsValue> {
    let field = WebDomTarget::new(host)
        .mount_text_field(TextField::new("", "Find a word"))
        .map_err(browser_error)?;
    let input = field.element();
    input.set_id("query");
    input.set_attribute("type", "search")?;
    input.set_attribute("enterkeyhint", "search")?;
    input.set_attribute("placeholder", "Search your dictionaries")?;
    // This WebDom pin has no heading declaration. Keep the semantic heading
    // in the same Rust mount lifetime as its field, not in the JS route.
    let heading = host.owner_document().ok_or_else(|| browser_error("Detached search host"))?
        .create_element("h1")?;
    heading.set_text_content(Some("Find a word"));
    host.insert_before(&heading, Some(input))?;
    Ok(SearchQuery { field, heading })
}

#[wasm_bindgen]
impl SearchQuery {
    pub fn focus(&self) -> Result<(), JsValue> { self.field.element().focus() }

    // Mirror the existing route: every native input (including an IME draft)
    // requests a search. Never rewrite the editor value or disturb its caret.
    #[wasm_bindgen(js_name = valueForInput)]
    pub fn value_for_input(&self, event: &Event) -> Result<Option<String>, JsValue> {
        if event.type_() != "input" || event.target().as_ref().map(AsRef::<JsValue>::as_ref)
            != Some(self.field.element().as_ref()) {
            return Ok(None);
        }
        Ok(Reflect::get(self.field.element(), &"value".into())?.as_string())
    }
}

fn string(hit: &JsValue, key: &str) -> Result<Option<String>, JsValue> {
    let value = Reflect::get(hit, &key.into())?;
    if value.is_null() || value.is_undefined() { return Ok(None); }
    value.as_string().map(Some).ok_or_else(|| browser_error(format_args!("Invalid search hit {key}")))
}

#[wasm_bindgen]
pub struct SearchResults {
    dom: MountedDom,
    hits: Vec<JsValue>,
}

#[wasm_bindgen(js_name = mountSearchResults)]
pub fn mount_search_results(host: &HtmlElement, hits: &Array, sources: &Array) -> Result<SearchResults, JsValue> {
    if hits.length() != sources.length() { return Err(browser_error("Missing result source label")); }
    let hits: Vec<_> = hits.iter().collect();
    let mut labels = Vec::with_capacity(hits.len());
    for (hit, source) in hits.iter().zip(sources.iter()) {
        let title = string(hit, "title")?.ok_or_else(|| browser_error("Missing search title"))?;
        let mut detail = match string(hit, "language")?.filter(|s| !s.is_empty()) {
            Some(language) => language,
            None => string(hit, "kind")?.ok_or_else(|| browser_error("Missing search kind"))?,
        };
        detail.push_str(&source.as_string().ok_or_else(|| browser_error("Invalid source label"))?);
        labels.push((title, detail, string(hit, "clue")?.filter(|s| !s.is_empty())));
    }
    let height = i32::try_from(labels.len()).map_err(browser_error)?.max(1);
    let rows: Vec<_> = labels.iter().enumerate().map(|(i, (label, _, _))| Node {
        bounds: IRect::from_xywh(0, i as i32, 1, 1), background: None,
        content: Content::Button { label, action: ActionId(i as u32), enabled: true,
            label_layout: ButtonLabelLayout::PlatformDefault },
    }).collect();
    let root = Node { bounds: IRect::from_xywh(0, 0, 1, height), background: None,
        content: Content::Frame { children: &rows } };
    let dom = WebDomTarget::new(host).mount_retained(&root).map_err(browser_error)?;
    // The pinned WebDom ordinary button has no structured caption binding.
    // Enrich its retained button (never replace it) with native text elements.
    // Flow layout avoids clipping long translations or zoomed reader text.
    dom.root().set_class_name("word-list");
    dom.root().set_id("matches");
    dom.root().set_attribute("style", "display:grid;min-width:0")?;
    let doc = host.owner_document().ok_or_else(|| browser_error("Detached search host"))?;
    let mut child = dom.root().first_element_child();
    for (title, detail, clue) in labels {
        let row = child.ok_or_else(|| browser_error("Missing retained search button"))?;
        row.set_class_name("word");
        row.set_attribute("aria-label", &format!("Open {title}"))?;
        row.set_attribute("aria-description", &match &clue {
            Some(text) => format!("{detail}. {text}"), None => detail.clone(),
        })?;
        row.set_attribute("style", "min-width:0;overflow-wrap:anywhere")?;
        row.set_attribute("dir", "auto")?;
        let meta = doc.create_element("small")?;
        meta.set_text_content(Some(&detail));
        row.append_child(&meta)?;
        if let Some(clue) = clue {
            let preview = doc.create_element("span")?;
            preview.set_attribute("style", "display:-webkit-box;font-size:1rem;margin:4px 0;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden")?;
            preview.set_text_content(Some(&clue));
            row.append_child(&preview)?;
        }
        child = row.next_element_sibling();
    }
    Ok(SearchResults { dom, hits })
}

#[wasm_bindgen]
impl SearchResults {
    #[wasm_bindgen(js_name = containsFocus)]
    pub fn contains_focus(&self) -> bool {
        let root = self.dom.root();
        root.owner_document().and_then(|doc| doc.active_element())
            .is_some_and(|active| root.contains(Some(&active)))
    }

    #[wasm_bindgen(js_name = hitForClick)]
    pub fn hit_for_click(&self, event: &Event) -> JsValue {
        self.dom.published_action(event).and_then(|id| self.hits.get(id.0 as usize))
            .cloned().unwrap_or(JsValue::UNDEFINED)
    }
}
