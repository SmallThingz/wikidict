use std::{cell::RefCell, convert::Infallible, fs, path::PathBuf, sync::mpsc};

use native_ui::{
    app::{App, AppChanges, AppEvent, AppHost, Frame, WindowMetrics},
    dsl::{ActionId, Content, Node},
};
use wikidict::{WORK_READY, WikiDict, update, view};

// Opening a real edition may write index sidecars. Keep them out of the fixture.
struct Edition(PathBuf);

impl Edition {
    fn pisany(case: &str) -> Self {
        let root = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join("../..")
            .canonicalize()
            .unwrap();
        let scratch = root.join(".tmp");
        fs::create_dir_all(&scratch).unwrap();
        assert_eq!(scratch.canonicalize().unwrap(), scratch);
        let path = scratch.join(format!("reader-journey-{case}-{}", std::process::id()));
        fs::create_dir(&path).expect("reserve a fresh test edition");
        let edition = Self(path);
        fs::create_dir(edition.0.join("languages")).unwrap();
        let source = root.join("desktop/tests/fixtures/bew-pisany");
        for file in [
            "languages.tsv",
            "languages/8370565179f520e7911be82a20f5e9817c307a83d330332c53b040f077991f94.wikblb",
        ] {
            fs::copy(source.join(file), edition.0.join(file)).unwrap();
        }
        edition
    }
}

impl Drop for Edition {
    fn drop(&mut self) {
        if let Err(e) = fs::remove_dir_all(&self.0) {
            eprintln!("could not remove test edition {}: {e}", self.0.display());
        }
    }
}

#[derive(Default, Debug)]
struct Probe {
    text: Vec<String>,
    buttons: Vec<(String, ActionId, bool)>,
}

impl Probe {
    fn record(&mut self, node: &Node<'_>) {
        match &node.content {
            Content::Frame { children } | Content::PassThroughFrame { children } => {
                children.iter().for_each(|child| self.record(child));
            }
            Content::RadioGroup { group } => group.children.iter().for_each(|child| self.record(child)),
            Content::Text { text } => self.text.push((*text).to_owned()),
            Content::Button { label, action, enabled, .. } => {
                self.buttons.push(((*label).to_owned(), *action, *enabled));
            }
            _ => {}
        }
    }

    fn button(&self, name: &str) -> ActionId {
        let mut hits = self.buttons.iter().filter(|(label, _, enabled)| label == name && *enabled);
        let action = hits.next().unwrap_or_else(|| panic!("missing enabled {name:?}: {self:?}")).1;
        assert!(hits.next().is_none(), "ambiguous button {name:?}");
        action
    }
}

impl AppHost for Probe {
    type Error = Infallible;

    fn present(&mut self, root: &Node<'_>) -> Result<(), Self::Error> {
        self.text.clear();
        self.buttons.clear();
        self.record(root);
        Ok(())
    }
}

