use native_ui::dsl::ActionId;

/// Tag the actual retained receiver and its activation at ingress. A bare ActionId
/// does not identify an expansion, resize, or re-open of the same section.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Generation { pub(super) owner: ActionId, serial: u64 }

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Proposal { pub(super) generation: Generation, expanded: bool, toggle: bool }

impl Proposal {
    pub fn expanded(self) -> bool { self.expanded }
}

/// Keep one per retained source. Release all state borrows before calling a
/// backend that can reenter. Staging suspends old ingress, even on same-sized reflow.
pub struct DisclosureState {
    owner: ActionId,
    serial: u64,
    expanded: bool,
    live: bool,
    pending: Option<Proposal>,
    disposed: bool,
}

impl DisclosureState {
    pub(super) fn new(owner: ActionId, expanded: bool) -> Self {
        Self { owner, serial: 0, expanded, live: false, pending: None, disposed: false }
    }
    pub fn expanded(&self) -> bool { self.expanded }
    pub fn current(&self) -> Option<Generation> {
        self.live.then_some(Generation { owner: self.owner, serial: self.serial })
    }
    pub fn pending(&self, p: Proposal) -> bool { self.pending == Some(p) }

    fn stage(&mut self, toggle: bool) -> Option<Proposal> {
        self.live = false;
        self.pending = None;
        if self.disposed { return None; }
        self.serial = self.serial.checked_add(1)?;
        let generation = Generation { owner: self.owner, serial: self.serial };
        let p = Proposal { generation, expanded: self.expanded ^ toggle, toggle };
        self.pending = Some(p);
        Some(p)
    }
    pub fn layout(&mut self) -> Option<Proposal> { self.stage(false) }
    pub fn toggle(&mut self, receiver: Generation, action: ActionId) -> Option<Proposal> {
        if self.current() != Some(receiver) || action != self.owner { return None; }
        self.stage(true)
    }
    /// Host precondition: identical source/tree accepted by the actual current
    /// receiver. No receipt here can verify DOM identity, focus or native layout.
    pub fn installed(&mut self, p: Proposal) -> Option<Generation> {
        if !self.pending(p) { return None; }
        self.expanded = p.expanded;
        self.republish()
    }
    /// Only after the retained toggle update returned Ok(false) AND the host
    /// verified the unchanged receiver, old geometry and old reveal state. A
    /// stale proposal, failed resize or DOM exception cannot republish old links.
    pub fn toggle_refused_unchanged(&mut self, p: Proposal) -> Option<Generation> {
        if !p.toggle || p.expanded || !self.expanded || !self.pending(p) { return None; }
        self.republish()
    }
    fn republish(&mut self) -> Option<Generation> {
        self.pending = None;
        self.live = true;
        self.current()
    }
    pub fn failed(&mut self, p: Proposal) {
        if self.pending(p) { self.pending = None; }
    }
    pub fn dispose(&mut self) {
        self.pending = None;
        self.live = false;
        self.disposed = true;
    }
}
