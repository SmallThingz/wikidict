//! Retained WebDom presentation for Learn / Cards. The controller owns hits,
//! scores, persistence, reads, and navigation; this leaf only resolves intent.
use js_sys::{Array, Error};
use native_ui::{
    IRect,
    dsl::{ActionId, ButtonLabelLayout, Content, Node},
    web_dom::{MountedDom, WebDomTarget},
};
use wasm_bindgen::{JsCast, prelude::*};
use web_sys::{Event, HtmlElement};

const EMPTY: &str = "Add a dictionary or open some words first.";
const PROMPT: &str = "Recall the meaning, then tap to reveal.";

fn error(cause: impl std::fmt::Display) -> JsValue {
    Error::new(&cause.to_string()).into()
}

fn html(host: &HtmlElement, tag: &str) -> Result<HtmlElement, JsValue> {
    let doc = host.owner_document().ok_or_else(|| error("Missing Cards document"))?;
    Ok(doc.create_element(tag)?.unchecked_into())
}

fn child_of(element: &HtmlElement, parent: &HtmlElement) -> bool {
    element.parent_element().as_ref() == Some(parent.as_ref())
}

#[derive(Clone, Copy)]
#[repr(u32)]
enum Intent {
    Quiz,
    Cards,
    Scramble,
    Flip,
    Again,
    GotIt,
    Retry,
    Read,
}

impl Intent {
    fn id(self) -> ActionId {
        ActionId(self as u32 + 1)
    }

    fn key(self) -> &'static str {
        match self {
            Self::Quiz => "quiz",
            Self::Cards => "cards",
            Self::Scramble => "scramble",
            Self::Flip => "flip",
            Self::Again => "again",
            Self::GotIt => "got-it",
            Self::Retry => "retry",
            Self::Read => "read",
        }
    }

    fn label(self) -> &'static str {
        match self {
            Self::Quiz => "Quiz",
            Self::Cards => "Cards",
            Self::Scramble => "Scramble",
            Self::Flip => "", // The retained button owns richer word/clue children.
            Self::Again => "Again",
            Self::GotIt => "Got it",
            Self::Retry => "Retry",
            Self::Read => "Read",
        }
    }

    fn declaration(self, enabled: bool) -> Node<'static> {
        Node {
            bounds: IRect::from_xywh(0, 0, 1, 1),
            background: None,
            content: Content::Button {
                label: self.label(),
                action: self.id(),
                enabled,
                label_layout: ButtonLabelLayout::PlatformDefault,
            },
        }
    }
}

struct Action {
    dom: MountedDom,
    intent: Intent,
}

impl Action {
    fn mount(host: &HtmlElement, intent: Intent) -> Result<Self, JsValue> {
        let dom = WebDomTarget::new(host).mount_retained(&intent.declaration(true)).map_err(error)?;
        // The native layout describes ownership, not the browser's responsive pixels.
        dom.root().remove_attribute("style")?;
        if matches!(intent, Intent::Retry) {
            dom.root().set_attribute("aria-label", "Retry next card")?;
        }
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
            && button.closest("[hidden], [aria-hidden='true'], [inert]").is_ok_and(|e| e.is_none())
            && button.offset_width() > 0
            && button.offset_height() > 0
            && button.owner_document().and_then(|doc| doc.default_view())
                .and_then(|window| window.get_computed_style(button).ok().flatten())
                .and_then(|style| style.get_property_value("visibility").ok())
                .is_some_and(|visibility| visibility == "visible")
    }

    fn click(&self, host: &HtmlElement, event: &Event, path: &Array) -> Option<&'static str> {
        // Both original dispatch membership and current mount ownership are
        // required; moving an unrelated target under a live button is not a click.
        (path.includes(self.element().as_ref(), 0)
            && self.live(host)
            && self.dom.published_action(event) == Some(self.intent.id()))
            .then(|| self.intent.key())
    }

    fn focus_target(&self, host: &HtmlElement) -> Option<HtmlElement> {
        self.live(host).then(|| self.element().clone())
    }
}

/// Shared retained mode row. Keep all three ordinary tab stops and labels
/// unchanged when moving between the native Learn surfaces.
pub(super) struct ModeChooser {
    root: HtmlElement,
    actions: [Action; 3],
}

impl ModeChooser {
    pub(super) fn mount(host: &HtmlElement, selected: &str) -> Result<Self, JsValue> {
        let root = html(host, "div")?;
        root.set_class_name("segments");
        root.set_attribute("role", "group")?;
        root.set_attribute("aria-label", "Practice mode")?;
        let actions = [
            Action::mount(&root, Intent::Quiz)?,
            Action::mount(&root, Intent::Cards)?,
            Action::mount(&root, Intent::Scramble)?,
        ];
        for action in &actions {
            action.element().set_attribute("aria-pressed",
                if action.intent.key() == selected { "true" } else { "false" })?;
        }
        host.append_child(&root)?;
        Ok(Self { root, actions })
    }

