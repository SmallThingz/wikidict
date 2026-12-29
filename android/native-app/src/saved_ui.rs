//! Saved/history/settings overlay. The caller supplies a committed learning generation
//! and the action range of this mount. Edits go to the single StateStore worker.
use native_ui::{dsl::{ActionId, CheckboxChange, CheckboxChip, Node}, ui, IRect};
use smallthingz_native_ui::{common_action::CommonAction, footer};
use std::{borrow::Cow, io};
use wikidict_native_state::{EntryLocator, Learning, SavedWord, Shared, State};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Panel { Saved, History, Settings }

impl Panel {
    pub(crate) fn title(self) -> &'static str {
        match self { Self::Saved => "Saved", Self::History => "History", Self::Settings => "Settings" }
    }

    fn words(self, data: &Learning) -> &[SavedWord] {
        match self { Self::Saved => &data.bookmarks, Self::History => &data.history, Self::Settings => &[] }
    }
}

/// Even a complete locator still needs an exact installed-record join on the worker.
/// Neither a display title nor a position in the prepared reader is that join.
pub(crate) fn require_exact(word: &SavedWord) -> io::Result<EntryLocator<'_>> {
    word.locator().ok_or_else(|| io::Error::new(io::ErrorKind::NotFound,
        format!("Choose {} again from search. Its original dictionary record is unknown.", word.title)))
}

#[derive(Clone, Debug)]
pub(crate) enum Edit {
    Trail { previous: (bool, u32), enabled: bool, limit: u32 },
    Remove { panel: Panel, index: usize, expected: Shared<Vec<SavedWord>> },
    ClearHistory(Shared<Vec<SavedWord>>),
}

impl Edit {
    pub(crate) fn apply(&self, state: &mut State) -> io::Result<()> {
        let learning = &mut state.learning;
        let stale = || io::Error::other("This list changed. Choose the word again.");
        match self {
            Self::Trail { previous, enabled, limit } => {
                if (learning.settings.history_enabled, learning.settings.history_limit) != *previous {
                    return Err(io::Error::other("History settings changed. Review the current limit."));
                }
                if !(1..=100_000).contains(limit) {
                    return Err(io::Error::new(io::ErrorKind::InvalidInput, "Remember words must be 1–100,000"));
                }
                // A legacy collection can exceed its recorded limit. Switching Off
                // is never a request to delete those rows; only a lower limit trims.
                if *limit < previous.1 && learning.history.len() > *limit as usize {
                    learning.history.truncate(*limit as usize);
                }
                learning.settings.history_enabled = *enabled;
                learning.settings.history_limit = *limit;
            }
            Self::Remove { panel, index, expected } => {
                let words = match panel {
                    Panel::History => &mut learning.history, Panel::Saved => &mut learning.bookmarks,
                    Panel::Settings => return Err(stale()),
                };
                // Old opaque keys may collide. Remove only the actual, still-selected row.
                if &*words != expected || *index >= words.len() { return Err(stale()); }
                words.remove(*index);
            }
            Self::ClearHistory(expected) => {
                if &learning.history != expected { return Err(stale()); }
                learning.history = Vec::new().into();
            }
        }
        Ok(())
    }
}

pub(crate) enum Effect { Redraw, Edit(Edit), Open(SavedWord) }

enum Mode {
    Browse,
    ConfirmClear(Shared<Vec<SavedWord>>),
    ConfirmRemove { index: usize, list: Shared<Vec<SavedWord>> },
    Limit { value: u32, step: u32, initial: (bool, u32) },
}
#[derive(Clone, Copy)]
enum Cmd {
    Remember, Limit, Less, More, Step, Apply, Cancel, AskClear, Clear,
    Page(usize), Open(usize), Remove(usize), CommitRemove,
}

pub(crate) struct SavedUi {
    pub(crate) panel: Panel,
    first: usize,
    mode: Mode,
}

struct Cell<'a> {
    label: Cow<'a, str>,
    rect: IRect,
    command: Option<Cmd>,
    checked: Option<bool>,
}

fn cell<'a>(rect: IRect, label: impl Into<Cow<'a, str>>, command: Option<Cmd>) -> Cell<'a> {
    Cell { label: label.into(), rect, command, checked: None }
}

const LINE: i32 = 48;
const RECORD: i32 = 128;
const ITEMS: usize = 490; // Four nodes/row plus pager, inside the app's 2,000-ID mount.
const HISTORY_NOTE: &str = "Existing history is retained. New visits are not recorded without a verified dictionary record.";

