//! Retained Web Catalogue controls. The application owns parsing, networking,
//! worker operations, persistence and the lifetime of every refresh.
use js_sys::{Array, Error, Object, Reflect, WeakMap};
use native_ui::{
    IRect,
    dsl::{ActionId, ButtonLabelLayout, Content, Node, TextField, TextInputMode},
    web_dom::{MountedDom, MountedTextField, WebDomTarget},
};
use std::collections::HashSet;
use wasm_bindgen::{JsCast, prelude::*};
use web_sys::{Element, Event, HtmlElement, HtmlInputElement, KeyboardEvent};

const LINK_MARK: &str = "data-native-catalogue-link";
const LINK_TARGET: &str = "_blank";
const LINK_REL: &str = "noopener noreferrer";
const FIELD_ID: &str = "native-catalogue-url";
const STATUS_ID: &str = "native-catalogue-input-status";

fn error(cause: impl std::fmt::Display) -> JsValue {
    Error::new(&cause.to_string()).into()
}

fn html(host: &HtmlElement, tag: &str) -> Result<HtmlElement, JsValue> {
    let doc = host.owner_document().ok_or_else(|| error("Missing Catalogue document"))?;
    Ok(doc.create_element(tag)?.unchecked_into())
}

fn text(host: &HtmlElement, tag: &str, value: &str) -> Result<HtmlElement, JsValue> {
    let node = html(host, tag)?;
    node.set_text_content(Some(value));
    host.append_child(&node)?;
    Ok(node)
}

fn ordinal(host: &HtmlElement, position: u32) -> Result<(), JsValue> {
    let number = text(host, "bdi", &format!("{position}."))?;
    number.set_class_name("catalogue-position");
    number.set_attribute("dir", "ltr")?;
    text(host, "span", " ")?;
    Ok(())
}

fn parent_of(element: &HtmlElement, host: &HtmlElement) -> bool {
    element.parent_element().as_ref() == Some(host.as_ref())
}

fn visible(element: &HtmlElement) -> bool {
    element.is_connected()
        && element.closest("[hidden], [aria-hidden='true'], [inert]").is_ok_and(|node| node.is_none())
        && element.offset_width() > 0
        && element.offset_height() > 0
        && element.owner_document().and_then(|doc| doc.default_view())
            .and_then(|window| window.get_computed_style(element).ok().flatten())
            .and_then(|style| style.get_property_value("visibility").ok())
            .is_some_and(|visibility| visibility == "visible")
}

fn enabled(element: &HtmlElement, host: &HtmlElement) -> bool {
    parent_of(element, host)
        && element.matches(":enabled:not([aria-disabled='true'])").unwrap_or(false)
        && visible(element)
}

fn field(record: &JsValue, key: &str) -> Result<JsValue, JsValue> {
    Reflect::get(record, &key.into())
}

fn string(record: &JsValue, key: &str) -> Result<String, JsValue> {
    field(record, key)?.as_string().ok_or_else(|| error(format!("Invalid Catalogue {key}")))
}

struct Button {
    dom: MountedDom,
    id: ActionId,
}

impl Button {
    fn mount(host: &HtmlElement, label: &str, id: u32) -> Result<Self, JsValue> {
        let id = ActionId(id);
        let dom = WebDomTarget::new(host).mount_retained(&Node {
            bounds: IRect::from_xywh(0, 0, 1, 1),
            background: None,
            content: Content::Button { label, action: id, enabled: true, label_layout: ButtonLabelLayout::PlatformDefault },
        }).map_err(error)?;
        dom.root().remove_attribute("style")?;
        Ok(Self { dom, id })
    }

    fn element(&self) -> &HtmlElement {
        self.dom.root()
    }

    fn clicked(&self, host: &HtmlElement, event: &Event, path: &Array) -> bool {
        path.includes(self.element().as_ref(), 0)
            && enabled(self.element(), host)
            && self.dom.published_action(event) == Some(self.id)
    }
}

struct Link {
    element: HtmlElement,
    parent: HtmlElement,
    href: String,
}

