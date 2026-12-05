//! Settings units over the retained native range, not over its integer carrier.

use super::settings_scale::Scale;
use js_sys::{Error, Function, Intl, Number};
use native_ui::{
    dsl::discrete_slider::DiscreteSlider,
    web_dom::{MountedDiscreteSlider, WebDomTarget},
};
use wasm_bindgen::{JsCast, JsValue};
use web_sys::{Event, HtmlElement, HtmlInputElement, KeyboardEvent};

fn error(message: &str) -> JsValue {
    Error::new(message).into()
}

pub(super) struct SettingSlider {
    row: HtmlElement,
    output: HtmlElement,
    range: MountedDiscreteSlider<'static>,
    field: &'static str,
    scale: Scale,
    formatter: Option<Function>,
    level: i32,
    shown: i32,
    accepted: i32,
    pending: bool,
    sync_level: bool,
}

impl SettingSlider {
    pub(super) fn new(
        host: &HtmlElement,
        field: &'static str,
        label: &'static str,
        value: i32,
        min: i32,
        max: i32,
        log: bool,
    ) -> Result<Self, JsValue> {
        let scale = Scale::new(min, max, log).ok_or_else(|| error("Invalid settings slider range"))?;
        let value = value.clamp(min, max);
        let level = scale.encode(value);
        let document = host
            .owner_document()
            .ok_or_else(|| error("Missing settings document"))?;
        let html = |tag: &str| -> Result<HtmlElement, JsValue> {
            Ok(document.create_element(tag)?.unchecked_into())
        };
        let row = html("label")?;
        row.set_class_name("slider");
        let head = html("span")?;
        let caption = html("span")?;
        caption.set_text_content(Some(label));
        let output = html("output")?;
        head.append_child(&caption)?;
        head.append_child(&output)?;
        row.append_child(&head)?;

        let slider = DiscreteSlider::new(label, scale.levels, level)
            .map_err(|cause| error(&cause.to_string()))?;
        let range = WebDomTarget::new(&row)
            .mount_discrete_slider(slider)
            .map_err(|cause| error(&cause.to_string()))?;
        // Linear quiz: one real HTML and accessibility value in 3..=50.
        // The native model accepts 0..=50; the browser and app clamp to 3.
        if min != 0 {
            range.element().set_attribute("min", &min.to_string())?;
        }
        let slider = Self {
            row,
            output,
            range,
            field,
            scale,
            formatter: (field != "mediaCacheMb").then(|| Intl::NumberFormat::default().format()),
            level,
            shown: value,
            accepted: value,
            pending: false,
            sync_level: false,
        };
        slider.publish(value)?;
        host.append_child(&slider.row)?;
        Ok(slider)
    }

    pub(super) fn element(&self) -> &HtmlElement {
        self.range.element()
    }