fn band(w: i32, y: i32, height: i32) -> IRect { IRect::from_xywh(0, y, w, height) }

/// Place a real pair of native buttons using the portable components footer. Each
/// button owns a full row on tight widths when vertical space is available.
fn pair<'a>(out: &mut Vec<Cell<'a>>, bounds: IRect, entries: [(Cow<'a, str>, Option<Cmd>); 2]) {
    let width = bounds.width() as u32;
    let target = LINE as u32;
    // A single available line cannot stack. Offer the reconciled half width
    // instead of letting two long captions spill into the next group.
    let preferred = if bounds.height() < 2 * LINE + 6 { (width / 2).min(128) } else { 128 };
    let Some(layout) = footer::layout(footer::Constraints {
        width, height_limit: Some(bounds.height() as u32), density: 1., rtl: false,
    }, &[width.min(target); 2], |_, constraint| {
        let width = match constraint {
            footer::Width::AtMost(w) => w.min(preferred), footer::Width::Exact(w) => w,
        };
        Some(footer::Size { width, height: target })
    }) else { return };
    for ((label, cmd), r) in entries.into_iter().zip(layout.actions) {
        out.push(cell(IRect::from_xywh(bounds.left + r.x as i32, bounds.top + r.y as i32,
            r.width as i32, r.height as i32), label, cmd));
    }
}

fn theme_label(mode: &str) -> Cow<'static, str> {
    // This host mounts framework Views using AppTheme and its values-night variant.
    // It cannot override the Activity's mode or observe whether the window is dark.
    match mode {
        "system" => "Atmosphere · Follows Android".into(),
        "dark" => "Atmosphere · Follows Android. Saved preference: Dark.".into(),
        "light" => "Atmosphere · Follows Android. Saved preference: Light.".into(),
        _ => "Atmosphere · Follows Android. Saved preference unavailable.".into(),
    }
}

impl SavedUi {
    pub(crate) fn new(panel: Panel) -> Self { Self { panel, first: 0, mode: Mode::Browse } }

    pub(crate) fn dismiss_prompt(&mut self) -> bool {
        if matches!(self.mode, Mode::Browse) { return false; }
        self.mode = Mode::Browse;
        true
    }