impl Link {
    fn new(parent: &HtmlElement, label: &str, href: String) -> Result<Self, JsValue> {
        let element = html(parent, "a")?;
        element.set_attribute("href", &href)?;
        // The browser's real anchor resolves/parses the owner-projected URL.
        // Do not accept a relative URL, other scheme, or embedded credentials.
        let property = |key| string(element.as_ref(), key);
        if !href.starts_with("https://")
            || property("protocol")? != "https:"
            || property("hostname")?.is_empty()
            || !property("username")?.is_empty()
            || !property("password")?.is_empty()
        {
            return Err(error("Invalid Catalogue link URL"));
        }
        element.set_attribute(LINK_MARK, "")?;
        element.set_attribute("target", LINK_TARGET)?;
        element.set_attribute("rel", LINK_REL)?;
        element.set_text_content(Some(label));
        Ok(Self { element, parent: parent.clone(), href })
    }

    fn current(&self, row: &HtmlElement) -> bool {
        row.contains(Some(&self.parent))
            && parent_of(&self.element, &self.parent)
            && self.element.has_attribute(LINK_MARK)
            && self.element.get_attribute("href").as_deref() == Some(self.href.as_str())
            && self.element.get_attribute("target").as_deref() == Some(LINK_TARGET)
            && self.element.get_attribute("rel").as_deref() == Some(LINK_REL)
            && visible(&self.element)
    }
}

impl Drop for Link {
    fn drop(&mut self) {
        // Stale original anchors are inert even if another listener retains
        // their objects. The document guardian additionally rejects clones.
        let _ = self.element.remove_attribute("href");
    }
}

#[derive(Clone, Copy)]
enum Kind {
    Source,
    Result,
}

struct Projection {
    key: String,
    label: String,
    detail: Option<String>,
    href: Option<String>,
}

impl Projection {
    fn read(row: &JsValue, kind: Kind) -> Result<Self, JsValue> {
        let key = string(row, "key")?;
        if key.is_empty() {
            return Err(error("Missing Catalogue row key"));
        }
        let label = string(row, "label")?;
        let (detail, href) = match kind {
            Kind::Source => {
                let href = field(row, "href")?;
                (None, if href.is_null() || href.is_undefined() { None } else {
                    Some(href.as_string().ok_or_else(|| error("Invalid Catalogue href"))?)
                })
            }
            Kind::Result => (Some(string(row, "detail")?), None),
        };
        Ok(Self { key, label, detail, href })
    }
}

struct Row {
    root: HtmlElement,
    key: String,
    button: Button,
    link: Option<Link>,
}

impl Row {
    fn mount(host: &HtmlElement, data: Projection, kind: Kind, position: u32) -> Result<Self, JsValue> {
        let root = html(host, "div")?;
        root.set_attribute("role", "listitem")?;
        let (button, link) = match kind {
            Kind::Source => {
                root.set_class_name("word-row catalogue-source");
                let info = html(host, "div")?;
                let caption = html(host, "small")?;
                caption.set_attribute("dir", "ltr")?;
                ordinal(&caption, position)?;
                let url = text(&caption, "bdi", &data.label)?;
                url.set_class_name("catalogue-source-url");
                url.set_attribute("dir", "auto")?;
                info.append_child(&caption)?;
                let link = match data.href {
                    Some(href) => {
                        let link = Link::new(&info, "Open downloads in browser", href)?;
                        link.element.set_attribute("aria-label", &format!("Open downloads in browser for source {position}"))?;
                        let description = if link.href == data.label {
                            data.label.clone()
                        } else {
                            link.element.set_attribute("title", &link.href)?;
                            format!("{}. Opens {}", data.label, link.href)
                        };
                        link.element.set_attribute("aria-description", &description)?;
                        info.append_child(&link.element)?;
                        Some(link)
                    }
                    None => None,
                };
                root.append_child(&info)?;
                let remove = Button::mount(&root, "×", 3)?;
                remove.element().set_attribute("aria-label", &format!("Remove source {position}: {}", data.label))?;
                remove.element().set_attribute("aria-description", &data.label)?;
                (remove, link)
            }
            Kind::Result => {
                root.set_class_name("catalogue-result");
                let download = Button::mount(&root, "", 4)?;
                download.element().set_class_name("wide-link");
                download.element().set_attribute("aria-label", &format!("Download {position}: {}", data.label))?;
                download.element().set_attribute("dir", "ltr")?;
                ordinal(download.element(), position)?;
                let label = text(download.element(), "bdi", &format!("↓ {}", data.label))?;
                label.set_class_name("catalogue-result-label");
                label.set_attribute("dir", "auto")?;
                if let Some(detail) = data.detail {
                    download.element().set_attribute("aria-description", &detail)?;
                    let caption = text(&root, "small", &detail)?;
                    caption.set_class_name("catalogue-result-detail");
                    caption.set_attribute("dir", "auto")?;
                }
                (download, None)
            }
        };
        host.append_child(&root)?;
        Ok(Self { root, key: data.key, button, link })
    }
}

