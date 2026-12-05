//! The normal, opt-in local dictionary manager. Picker, worker, mutations and
//! catalogue sources remain under the app controller.
use js_sys::{Array, Error, Object, Reflect, WeakMap};
use native_ui::{
    IRect,
    dsl::{ActionId, ButtonLabelLayout, Content, Node},
    web_dom::{MountedDom, WebDomTarget},
};
use std::collections::{HashMap, HashSet};
use wasm_bindgen::{JsCast, prelude::*};
use web_sys::{Event, HtmlElement};

const NOTE: &str = "Download the individual .wikblb or .wikblb.xz dictionary files in your browser, keep their filenames, then import them here.";

fn error(cause: impl std::fmt::Display) -> JsValue {
    Error::new(&cause.to_string()).into()
}

fn html(host: &HtmlElement, tag: &str) -> Result<HtmlElement, JsValue> {
    let doc = host.owner_document().ok_or_else(|| error("Missing Dictionaries document"))?;
    Ok(doc.create_element(tag)?.unchecked_into())
}

fn text(host: &HtmlElement, tag: &str, value: &str) -> Result<HtmlElement, JsValue> {
    let node = html(host, tag)?;
    node.set_text_content(Some(value));
    host.append_child(&node)?;
    Ok(node)
}

fn child_of(element: &HtmlElement, parent: &HtmlElement) -> bool {
    element.parent_element().as_ref() == Some(parent.as_ref())
}

#[derive(Clone, Copy)]
enum Intent {
    Import,
    Remove,
}

impl Intent {
    fn id(self) -> ActionId {
        match self {
            Self::Import => ActionId(1),
            Self::Remove => ActionId(2),
        }
    }

    fn declaration(self, enabled: bool) -> Node<'static> {
        Node {
            bounds: IRect::from_xywh(0, 0, 1, 1),
            background: None,
            content: Content::Button {
                label: match self { Self::Import => "↥ Import dictionary", Self::Remove => "×" },
                action: self.id(),
                enabled,
                label_layout: ButtonLabelLayout::PlatformDefault,
            },
        }
    }
}

struct Button {
    dom: MountedDom,
    intent: Intent,
}

impl Button {
    fn mount(host: &HtmlElement, intent: Intent, enabled: bool) -> Result<Self, JsValue> {
        let dom = WebDomTarget::new(host).mount_retained(&intent.declaration(enabled)).map_err(error)?;
        dom.root().remove_attribute("style")?;
        Ok(Self { dom, intent })
    }

    fn element(&self) -> &HtmlElement {
        self.dom.root()
    }

    fn enable(&mut self, enabled: bool) -> Result<(), JsValue> {
        self.dom.update(&self.intent.declaration(enabled)).map_err(error)
    }

    fn live(&self, host: &HtmlElement) -> bool {
        let button = self.element();
        button.is_connected()
            && child_of(button, host)
            && button.matches(":enabled:not([aria-disabled='true'])").unwrap_or(false)
            && button.closest("[hidden], [aria-hidden='true'], [inert]").is_ok_and(|node| node.is_none())
            && button.offset_width() > 0
            && button.offset_height() > 0
            && button.owner_document().and_then(|doc| doc.default_view())
                .and_then(|window| window.get_computed_style(button).ok().flatten())
                .and_then(|style| style.get_property_value("visibility").ok())
                .is_some_and(|visibility| visibility == "visible")
    }

    fn clicked(&self, host: &HtmlElement, event: &Event, path: &Array) -> bool {
        path.includes(self.element().as_ref(), 0)
            && self.live(host)
            && self.dom.published_action(event) == Some(self.intent.id())
    }

    fn focus_target(&self, host: &HtmlElement) -> Option<HtmlElement> {
        self.live(host).then(|| self.element().clone())
    }
}

struct Dictionary {
    id: String,
    title: String,
    name: String,
    detail: String,
}

impl Dictionary {
    fn display_key(&self) -> (&str, &str) {
        (&self.title, &self.name)
    }

    fn read(value: &JsValue) -> Result<Self, JsValue> {
        let string = |field: &str| {
            Reflect::get(value, &field.into())?.as_string()
                .ok_or_else(|| error(format!("Invalid dictionary {field}")))
        };
        let id = string("id")?;
        if id.is_empty() {
            return Err(error("Missing dictionary identity"));
        }
        Ok(Self { id, title: string("title")?, name: string("name")?, detail: string("detail")? })
    }
}

struct Row {
    root: HtmlElement,
    remove: Button,
    id: String,
}