    fn cells<'a>(&self, bounds: IRect, data: &'a Learning) -> Vec<Cell<'a>> {
        let (w, h) = (bounds.width(), bounds.height());
        let mut out = Vec::new();
        if w < 2 * LINE || h < 2 * LINE {
            if w > 0 && h > 0 { out.push(cell(band(w, 0, h), "More space is needed for these controls.", None)); }
            return out;
        }
        if let Mode::ConfirmRemove { index, list } = &self.mode {
            let word = &list[*index];
            // Retained framework buttons can be rebound by slot. A row activation
            // only opens a distinct confirmation scene; it cannot delete anything.
            if h < 5 * LINE || w < 3 * LINE {
                out.push(cell(band(w, 0, h - LINE), "More space is needed to review this word before removing it.", None));
                out.push(cell(band(w, h - LINE, LINE), "Keep", Some(Cmd::Cancel)));
                return out;
            }
            let owner = word.dictionary.as_deref().unwrap_or("Unknown");
            let scope = word.edition.as_deref().filter(|s| !s.is_empty()).unwrap_or("Unscoped");
            let context = word.context_dictionary.as_deref().unwrap_or("None");
            let record = word.record_key.as_deref().unwrap_or("Unknown");
            let language = word.language.as_deref().unwrap_or(&word.kind);
            let origin = if word.locator().is_some() {
                format!("Context: {context}\nRecord: {}\nEdition: {scope}\nDictionary: {owner}", record.escape_debug())
            } else {
                format!("Original key: {}\nEdition: {scope}\nDictionary: {owner}\nContext: {context}\nRecord: {}",
                    word.key.escape_debug(), record.escape_debug())
            };
            let info = format!("Remove {} from {}?\nWord {} of {} · {language}\n{origin}\n{}",
                word.title, self.panel.title(), index + 1, list.len(), word.clue);
            out.push(cell(band(w, 0, h - LINE), info, None));
            pair(&mut out, band(w, h - LINE, LINE), [
                ("Keep".into(), Some(Cmd::Cancel)), ("Remove".into(), Some(Cmd::CommitRemove)),
            ]);
            return out;
        }
        if self.panel == Panel::Settings {
            match &self.mode {
                Mode::ConfirmClear(_) => {
                    out.push(cell(band(w, 0, LINE), "Clear history?", None));
                    pair(&mut out, band(w, LINE, h - LINE), [
                        ("Keep".into(), Some(Cmd::Cancel)), ("Clear".into(), Some(Cmd::Clear)),
                    ]);
                    return out;
                }
                Mode::Limit { value, step, .. } => {
                    if h < 4 * LINE {
                        out.push(cell(band(w, 0, LINE), "More space is needed to edit the history limit.", None));
                        out.push(cell(band(w, LINE, LINE), CommonAction::Cancel.label(&[]), Some(Cmd::Cancel)));
                        return out;
                    }
                    let current = if *value == 0 { "Off".into() } else { value.to_string() };
                    out.push(cell(band(w, 0, LINE), format!("Remember words: {current}"), None));
                    pair(&mut out, band(w, LINE, LINE), [
                        (format!("−{step}").into(), (*value > 0).then_some(Cmd::Less)),
                        (format!("+{step}").into(), (*value < 100_000).then_some(Cmd::More)),
                    ]);
                    out.push(cell(band(w, 2 * LINE, LINE), format!("Change step size: {step}"), Some(Cmd::Step)));
                    pair(&mut out, band(w, 3 * LINE, h - 3 * LINE), [
                        (CommonAction::Cancel.label(&[]).into(), Some(Cmd::Cancel)), ("Save".into(), Some(Cmd::Apply)),
                    ]);
                    return out;
                }
                Mode::Browse | Mode::ConfirmRemove { .. } => {}
            }
        }

        let words = self.panel.words(data);
        let settings = self.panel == Panel::Settings;
        let len = if settings { 5 } else { words.len() };
        if len == 0 {
            let text = if self.panel == Panel::History { "No viewed words yet." } else { "No saved words." };
            out.push(cell(band(w, 0, h), text, None));
            return out;
        }
        let ideal = if settings { LINE } else { RECORD };
        let paged = ((h / ideal) as usize).clamp(1, ITEMS) < len;
        let available = if paged { h - LINE } else { h };
        let capacity = ((available / ideal) as usize).clamp(1, ITEMS);
        // Preserve the user's first row across resize/removal, clamped to the last page.
        let first = (self.first.min(len - 1) / capacity) * capacity;
        let count = capacity.min(len - first);
        let row_h = ideal.min(available);
        out.reserve(count * if settings { 1 } else { 4 } + 2);
        for slot in 0..count {
            let i = first + slot;
            let y = slot as i32 * row_h;
            if settings {
                let r = band(w, y, row_h);
                out.push(match i {
                    0 => cell(r, theme_label(&data.settings.dark_mode), None),
                    1 => Cell { rect: r, label: "Remember words".into(), checked: Some(data.settings.history_enabled), command: Some(Cmd::Remember) },
                    2 => cell(r, format!("Edit history limit · {}", data.settings.history_limit), Some(Cmd::Limit)),
                    3 => cell(r, "Clear history", (!data.history.is_empty()).then_some(Cmd::AskClear)),
                    _ => cell(r, HISTORY_NOTE, None),
                });
            } else {
                let word = &words[i];
                let lead = w - (w / 3).clamp(LINE, 160);
                let open = IRect::from_xywh(0, y, lead, LINE);
                out.push(if word.locator().is_some() {
                    cell(open, format!("Check stored entry: {}", word.title), Some(Cmd::Open(i)))
                } else {
                    cell(open, format!("{} · Choose again from search", word.title), None)
                });
                out.push(cell(IRect::from_xywh(lead, y, w - lead, LINE), format!("Remove {}", word.title), Some(Cmd::Remove(i))));
                let remaining = row_h - LINE;
                if remaining > 0 {
                    let language = word.language.as_deref().map(Cow::Borrowed)
                        .unwrap_or_else(|| Cow::Owned(word.kind.replace('_', " ")));
                    let edition = word.edition.as_deref().filter(|s| !s.is_empty()).unwrap_or("Unknown source");
                    let meta = if word.clue.is_empty() { remaining } else { remaining / 2 };
                    out.push(cell(band(w, y + LINE, meta), format!("{language} · {edition}"), None));
                    if meta < remaining { out.push(cell(band(w, y + LINE + meta, remaining - meta), word.clue.as_str(), None)); }
                }
            }
        }
        if count < len {
            pair(&mut out, band(w, h - LINE, LINE), [
                ("Previous".into(), (first > 0).then(|| Cmd::Page(first.saturating_sub(capacity)))),
                ("Next".into(), (first + count < len).then_some(Cmd::Page(first + count))),
            ]);
        }
        out
    }

    pub(crate) fn with_view<R>(&self, bounds: IRect, learning: &Learning, base: u32,
        present: impl FnOnce(Node<'_>) -> R) -> R
    {
        let cells = self.cells(bounds, learning);
        let chip = cells.iter().enumerate().find_map(|(i, c)| c.checked.map(|checked| CheckboxChip {
            label: c.label.as_ref(), checked, enabled: true, accessible_name: None, action: ActionId(base + i as u32),
        }));
        let nodes: Vec<_> = cells.iter().enumerate().map(|(i, c)| {
            if c.checked.is_some() { return ui!(checkbox_chip(c.rect, None, chip.as_ref().unwrap())); }
            if c.command.is_some() { ui!(button(c.rect, None, c.label.as_ref(), ActionId(base + i as u32), true)) }
            else { ui!(text(c.rect, None, c.label.as_ref())) }
        }).collect();
        present(ui!(frame(bounds, None, &nodes)))
    }

    fn target(&self, id: ActionId, bounds: IRect, data: &Learning, base: u32) -> Option<Cmd> {
        let i = id.0.checked_sub(base)? as usize;
        if i >= 2000 { return None; }
        self.cells(bounds, data).get(i)?.command
    }

    pub(crate) fn checkbox(&mut self, change: CheckboxChange, bounds: IRect, data: &Learning, base: u32) -> Option<Effect> {
        if !matches!(self.target(change.action, bounds, data, base), Some(Cmd::Remember)) { return None; }
        if change.checked == data.settings.history_enabled { return Some(Effect::Redraw); }
        Some(Effect::Edit(Edit::Trail {
            previous: (data.settings.history_enabled, data.settings.history_limit),
            enabled: change.checked, limit: data.settings.history_limit,
        }))
    }

    pub(crate) fn action(&mut self, id: ActionId, bounds: IRect, data: &Learning, base: u32) -> Option<Effect> {
        let command = self.target(id, bounds, data, base)?;
        Some(match command {
            Cmd::Remember => return None, // Requires a typed committed checkbox value.
            Cmd::Open(i) => Effect::Open(self.panel.words(data).get(i)?.clone()),
            Cmd::Remove(index) => {
                let list = match self.panel {
                    Panel::History => data.history.clone(), Panel::Saved => data.bookmarks.clone(),
                    Panel::Settings => return None,
                };
                self.mode = Mode::ConfirmRemove { index, list };
                Effect::Redraw
            }
            Cmd::CommitRemove => {
                let Mode::ConfirmRemove { index, list } = std::mem::replace(&mut self.mode, Mode::Browse) else { return None };
                Effect::Edit(Edit::Remove { panel: self.panel, index, expected: list })
            }
            Cmd::AskClear => { self.mode = Mode::ConfirmClear(data.history.clone()); Effect::Redraw }
            Cmd::Clear => {
                let Mode::ConfirmClear(expected) = std::mem::replace(&mut self.mode, Mode::Browse) else { return None };
                Effect::Edit(Edit::ClearHistory(expected))
            }
            Cmd::Cancel => { self.mode = Mode::Browse; Effect::Redraw }
            Cmd::Limit => {
                self.mode = Mode::Limit {
                    value: if data.settings.history_enabled { data.settings.history_limit } else { 0 },
                    step: 1, initial: (data.settings.history_enabled, data.settings.history_limit),
                };
                Effect::Redraw
            }
            Cmd::Apply => {
                let Mode::Limit { value, initial, .. } = std::mem::replace(&mut self.mode, Mode::Browse) else { return None };
                Effect::Edit(Edit::Trail {
                    previous: initial, enabled: value != 0, limit: if value == 0 { initial.1 } else { value },
                })
            }
            Cmd::Less | Cmd::More | Cmd::Step => {
                let Mode::Limit { value, step, .. } = &mut self.mode else { return None };
                match command {
                    Cmd::Less => *value = value.saturating_sub(*step),
                    Cmd::More => *value = value.saturating_add(*step).min(100_000),
                    _ => *step = if *step < 10_000 { *step * 10 } else { 1 },
                }
                Effect::Redraw
            }
            Cmd::Page(next) => { self.first = next; Effect::Redraw }
        })
    }
}

#[cfg(test)]
mod tests {
    use super::{require_exact, Edit, Effect, Panel, SavedUi};
    use native_ui::{dsl::{ActionId, CheckboxChange, Content, Node}, IRect};
    use wikidict_native_state::{EntryLocator, SavedWord, State};

    const BODY: IRect = IRect::from_xywh(0, 0, 320, 500);

    #[derive(Default, Debug)]
    struct View {
        text: Vec<String>,
        buttons: Vec<(String, ActionId)>,
        checks: Vec<(String, bool, ActionId)>,
        has_ink: bool,
    }

    impl View {
        fn observe(&mut self, node: &Node<'_>) {
            self.has_ink |= node.background.is_some();
            match &node.content {
                Content::Frame { children } => children.iter().for_each(|child| self.observe(child)),
                Content::Text { text } => self.text.push((*text).into()),
                Content::Button { label, action, enabled: true, .. } => self.buttons.push(((*label).into(), *action)),
                Content::CheckboxChip { chip } if chip.enabled => self.checks.push((chip.label.into(), chip.checked, chip.action)),
                other => panic!("unexpected panel content: {other:?}"),
            }
        }

        fn button(&self, label: &str) -> ActionId {
            let mut hits = self.buttons.iter().filter(|(name, _)| name == label);
            let id = hits.next().unwrap_or_else(|| panic!("missing {label:?}: {self:?}")).1;
            assert!(hits.next().is_none(), "ambiguous {label:?}");
            id
        }
    }

    struct Screen { ui: SavedUi, state: State, base: u32 }

    impl Screen {
        fn new(panel: Panel, state: State) -> Self { Self { ui: SavedUi::new(panel), state, base: 16 } }

        fn view(&self) -> View {
            self.ui.with_view(BODY, &self.state.learning, self.base, |root| {
                let mut view = View::default();
                view.observe(&root);
                view
            })
        }

        fn press(&mut self, label: &str) -> Effect {
            let id = self.view().button(label);
            let effect = self.ui.action(id, BODY, &self.state.learning, self.base).expect(label);
            self.base += 2000; // The next presentation is a new mount.
            effect
        }

        fn redraw(&mut self, label: &str) { assert!(matches!(self.press(label), Effect::Redraw), "{label}"); }
    }

    fn edit(effect: Effect) -> Edit {
        let Effect::Edit(edit) = effect else { panic!("expected a state edit") };
        edit
    }

    fn word(title: &str) -> SavedWord {
        SavedWord {
            title: title.into(), key: format!("legacy\0{title}"), language: Some("English".into()),
            kind: "language".into(), clue: "a clue".into(), saved_at: 5, last_viewed: 9, views: 2,
            dictionary: Some("aliases".into()), context_dictionary: Some("english".into()),
            edition: Some("en-2026".into()), record_key: Some(format!("1\t{title}-record")),
        }
    }

    fn populated() -> State {
        let mut s = State::default();
        s.learning.history = ["Zulu", "Alpha", "Middle"].map(word).to_vec().into();
        s.learning.bookmarks = s.learning.history.clone();
        s.learning.study.insert("legacy\0Middle".into(), Default::default());
        s.learning.settings.history_limit = 3;
        s.learning.settings.dark_mode = "dark".into();
        s.learning.settings.allow_audio = true;
        s
    }

    #[test]
    fn panel_titles_and_empty_lists() {
        assert_eq!([Panel::Saved, Panel::History, Panel::Settings].map(Panel::title), ["Saved", "History", "Settings"]);
        for (panel, message) in [(Panel::Saved, "No saved words."), (Panel::History, "No viewed words yet.")] {
            let v = Screen::new(panel, State::default()).view();
            assert_eq!(v.text, [message]);
            assert!(v.buttons.is_empty());
        }
    }

    #[test]
    fn theme_is_text_and_remember_requires_a_committed_checkbox_value() {
        let mut screen = Screen::new(Panel::Settings, populated());
        for (mode, label) in [
            ("system", "Atmosphere · Follows Android"),
            ("light", "Atmosphere · Follows Android. Saved preference: Light."),
            ("dark", "Atmosphere · Follows Android. Saved preference: Dark."),
        ] {
            screen.state.learning.settings.dark_mode = mode.into();
            let v = screen.view();
            assert_eq!(v.text, [label, super::HISTORY_NOTE]);
            assert!(!v.has_ink);
            assert_eq!(v.buttons.len(), 2);
            v.button("Edit history limit · 3");
            v.button("Clear history");
            assert!(matches!(v.checks.as_slice(), [(name, true, _)] if name == "Remember words"));
        }
        let id = screen.view().checks[0].2;
        let data = &screen.state.learning;
        assert!(screen.ui.action(id, BODY, data, screen.base).is_none());
        let change = |checked| CheckboxChange { action: id, checked };
        assert!(matches!(screen.ui.checkbox(change(true), BODY, data, screen.base), Some(Effect::Redraw)));
        let off = edit(screen.ui.checkbox(change(false), BODY, data, screen.base).unwrap());
        let mut expected = screen.state.clone();
        expected.learning.settings.history_enabled = false;
        off.apply(&mut screen.state).unwrap();
        assert_eq!(screen.state, expected); // Switching off is not a clear.
        assert!(!screen.view().checks[0].1);
        // Older files need not already satisfy their stored limit. Off is not
        // consent to trim, even when there are extra imported rows.
        let mut legacy = populated();
        legacy.learning.settings.history_limit = 2;
        let mut over = Screen::new(Panel::Settings, legacy);
        let action = over.view().checks[0].2;
        let toggle = edit(over.ui.checkbox(CheckboxChange { action, checked: false }, BODY,
            &over.state.learning, over.base).unwrap());
        toggle.apply(&mut over.state).unwrap();
        assert_eq!(over.state.learning.history.len(), 3);
    }

    #[test]
    fn cancel_discards_the_draft_and_save_trims_only_the_mru_tail() {
        let mut screen = Screen::new(Panel::Settings, populated());
        let mut expected = screen.state.clone();
        screen.redraw("Edit history limit · 3");
        screen.redraw("+1");
        assert_eq!(screen.view().text, ["Remember words: 4"]);
        screen.redraw("Cancel");
        assert!(!screen.ui.dismiss_prompt());
        screen.redraw("Clear history");
        assert!(screen.ui.dismiss_prompt());
        assert_eq!(screen.state, expected);
        screen.redraw("Edit history limit · 3");
        assert_eq!(screen.view().text, ["Remember words: 3"]);
        screen.redraw("−1");
        assert_eq!(screen.view().text, ["Remember words: 2"]);
        edit(screen.press("Save")).apply(&mut screen.state).unwrap();
        expected.learning.settings.history_limit = 2;
        expected.learning.history.pop();
        assert_eq!(screen.state, expected);
        screen.view().button("Edit history limit · 2");
    }

    #[test]
    fn keep_then_confirm_clear_only_the_displayed_history() {
        let mut screen = Screen::new(Panel::Settings, populated());
        let mut expected = screen.state.clone();
        screen.redraw("Clear history");
        assert_eq!(screen.view().text, ["Clear history?"]);
        screen.redraw("Keep");
        assert_eq!(screen.state, expected);
        screen.redraw("Clear history");
        let clear = edit(screen.press("Clear"));
        let mut stale = expected.clone();
        stale.learning.history.push(word("New"));
        let before = stale.clone();
        assert!(clear.apply(&mut stale).is_err());
        assert_eq!(stale, before);
        clear.apply(&mut screen.state).unwrap();
        expected.learning.history.clear();
        assert_eq!(screen.state, expected);
    }

    #[test]
    fn remove_targets_the_selected_owner_and_rejects_a_replaced_row() {
        let first = word("Lead");
        let second = SavedWord { context_dictionary: Some("welsh".into()), ..first.clone() };
        for panel in [Panel::Saved, Panel::History] {
            let mut state = populated();
            state.learning.history = vec![first.clone(), second.clone()].into();
            state.learning.bookmarks = state.learning.history.clone();
            let mut screen = Screen::new(panel, state);
            let view = screen.view();
            let ids: Vec<_> = view.buttons.iter().filter(|(s, _)| s == "Remove Lead").map(|b| b.1).collect();
            let [_, second_id] = ids[..] else { panic!("expected two Remove Lead buttons") };
            assert!(matches!(screen.ui.action(second_id, BODY, &screen.state.learning, screen.base), Some(Effect::Redraw)));
            screen.base += 2000;
            assert!(screen.view().text[0].contains("Context: welsh"));
            let remove = edit(screen.press("Remove"));
            let mut stale = screen.state.clone();
            let mut expected = screen.state.clone();
            if panel == Panel::Saved {
                stale.learning.bookmarks.swap(0, 1);
                expected.learning.bookmarks.remove(1);
            } else {
                stale.learning.history.swap(0, 1);
                expected.learning.history.remove(1);
            }
            let before = stale.clone();
            assert!(remove.apply(&mut stale).is_err());
            assert_eq!(stale, before);
            remove.apply(&mut screen.state).unwrap();
            assert_eq!(screen.state, expected);
        }
    }

    #[test]
    fn only_complete_stored_candidates_offer_an_exact_check() {
        let candidate = word("Lead");
        let ownerless = SavedWord { dictionary: None, context_dictionary: None, ..candidate.clone() };
        assert!(require_exact(&ownerless).is_err());
        assert!(require_exact(&SavedWord { record_key: None, ..candidate.clone() }).is_err());
        let mut state = State::default();
        state.learning.bookmarks = vec![ownerless, candidate.clone()].into();
        let mut screen = Screen::new(Panel::Saved, state);
        let view = screen.view();
        assert!(view.text.iter().any(|s| s == "Lead · Choose again from search"));
        assert!(view.text.iter().any(|s| s == "English · en-2026"));
        assert!(view.text.iter().any(|s| s == "a clue"));
        assert_eq!(view.buttons.len(), 3); // Two removals, only one lookup despite the identical title.
        assert_eq!(view.buttons.iter().filter(|(s, _)| s == "Remove Lead").count(), 2);
        let Effect::Open(selected) = screen.press("Check stored entry: Lead") else { panic!("expected stored candidate") };
        assert_eq!(selected, candidate);
        assert_eq!(require_exact(&selected).unwrap(), EntryLocator {
            edition: "en-2026", dictionary: "aliases", context_dictionary: Some("english"), record_key: "1\tLead-record",
        });
    }

    #[test]
    fn pager_bounds_visible_rows_and_ignores_the_previous_mount() {
        let mut state = State::default();
        state.learning.history = ["A", "B", "C", "D"].map(word).to_vec().into();
        let mut screen = Screen::new(Panel::History, state);
        let titles = |v: View| v.buttons.into_iter().filter_map(|(s, _)| s.strip_prefix("Remove ").map(str::to_owned)).collect::<Vec<_>>();
        let first = screen.view();
        let stale = first.button("Remove A");
        assert_eq!(titles(first), ["A", "B", "C"]);
        screen.redraw("Next");
        assert_eq!(titles(screen.view()), ["D"]);
        assert!(screen.ui.action(stale, BODY, &screen.state.learning, screen.base).is_none());
        assert!(!screen.view().buttons.iter().any(|(s, _)| s == "Next"));
        screen.redraw("Previous");
        assert_eq!(titles(screen.view()), ["A", "B", "C"]);
    }

    #[test]
    fn compact_pager_stays_inside_the_offset_body_and_outside_the_record() {
        let mut screen = Screen::new(Panel::History, populated());
        let body = IRect::from_xywh(17, 29, 120, 96);
        let ask = screen.ui.with_view(body, &screen.state.learning, screen.base, |root| {
            assert_eq!(root.bounds, body);
            let Content::Frame { children } = root.content else { panic!("expected a local frame") };
            for (i, node) in children.iter().enumerate() {
                let a = node.bounds;
                assert!(a.left >= 0 && a.top >= 0 && a.right <= 120 && a.bottom <= 96 && !a.is_empty());
                for b in children[..i].iter().map(|n| n.bounds) {
                    assert!(a.left >= b.right || a.right <= b.left || a.top >= b.bottom || a.bottom <= b.top);
                }
            }
            let mut v = View::default();
            children.iter().for_each(|node| v.observe(node));
            v.button("Next");
            v.button("Remove Zulu")
        });
        assert!(matches!(screen.ui.action(ask, body, &screen.state.learning, screen.base), Some(Effect::Redraw)));
        screen.ui.with_view(body, &screen.state.learning, screen.base + 2000, |root| {
            let mut v = View::default();
            v.observe(&root);
            assert_eq!(v.buttons.len(), 1);
            v.button("Keep"); // Cannot confirm the deletion in a clipped identity prompt.
        });
    }
}