type Model = RefCell<WikiDict>;
type ProbeApp =
    App<Model, fn(&mut Model, AppEvent) -> AppChanges, fn(&Model, Frame<'_, Probe>) -> Result<(), Infallible>>;

struct Window {
    app: ProbeApp,
    host: Probe,
    wakes: Option<mpsc::Receiver<mpsc::Sender<()>>>,
}

impl Window {
    fn open(path: PathBuf) -> Self {
        let (wake, wakes) = mpsc::channel();
        let model = WikiDict::open(path, move || {
            // Publication precedes this callback. Holding its sender stops the real
            // worker here, without delivering a UI event or racing its next request.
            let (gate, released) = mpsc::channel();
            if wake.send(gate).is_ok() { let _ = released.recv(); }
        });
        let mut app: ProbeApp = App::new(
            RefCell::new(model),
            |model, event| update(model.get_mut(), event),
            |model, frame| view(&model.borrow(), frame),
        );
        let mut host = Probe::default();
        app.open(WindowMetrics::new(420, 800), &mut host).unwrap();
        Self { app, host, wakes: Some(wakes) }
    }

    fn published(&self, phase: &str) -> mpsc::Sender<()> {
        self.wakes.as_ref().unwrap().recv().unwrap_or_else(|_| panic!("worker disconnected during {phase}"))
    }

    fn action(&mut self, id: ActionId) { self.app.action(id, &mut self.host).unwrap(); }

    fn reply(&mut self, phase: &str) {
        let gate = self.published(phase);
        self.action(WORK_READY);
        drop(gate);
    }

    fn edit(&mut self, prefix: &str) {
        let changes = self.app.state().borrow_mut().set_query(prefix.to_owned());
        assert!(!changes.is_empty(), "prefix edit was ignored");
        self.app.invalidate(changes);
        self.app.flush(&mut self.host).unwrap();
    }
}

impl Drop for Window {
    fn drop(&mut self) {
        // Also retire on assertion failure, before the backing Edition is dropped.
        self.app.close();
        drop(self.wakes.take()); // Release even an unread callback before joining.
        let retired = self.app.state().borrow_mut().take_retired_reader();
        let joined = retired.map(|thread| thread.join());
        if !std::thread::panicking() {
            joined.expect("reader was not retired").expect("reader panicked");
        }
    }
}

#[test]
fn search_open_and_return_to_pisany() {
    let edition = Edition::pisany("search");
    let mut w = Window::open(edition.0.clone());
    w.reply("catalogue");
    assert!(w.app.state().borrow().can_edit_query(), "sole heading was not selected: {:?}", w.host);
    assert_eq!(w.app.state().borrow().query(), "");
    w.reply("initial search");
    w.host.button("pisany");

    w.edit("pis");
    let preceding_wake = w.published("prefix search");
    w.action(WORK_READY);
    let old = w.host.button("pisany");
    let committed_text = w.host.text.clone();
    let labels = |p: &Probe| p.buttons.iter().map(|(s, _, on)| (s.clone(), *on)).collect::<Vec<_>>();
    let committed_buttons = labels(&w.host);
    w.edit("pisany-cancel-this-miss");
    assert_eq!(w.app.state().borrow().query(), "pisany-cancel-this-miss");
    // Back genuinely precedes publication: the worker is still in the previous callback.
    w.action(w.host.button("Back"));
    assert!(w.app.state().borrow().can_edit_query());
    assert_eq!(w.app.state().borrow().query(), "pis");
    assert_eq!(w.host.text, committed_text);
    assert_eq!(labels(&w.host), committed_buttons);
    drop(preceding_wake);

    w.edit("pisany-no-such-title");
    let miss = w.published("no-match search");
    // No WORK_READY: a genuine resize must pick up a reply even when its post is lost.
    w.app.resize(WindowMetrics::new(421, 800), &mut w.host).unwrap();
    drop(miss);
    assert!(w.host.text.iter().any(|s| s == "No matching entries."), "{:?}", w.host);
    assert!(!w.host.buttons.iter().any(|(label, ..)| label == "pisany"));

    w.edit("pis");
    w.reply("restored prefix search");
    let current = w.host.button("pisany");
    assert_ne!(old, current);
    w.action(old); // Same slot and spelling; only the current binding may start a lookup.
    assert_eq!(w.host.button("pisany"), current);
    w.action(current);
    let loading_back = w.host.button("Back");
    let entry = w.published("entry lookup");
    // Back belongs to the loading frame. Drain the entry, do not apply that Back
    // to the newly mounted article, and do not rely on a WORK_READY event.
    w.action(loading_back);
    drop(entry);
    assert!(!w.app.state().borrow().can_edit_query());
    // This is a source heading in the article, not a table layout assertion.
    assert!(w.host.text.iter().any(|s| s.contains("Basa Pol")), "article: {:?}", w.host);

    w.action(w.host.button("Back"));
    assert!(w.app.state().borrow().can_edit_query());
    assert_eq!(w.app.state().borrow().query(), "pis");
    w.host.button("pisany");
}

#[test]
fn close_does_not_commit_a_published_catalogue() {
    let edition = Edition::pisany("close");
    let mut w = Window::open(edition.0.clone());
    let gate = w.published("catalogue at close");
    assert!(!w.app.state().borrow().can_back());
    w.app.close(); // Consuming the sole heading here would change Catalog to Search.
    drop(gate);
    w.action(WORK_READY);
    assert!(!w.app.state().borrow().can_back(), "closed model advanced into search");
    assert!(!w.app.frame_pending());
}

#[test]
fn missing_edition_is_an_error_not_an_empty_search() {
    let missing = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../desktop/tests/fixtures/bew-pisany/no-such-edition");
    assert!(!missing.exists());
    let mut w = Window::open(missing);
    w.reply("missing catalogue");
    assert!(w.host.text.iter().any(|s| s.starts_with("Error:")), "{:?}", w.host);
    assert!(!w.host.text.iter().any(|s| s == "No matching entries."));
    assert!(!w.app.state().borrow().can_edit_query());
    w.host.button("Retry");
}

// Independent ordinary-edition ownership control. Each publication wait in this
// case has a deadline; the real worker is gated by the existing wake handshake.
#[test]
fn lookup_owns_the_search_route_before_and_after_publication() {
    let edition = Edition::pisany("edit-owner");
    let mut w = Window::open(edition.0.clone());
    let published = |w: &Window, phase: &str| w.wakes.as_ref().unwrap()
        .recv_timeout(std::time::Duration::from_secs(10))
        .unwrap_or_else(|e| panic!("{phase}: {e}"));
    let refuse = |w: &Window| {
        let mut s = w.app.state().borrow_mut();
        assert!(!s.can_edit_query());
        assert!(s.set_query("late edit".into()).is_empty());
        assert_eq!(s.query(), "pis");
    };

    let catalog = published(&w, "catalogue");
    w.action(WORK_READY); drop(catalog);
    let initial = published(&w, "initial page");
    w.action(WORK_READY);
    w.edit("pi"); w.edit("pis"); // queued Search can still be replaced
    drop(initial);
    let page = published(&w, "latest prefix");
    w.action(WORK_READY); assert_eq!(w.app.state().borrow().query(), "pis");
    let selected = w.host.button("pisany");
    w.action(selected);
    refuse(&w); // worker still held in the prefix wake: no lookup receipt yet
    w.action(w.host.button("Back")); // genuinely cancel before work
    assert!(w.app.state().borrow().can_edit_query());
    let current = w.host.button("pisany"); assert_ne!(current, selected);
    w.action(selected); assert_eq!(w.host.button("pisany"), current);
    w.action(current); refuse(&w);
    drop(page);

    let lookup = published(&w, "lookup");
    refuse(&w); // same model operation with its real matching receipt now waiting
    let back = w.host.button("Back");
    w.action(back); drop(lookup); // receipt first: this Back must not pop the new article
    assert!(w.host.text.iter().any(|s| s.contains("Basa Pol")));
    assert!(!w.app.state().borrow().can_edit_query());
    w.action(w.host.button("Back"));
    assert!(w.app.state().borrow().can_edit_query());
    assert_eq!(w.app.state().borrow().query(), "pis");
    w.host.button("pisany");
}

// Appendix to the original reader_journey; uses its actual App, worker and declared actions.
// Mirrors edition.rs::neutral_aliases_preserve_exact_prefix_pages_and_one_hop_provenance.
#[test]
#[ignore = "requires the qualified host Reader ABI and an isolated fixture copy"]
fn direct_neutral_choice_keeps_one_hop_and_returns_to_the_same_catalog() {
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../..").canonicalize().unwrap();
    let scratch = root.join(".tmp");
    fs::create_dir_all(&scratch).unwrap();
    assert_eq!(scratch.canonicalize().unwrap(), scratch);
    let path = scratch.join(format!("reader-journey-neutral-{}", std::process::id()));
    fs::create_dir(&path).expect("reserve private edition");
    let edition = Edition(path);
    fs::copy(root.join("desktop/tests/fixtures/alias-cases/aliases.wikblb"),
        edition.0.join("aliases.wikblb")).unwrap();
    fs::write(edition.0.join("languages.tsv"), b"heading\n").unwrap();
    let mut w = Window::open(edition.0.clone());
    let take = |w: &mut Window, phase: &str| {
        let gate = w.wakes.as_ref().unwrap().recv_timeout(std::time::Duration::from_secs(10))
            .unwrap_or_else(|e| panic!("{phase}: {e}"));
        w.action(WORK_READY);
        gate
    };

    drop(take(&mut w, "catalog"));
    assert!(!w.app.state().borrow().can_edit_query());
    let choice = w.host.button("Redirects");
    assert!(!w.host.buttons.iter().any(|(name, _, on)| *on && name.is_empty()));
    w.action(choice);
    drop(take(&mut w, "initial neutral page"));
    assert!(w.host.text.iter().any(|t| t == "Search dictionary · Redirects"));

    w.edit("loop");
    drop(take(&mut w, "literal miss"));
    assert!(w.host.text.iter().any(|t| t == "No matching entries."));
    w.edit("Loop");
    drop(take(&mut w, "literal hits"));
    let hits: Vec<_> = w.host.buttons.iter().filter(|(s, _, on)| *on && (s == "Loop A" || s == "Loop B"))
        .map(|(s, ..)| s.as_str()).collect();
    assert_eq!(hits, ["Loop A", "Loop B"]);
    w.action(w.host.button("Loop A"));
    let entry = take(&mut w, "one-hop lookup");
    assert!(!w.app.state().borrow().can_edit_query());
    assert_eq!(w.host.text.first().map(String::as_str), Some("Loop B"));

    // The worker is still in the lookup notification. Neither Back requires a new read.
    w.action(w.host.button("Back"));
    assert_eq!(w.app.state().borrow().query(), "Loop");
    w.host.button("Loop A");
    w.action(w.host.button("Back"));
    let fresh = w.host.button("Redirects");
    assert_ne!(fresh, choice);
    w.action(choice);
    assert_eq!(w.host.button("Redirects"), fresh);
    w.action(fresh);
    drop(entry);
    drop(take(&mut w, "reopened neutral page"));
    assert_eq!(w.app.state().borrow().query(), "");
    assert!(w.host.text.iter().any(|t| t == "Search dictionary · Redirects"));
    w.host.button("Loop A");
}
