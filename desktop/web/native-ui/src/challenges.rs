//! Native Learn / Quiz and Scramble presentation. Only the application
//! chooses hits, reads dictionaries, and accepts scores or persistence.
use super::cards::ModeChooser;
use js_sys::{Array, Error, Reflect};
use native_ui::{
    IRect,
    dsl::{ActionId, ButtonLabelLayout, Content, Node, TextField},
    web_dom::{MountedDom, MountedTextField, WebDomTarget},
};
use wasm_bindgen::{JsCast, prelude::*};
use web_sys::{Event, HtmlElement, HtmlInputElement};

const EMPTY: &str = "Add a dictionary or open some words first.";
const UNAVAILABLE: &str = "Scramble is unavailable in this browser. Choose Quiz or Cards.";
const EDITOR_NAME: &str = "Your answer";

fn error(cause: impl std::fmt::Display) -> JsValue {
    Error::new(&cause.to_string()).into()
}

fn html(host: &HtmlElement, tag: &str) -> Result<HtmlElement, JsValue> {
    let doc = host.owner_document().ok_or_else(|| error("Missing practice document"))?;
    Ok(doc.create_element(tag)?.unchecked_into())
}

fn text(host: &HtmlElement, tag: &str, value: &str) -> Result<HtmlElement, JsValue> {
    let node = html(host, tag)?;
    node.set_text_content(Some(value));
    host.append_child(&node)?;
    Ok(node)
}

fn child_of(element: &HtmlElement, host: &HtmlElement) -> bool {
    element.parent_element().as_ref() == Some(host.as_ref())
}

fn available(element: &HtmlElement, host: &HtmlElement) -> bool {
    element.is_connected()
        && child_of(element, host)
        && element.matches(":enabled:not([aria-disabled='true'])").unwrap_or(false)
        && element.closest("[hidden], [aria-hidden='true'], [inert]").is_ok_and(|e| e.is_none())
        && element.offset_width() > 0
        && element.offset_height() > 0
        && element.owner_document().and_then(|doc| doc.default_view())
            .and_then(|window| window.get_computed_style(element).ok().flatten())
            .and_then(|style| style.get_property_value("visibility").ok())
            .is_some_and(|visibility| visibility == "visible")
}

struct Button {
    dom: MountedDom,
    label: String,
    action: ActionId,
}

impl Button {
    fn declaration(label: &str, action: ActionId, enabled: bool) -> Node<'_> {
        Node {
            bounds: IRect::from_xywh(0, 0, 1, 1),
            background: None,
            content: Content::Button {
                label, action, enabled, label_layout: ButtonLabelLayout::PlatformDefault,
            },
        }
    }

    fn mount(host: &HtmlElement, label: String, id: u32) -> Result<Self, JsValue> {
        let action = ActionId(id);
        let dom = WebDomTarget::new(host)
            .mount_retained(&Self::declaration(&label, action, true)).map_err(error)?;
        dom.root().remove_attribute("style")?;
        Ok(Self { dom, label, action })
    }

    fn element(&self) -> &HtmlElement {
        self.dom.root()
    }

    fn enable(&mut self, enabled: bool) -> Result<(), JsValue> {
        self.dom.update(&Self::declaration(&self.label, self.action, enabled)).map_err(error)
    }

    fn clicked(&self, host: &HtmlElement, event: &Event, path: &Array) -> bool {
        path.includes(self.element().as_ref(), 0)
            && available(self.element(), host)
            && self.dom.published_action(event) == Some(self.action)
    }

    fn focus_target(&self, host: &HtmlElement) -> Option<HtmlElement> {
        available(self.element(), host).then(|| self.element().clone())
    }
}

struct QuizOption {
    button: Button,
    hit: JsValue,
}

struct Feedback {
    status: HtmlElement,
    next: Button,
    published: bool,
}

