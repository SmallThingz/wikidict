//! One producer and one consumer on the shell's GUI thread.
use super::{EDIT_QUERY, Event, TextFieldChange};
use std::cell::Cell;

#[derive(Default)]
pub(super) struct EditRoute {
    epoch: Cell<u64>,
    waiting: Cell<bool>,
    // One value-free FIFO nudge per retained widget, not per edit or scene.
    queued: Cell<bool>,
}

impl EditRoute {
    pub(super) fn live(&self) -> u64 { self.epoch.get() }
    pub(super) fn waiting(&self) -> bool { self.waiting.get() }
    pub(super) fn retire(&self) {
        self.epoch.set(0);
        self.waiting.set(false);
        // If a nudge is already in the FIFO it still occupies its slot.
    }
    pub(super) fn ready_to_bind(&self, composing: impl FnOnce() -> bool) -> bool {
        self.retire();
        let busy = composing();
        self.waiting.set(busy);
        !busy
    }
    // Only after successful creation or explicit noncomposing QtTextField::bind.
    pub(super) fn publish(&self, epoch: u64) {
        debug_assert!(epoch != 0 && !self.waiting());
        self.epoch.set(epoch);
    }
    pub(super) fn change(&self, change: TextFieldChange<'_>, post: &dyn Fn(Event)) {
        if change.action != EDIT_QUERY { return; }
        let epoch = self.live();
        if epoch != 0 {
            post(Event::Edit(epoch, change.value.to_owned()));
        } else if self.waiting() && !self.queued.replace(true) {
            // No text or owner travels with this event. A silent composition
            // end may not call us at all. Never manufacture a worker receipt.
            post(Event::EditorRecheck);
        }
    }
    pub(super) fn took_recheck(&self) { self.queued.set(false); }
}

// Append only to widgets/editor_route.rs for source conformance. The sample
// and successful bind epochs below are supplied; there is no QLineEdit here.
#[cfg(test)]
mod tests {
    use super::*;
    use std::{cell::RefCell, collections::VecDeque};

    #[test]
    fn busy_disarms_before_sampling_and_coalesces_without_carrying_text() {
        let route = EditRoute::default();
        let queue = RefCell::new(VecDeque::new());
        let post = |event| queue.borrow_mut().push_back(event);
        let change = |value: &str| route.change(TextFieldChange { action: EDIT_QUERY, value }, &post);

        route.publish(7);
        change("old accepted edit queued before rebind");
        assert!(!route.ready_to_bind(|| { assert_eq!(route.live(), 0); true }));
        change("old owner commit");
        assert!(!route.ready_to_bind(|| true));
        change("another obsolete value");
        assert_eq!(queue.borrow().len(), 2);
        assert!(matches!(queue.borrow_mut().pop_front(), Some(Event::Edit(7, _))));
        assert_eq!(route.live(), 0);
        assert!(matches!(queue.borrow_mut().pop_front(), Some(Event::EditorRecheck)));
        route.took_recheck();
        assert!(route.waiting()); // notice is no settlement proof
        assert!(!route.ready_to_bind(|| true));
        assert!(queue.borrow().is_empty()); // no autonomous retry
        assert!(route.ready_to_bind(|| false)); // later actual FIFO opportunity in host
        assert_eq!(route.live(), 0); // even equal text cannot rearm before successful bind
        route.publish(8);
        change("new edit");
        assert!(matches!(queue.borrow_mut().pop_front(), Some(Event::Edit(8, s)) if s == "new edit"));
        assert!(queue.borrow().is_empty());
    }

    #[test]
    fn withdrawal_cannot_turn_a_prior_nudge_into_an_edit() {
        let route = EditRoute::default();
        let queue = RefCell::new(Vec::new());
        let change = |value: &str| route.change(TextFieldChange { action: EDIT_QUERY, value },
            &|event| queue.borrow_mut().push(event));
        route.publish(9);
        assert!(!route.ready_to_bind(|| true));
        change("queued before hide");
        route.retire();
        change("focus-out while hidden");
        assert_eq!(queue.borrow().len(), 1);
        assert!(matches!(queue.borrow_mut().pop(), Some(Event::EditorRecheck)));
        route.took_recheck();
        assert!(!route.waiting() && route.live() == 0);
        assert!(queue.borrow().is_empty());

        // Independent later eligible owner has a new binding, not a replay.
        assert!(route.ready_to_bind(|| false));
        route.publish(10);
        change("same spelling");
        assert!(matches!(queue.borrow_mut().pop(), Some(Event::Edit(10, s)) if s == "same spelling"));
    }
}
