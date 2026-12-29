//! Native Web Settings presentation. The app accepts requests and owns all
//! storage, effects and navigation. These handles only bind/preview controls.
use crate::settings_slider::SettingSlider;
use js_sys::{Array, Error, Reflect};
use native_ui::{
    IRect,
    dsl::{
        ActionId, ButtonLabelLayout, Content, Node, RadioChoice, RadioGroup, SegmentedInput,
        SegmentedInputGate, ToggleRow,
    },
    web_dom::{MountedDom, MountedToggleRow, WebDomTarget},
};
use wasm_bindgen::{JsCast, prelude::*};
use web_sys::{Element, Event, HtmlElement, KeyboardEvent};

const TOGGLES: [(&str, &str); 6] = [
    ("collapsePronunciation", "Pronunciation"),
    ("collapseEtymology", "Etymology"),
    ("collapseOtherSections", "Other sections"),
    ("allowImages", "Load images online"),
    ("allowAudio", "Play online audio"),
    ("allowVideo", "Play online video"),
];
const COMMANDS: [(&str, &str); 4] = [
    ("dictionaries", "Dictionaries"),
    ("clearMedia", "Clear cached media"),
    ("clearHistory", "Clear history"),
    ("resetScores", "Reset scores"),
];
const THEME: [&str; 3] = ["system", "light", "dark"];
const POOL: [&str; 3] = ["all", "history", "saved"];

fn error(cause: impl std::fmt::Display) -> JsValue {
    Error::new(&cause.to_string()).into()
}

fn field(settings: &JsValue, name: &str) -> Result<JsValue, JsValue> {
    Reflect::get(settings, &name.into())
}

fn integer(value: &JsValue, min: i32, max: i32) -> Result<i32, JsValue> {
    value.as_f64().filter(|n| (f64::from(min)..=f64::from(max)).contains(n) && n.fract() == 0.0)
        .map(|n| n as i32).ok_or_else(|| error("Invalid settings number"))
}

fn toggle(index: usize, checked: bool) -> ToggleRow<'static> {
    ToggleRow {
        title: TOGGLES[index].1, description: None, checked, enabled: true,
        action: ActionId(index as u32),
    }
}

fn element(host: &HtmlElement, tag: &str) -> Result<HtmlElement, JsValue> {
    let doc = host.owner_document().ok_or_else(|| error("Missing Settings document"))?;
    Ok(doc.create_element(tag)?.unchecked_into())
}

fn heading(host: &HtmlElement, tag: &str, title: &str) -> Result<(), JsValue> {
    let heading = element(host, tag)?;
    heading.set_text_content(Some(title));
    host.append_child(&heading)?;
    Ok(())
}

fn action(host: &HtmlElement, index: usize) -> Result<MountedDom, JsValue> {
    let (_, name) = COMMANDS[index];
    let label = if index == 0 { "Dictionaries →" } else { name };
    let dom = WebDomTarget::new(host).mount_retained(&Node {
        bounds: IRect::from_xywh(0, 0, 1, 1), background: None,
        content: Content::Button {
            label, action: ActionId(index as u32), enabled: true,
            label_layout: ButtonLabelLayout::PlatformDefault,
        },
    }).map_err(error)?;
    dom.root().remove_attribute("style")?;
    dom.root().set_attribute("aria-label", name)?;
    if index == 0 { dom.root().set_class_name("wide-link"); }
    Ok(dom)
}