struct Area {
    root: HtmlElement,
    list: HtmlElement,
    notices: Option<HtmlElement>,
    rows: Vec<Row>,
    buttons: WeakMap,
    links: WeakMap,
}

impl Area {
    fn new(host: &HtmlElement, kind: Kind) -> Result<Self, JsValue> {
        let list = html(host, "div")?;
        list.set_attribute("role", "list")?;
        let (root, notices) = match kind {
            Kind::Source => {
                list.set_class_name("catalogue-sources");
                list.set_attribute("aria-label", "Catalogue sources")?;
                (list.clone(), None)
            }
            Kind::Result => {
                list.set_class_name("catalogue-results");
                list.set_attribute("aria-label", "Catalogue results")?;
                let root = html(host, "div")?;
                root.set_class_name("catalogue-output");
                root.append_child(&list)?;
                let notices = html(host, "div")?;
                notices.set_class_name("catalogue-errors");
                notices.set_attribute("aria-live", "polite")?;
                root.append_child(&notices)?;
                (root, Some(notices))
            }
        };
        Ok(Self { root, list, notices, rows: Vec::new(), buttons: WeakMap::new(), links: WeakMap::new() })
    }

    fn build(host: &HtmlElement, kind: Kind, data: &Array) -> Result<Self, JsValue> {
        let mut next = Self::new(host, kind)?;
        let count = data.length();
        let mut projections = Vec::new();
        projections.try_reserve_exact(count as usize).map_err(error)?;
        for index in 0..count {
            projections.push(Projection::read(&data.get(index), kind)?);
        }
        {
            let mut keys = HashSet::new();
            keys.try_reserve(projections.len()).map_err(error)?;
            if !projections.iter().all(|row| keys.insert(row.key.as_str())) {
                return Err(error("Duplicate Catalogue row key"));
            }
        }
        next.rows.try_reserve_exact(projections.len()).map_err(error)?;
        for (index, data) in (0..count).zip(projections) {
            let row = Row::mount(&next.list, data, kind, index + 1)?;
            next.buttons.set(row.button.element().unchecked_ref::<Object>(), &index.into());
            if let Some(link) = &row.link {
                next.links.set(link.element.unchecked_ref::<Object>(), &index.into());
            }
            next.rows.push(row);
        }
        Ok(next)
    }

    fn attached(&self, host: &HtmlElement) -> bool {
        parent_of(&self.root, host)
            && (self.notices.is_none() || parent_of(&self.list, &self.root))
    }

    fn row_for(&self, index: JsValue) -> Option<&Row> {
        let row = self.rows.get(index.as_f64()? as usize)?;
        parent_of(&row.root, &self.list).then_some(row)
    }

    fn click_row(&self, event: &Event, path: &Array) -> Option<&Row> {
        if !path.includes(self.list.as_ref(), 0) {
            return None;
        }
        let target = event.target()?.dyn_into::<Element>().ok()?;
        let button = target.closest("button").ok()??;
        let row = self.row_for(self.buttons.get(button.unchecked_ref::<Object>()))?;
        (path.includes(row.root.as_ref(), 0) && row.button.clicked(&row.root, event, path)).then_some(row)
    }

    fn owns_link(&self, anchor: &Element, path: &Array) -> bool {
        if !path.includes(self.list.as_ref(), 0) || !path.includes(anchor.as_ref(), 0) {
            return false;
        }
        self.row_for(self.links.get(anchor.unchecked_ref::<Object>())).is_some_and(|row| {
            path.includes(row.root.as_ref(), 0)
                && row.link.as_ref().is_some_and(|link| {
                    AsRef::<Element>::as_ref(&link.element) == anchor && link.current(&row.root)
                })
        })
    }