impl Row {
    fn mount(
        host: &HtmlElement,
        data: Dictionary,
        position: Option<u32>,
        (ordinal, total): (u32, u32),
        enabled: bool,
    ) -> Result<Self, JsValue> {
        let root = html(host, "div")?;
        root.set_class_name("word-row dictionary-row");
        root.set_attribute("role", "listitem")?;
        let info = html(host, "div")?;
        if let Some(position) = position {
            let summary = html(host, "p")?;
            let number = text(&summary, "bdi", &format!("{position}."))?;
            number.set_class_name("dictionary-position");
            number.set_attribute("dir", "ltr")?;
            text(&summary, "span", " ")?;
            text(&summary, "bdi", &data.detail)?.set_attribute("dir", "auto")?;
            info.append_child(&summary)?;
        } else {
            text(&info, "p", &data.detail)?.set_attribute("dir", "auto")?;
        }
        let filename = html(host, "small")?;
        let name = text(&filename, "span", &data.name)?;
        name.set_class_name("dictionary-file-name");
        name.set_attribute("dir", "auto")?;
        let mut remove_label = match position {
            Some(position) => format!("Remove dictionary {position}: {}: {}", data.title, data.name),
            None => format!("Remove {}: {}", data.title, data.name),
        };
        if total > 1 {
            let suffix = format!(" (copy {ordinal} of {total})");
            let note = text(&filename, "bdi", &suffix)?;
            note.set_class_name("dictionary-copy-note");
            note.set_attribute("dir", "ltr")?;
            remove_label.push_str(&suffix);
        }
        info.append_child(&filename)?;
        root.append_child(&info)?;

        let remove = Button::mount(&root, Intent::Remove, enabled)?;
        remove.element().set_class_name("dictionary-remove");
        remove.element().set_attribute("aria-label", &remove_label)?;
        remove.element().set_attribute("aria-description", &format!("{}. {}", data.detail, data.name))?;
        host.append_child(&root)?;
        Ok(Self { root, remove, id: data.id })
    }
}

struct Installed {
    root: HtmlElement,
    rows: Vec<Row>,
    // Only exact current buttons can obtain an index; nothing read from DOM
    // attributes, label, visual position, or an old snapshot keys a removal.
    by_button: WeakMap,
}

impl Installed {
    fn new(host: &HtmlElement) -> Result<Self, JsValue> {
        let root = html(host, "div")?;
        root.set_class_name("dictionary-installed");
        root.set_attribute("role", "list")?;
        root.set_attribute("aria-label", "Installed dictionaries")?;
        Ok(Self { root, rows: Vec::new(), by_button: WeakMap::new() })
    }

    fn read(host: &HtmlElement, data: &Array, enabled: bool) -> Result<Self, JsValue> {
        let count = data.length();
        let mut records = Vec::new();
        records.try_reserve_exact(count as usize).map_err(error)?;
        for i in 0..count {
            records.push(Dictionary::read(&data.get(i))?);
        }
        // Display groups qualify a name only. Removal always uses the
        // exact UUID carried by the owned button, never a display-group key.
        let copies = {
            let mut ids = HashSet::new();
            let mut groups = HashMap::new();
            ids.try_reserve(records.len()).map_err(error)?;
            groups.try_reserve(records.len()).map_err(error)?;
            for entry in &records {
                if !ids.insert(entry.id.as_str()) {
                    return Err(error("Duplicate dictionary identity"));
                }
                groups.entry(entry.display_key()).or_insert((0_u32, 0_u32)).1 += 1;
            }
            let mut ordered = Vec::new();
            ordered.try_reserve_exact(records.len()).map_err(error)?;
            for entry in &records {
                let group = groups.get_mut(&entry.display_key()).expect("each display key was counted");
                group.0 += 1;
                ordered.push(*group);
            }
            ordered
        };

        let mut next = Self::new(host)?;
        next.rows.try_reserve_exact(records.len()).map_err(error)?;
        for (index, (data, copy)) in (0..count).zip(records.into_iter().zip(copies)) {
            let row = Row::mount(&next.root, data, (count > 1).then_some(index + 1), copy, enabled)?;
            next.by_button.set(row.remove.element().unchecked_ref::<Object>(), &index.into());
            next.rows.push(row);
        }
        Ok(next)
    }

