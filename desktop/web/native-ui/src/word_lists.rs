//! Retained WebDom surface shared by Saved and History. The app owns the hit
//! objects, their order, navigation and persistence.
use js_sys::{Array, Error, Reflect};
use native_ui::{
    IRect,
    dsl::{ActionId, ButtonLabelLayout, Content, Node},
    web_dom::{MountedDom, WebDomTarget},
};
use wasm_bindgen::{JsCast, prelude::*};
use web_sys::{Event, HtmlElement};

fn error(message: &str) -> JsValue {
    Error::new(message).into()
}

fn text(hit: &JsValue, name: &str) -> Result<Option<String>, JsValue> {
    let value = Reflect::get(hit, &name.into())?;
    if value.is_null() || value.is_undefined() {
        return Ok(None);
    }
    value.as_string().map(Some).ok_or_else(|| error("Invalid word list caption"))
}

fn node(x: i32, y: i32, width: i32, height: i32, content: Content<'_>) -> Node<'_> {
    Node {
        bounds: IRect::from_xywh(x, y, width, height),
        background: None,
        content,
    }
}

fn button(x: i32, label: &str, id: u32) -> Node<'_> {
    node(x, 0, 1, 1, Content::Button {
        label,
        action: ActionId(id),
        enabled: true,
        label_layout: ButtonLabelLayout::PlatformDefault,
    })
}

struct WordRow {
    hit: JsValue,
    remove: HtmlElement,
}

#[wasm_bindgen]
pub struct WordList {
    dom: MountedDom,
    host: HtmlElement,
    rows: Vec<WordRow>,
}

#[wasm_bindgen(js_name = mountWordList)]
pub fn mount_word_list(
    host: &HtmlElement,
    which: &str,
    hits: &Array,
    sources: &Array,
) -> Result<WordList, JsValue> {
    let empty_text = match which {
        "saved" => "Bookmark a word to keep it here.",
        "history" => "Words you open will appear here.",
        _ => return Err(error("Unknown word list")),
    };
    if !host.is_connected() || hits.length() != sources.length() {
        return Err(error("Invalid word list host or source labels"));
    }
    let height = i32::try_from(hits.length()).map_err(|_| error("Too many words"))?.max(1);
    let labels: Vec<_> = hits.iter().zip(sources.iter()).map(|(hit, source)| {
        let title = text(&hit, "title")?.ok_or_else(|| error("Missing word title"))?;
        let mut detail = match text(&hit, "language")?.filter(|s| !s.is_empty()) {
            Some(language) => language,
            None => text(&hit, "kind")?.ok_or_else(|| error("Missing word kind"))?,
        };
        detail.push_str(&source.as_string().ok_or_else(|| error("Invalid word source label"))?);
        let clue = text(&hit, "clue")?.filter(|s| !s.is_empty());
        Ok((hit, title, detail, clue))
    }).collect::<Result<_, JsValue>>()?;

    let buttons: Vec<_> = labels.iter().enumerate().map(|(i, (_, title, _, _))| [
        button(0, title, 2 * i as u32),
        button(1, "×", 2 * i as u32 + 1),
    ]).collect();
    let mut rows: Vec<_> = buttons.iter().enumerate().map(|(i, pair)| {
        node(0, i as i32, 2, 1, Content::Frame { children: pair })
    }).collect();
    if rows.is_empty() {
        rows.push(node(0, 0, 2, 1, Content::Text { text: empty_text }));
    }

    let root = node(0, 0, 2, height, Content::Frame { children: &rows });
    let dom = WebDomTarget::new(host).mount_retained(&root)
        .map_err(|cause| error(&cause.to_string()))?;
    let root = dom.root();
    root.set_class_name("word-list");
    root.set_attribute("data-native-word-list", which)?;
    // The WebDom bounds declare action order, not CSS pixel dimensions.
    // Keep browser flow, wrapping, the stock theme and native button behavior.
    root.remove_attribute("style")?;
    let first = root.first_element_child().ok_or_else(|| error("Missing word list content"))?;
    if labels.is_empty() {
        first.set_attribute("role", "paragraph")?;
        first.set_attribute("style", "display:block;line-height:1.5;margin:1em 0")?;
        return Ok(WordList { dom, host: host.clone(), rows: Vec::new() });
    }

    root.set_attribute("role", "list")?;
    let doc = host.owner_document().ok_or_else(|| error("Missing word list document"))?;
    let mut child = Some(first);
    let mut rows = Vec::with_capacity(labels.len());
    for (hit, title, detail, clue) in labels {
        let row = child.ok_or_else(|| error("Missing word row"))?;
        let open = row.first_element_child().ok_or_else(|| error("Missing open button"))?;
        let remove = row.last_element_child().ok_or_else(|| error("Missing remove button"))?;
        row.set_class_name("word-row");
        row.set_attribute("role", "listitem")?;
        row.remove_attribute("style")?;
        open.set_class_name("word");
        open.set_attribute("style", "overflow-wrap:anywhere")?;
        open.set_attribute("dir", "auto")?;
        open.set_attribute("aria-label", &format!("Open {title}"))?;
        open.set_attribute("aria-description", &match &clue {
            Some(text) => format!("{detail}. {text}"),
            None => detail.clone(),
        })?;
        remove.remove_attribute("style")?;
        remove.set_attribute("aria-label", &format!("Remove {title}"))?;
        remove.set_attribute("aria-description", &detail)?;

        // WebDom's ordinary button has a plain-text label. Enrich the retained
        // button without replacing the element through which it publishes actions.
        let meta = doc.create_element("small")?;
        meta.set_text_content(Some(&detail));
        open.append_child(&meta)?;
        if let Some(clue) = clue {
            let preview = doc.create_element("span")?;
            preview.set_attribute("style", "display:-webkit-box;font-size:1rem;margin:4px 0;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden")?;
            preview.set_text_content(Some(&clue));
            open.append_child(&preview)?;
        }
        rows.push(WordRow { hit, remove: remove.dyn_into::<HtmlElement>()? });
        child = row.next_element_sibling();
    }
    Ok(WordList { dom, host: host.clone(), rows })
}

impl WordList {
    fn owns_host(&self) -> bool {
        self.host.is_connected()
            && self.dom.root().parent_element().as_ref() == Some(self.host.as_ref())
    }
}

#[wasm_bindgen]
impl WordList {
    #[wasm_bindgen(js_name = actionForClick)]
    pub fn action_for_click(&self, event: &Event) -> Option<Array> {
        if !self.owns_host() || event.current_target().as_ref() != Some(self.host.as_ref()) {
            return None;
        }
        // Only the actual mounted button publishes this ID, not a DOM
        // attribute, a clone, or an index interpreted against the app's lists.
        let id = self.dom.published_action(event)?.0;
        let index = id / 2;
        let hit = &self.rows.get(index as usize)?.hit;
        Some(Array::of3(hit, &index.into(), &(id % 2 == 1).into()))
    }

    #[wasm_bindgen(js_name = removalFocusTarget)]
    pub fn removal_focus_target(&self, index: usize) -> Option<HtmlElement> {
        if !self.owns_host() {
            return None;
        }
        let last = self.rows.len().checked_sub(1)?;
        let remove = &self.rows[index.min(last)].remove;
        self.dom.root().contains(Some(remove)).then(|| remove.clone())
    }
}