    fn focus(&self, index: usize) -> Option<HtmlElement> {
        let row = self.rows.get(index.min(self.rows.len().checked_sub(1)?))?;
        let button = row.button.element();
        (parent_of(&row.root, &self.list) && enabled(button, &row.root)).then(|| button.clone())
    }

    fn set_fallback(&mut self, key: &str, label: &str, href: String) -> Result<(), JsValue> {
        let Some((index, row)) = self.rows.iter_mut().enumerate().find(|(_, row)| row.key == key) else {
            return Ok(()); // A replacement retired the key.
        };
        if !parent_of(&row.root, &self.list) {
            return Ok(());
        }
        let link = Link::new(&row.root, label, href)?;
        link.element.set_class_name("catalogue-fallback");
        link.element.set_attribute("aria-label", &format!("{label} for result {}", index + 1))?;
        if let Some(previous) = &row.link {
            if parent_of(&previous.element, &row.root) {
                row.root.replace_child(&link.element, &previous.element)?;
            } else {
                row.root.append_child(&link.element)?;
            }
            self.links.delete(previous.element.unchecked_ref::<Object>());
        } else {
            row.root.append_child(&link.element)?;
        }
        self.links.set(link.element.unchecked_ref::<Object>(), &(index as u32).into());
        row.link = Some(link);
        Ok(())
    }
}

#[wasm_bindgen]
pub struct MountedCatalogue {
    host: HtmlElement,
    root: HtmlElement,
    sources: Area,
    field: MountedTextField,
    add: Button,
    refresh: Button,
    status: HtmlElement,
    results: Area,
}

impl Drop for MountedCatalogue {
    fn drop(&mut self) {
        self.root.remove();
    }
}

#[wasm_bindgen(js_name = mountCatalogue)]
pub fn mount_catalogue(host: &HtmlElement) -> Result<MountedCatalogue, JsValue> {
    if !host.is_connected() || host.id() != "panel" || host.query_selector("[data-native-catalogue]")?.is_some() {
        return Err(error("Invalid Catalogue host"));
    }
    let root = html(host, "section")?;
    root.set_attribute("data-native-catalogue", "")?;
    text(&root, "h2", "Catalogue sources")?;
    let sources = Area::new(&root, Kind::Source)?;
    root.append_child(&sources.root)?;
    let label = text(&root, "label", "Catalogue URL")?;
    label.set_class_name("catalogue-url-label");
    label.set_attribute("for", FIELD_ID)?;
    let field = WebDomTarget::new(&root)
        .mount_text_field_with_input_mode(TextField::new("", "Catalogue URL"), TextInputMode::Uri)
        .map_err(error)?;
    field.element().set_id(FIELD_ID);
    field.element().set_class_name("catalogue-url");
    field.element().set_attribute("placeholder", "https://…/dictionaries.list")?;
    field.element().unchecked_ref::<HtmlInputElement>().set_type("url");

    let add = Button::mount(&root, "+ Add list", 1)?;
    add.element().set_attribute("aria-label", "Add list")?;
    let refresh = Button::mount(&root, "↻ Refresh lists", 2)?;
    refresh.element().set_attribute("aria-label", "Refresh lists")?;
    let status = text(&root, "p", "")?;
    status.set_class_name("catalogue-status");
    status.set_id(STATUS_ID);
    status.set_attribute("role", "status")?;
    status.set_attribute("aria-live", "polite")?;
    status.set_attribute("aria-atomic", "true")?;
    let results = Area::new(&root, Kind::Result)?;
    root.append_child(&results.root)?;
    host.append_child(&root)?;
    Ok(MountedCatalogue { host: host.clone(), root, sources, field, add, refresh, status, results })
}

impl MountedCatalogue {
    fn attached(&self) -> bool {
        self.host.is_connected() && parent_of(&self.root, &self.host)
            && self.sources.attached(&self.root) && self.results.attached(&self.root)
    }

    fn require_attached(&self) -> Result<(), JsValue> {
        if self.attached() { Ok(()) } else { Err(error("Catalogue mount is detached")) }
    }

    fn from_panel(&self, event: &Event) -> bool {
        self.attached() && event.is_trusted()
            && event.current_target().as_ref() == Some(self.host.as_ref())
    }