    fn exact_row(&self, event: &Event, path: &Array) -> Option<&Row> {
        let target = event.target()?;
        let index = self.by_button.get(target.unchecked_ref::<Object>()).as_f64()? as usize;
        let row = self.rows.get(index)?;
        let button: &JsValue = row.remove.element().as_ref();
        if AsRef::<JsValue>::as_ref(&target) != button
            || !child_of(&row.root, &self.root)
            || !path.includes(row.root.as_ref(), 0)
            || !row.remove.clicked(&row.root, event, path)
        {
            return None;
        }
        Some(row)
    }

    fn removal_target(&self, index: usize) -> Option<HtmlElement> {
        let row = self.rows.get(index.min(self.rows.len().checked_sub(1)?))?;
        if !child_of(&row.root, &self.root) {
            return None;
        }
        row.remove.focus_target(&row.root)
    }
}

#[wasm_bindgen]
pub struct MountedDictionaries {
    host: HtmlElement,
    root: HtmlElement,
    import: Button,
    installed: Installed,
    busy: bool,
}

impl Drop for MountedDictionaries {
    fn drop(&mut self) {
        self.root.remove();
    }
}

#[wasm_bindgen(js_name = mountDictionaries)]
pub fn mount_dictionaries(host: &HtmlElement) -> Result<MountedDictionaries, JsValue> {
    if !host.is_connected() || host.id() != "panel" || host.has_child_nodes() {
        return Err(error("Dictionaries host must be the connected empty #panel"));
    }
    let root = html(host, "section")?;
    root.set_attribute("data-native-dictionaries", "")?;
    text(&root, "h1", "Dictionaries")?;
    let import = Button::mount(&root, Intent::Import, true)?;
    import.element().set_class_name("dictionary-import");
    import.element().set_attribute("aria-label", "Import dictionary")?;
    let installed = Installed::new(&root)?;
    root.append_child(&installed.root)?;
    text(&root, "p", NOTE)?;
    host.append_child(&root)?;
    Ok(MountedDictionaries { host: host.clone(), root, import, installed, busy: false })
}

impl MountedDictionaries {
    fn attached(&self) -> bool {
        self.host.is_connected() && child_of(&self.root, &self.host)
            && child_of(&self.installed.root, &self.root)
    }
}

#[wasm_bindgen]
impl MountedDictionaries {
    #[wasm_bindgen(js_name = replaceInstalled)]
    pub fn replace_installed(&mut self, rows: &Array) -> Result<(), JsValue> {
        if !self.attached() {
            return Err(error("Dictionaries mount is detached"));
        }
        let next = Installed::read(&self.root, rows, !self.busy)?;
        self.root.replace_child(&next.root, &self.installed.root)?;
        self.installed = next;
        Ok(())
    }

    #[wasm_bindgen(js_name = setBusy)]
    pub fn set_busy(&mut self, busy: bool) -> Result<(), JsValue> {
        if !self.attached() {
            return Err(error("Dictionaries mount is detached"));
        }
        // Fail closed during a partial update. A replacement while busy
        // creates already-disabled native buttons, with no enabled interval.
        self.busy = true;
        self.import.enable(!busy)?;
        for row in &mut self.installed.rows {
            row.remove.enable(!busy)?;
        }
        self.busy = busy;
        Ok(())
    }

    #[wasm_bindgen(js_name = actionForClick)]
    pub fn action_for_click(&self, event: &Event) -> Option<Array> {
        if self.busy || !self.attached() || !event.is_trusted() || event.type_() != "click"
            || event.current_target().as_ref() != Some(self.host.as_ref())
        {
            return None;
        }
        let path = event.composed_path();
        if !path.includes(self.root.as_ref(), 0) {
            return None;
        }
        if self.import.clicked(&self.root, event, &path) {
            return Some(Array::of1(&"import".into()));
        }
        if !path.includes(self.installed.root.as_ref(), 0) {
            return None;
        }
        let row = self.installed.exact_row(event, &path)?;
        Some(Array::of2(&"remove".into(), &row.id.as_str().into()))
    }

    #[wasm_bindgen(js_name = focusTarget)]
    pub fn focus_target(&self, index: i32) -> Option<HtmlElement> {
        if self.busy || !self.attached() || index < -1 {
            return None;
        }
        if index == -1 || self.installed.rows.is_empty() {
            self.import.focus_target(&self.root)
        } else {
            self.installed.removal_target(index as usize)
        }
    }

    #[wasm_bindgen(js_name = containsFocus)]
    pub fn contains_focus(&self) -> bool {
        self.attached() && self.root.owner_document().and_then(|doc| doc.active_element())
            .is_some_and(|active| self.root.contains(Some(&active)))
    }
}