    pub(super) fn click(&self, host: &HtmlElement, event: &Event, path: &Array) -> Option<&'static str> {
        if !child_of(&self.root, host) {
            return None;
        }
        self.actions.iter().find_map(|action| action.click(&self.root, event, path))
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Phase {
    Idle,
    Busy,
    Retry,
}

impl Phase {
    fn parse(phase: &str) -> Result<Self, JsValue> {
        match phase {
            "idle" => Ok(Self::Idle),
            "busy" => Ok(Self::Busy),
            "retry" => Ok(Self::Retry),
            _ => Err(error("Unknown card phase")),
        }
    }
}

struct Card {
    flip: Action,
    controls: HtmlElement,
    again: Action,
    got_it: Action,
    retry: Action,
    read: Action,
    caption: HtmlElement,
    live: HtmlElement,
    title: String,
    clue: String,
    revealed: bool,
    phase: Phase,
}

impl Card {
    fn mount(host: &HtmlElement, title: &str, clue: &str) -> Result<Self, JsValue> {
        let flip = Action::mount(host, Intent::Flip)?;
        let button = flip.element();
        button.set_class_name("flashcard");
        button.set_attribute("dir", "auto")?;
        let word = html(host, "h2")?;
        word.set_class_name("cards-word");
        word.set_attribute("dir", "auto")?;
        word.set_text_content(Some(title));
        let caption = html(host, "p")?;
        caption.set_class_name("cards-clue");
        caption.set_attribute("dir", "auto")?;
        button.append_child(&word)?;
        button.append_child(&caption)?;

        let controls = html(host, "div")?;
        controls.set_class_name("segments cards-actions");
        let again = Action::mount(&controls, Intent::Again)?;
        let got_it = Action::mount(&controls, Intent::GotIt)?;
        let retry = Action::mount(&controls, Intent::Retry)?;
        let read = Action::mount(&controls, Intent::Read)?;
        host.append_child(&controls)?;

        let live = html(host, "p")?;
        live.set_class_name("cards-live");
        live.set_attribute("aria-live", "polite")?;
        live.set_attribute("aria-atomic", "true")?;
        live.set_attribute("dir", "auto")?;
        host.append_child(&live)?;

        let mut card = Self {
            flip, controls, again, got_it, retry, read, caption, live,
            title: title.into(), clue: clue.into(), revealed: false, phase: Phase::Idle,
        };
        card.publish_face(false)?;
        card.retry.element().set_hidden(true);
        card.retry.enable(false)?;
        Ok(card)
    }

    fn publish_face(&self, revealed: bool) -> Result<(), JsValue> {
        let button = self.flip.element();
        if revealed {
            button.set_attribute("aria-label", &format!("{}. {}. Hide meaning", self.title, self.clue))?;
            button.set_attribute("aria-expanded", "true")?;
            self.caption.set_text_content(Some(&self.clue));
        } else {
            button.set_attribute("aria-label", &format!("{}. Reveal meaning", self.title))?;
            button.set_attribute("aria-expanded", "false")?;
            self.caption.set_text_content(Some(PROMPT));
        }
        self.controls.set_hidden(!revealed);
        Ok(())
    }

    fn bind(&mut self, revealed: bool, phase: Phase) -> Result<(), JsValue> {
        if phase != self.phase {
            self.flip.enable(phase != Phase::Busy)?;
            self.again.enable(phase == Phase::Idle)?;
            self.got_it.enable(phase == Phase::Idle)?;
            self.retry.enable(phase == Phase::Retry)?;
            // Retry is absent on the first advance but stays visible and
            // disabled while an already-shown retry is itself in progress.
            let retry_visible = phase == Phase::Retry
                || (phase == Phase::Busy && self.phase == Phase::Retry);
            self.retry.element().set_hidden(!retry_visible);
            self.phase = phase;
        }
        if revealed != self.revealed {
            self.publish_face(revealed)?;
            // Do not re-announce on a phase-only update or announce the prompt.
            self.live.set_text_content(revealed.then_some(self.clue.as_str()));
            self.revealed = revealed;
        }
        Ok(())
    }

    fn click(&self, host: &HtmlElement, event: &Event, path: &Array) -> Option<&'static str> {
        if self.phase != Phase::Busy
            && let Some(intent) = self.flip.click(host, event, path)
        {
            return Some(intent);
        }
        if !self.revealed || !child_of(&self.controls, host) {
            return None;
        }
        let action = match self.phase {
            Phase::Idle => self.again.click(&self.controls, event, path)
                .or_else(|| self.got_it.click(&self.controls, event, path)),
            Phase::Busy => None,
            Phase::Retry => self.retry.click(&self.controls, event, path),
        };
        action.or_else(|| self.read.click(&self.controls, event, path))
    }

    fn focus_target(&self, host: &HtmlElement, key: &str) -> Option<HtmlElement> {
        match key {
            "flip" if self.phase != Phase::Busy => self.flip.focus_target(host),
            "retry" if self.revealed && self.phase == Phase::Retry && child_of(&self.controls, host) =>
                self.retry.focus_target(&self.controls),
            "read" if self.revealed && child_of(&self.controls, host) =>
                self.read.focus_target(&self.controls),
            _ => None,
        }
    }
}

enum PracticeView {
    Waiting,
    Empty,
    InitialRetry(Action),
    Card(Box<Card>),
}