    fn add_request(&self) -> Option<Array> {
        let input = self.field.element();
        if !enabled(input, &self.root) {
            return None;
        }
        let value = field(input.as_ref(), "value").ok()?;
        value.is_string().then(|| Array::of2(&"add".into(), &value))
    }

    fn owned_input(&self) -> Result<&HtmlElement, JsValue> {
        let input = self.field.element();
        if !parent_of(input, &self.root) {
            return Err(error("Catalogue URL field is detached"));
        }
        Ok(input)
    }

    fn publish_status(&self, message: &str, failed: bool) -> Result<(), JsValue> {
        if !parent_of(&self.status, &self.root) {
            return Err(error("Catalogue status is detached"));
        }
        self.status.set_class_name(if failed { "catalogue-status error" } else { "catalogue-status" });
        self.status.set_text_content(Some(message));
        Ok(())
    }

    fn clear_validation(&self, input: &HtmlElement) -> Result<(), JsValue> {
        input.remove_attribute("aria-invalid")?;
        input.remove_attribute("aria-describedby")
    }

    fn has_validation(input: &HtmlElement) -> bool {
        input.get_attribute("aria-invalid").as_deref() == Some("true")
            && input.get_attribute("aria-describedby").as_deref() == Some(STATUS_ID)
    }
}

#[wasm_bindgen]
impl MountedCatalogue {
    #[wasm_bindgen(js_name = replaceSources)]
    pub fn replace_sources(&mut self, rows: &Array) -> Result<(), JsValue> {
        self.require_attached()?;
        let next = Area::build(&self.root, Kind::Source, rows)?;
        self.root.replace_child(&next.root, &self.sources.root)?;
        self.sources = next;
        Ok(())
    }

    #[wasm_bindgen(js_name = replaceResults)]
    pub fn replace_results(&mut self, rows: &Array) -> Result<(), JsValue> {
        self.require_attached()?;
        let next = Area::build(&self.root, Kind::Result, rows)?;
        self.root.replace_child(&next.root, &self.results.root)?;
        self.results = next;
        Ok(())
    }

    #[wasm_bindgen(js_name = appendError)]
    pub fn append_error(&self, message: &str) -> Result<(), JsValue> {
        self.require_attached()?;
        let notices = self.results.notices.as_ref().ok_or_else(|| error("Missing Catalogue notices"))?;
        if !parent_of(notices, &self.results.root) {
            return Err(error("Catalogue notices are detached"));
        }
        text(notices, "small", message)?.set_attribute("dir", "auto")
    }

    #[wasm_bindgen(js_name = setStatus)]
    pub fn set_status(&self, message: &str, failed: bool) -> Result<(), JsValue> {
        self.require_attached()?;
        self.clear_validation(self.owned_input()?)?;
        self.publish_status(message, failed)
    }

    #[wasm_bindgen(js_name = setInputError)]
    pub fn set_input_error(&self, message: &str) -> Result<(), JsValue> {
        self.require_attached()?;
        let input = self.owned_input()?;
        self.publish_status(message, true)?;
        input.set_attribute("aria-describedby", STATUS_ID)?;
        input.set_attribute("aria-invalid", "true")
    }

    #[wasm_bindgen(js_name = setFallback)]
    pub fn set_fallback(&mut self, key: &str, label: &str, href: String) -> Result<(), JsValue> {
        self.require_attached()?;
        self.results.set_fallback(key, label, href)
    }

    #[wasm_bindgen(js_name = actionForClick)]
    pub fn action_for_click(&self, event: &Event) -> Option<Array> {
        if !self.from_panel(event) || event.type_() != "click" {
            return None;
        }
        let path = event.composed_path();
        if !path.includes(self.root.as_ref(), 0) {
            return None;
        }
        if self.add.clicked(&self.root, event, &path) {
            return self.add_request();
        }
        if self.refresh.clicked(&self.root, event, &path) {
            return Some(Array::of1(&"refresh".into()));
        }
        if let Some(row) = self.sources.click_row(event, &path) {
            return Some(Array::of2(&"remove".into(), &row.key.as_str().into()));
        }
        let row = self.results.click_row(event, &path)?;
        Some(Array::of2(&"download".into(), &row.key.as_str().into()))
    }