    pub(super) fn field(&self) -> &'static str {
        self.field
    }

    /// Accepts an app value without replacing or focusing the retained input.
    pub(super) fn bind(&mut self, value: i32) -> Result<(), JsValue> {
        let value = value.clamp(self.scale.min, self.scale.max);
        // Keep the physical pointer position for a matching native preview.
        let level = if value == self.shown {
            self.level
        } else {
            self.scale.encode(value)
        };
        self.set_level(level, value)?;
        self.accepted = value;
        self.pending = false;
        Ok(())
    }

    /// Preview trusted native input, and only return commits on change or keydown.
    pub(super) fn input(&mut self, event: &Event) -> Result<Option<i32>, JsValue> {
        let owns_input = {
            let element = self.element();
            element.is_connected()
                && element.parent_element().as_ref() == Some(self.row.as_ref())
                && event.target()
                    .is_some_and(|target| AsRef::<JsValue>::as_ref(&target) == AsRef::<JsValue>::as_ref(element))
        };
        if !owns_input { return Ok(None); }
        let kind = event.type_();
        if self.sync_level {
            if self.element().matches(":disabled")? {
                // The parked core still holds the rejected preview; do not
                // let its pre-trust restore put that value back on the input.
                if kind == "input" {
                    self.input_element().set_value_as_number(f64::from(self.level));
                }
                return Ok(None);
            }
            // Rejoin the retained enabled model only when the DOM admits new
            // input, carrying a real browser proposal through the rebind.
            let proposal = (kind == "input").then(|| self.input_element().value_as_number());
            self.range.bind(self.level, true)?;
            self.sync_level = false;
            if let Some(proposal) = proposal {
                self.input_element().set_value_as_number(proposal);
            }
        }
        match kind.as_str() {
            "input" => {
                if let Some(level) = self.range.request_for_event(event) {
                    self.set_level(level, self.scale.decode(level))?;
                    self.pending = true;
                }
            }
            "focusout" if self.pending && self.element().matches(":disabled")? => {
                self.cancel_preview()?;
            }
            "change" if event.is_trusted() && self.pending => {
                // Unlike the pin's input/keydown handler, change is ours. Check
                // the live light-DOM boundary and exact original dispatch path.
                let element = self.element();
                if !element.matches(":enabled")?
                    || !event.composed_path().includes(element.as_ref(), 0)
                    || element
                        .closest("[inert], dialog:modal")?
                        .is_some_and(|e| e.has_attribute("inert"))
                {
                    self.cancel_preview()?;
                    return Ok(None);
                }
                self.pending = false;
                return Ok(Some(self.shown));
            }
            "keydown" if !event.default_prevented() => {
                let proposal = self.range.request_for_event(event);
                if event.default_prevented() {
                    // The adapter validated trust, focus, composition, modifiers
                    // and inertness and consumed a real slider key (or endpoint).
                    let key = event.unchecked_ref::<KeyboardEvent>().key();
                    let value = self.keyboard_value(&key, proposal);
                    self.pending = false;
                    let level = self.scale.encode(value);
                    self.set_level(level, value)?;
                    return Ok((value != self.accepted).then_some(value));
                }
            }
            _ => {}
        }
        Ok(None)
    }

    fn keyboard_value(&self, key: &str, proposal: Option<i32>) -> i32 {
        let next = |direction: i32| {
            let value = proposal.map_or(self.shown, |level| self.scale.decode(level));
            if value == self.shown {
                value + direction
            } else {
                value
            }
        };
        match key {
            "Home" => self.scale.min,
            "End" => self.scale.max,
            "ArrowUp" | "ArrowRight" => next(1),
            "ArrowDown" | "ArrowLeft" => next(-1),
            // The Web range convention is PageUp to increase, not the pin's
            // directional page policy. Move by a tenth of the physical range.
            "PageUp" => self
                .scale
                .decode((self.level + (self.scale.levels + 5) / 10).min(self.scale.levels)),
            "PageDown" => self
                .scale
                .decode((self.level - (self.scale.levels + 5) / 10).max(0)),
            _ => self.shown,
        }
        .clamp(self.scale.min, self.scale.max)
    }

    fn input_element(&self) -> &HtmlInputElement {
        self.element().unchecked_ref()
    }

    fn cancel_preview(&mut self) -> Result<(), JsValue> {
        self.set_level(self.scale.encode(self.accepted), self.accepted)?;
        self.pending = false;
        Ok(())
    }

    fn set_level(&mut self, level: i32, value: i32) -> Result<(), JsValue> {
        if self.element().matches(":disabled")? {
            // Restore the real disabled input without clearing disabled or
            // treating this transient browser restriction as owner state.
            self.input_element().set_value_as_number(f64::from(level));
            self.element().set_attribute("value", &level.to_string())?;
            self.sync_level = true;
        } else {
            self.range.bind(level, true)?;
            self.sync_level = false;
        }
        if value != self.shown {
            self.publish(value)?;
        }
        self.level = level;
        self.shown = value;
        Ok(())
    }

    fn publish(&self, value: i32) -> Result<(), JsValue> {
        let text = if value == 0 {
            "Off".into()
        } else if let Some(formatter) = &self.formatter {
            formatter
                .call1(&JsValue::UNDEFINED, &JsValue::from(value))?
                .as_string()
                .ok_or_else(|| error("Could not format settings value"))?
        } else if value >= 1024 {
            let gb: String = Number::from(f64::from(value) / 1024.0).to_fixed(1)?.into();
            format!("{gb} GB")
        } else {
            format!("{value} MB")
        };
        self.element().set_attribute("aria-valuetext", &text)?;
        if self.field != "quizLength" {
            // Keep the real carrier for AT SetValue. Chromium can announce
            // its native numeric text instead of authored aria-valuetext;
            // publish the human value separately on the same AX node.
            let exact = if self.field == "mediaCacheMb" && value >= 1024 {
                format!("{text} ({value} MB)")
            } else {
                text.clone()
            };
            self.element().set_attribute("aria-description",
                &format!("Logarithmic position. Current setting: {exact}."))?;
        }
        self.output.set_text_content(Some(&text));
        Ok(())
    }
}

impl Drop for SettingSlider {
    fn drop(&mut self) {
        self.row.remove();
    }
}