struct Practice {
    root: HtmlElement,
    view: PracticeView,
}

impl Practice {
    fn new(host: &HtmlElement) -> Result<Self, JsValue> {
        let root = html(host, "div")?;
        root.set_class_name("practice");
        Ok(Self { root, view: PracticeView::Waiting })
    }
}

#[wasm_bindgen]
pub struct MountedCards {
    host: HtmlElement,
    root: HtmlElement,
    modes: ModeChooser,
    practice: Practice,
}

impl Drop for MountedCards {
    fn drop(&mut self) {
        self.root.remove();
    }
}

#[wasm_bindgen(js_name = mountCards)]
pub fn mount_cards(host: &HtmlElement) -> Result<MountedCards, JsValue> {
    if !host.is_connected() || host.id() != "panel" || host.has_child_nodes() {
        return Err(error("Cards host must be the connected empty #panel"));
    }
    let root = html(host, "div")?;
    root.set_attribute("data-native-cards", "")?;
    let heading = html(host, "h1")?;
    heading.set_text_content(Some("Learn"));
    root.append_child(&heading)?;

    let modes = ModeChooser::mount(&root, "cards")?;
    let practice = Practice::new(host)?;
    root.append_child(&practice.root)?;
    host.append_child(&root)?;
    Ok(MountedCards { host: host.clone(), root, modes, practice })
}

impl MountedCards {
    fn attached(&self) -> bool {
        self.host.is_connected() && child_of(&self.root, &self.host) && child_of(&self.practice.root, &self.root)
    }

    fn install(&mut self, next: Practice) -> Result<(), JsValue> {
        if !self.attached() {
            return Err(error("Cards mount is detached"));
        }
        self.root.replace_child(&next.root, &self.practice.root)?;
        self.practice = next;
        Ok(())
    }
}

#[wasm_bindgen]
impl MountedCards {
    #[wasm_bindgen(js_name = replaceCard)]
    pub fn replace_card(&mut self, title: &str, clue: &str) -> Result<(), JsValue> {
        let mut next = Practice::new(&self.host)?;
        next.view = PracticeView::Card(Box::new(Card::mount(&next.root, title, clue)?));
        self.install(next)
    }

    #[wasm_bindgen(js_name = setCardState)]
    pub fn set_card_state(&mut self, revealed: bool, phase: &str) -> Result<(), JsValue> {
        let phase = Phase::parse(phase)?;
        if !self.attached() {
            return Err(error("Cards mount is detached"));
        }
        match &mut self.practice.view {
            PracticeView::Card(card) => card.bind(revealed, phase),
            PracticeView::InitialRetry(retry) => retry.enable(phase == Phase::Retry),
            PracticeView::Waiting if phase == Phase::Busy => Ok(()),
            _ => Err(error("No active card")),
        }
    }

    #[wasm_bindgen(js_name = showEmpty)]
    pub fn show_empty(&mut self) -> Result<(), JsValue> {
        let mut next = Practice::new(&self.host)?;
        let text = html(&self.host, "p")?;
        text.set_text_content(Some(EMPTY));
        next.root.append_child(&text)?;
        next.view = PracticeView::Empty;
        self.install(next)
    }

    #[wasm_bindgen(js_name = showInitialRetry)]
    pub fn show_initial_retry(&mut self) -> Result<(), JsValue> {
        if !self.attached() {
            return Err(error("Cards mount is detached"));
        }
        match &mut self.practice.view {
            PracticeView::InitialRetry(retry) => return retry.enable(true),
            PracticeView::Waiting => {},
            _ => return Err(error("Initial retry is only available before the first card")),
        }
        let mut next = Practice::new(&self.host)?;
        next.view = PracticeView::InitialRetry(Action::mount(&next.root, Intent::Retry)?);
        self.install(next)
    }

    #[wasm_bindgen(js_name = actionForClick)]
    pub fn action_for_click(&self, event: &Event) -> Option<String> {
        if !self.attached() || !event.is_trusted() || event.type_() != "click"
            || event.current_target().as_ref() != Some(self.host.as_ref())
        {
            return None;
        }
        let path = event.composed_path();
        if !path.includes(self.root.as_ref(), 0) {
            return None;
        }
        if let Some(key) = self.modes.click(&self.root, event, &path) {
            return Some(key.into());
        }
        if !path.includes(self.practice.root.as_ref(), 0) {
            return None;
        }
        match &self.practice.view {
            PracticeView::InitialRetry(retry) => retry.click(&self.practice.root, event, &path),
            PracticeView::Card(card) => card.click(&self.practice.root, event, &path),
            _ => None,
        }.map(str::to_owned)
    }

    #[wasm_bindgen(js_name = focusTarget)]
    pub fn focus_target(&self, key: &str) -> Option<HtmlElement> {
        if !self.attached() {
            return None;
        }
        match &self.practice.view {
            PracticeView::InitialRetry(retry) if key == "retry" => retry.focus_target(&self.practice.root),
            PracticeView::Card(card) => card.focus_target(&self.practice.root, key),
            _ => None,
        }
    }
}