impl Feedback {
    fn mount(host: &HtmlElement) -> Result<Self, JsValue> {
        let status = text(host, "p", "")?;
        status.set_class_name("challenge-feedback");
        status.set_attribute("role", "status")?;
        status.set_attribute("aria-live", "polite")?;
        status.set_attribute("aria-atomic", "true")?;
        status.set_attribute("dir", "auto")?;
        let next = Button::mount(host, "Next".into(), 6)?;
        next.element().set_hidden(true);
        Ok(Self { status, next, published: false })
    }
}

enum Question {
    Quiz { group: HtmlElement, choices: Vec<QuizOption> },
    Scramble { input: MountedTextField, check: Button },
}

impl Question {
    fn disable(&mut self, host: &HtmlElement) -> Result<(), JsValue> {
        match self {
            Self::Quiz { choices, .. } => {
                for choice in choices {
                    choice.button.enable(false)?;
                }
            }
            Self::Scramble { input, check } => {
                check.enable(false)?;
                if child_of(input.element(), host) {
                    // The native editor owns the live draft and IME. Freezing
                    // this exact input does not re-encode or reset that draft.
                    input.element().unchecked_ref::<HtmlInputElement>().set_disabled(true);
                }
            }
        }
        Ok(())
    }

    fn primary(&self, host: &HtmlElement) -> Option<HtmlElement> {
        match self {
            Self::Quiz { group, choices } if child_of(group, host) =>
                choices.first()?.button.focus_target(group),
            Self::Scramble { input, .. } =>
                available(input.element(), host).then(|| input.element().clone()),
            _ => None,
        }
    }

    fn answer(&self, host: &HtmlElement, event: &Event, path: &Array) -> Option<Array> {
        match self {
            Self::Quiz { group, choices } if child_of(group, host) && path.includes(group.as_ref(), 0) => {
                let choice = choices.iter().find(|choice| choice.button.clicked(group, event, path))?;
                Some(Array::of2(&"answer".into(), &choice.hit))
            }
            Self::Scramble { input, check } if check.clicked(host, event, path) && available(input.element(), host) => {
                // Keep the complete browser string (including UTF-16 code
                // units); the application alone normalizes or grades it.
                let value = Reflect::get(input.element().as_ref(), &"value".into()).ok()?;
                value.is_string().then(|| Array::of2(&"check".into(), &value))
            }
            _ => None,
        }
    }
}

enum View {
    Static,
    Summary(Button),
    Question { question: Question, feedback: Feedback },
}

struct Practice {
    root: HtmlElement,
    view: View,
    busy: bool,
}

impl Practice {
    fn new(host: &HtmlElement) -> Result<Self, JsValue> {
        let root = html(host, "div")?;
        root.set_class_name("practice");
        Ok(Self { root, view: View::Static, busy: false })
    }

    fn advance(&self) -> Option<(&Button, &'static str)> {
        if self.busy {
            return None;
        }
        match &self.view {
            View::Summary(round) => Some((round, "round")),
            View::Question { feedback, .. } if feedback.published => Some((&feedback.next, "next")),
            _ => None,
        }
    }

