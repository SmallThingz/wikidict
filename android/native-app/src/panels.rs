//! Android panels borrow the worker's last *committed* learning snapshot.
//! They temporarily replace the body, not the reader's active route or lookup history.
use super::*;
use native_ui::dsl::CheckboxChange;
use saved_ui::{Effect, Panel, SavedUi};

impl WikiDict {
    pub(super) fn can_show_dictionary(&self) -> bool {
        self.panel_open() || self.route == Route::Entry
    }

    fn show_dictionary(&mut self) -> AppChanges {
        if self.pending { return AppChanges::NONE }
        if self.panel_open() { return self.leave_panel() }
        if self.route != Route::Entry { return AppChanges::NONE }
        self.error = None;
        self.request = None;
        self.visit = None;
        self.history.clear();
        self.route = Route::Search;
        self.invalidate_items();
        AppChanges::ALL
    }

    fn enter_panel(&mut self, panel: Panel) -> AppChanges {
        if self.pending || !self.has_library_panels()
            || self.saved.as_ref().is_some_and(|active| active.panel == panel)
        { return AppChanges::NONE }
        if self.saved.is_none() {
            self.parked = Some((self.error.take(), self.request.take()));
        }
        self.saved = Some(SavedUi::new(panel));
        self.error = None;
        self.request = None;
        if self.learning.is_none() {
            self.begin(Request::ReadLearning)
        } else {
            self.invalidate_items();
            AppChanges::ALL
        }
    }

    pub(super) fn leave_panel(&mut self) -> AppChanges {
        if self.saved.is_none() || !self.can_back() { return AppChanges::NONE }
        if self.pending && let Some(worker) = &self.worker { worker.cancel(); }
        self.saved = None;
        self.learning = None;
        self.pending = false;
        (self.error, self.request) = self.parked.take().unwrap_or_default();
        self.invalidate_items();
        AppChanges::ALL
    }

    fn panel_effect(&mut self, effect: Effect) -> AppChanges {
        match effect {
            Effect::Redraw => {
                self.invalidate_items();
                AppChanges::ALL
            }
            Effect::Edit(edit) => self.begin(Request::EditLearning(edit)),
            Effect::Open(row) => self.begin(Request::OpenSaved(row)),
        }
    }

    pub(super) fn panel_action(&mut self, id: ActionId) -> Option<AppChanges> {
        match id {
            OPEN_SETTINGS => return Some(self.enter_panel(Panel::Settings)),
            OPEN_SAVED => return Some(self.enter_panel(Panel::Saved)),
            OPEN_HISTORY => return Some(self.enter_panel(Panel::History)),
            DICTIONARY => return Some(self.show_dictionary()),
            _ => {}
        }
        let panel = self.saved.as_mut()?;
        if self.pending || self.error.is_some() { return Some(AppChanges::NONE); }
        let bounds = scene::body_bounds(self.metrics);
        let effect = self.learning.as_ref().and_then(|s| panel.action(id, bounds, s, self.item_base));
        Some(effect.map_or(AppChanges::NONE, |effect| self.panel_effect(effect)))
    }

    pub(super) fn panel_checkbox(&mut self, change: CheckboxChange) -> AppChanges {
        if !self.pending && self.error.is_none()
            && let (Some(panel), Some(learning)) = (&mut self.saved, &self.learning)
            && let Some(effect) = panel.checkbox(change, scene::body_bounds(self.metrics), learning, self.item_base)
        {
            return self.panel_effect(effect);
        }
        // Native checkbox input changes the widget before delivery. Rebind
        // from the owner even for an ignored stale or disabled activation.
        AppChanges::ALL
    }
}