    #[wasm_bindgen(js_name = actionForKey)]
    pub fn action_for_key(&self, event: &Event) -> Option<Array> {
        if !self.from_panel(event) || event.type_() != "keydown" || event.default_prevented() {
            return None;
        }
        let key = event.dyn_ref::<KeyboardEvent>()?;
        if key.key() != "Enter" || key.is_composing() || key.repeat() || key.alt_key()
            || key.ctrl_key() || key.meta_key() || key.shift_key()
        {
            return None;
        }
        let input = self.field.element();
        let target = event.target()?;
        if AsRef::<JsValue>::as_ref(&target) != AsRef::<JsValue>::as_ref(input)
            || !input.matches(":focus").ok()?
            || !event.composed_path().includes(self.root.as_ref(), 0)
        {
            return None;
        }
        self.add_request()
    }

    #[wasm_bindgen(js_name = inputChanged)]
    pub fn input_changed(&self, event: &Event) -> Result<bool, JsValue> {
        if !self.from_panel(event) || event.type_() != "input" {
            return Ok(false);
        }
        let input = self.field.element();
        let Some(target) = event.target() else {
            return Ok(false);
        };
        if AsRef::<JsValue>::as_ref(&target) != AsRef::<JsValue>::as_ref(input)
            || !Self::has_validation(input)
            || !enabled(input, &self.root)
            || !event.composed_path().includes(self.root.as_ref(), 0)
        {
            return Ok(false);
        }
        self.publish_status("", false)?;
        self.clear_validation(input)?;
        Ok(true)
    }

    #[wasm_bindgen(js_name = allowsLink)]
    pub fn allows_link(&self, event: &Event) -> bool {
        if !self.attached() || !event.is_trusted() || !matches!(event.type_().as_str(), "click" | "auxclick" | "contextmenu") {
            return false;
        }
        let Some(target) = event.target().and_then(|target| target.dyn_into::<Element>().ok()) else {
            return false;
        };
        let Ok(Some(link)) = target.closest("a[data-native-catalogue-link]") else {
            return false;
        };
        // The app's document guardian also covers gaps between mounted routes.
        let path = event.composed_path();
        path.includes(self.host.as_ref(), 0) && path.includes(self.root.as_ref(), 0)
            && (self.sources.owns_link(&link, &path) || self.results.owns_link(&link, &path))
    }

    #[wasm_bindgen(js_name = clearInput)]
    pub fn clear_input(&self) -> Result<(), JsValue> {
        self.require_attached()?;
        let input = self.owned_input()?;
        input.unchecked_ref::<HtmlInputElement>().set_value("");
        if Self::has_validation(input) {
            self.publish_status("", false)?;
        }
        self.clear_validation(input)
    }

    #[wasm_bindgen(js_name = focusTarget)]
    pub fn focus_target(&self, kind: &str, index: i32) -> Option<HtmlElement> {
        if !self.attached() {
            return None;
        }
        match kind {
            "source" if !self.sources.rows.is_empty() => self.sources.focus(index.max(0) as usize),
            "source" | "input" => enabled(self.field.element(), &self.root).then(|| self.field.element().clone()),
            _ => None,
        }
    }

    #[wasm_bindgen(js_name = containsFocus)]
    pub fn contains_focus(&self) -> bool {
        self.attached() && self.root.owner_document().and_then(|doc| doc.active_element())
            .is_some_and(|active| self.root.contains(Some(&active)))
    }

    #[wasm_bindgen(js_name = containsSourceFocus)]
    pub fn contains_source_focus(&self) -> bool {
        if !self.attached() {
            return false;
        }
        let Some(active) = self.root.owner_document().and_then(|doc| doc.active_element()) else {
            return false;
        };
        let active_key = active.unchecked_ref::<Object>();
        if let Some(row) = self.sources.row_for(self.sources.buttons.get(active_key)) {
            return AsRef::<Element>::as_ref(row.button.element()) == &active && enabled(row.button.element(), &row.root);
        }
        self.sources.row_for(self.sources.links.get(active_key)).is_some_and(|row| {
            row.link.as_ref().is_some_and(|link| AsRef::<Element>::as_ref(&link.element) == &active && link.current(&row.root))
        })
    }
}