    fn focus(&self, key: &str) -> Option<HtmlElement> {
        match (key, &self.view) {
            ("primary", View::Question { question, feedback }) if !self.busy && !feedback.published =>
                question.primary(&self.root),
            ("primary", View::Summary(_)) | ("advance", _) =>
                self.advance()?.0.focus_target(&self.root),
            ("next", View::Question { .. }) => self.advance()?.0.focus_target(&self.root),
            _ => None,
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Mode {
    Quiz,
    Scramble,
}

#[wasm_bindgen]
pub struct MountedChallenges {
    host: HtmlElement,
    root: HtmlElement,
    chooser: ModeChooser,
    mode: Mode,
    practice: Practice,
}

impl Drop for MountedChallenges {
    fn drop(&mut self) {
        self.root.remove();
    }
}

#[wasm_bindgen(js_name = mountChallenges)]
pub fn mount_challenges(host: &HtmlElement, mode: &str) -> Result<MountedChallenges, JsValue> {
    let active = match mode {
        "quiz" => Mode::Quiz,
        "scramble" => Mode::Scramble,
        _ => return Err(error("Unknown challenge mode")),
    };
    if !host.is_connected() || host.id() != "panel" || host.has_child_nodes() {
        return Err(error("Challenge host must be the connected empty #panel"));
    }
    let root = html(host, "div")?;
    root.set_attribute("data-native-challenges", mode)?;
    text(&root, "h1", "Learn")?;
    let chooser = ModeChooser::mount(&root, mode)?;
    let practice = Practice::new(&root)?;
    root.append_child(&practice.root)?;
    host.append_child(&root)?;
    Ok(MountedChallenges { host: host.clone(), root, chooser, mode: active, practice })
}

impl MountedChallenges {
    fn attached(&self) -> bool {
        self.host.is_connected() && child_of(&self.root, &self.host) && child_of(&self.practice.root, &self.root)
    }

    fn install(&mut self, next: Practice) -> Result<(), JsValue> {
        if !self.attached() {
            return Err(error("Challenge mount is detached"));
        }
        self.root.replace_child(&next.root, &self.practice.root)?;
        self.practice = next;
        Ok(())
    }

    fn message(&mut self, message: &str) -> Result<(), JsValue> {
        let next = Practice::new(&self.host)?;
        text(&next.root, "p", message)?;
        self.install(next)
    }
}

#[wasm_bindgen]
impl MountedChallenges {
    #[wasm_bindgen(js_name = showQuiz)]
    pub fn show_quiz(
        &mut self,
        progress: &str,
        clue: &str,
        hits: &Array,
        details: &Array,
        question_detail: Option<String>,
    ) -> Result<(), JsValue> {
        let count = hits.length();
        if self.mode != Mode::Quiz || !(1..=4).contains(&count) || (details.length() != 0 && details.length() != count) {
            return Err(error("Invalid Quiz occurrence"));
        }
        let mut next = Practice::new(&self.host)?;
        text(&next.root, "p", progress)?;
        text(&next.root, "h2", clue)?.set_attribute("dir", "auto")?;
        if let Some(detail) = question_detail.filter(|detail| !detail.is_empty()) {
            let context = text(&next.root, "small", &detail)?;
            context.set_class_name("challenge-question-detail");
            context.set_attribute("dir", "auto")?;
        }
        let group = html(&next.root, "div")?;
        group.set_class_name("challenge-options");
        group.set_attribute("role", "group")?;
        group.set_attribute("aria-label", "Answer choices")?;

        let mut choices = Vec::with_capacity(count as usize);
        for index in 0..count {
            let hit = hits.get(index);
            let title = Reflect::get(&hit, &"title".into())?.as_string()
                .ok_or_else(|| error("Missing Quiz option title"))?;
            let detail = details.get(index);
            let button = Button::mount(&group, title, index + 1)?;
            let element = button.element();
            element.set_attribute("dir", "auto")?;
            element.set_attribute("aria-label", &button.label)?;
            if !detail.is_null() && !detail.is_undefined() {
                let detail = detail.as_string().ok_or_else(|| error("Invalid Quiz option detail"))?;
                if !detail.is_empty() {
                    element.set_attribute("aria-description", &detail)?;
                    let small = text(element, "small", &detail)?;
                    small.set_class_name("challenge-option-detail");
                    small.set_attribute("dir", "auto")?;
                    small.set_attribute("aria-hidden", "true")?;
                }
            }
            choices.push(QuizOption { button, hit });
        }
        next.root.append_child(&group)?;
        let feedback = Feedback::mount(&next.root)?;
        next.view = View::Question { question: Question::Quiz { group, choices }, feedback };
        self.install(next)
    }

    #[wasm_bindgen(js_name = showScramble)]
    pub fn show_scramble(&mut self, shuffled: &str, clue: &str) -> Result<(), JsValue> {
        if self.mode != Mode::Scramble {
            return Err(error("Not a Scramble mount"));
        }
        let mut next = Practice::new(&self.host)?;
        text(&next.root, "h2", shuffled)?.set_attribute("dir", "auto")?;
        text(&next.root, "p", clue)?.set_attribute("dir", "auto")?;
        let input = WebDomTarget::new(&next.root)
            .mount_text_field(TextField::new("", EDITOR_NAME)).map_err(error)?;
        input.element().set_class_name("challenge-answer");
        let check = Button::mount(&next.root, "Check".into(), 5)?;
        let feedback = Feedback::mount(&next.root)?;
        next.view = View::Question { question: Question::Scramble { input, check }, feedback };
        self.install(next)
    }

    #[wasm_bindgen(js_name = showSummary)]
    pub fn show_summary(&mut self, score: &str) -> Result<(), JsValue> {
        if self.mode != Mode::Quiz {
            return Err(error("Not a Quiz mount"));
        }
        let mut next = Practice::new(&self.host)?;
        text(&next.root, "h2", score)?;
        next.view = View::Summary(Button::mount(&next.root, "Another round".into(), 7)?);
        self.install(next)
    }

    #[wasm_bindgen(js_name = showEmpty)]
    pub fn show_empty(&mut self) -> Result<(), JsValue> {
        self.message(EMPTY)
    }

    #[wasm_bindgen(js_name = showUnavailable)]
    pub fn show_unavailable(&mut self) -> Result<(), JsValue> {
        if self.mode != Mode::Scramble {
            return Err(error("Not a Scramble mount"));
        }
        self.message(UNAVAILABLE)
    }

    #[wasm_bindgen(js_name = setFeedback)]
    pub fn set_feedback(&mut self, message: &str) -> Result<(), JsValue> {
        if !self.attached() {
            return Err(error("Challenge mount is detached"));
        }
        let View::Question { question, feedback } = &mut self.practice.view else {
            return Err(error("No active question"));
        };
        if feedback.published {
            return Ok(());
        }
        question.disable(&self.practice.root)?;
        feedback.status.set_text_content(Some(message));
        feedback.next.element().set_hidden(false);
        feedback.published = true;
        Ok(())
    }

    #[wasm_bindgen(js_name = setBusy)]
    pub fn set_busy(&mut self, busy: bool) -> Result<(), JsValue> {
        if !self.attached() {
            return Err(error("Challenge mount is detached"));
        }
        match &mut self.practice.view {
            View::Summary(round) => round.enable(!busy)?,
            View::Question { feedback, .. } if feedback.published => feedback.next.enable(!busy)?,
            _ => return Ok(()),
        }
        self.practice.busy = busy;
        Ok(())
    }

    #[wasm_bindgen(js_name = actionForClick)]
    pub fn action_for_click(&self, event: &Event) -> Option<Array> {
        if !self.attached() || !event.is_trusted() || event.type_() != "click"
            || event.current_target().as_ref() != Some(self.host.as_ref())
        {
            return None;
        }
        let path = event.composed_path();
        if !path.includes(self.root.as_ref(), 0) {
            return None;
        }
        if let Some(mode) = self.chooser.click(&self.root, event, &path) {
            return Some(Array::of1(&mode.into()));
        }
        let host = &self.practice.root;
        if self.practice.busy || !path.includes(host.as_ref(), 0) {
            return None;
        }
        if let Some((button, action)) = self.practice.advance() {
            return button.clicked(host, event, &path).then(|| Array::of1(&action.into()));
        }
        match &self.practice.view {
            View::Question { question, feedback } if !feedback.published => question.answer(host, event, &path),
            _ => None,
        }
    }

    #[wasm_bindgen(js_name = focusTarget)]
    pub fn focus_target(&self, key: &str) -> Option<HtmlElement> {
        if !self.attached() {
            return None;
        }
        self.practice.focus(key)
    }
}