struct Choices {
    field: &'static str,
    label: &'static str,
    values: [&'static str; 3],
    dom: MountedDom,
    keys: SegmentedInput<()>,
}

impl Choices {
    fn declaration<T>(
        label: &str, values: [&str; 3], selected: &str, use_node: impl FnOnce(&Node<'_>) -> T,
    ) -> Result<T, JsValue> {
        if !values.contains(&selected) { return Err(error("Unknown settings choice")); }
        let choices = std::array::from_fn::<_, 3, _>(|i| RadioChoice {
            selected: values[i] == selected,
            ..RadioChoice::new(values[i], values[i], ActionId(i as u32))
        });
        let nodes = std::array::from_fn::<_, 3, _>(|i| Node {
            bounds: IRect::from_xywh(i as i32, 0, 1, 1), background: None,
            content: Content::Radio { choice: &choices[i] },
        });
        let group = RadioGroup { label: Some(label), ..RadioGroup::new(&nodes) };
        Ok(use_node(&Node {
            bounds: IRect::from_xywh(0, 0, 3, 1), background: None,
            content: Content::RadioGroup { group: &group },
        }))
    }

    fn mount(host: &HtmlElement, settings: &JsValue, key: &'static str, label: &'static str,
             values: [&'static str; 3]) -> Result<Self, JsValue> {
        let selected = field(settings, key)?.as_string().ok_or_else(|| error("Missing settings choice"))?;
        let dom = Self::declaration(label, values, &selected, |node| {
            WebDomTarget::new(host).mount_retained(node).map_err(error)
        })??;
        dom.root().set_class_name("settings-choices");
        Ok(Self { field: key, label, values, dom, keys: SegmentedInput::new() })
    }

    fn bind(&mut self, selected: &str) -> Result<(), JsValue> {
        Self::declaration(self.label, self.values, selected, |node| self.dom.update(node).map_err(error))?
    }

    fn key(&mut self, event: &KeyboardEvent, target: &Element) -> Result<(), JsValue> {
        if self.dom.root().contains(Some(target)) && target.matches(":enabled")?
            && target.closest("[inert]")?.is_none() {
            self.dom.navigate_radio(event, &mut self.keys, SegmentedInputGate::ACTIVE)?;
        }
        Ok(())
    }
}

#[wasm_bindgen]
pub struct MountedSettings {
    host: HtmlElement,
    root: HtmlElement,
    toggles: Vec<MountedToggleRow>,
    sliders: [SettingSlider; 3],
    choices: [Choices; 2],
    commands: [MountedDom; 4],
}

impl Drop for MountedSettings {
    fn drop(&mut self) { self.root.remove(); }
}

#[wasm_bindgen(js_name = mountSettings)]
pub fn mount_settings(host: &HtmlElement, settings: &JsValue) -> Result<MountedSettings, JsValue> {
    if !host.is_connected() || host.has_child_nodes() {
        return Err(error("Settings host must be connected and empty"));
    }
    let root = element(host, "div")?;
    root.set_attribute("data-native-settings", "")?;
    let mut toggles = Vec::with_capacity(TOGGLES.len());
    let mut mount_toggle = |i: usize| -> Result<(), JsValue> {
        let checked = field(settings, TOGGLES[i].0)?.as_bool().ok_or_else(|| error("Invalid switch value"))?;
        let view = WebDomTarget::new(&root).mount_toggle_row(&toggle(i, checked)).map_err(error)?;
        view.element().set_class_name("settings-switch");
        toggles.push(view);
        Ok(())
    };
    let slider = |key, label, min, max, log| {
        SettingSlider::new(&root, key, label, integer(&field(settings, key)?, min, max)?, min, max, log)
    };

    heading(&root, "h1", "Settings")?;
    let dictionaries = action(&root, 0)?;
    heading(&root, "h2", "Atmosphere")?;
    let theme = Choices::mount(&root, settings, "darkMode", "Atmosphere", THEME)?;
    heading(&root, "h2", "Start folded")?;
    for i in 0..3 { mount_toggle(i)?; }
    heading(&root, "h2", "Images & sound")?;
    for i in 3..6 { mount_toggle(i)?; }
    let media = slider("mediaCacheMb", "Media cache", 0, 4096, true)?;
    let clear_media = action(&root, 1)?;
    heading(&root, "h2", "Your trail")?;
    let history = slider("historyLimit", "Remember words", 0, 100000, true)?;
    let clear_history = action(&root, 2)?;
    heading(&root, "h2", "A little practice")?;
    let quiz = slider("quizLength", "Questions per round", 3, 50, false)?;
    let pool = Choices::mount(&root, settings, "randomPool", "Practice pool", POOL)?;
    let reset_scores = action(&root, 3)?;

    host.append_child(&root)?;
    Ok(MountedSettings { host: host.clone(), root, toggles, sliders: [media, history, quiz],
        choices: [theme, pool], commands: [dictionaries, clear_media, clear_history, reset_scores] })
}

impl MountedSettings {
    fn owns_host(&self) -> bool {
        self.host.is_connected() && self.root.parent_element().as_ref() == Some(self.host.as_ref())
    }
}

#[wasm_bindgen]
impl MountedSettings {
    #[wasm_bindgen(js_name = requestForEvent)]
    pub fn request_for_event(&mut self, event: &Event) -> Result<Option<Array>, JsValue> {
        if !self.owns_host() || event.current_target().as_ref() != Some(self.host.as_ref()) {
            return Ok(None);
        }
        let Some(target) = event.target().and_then(|t| t.dyn_into::<Element>().ok()) else {
            return Ok(None);
        };
        if !self.root.contains(Some(&target)) { return Ok(None); }
        if let Some(slider) = self.sliders.iter_mut()
            .find(|slider| AsRef::<Element>::as_ref(slider.element()) == &target) {
            // The core restores an untrusted change to the original input's
            // last bound value before rejecting the request.
            return Ok(slider.input(event)?.map(|n| Array::of2(&slider.field().into(), &n.into())));
        }
        if !event.is_trusted() { return Ok(None); }
        match event.type_().as_str() {
            "click" => {
                for toggle in &self.toggles {
                    if let Some(change) = toggle.request_for_click(event) {
                        let (name, _) = TOGGLES[change.action.0 as usize];
                        return Ok(Some(Array::of2(&name.into(), &change.checked.into())));
                    }
                }
                for choice in &self.choices {
                    if let Some(id) = choice.dom.published_action(event) {
                        let value = choice.values[id.0 as usize];
                        return Ok(Some(Array::of2(&choice.field.into(), &value.into())));
                    }
                }
                for command in &self.commands {
                    if let Some(id) = command.published_action(event) {
                        return Ok(Some(Array::of1(&COMMANDS[id.0 as usize].0.into())));
                    }
                }
            }
            "keydown" | "keyup" => {
                if let Some(key) = event.dyn_ref::<KeyboardEvent>() {
                    for choice in &mut self.choices { choice.key(key, &target)?; }
                }
            }
            _ => {}
        }
        Ok(None)
    }

    pub fn bind(&mut self, name: &str, value: &JsValue) -> Result<(), JsValue> {
        if !self.owns_host() { return Ok(()); }
        if let Some(i) = TOGGLES.iter().position(|(key, _)| *key == name) {
            let checked = value.as_bool().ok_or_else(|| error("Invalid switch value"))?;
            self.toggles[i].update(&toggle(i, checked))
        } else if let Some(choice) = self.choices.iter_mut().find(|choice| choice.field == name) {
            choice.bind(&value.as_string().ok_or_else(|| error("Invalid choice value"))?)
        } else if let Some(slider) = self.sliders.iter_mut().find(|slider| slider.field() == name) {
            slider.bind(integer(value, 0, 100000)?)
        } else {
            Err(error("Unknown settings field"))
        }
    }
}
