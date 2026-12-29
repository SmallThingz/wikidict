use std::{
    io,
    path::Path,
    sync::{Arc, Condvar, Mutex},
    thread,
};

use crate::{EditionCatalog, Source};
use wikidict_native_reader::{Kind, Reader, SearchPage};
use wikidict_native_ui::Article;
#[cfg(all(target_os = "android", feature = "android-activity-wake"))]
use {
    crate::saved_ui::{self, Edit},
    std::path::PathBuf,
    wikidict_native_library::{Inventory, PreparedEdition},
    wikidict_native_state::{EntryLocator, Learning, SavedWord, StateStore},
};

pub(crate) enum Job {
    #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
    ReadLearning,
    #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
    EditLearning(Edit),
    #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
    OpenSaved(SavedWord),
    #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
    Installed,
    #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
    Prepare(String),
    Catalog,
    Search { language: String, query: String, offset: usize, limit: usize },
    Lookup { language: String, title: String },
    Random { language: String },
}

pub(crate) enum Answer {
    #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
    Learning(Learning),
    #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
    Installed(Inventory),
    #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
    Prepared { root: PathBuf, language: String },
    Catalog(EditionCatalog),
    Page(SearchPage),
    // Original lookup key for a return visit, resolved title for display.
    Entry(Option<(String, String, Article)>),
}

pub(crate) type Reply = Result<Answer, String>;

enum Command {
    Request(u64, Job),
    Discard,
}

impl Command {
    fn is_edit(&self) -> bool {
        #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
        { matches!(self, Self::Request(_, Job::EditLearning(_))) }
        #[cfg(not(all(target_os = "android", feature = "android-activity-wake")))]
        { false }
    }
}

#[derive(Default)]
struct Slots {
    queued: Option<Command>,
    reply: Option<(u64, Reply)>,
    reply_taken: bool,
    // From edit admission until its matching success/error receipt is consumed.
    edit_pending: bool,
    closed: bool,
}

#[derive(Default)]
struct Mailbox {
    slots: Mutex<Slots>,
    ready: Condvar,
}

impl Mailbox {
    // Only the worker takes jobs. A queued successor therefore invalidates the
    // current computation even if the caller reused its numeric correlation ID.
    fn next(&self) -> Option<(Command, bool)> {
        let slots = self.slots.lock().unwrap();
        let mut slots = self.ready.wait_while(slots, |s| !s.closed && s.queued.is_none()).unwrap();
        let closed = slots.closed;
        let taken = std::mem::take(&mut slots.reply_taken);
        let queued = slots.queued.take();
        let stale = slots.reply.take();
        drop(slots);
        drop(stale); // Potentially large article, destroyed off-lock on this thread.
        // Close revokes delivery, not an admitted write. Taking the slot above
        // drains that edit exactly once; the following next() sees closed + empty.
        queued.filter(|command| !closed || command.is_edit()).map(|command| (command, taken))
    }

    fn publish(&self, id: u64, reply: Reply) -> bool {
        let mut slots = self.slots.lock().unwrap();
        if slots.closed || slots.queued.is_some() {
            return false;
        }
        debug_assert!(slots.reply.is_none());
        slots.reply = Some((id, reply));
        true
    }

    fn publish_then_wake(&self, id: u64, reply: Reply, wake: impl FnOnce() -> bool) {
        if self.publish(id, reply) {
            // Unconfirmed delivery is not a failed job. Leave the receipt for
            // the next eligible UI event; never retry a wake or replay an edit.
            let _ = wake();
        }
    }
}

pub(crate) struct Worker {
    mailbox: Arc<Mailbox>,
    thread: Option<thread::JoinHandle<()>>,
}

impl Worker {
    pub(crate) fn start(source: Source, wake: impl Fn() -> bool + Send + 'static) -> io::Result<Self> {
        #[cfg(target_os = "android")]
        if matches!(&source, Source::Edition(_)) {
            return Err(io::Error::new(io::ErrorKind::Unsupported,
                "Android requires a verified installed dictionary, not a desktop edition root"));
        }
        let shared = Arc::<Mailbox>::default();
        let mailbox = Arc::clone(&shared);
        let thread = thread::Builder::new().name("wikidict-reader".into()).spawn(move || {
            #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
            let mut state_store = None;
            let mut session = None;
            #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
            let mut offered: Option<Session> = None;
            while let Some((command, _previous_taken)) = mailbox.next() {
                // A Prepare that finished just before the user issued a new
                // request must not silently redirect that request to another
                // dictionary with the same heading. Commit only after take().
                #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
                if let Some(next) = offered.take() {
                    if _previous_taken { session = Some(next); }
                }
                // A discard has now retired the unread reply and any unaccepted
                // edition. Go back to sleep without doing I/O or notifying the UI.
                let Command::Request(id, job) = command else { continue };
                #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
                let mut replacement = None;
                let reply = (|| match &source {
                    Source::Edition(path) => {
                        let active = open_or_retry(&mut session, || Session::open(path))?;
                        match job { Job::Catalog => active.catalog(path), other => active.run(other) }
                    }
                    #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
                    Source::Android { files_dir, cache_dir } => {
                        match job {
                            Job::ReadLearning => {
                                let store = open_or_retry(&mut state_store, || StateStore::open_android(files_dir)
                                    .map_err(|e| format!("Open Android learning state: {e}")))?;
                                Ok(Answer::Learning(store.state().learning.clone()))
                            }
                            Job::EditLearning(edit) => {
                                let store = state_store.as_mut().ok_or("Read learning state before editing")?;
                                if let Err(e) = store.update(|s| edit.apply(s)) {
                                    // A failed directory sync can follow a successful rename.
                                    // Only an explicit ReadLearning reopens; never replay a toggle.
                                    drop(state_store.take());
                                    return Err(format!("Learning update failed: {e}. Reload before editing again."));
                                }
                                Ok(Answer::Learning(store.state().learning.clone()))
                            }
                            Job::OpenSaved(word) => {
                                let locator = saved_ui::require_exact(&word).map_err(|e| e.to_string())?;
                                let inventory = wikidict_native_library::discover(files_dir)
                                    .map_err(|e| format!("Read installed dictionaries for saved entry: {e}"))?;
                                require_saved_owners(&inventory, locator)?;
                                Err("Stored owner is registered, but the record identity is not verified. Choose the exact entry from the dictionary.".into())
                            }
                            Job::Installed => {
                                // Back to inventory releases this worker's private stage.
                                drop(session.take());
                                wikidict_native_library::discover(files_dir)
                                    .map(Answer::Installed).map_err(|e| format!("Read installed dictionaries: {e}"))
                            }
                            Job::Prepare(id) => {
                                let guard = wikidict_native_library::prepare_installed(files_dir, cache_dir, &id)
                                    .map_err(|e| format!("Prepare installed dictionary {id:?}: {e}"))?;
                                let root = guard.root().to_owned();
                                let language = guard.selection_heading().to_owned();
                                replacement = Some(Session::prepared(guard, &language)?);
                                Ok(Answer::Prepared { root, language })
                            }
                            Job::Catalog => Err("Android uses the installed dictionary inventory.".into()),
                            job => session.as_mut().ok_or("No prepared dictionary selected")?.run(job),
                        }
                    }
                })();
                // The signal carries no data. An already-admitted wake may race
                // teardown or replacement; take() never delivers a revoked reply.
                mailbox.publish_then_wake(id, reply, || {
                    #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
                    { offered = replacement; }
                    wake()
                });
            }
        })?;
        Ok(Self { mailbox: shared, thread: Some(thread) })
    }

    pub(crate) fn retire(mut self) -> Option<thread::JoinHandle<()>> {
        self.thread.take()
    }

    // On refusal the caller must keep its pending request and receipt ID.
    pub(crate) fn request(&self, id: u64, job: Job) -> bool {
        self.enqueue(Command::Request(id, job))
    }

    pub(crate) fn cancel(&self) {
        self.enqueue(Command::Discard);
    }

    fn enqueue(&self, command: Command) -> bool {
        let mut slots = self.mailbox.slots.lock().unwrap();
        if slots.closed || slots.edit_pending { return false; }
        slots.edit_pending = command.is_edit();
        let old = slots.queued.replace(command);
        drop(slots);
        self.mailbox.ready.notify_one();
        drop(old);
        true
    }

    // The reducer calls this only for its pending request. A mismatch neither
    // authorizes an edition switch nor destroys the stale article on the UI.
    pub(crate) fn take(&self, expected: u64) -> Option<(u64, Reply)> {
        let mut slots = self.mailbox.slots.lock().unwrap();
        if slots.closed || slots.queued.is_some() || slots.reply.as_ref()?.0 != expected {
            return None;
        }
        slots.reply_taken = true;
        slots.edit_pending = false;
        slots.reply.take()
    }
}

impl Drop for Worker {
    fn drop(&mut self) {
        self.mailbox.slots.lock().unwrap().closed = true;
        self.mailbox.ready.notify_one(); // No join: the worker retires its own reader and reply.
    }
}

#[cfg(all(target_os = "android", feature = "android-activity-wake"))]
fn require_saved_owners(inventory: &Inventory, locator: EntryLocator<'_>) -> Result<(), String> {
    let mut owner_found = false;
    let mut missing_context = locator.context_dictionary;
    for row in &inventory.dictionaries {
        if row.edition != locator.edition { continue; }
        owner_found |= row.id == locator.dictionary;
        if missing_context == Some(row.id.as_str()) { missing_context = None; }
        if owner_found && missing_context.is_none() { return Ok(()); }
    }
    match (owner_found, missing_context) {
        (true, Some(id)) => Err(format!("Stored context dictionary {id:?} is not registered in edition {:?}.", locator.edition)),
        _ => Err(format!("Stored dictionary owner {:?} is not registered in edition {:?}.", locator.dictionary, locator.edition)),
    }
}

struct Session {
    // Fields drop in declaration order: close all reader resources before
    // PreparedEdition can remove its private derived root.
    reader: Reader,
    kind: Kind,
    selected: Option<String>,
    #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
    guard: Option<PreparedEdition>,
}

fn open_or_retry<T>(slot: &mut Option<T>, open: impl FnOnce() -> Result<T, String>) -> Result<&mut T, String> {
    Ok(match slot { Some(value) => value, None => slot.insert(open()?) })
}

impl Session {
    fn open(path: &Path) -> Result<Self, String> {
        let reader = Reader::open(path).map_err(|e| format!("Open edition {}: {e}", path.display()))?;
        Ok(Self { reader, kind: Kind::Language, selected: None,
            #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
            guard: None,
        })
    }

    #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
    fn prepared(guard: PreparedEdition, heading: &str) -> Result<Self, String> {
        let kind = [Kind::Language, Kind::Thesaurus, Kind::Citations, Kind::Reconstruction,
            Kind::Rhymes, Kind::SignGloss, Kind::Supplemental].into_iter()
            .find(|k| k.as_str() == guard.selection_kind())
            .ok_or_else(|| format!("Unsupported installed dictionary kind {:?}", guard.selection_kind()))?;
        let mut session = Self::open(guard.root())?;
        session.kind = kind;
        session.select(heading.to_owned())?;
        session.guard = Some(guard);
        Ok(session)
    }

    fn catalog(&mut self, root: &Path) -> Reply {
        let names = self.reader.languages().map_err(|e| format!("Read edition catalogue: {e}"))?;
        if names.is_empty() {
            // A missing neutral collection and a malformed one can both yield InvalidArgument.
            // Inspect only the two exact member paths for absence; the Reader decides validity.
            for name in ["aliases.wikblb", "aliases.wikblb.xz"] {
                let path = root.join(name);
                let meta = match std::fs::symlink_metadata(&path) {
                    Err(e) if e.kind() == io::ErrorKind::NotFound => continue,
                    other => other.map_err(|e| format!("Inspect {name}: {e}"))?,
                };
                let ty = if meta.is_symlink() {
                    std::fs::metadata(&path).map_err(|e| format!("Resolve {name}: {e}"))?.file_type()
                } else { meta.file_type() };
                if !ty.is_file() { return Err(format!("{name} is not a regular edition member")); }
                self.reader.select("", Kind::Language).map_err(|e| format!("Select redirects: {e}"))?;
                self.selected = Some(String::new());
                return Ok(Answer::Catalog(EditionCatalog::Redirects));
            }
        }
        Ok(Answer::Catalog(EditionCatalog::Headings(names)))
    }

    fn select(&mut self, language: String) -> Result<(), String> {
        if self.selected.as_deref() != Some(language.as_str()) {
            #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
            if self.guard.is_some() {
                return Err(format!("Heading {language:?} does not match the prepared dictionary"));
            }
            self.reader.select(&language, self.kind)
                .map_err(|e| format!("Select {} {language:?}: {e}", self.kind.as_str()))?;
            self.selected = Some(language);
        }
        Ok(())
    }

    fn run(&mut self, job: Job) -> Reply {
        match job {
            #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
            Job::Installed | Job::Prepare(_) | Job::ReadLearning | Job::EditLearning(_) | Job::OpenSaved(_) =>
                Err("This operation requires Android storage.".into()),
            Job::Catalog => Err("A direct edition root is required for its catalogue.".into()),
            Job::Search { language, query, offset, limit } => {
                self.select(language)?;
                self.reader.search(&query, limit, offset).map(Answer::Page)
                    .map_err(|e| format!("Read search page at offset {offset}: {e}"))
            }
            Job::Lookup { language, title } => {
                self.select(language)?;
                let hit = self.reader.lookup(&title)
                    .map_err(|e| format!("Read entry {title:?}: {e}"))?;
                article(hit)
            }
            Job::Random { language } => {
                self.select(language)?;
                let hit = self.reader.random().map_err(|e| format!("Read random entry: {e}"))?;
                article(hit)
            }
        }
    }
}

// This worker is shared with desktop. Choose the projection by target, not by Cargo features.
fn project_article(p: &wikidict_native_reader::Presentation) -> Result<Article, wikidict_native_ui::RenderError> {
    #[cfg(target_os = "android")]
    { Article::from_android_entry(p.entry()) }
    #[cfg(not(target_os = "android"))]
    { Article::from_entry(p.entry()) }
}

fn article(hit: Option<wikidict_native_reader::Presentation>) -> Reply {
    // A genuine miss is Entry(None), not a decoding error or a synthetic entry.
    let Some(p) = hit else { return Ok(Answer::Entry(None)) };
    let article = project_article(&p)
        .map_err(|e| format!("Decode article {:?}: {e}", p.title()))?;
    Ok(Answer::Entry(Some((p.query().to_owned(), p.title().to_owned(), article))))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unconfirmed_first_wake_leaves_one_receipt_for_the_next_ui_event() {
        let worker = Worker { mailbox: Arc::default(), thread: None };
        let mailbox = &worker.mailbox;
        let calls = std::cell::Cell::new(0);
        let wake = || {
            let attempt = calls.get() + 1;
            calls.set(attempt);
            // The receipt must already be published, with no lock held by the notifier.
            assert_eq!(mailbox.slots.try_lock().unwrap().reply.as_ref().unwrap().0, attempt);
            attempt != 1
        };
        for id in [1, 2] {
            assert!(worker.request(id, Job::Catalog));
            assert!(matches!(mailbox.next(), Some((Command::Request(n, Job::Catalog), _)) if n == id));
            mailbox.publish_then_wake(id, Ok(Answer::Catalog(EditionCatalog::Headings(vec![]))), &wake);
            assert_eq!(calls.get(), id); // Exactly one attempt, including on false.
            assert!(worker.take(id + 1).is_none());
            assert!(matches!(worker.take(id), Some((n, Ok(Answer::Catalog(_)))) if n == id));
            assert!(worker.take(id).is_none());
        }
    }

    #[test]
    fn close_before_recovery_drain_retires_unread_receipt_without_another_wake() {
        let worker = Worker { mailbox: Arc::default(), thread: None };
        let mailbox = Arc::clone(&worker.mailbox);
        assert!(worker.request(7, Job::Catalog));
        assert!(mailbox.next().is_some());
        mailbox.publish_then_wake(7, Err("unread".into()), || false);
        assert!(mailbox.slots.lock().unwrap().reply.is_some());
        drop(worker);
        assert!(mailbox.next().is_none());
        assert!(mailbox.slots.lock().unwrap().reply.is_none());
        mailbox.publish_then_wake(8, Err("late".into()), || panic!("wake after close"));
    }

    #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
    #[test]
    fn unconfirmed_post_commit_wake_keeps_committed_learning_until_taken_once() {
        use std::{cell::Cell, fs, sync::mpsc};
        struct Scratch(PathBuf);
        impl Drop for Scratch {
            fn drop(&mut self) {
                if let Err(e) = fs::remove_dir_all(&self.0) {
                    eprintln!("Could not remove test directory {}: {e}", self.0.display());
                }
            }
        }
        let base = PathBuf::from(std::env::var_os("TMPDIR").expect("set TMPDIR to the admitted private test directory"));
        assert!(base.is_absolute(), "TMPDIR must be an absolute harness path");
        let path = base.join(format!("wikidict-wake-edit-{}", std::process::id()));
        fs::create_dir(&path).unwrap();
        let scratch = Scratch(path);
        let files_dir = scratch.0.join("files");
        let cache_dir = scratch.0.join("cache");
        fs::create_dir(&files_dir).unwrap();
        fs::create_dir(&cache_dir).unwrap();
        let (tx, rx) = mpsc::channel();
        let calls = Cell::new(0);
        let worker = Worker::start(Source::Android { files_dir: files_dir.clone(), cache_dir }, move || {
            let n = calls.get() + 1;
            calls.set(n);
            tx.send(n).unwrap();
            n != 2 // The edit committed, but its wake was not confirmed.
        }).unwrap();
        assert!(worker.request(1, Job::ReadLearning));
        assert_eq!(rx.recv().unwrap(), 1);
        let Some((1, Ok(Answer::Learning(before)))) = worker.take(1) else { panic!("missing state") };
        let previous = (before.settings.history_enabled, before.settings.history_limit);
        let edit = Edit::Trail { previous, enabled: !previous.0, limit: previous.1 };
        assert!(worker.request(2, Job::EditLearning(edit)));
        assert_eq!(rx.recv().unwrap(), 2);
        assert!(!worker.request(3, Job::ReadLearning)); // A failed signal cannot release the edit barrier.
        let Some((2, Ok(Answer::Learning(after)))) = worker.take(2) else { panic!("missing commit") };
        assert_eq!(after.settings.history_enabled, !previous.0);
        assert!(worker.take(2).is_none());
        worker.retire().unwrap().join().unwrap();
        assert!(matches!(rx.try_recv(), Err(mpsc::TryRecvError::Disconnected)));
        let reopened = StateStore::open_android(&files_dir).unwrap();
        assert_eq!(&reopened.state().learning, &after);
    }

    #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
    #[test]
    fn close_before_edit_dequeue_drains_one_admitted_edit_without_notifying() {
        let worker = Worker { mailbox: Arc::default(), thread: None };
        let mailbox = Arc::clone(&worker.mailbox);
        let mut state = wikidict_native_state::State::default();
        let previous = (state.learning.settings.history_enabled, state.learning.settings.history_limit);
        let edit = Edit::Trail { previous, enabled: !previous.0, limit: previous.1 };
        assert!(worker.request(4, Job::EditLearning(edit)));
        drop(worker);
        let Some((Command::Request(4, Job::EditLearning(edit)), _)) = mailbox.next() else {
            panic!("close lost admitted edit")
        };
        edit.apply(&mut state).unwrap();
        assert_eq!(state.learning.settings.history_enabled, !previous.0);
        mailbox.publish_then_wake(4, Ok(Answer::Learning(state.learning)), || panic!("wake after close"));
        assert!(mailbox.next().is_none()); // The terminal drain cannot replay the edit.
    }

    #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
    #[test]
    fn saved_owners_require_exact_registration_in_the_stored_edition() {
        let row = |id: &str, edition: &str| wikidict_native_library::Dictionary {
            id: id.into(), edition: edition.into(), kind: "language".into(),
            language: "English".into(), code: "en".into(), count: 1, bytes: 128,
        };
        let mut inventory = Inventory {
            dictionaries: vec![row("owner", "A"), row("context", "B")], empty_editions: vec![],
        };
        let locator = EntryLocator {
            dictionary: "owner", edition: "A", context_dictionary: Some("context"), record_key: "key",
        };
        assert!(require_saved_owners(&inventory, locator).unwrap_err().contains("context dictionary"));
        assert!(require_saved_owners(&inventory, EntryLocator { edition: "", ..locator })
            .unwrap_err().contains("dictionary owner"));
        assert!(require_saved_owners(&inventory, EntryLocator { context_dictionary: None, ..locator }).is_ok());
        assert!(require_saved_owners(&inventory, EntryLocator { context_dictionary: Some(""), ..locator })
            .unwrap_err().contains("context dictionary"));
        inventory.dictionaries.push(row("context", "A"));
        assert!(require_saved_owners(&inventory, locator).is_ok());
    }

    #[test]
    fn latest_submission_wins_even_if_ids_repeat() {
        let worker = Worker { mailbox: Arc::default(), thread: None };
        let mailbox = &worker.mailbox;
        worker.request(9, Job::Catalog);
        assert!(matches!(mailbox.next(), Some((Command::Request(9, Job::Catalog), false))));
        worker.request(10, Job::Catalog);
        worker.request(9, Job::Random { language: "new".into() });
        assert!(!mailbox.publish(9, Ok(Answer::Entry(None))));
        assert!(matches!(mailbox.next(), Some((Command::Request(9, Job::Random { language }), false)) if language == "new"));
        assert!(mailbox.publish(9, Err("unread reply".into())));
        assert!(worker.take(8).is_none()); // A stale wake cannot acknowledge a Prepare.
        worker.request(11, Job::Catalog);
        assert!(worker.take(9).is_none());
        assert!(matches!(mailbox.next(), Some((Command::Request(11, Job::Catalog), false))));
        assert!(mailbox.publish(11, Err("current reply".into())));
        assert!(worker.take(9).is_none());
        assert!(matches!(worker.take(11), Some((11, Err(e))) if e == "current reply"));
        assert!(worker.take(11).is_none());
        worker.request(12, Job::Catalog);
        assert!(matches!(mailbox.next(), Some((Command::Request(12, Job::Catalog), true))));
    }

    #[test]
    fn cancel_discards_inflight_or_already_published_without_a_successor() {
        let worker = Worker { mailbox: Arc::default(), thread: None };
        let mailbox = &worker.mailbox;
        worker.request(1, Job::Catalog);
        assert!(mailbox.next().is_some());
        worker.request(2, Job::Catalog);
        worker.cancel();
        assert!(!mailbox.publish(1, Err("late".into())));
        assert!(matches!(mailbox.next(), Some((Command::Discard, false))));

        worker.request(3, Job::Catalog);
        assert!(mailbox.next().is_some());
        assert!(mailbox.publish(3, Ok(Answer::Entry(None))));
        worker.cancel();
        assert!(worker.take(3).is_none());
        assert!(matches!(mailbox.next(), Some((Command::Discard, false))));
        let slots = mailbox.slots.lock().unwrap();
        assert!(slots.reply.is_none() && slots.queued.is_none());
    }

    #[test]
    fn close_revokes_inflight_and_queued_work() {
        let worker = Worker { mailbox: Arc::default(), thread: None };
        let mailbox = Arc::clone(&worker.mailbox);
        worker.request(1, Job::Catalog);
        assert!(mailbox.next().is_some());
        worker.request(2, Job::Catalog);
        drop(worker);
        assert!(!mailbox.publish(1, Err("late".into())));
        assert!(mailbox.next().is_none());
    }

    #[test]
    fn pending_edit_error_survives_cancel_and_read_until_matching_take() {
        let worker = Worker { mailbox: Arc::default(), thread: None };
        let mailbox = &worker.mailbox;
        // Start at the point where the worker has taken an admitted edit.
        mailbox.slots.lock().unwrap().edit_pending = true;
        worker.cancel();
        assert!(!worker.request(2, Job::Catalog));
        assert!(mailbox.publish(1, Err("commit uncertain".into())));
        assert!(worker.take(2).is_none());
        assert!(!worker.request(3, Job::Catalog));
        assert!(matches!(worker.take(1), Some((1, Err(e))) if e == "commit uncertain"));
        assert!(worker.request(4, Job::Catalog));
    }

    #[test]
    fn factory_error_is_not_cached() {
        let mut slot = None;
        assert_eq!(open_or_retry(&mut slot, || Err("locked".into())).unwrap_err(), "locked");
        assert_eq!(*open_or_retry(&mut slot, || Ok(7)).unwrap(), 7);
        assert_eq!(*open_or_retry(&mut slot, || panic!("already open")).unwrap(), 7);
    }
}

#[cfg(all(test, target_os = "linux"))]
mod linux_search_body {
    use super::{Answer, Command, EditionCatalog, Job, Mailbox, Reply, SearchPage, Worker};
    use crate::{FIRST_ITEM, Request, Route, WORK_READY, WikiDict, update, view};
    use native_ui::{app::{App, AppChanges, AppEvent, AppHost, Frame, WindowMetrics}, dsl::{Content, Node}};

    const EMPTY: &str = "This collection is empty.";
    const MISS: &str = "No matching entries.";

    // This app borrows the model for one frame; drawing cannot take a pending reply.
    fn body_is(s: &WikiDict, expected: &str) {
        struct Body<'a> { expected: &'a str, seen: bool }
        impl AppHost for Body<'_> {
            type Error = ();
            fn present(&mut self, root: &Node<'_>) -> Result<(), ()> {
                let Content::Frame { children } = &root.content else { panic!("expected window") };
                let Content::Text { text } = &children[1].content else { panic!("expected body text") };
                assert_eq!(*text, self.expected);
                assert!(!self.seen);
                self.seen = true;
                Ok(())
            }
        }
        let mut host = Body { expected, seen: false };
        let mut app = App::new(s, |_: &mut &WikiDict, _: AppEvent| AppChanges::ALL,
            |s: &&WikiDict, frame: Frame<'_, Body<'_>>| view(*s, frame));
        app.open(s.metrics, &mut host).unwrap();
        assert!(host.seen);
    }

    fn mailbox(s: &WikiDict) -> &Mailbox { &s.worker.as_ref().unwrap().mailbox }

    fn next(s: &WikiDict) -> Command {
        let m = mailbox(s);
        assert!(m.slots.lock().unwrap().queued.is_some(), "expected a queued command");
        let command = m.next().unwrap().0;
        if let Command::Request(id, _) = &command { assert_eq!(*id, s.serial); }
        command
    }

    fn take_search(s: &WikiDict, prefix: &str, at: usize) {
        assert!(matches!(next(s), Command::Request(_, Job::Search { language, query, offset, limit })
            if language == "Pol" && query == prefix && offset == at && limit == s.slots().max(1)));
    }

    fn post(s: &WikiDict, reply: Reply) { assert!(mailbox(s).publish(s.serial, reply)); }
    fn ready(s: &mut WikiDict) { assert!(!update(s, AppEvent::Action(WORK_READY)).is_empty()); }
    fn page(offset: usize, total_matches: usize) -> Reply {
        assert!(offset >= total_matches);
        Ok(Answer::Page(SearchPage { titles: Vec::new(), total_matches, offset, has_more: false }))
    }

    // Start with the same threadless mailbox as the worker tests, not a real edition.
    fn unopened() -> WikiDict {
        WikiDict {
            typed_feedback: crate::TypedFeedback::Idle,
            worker: Some(Worker { mailbox: Default::default(), thread: None }), retired_reader: None,
            edition_dir: Some("unused".into()), installed_at: None, contexts: None,
            metrics: WindowMetrics::new(0, 0), route: Route::Catalog, catalog: EditionCatalog::Headings(vec![]), catalog_at: 0,
            language: None, query: String::new(), page: None, previous_query: None, visit: None,
            history: vec![], pending: false, error: None, request: None, serial: 0, item_base: FIRST_ITEM,
        }
    }

    fn blank_page() -> WikiDict {
        let mut s = unopened();
        update(&mut s, AppEvent::Opened(WindowMetrics::new(420, 800)));
        assert!(matches!(next(&s), Command::Request(_, Job::Catalog)));
        post(&s, Ok(Answer::Catalog(EditionCatalog::Headings(vec!["Pol".into()]))));
        ready(&mut s);
        take_search(&s, "", 0);
        post(&s, page(0, 0));
        ready(&mut s);
        s
    }

    #[test]
    fn a_visible_local_link_repositions_the_same_reader_entry() {
        use native_ui::dsl::ActionId;
        use wikidict_native_ui::Article;
        let captured: serde_json::Value = serde_json::from_str(include_str!(
            "../../../compiler/src/encoder/li-medisch-reader.json")).unwrap();
        let entry = &captured["entries"][0];
        assert_eq!(entry["title"], "medisch");
        assert_eq!(entry["language"], "Unclassified");
        // One complete article row. Capture the actual scene child rather than
        // searching the article index for an action that was never offered.
        fn shown(s: &WikiDict) -> (String, Option<ActionId>) {
            struct Host(Option<(String, Option<ActionId>)>);
            impl AppHost for Host {
                type Error = ();
                fn present(&mut self, root: &Node<'_>) -> Result<(), ()> {
                    let Content::Frame { children } = &root.content else { panic!("window") };
                    let Content::Frame { children: rows } = &children[1].content else { panic!("article body") };
                    let [row] = *rows else { panic!("expected one visible article row") };
                    self.0 = Some(match &row.content {
                        Content::Text { text, .. } => (text.to_string(), None),
                        Content::Button { label, action, enabled: true, .. } => (label.to_string(), Some(*action)),
                        _ => panic!("unexpected article row"),
                    });
                    Ok(())
                }
            }
            let mut h = Host(None);
            let mut app = App::new(s, |_: &mut &WikiDict, _: AppEvent| AppChanges::ALL,
                |s: &&WikiDict, f: Frame<'_, Host>| view(*s, f));
            app.open(s.metrics, &mut h).unwrap();
            h.0.unwrap()
        }
        let mut s = unopened();
        update(&mut s, AppEvent::Opened(WindowMetrics::new(420, 180)));
        assert!(matches!(next(&s), Command::Request(_, Job::Catalog)));
        post(&s, Ok(Answer::Catalog(EditionCatalog::Headings(vec!["Unclassified".into()]))));
        ready(&mut s);
        assert!(matches!(next(&s), Command::Request(_, Job::Search { language, .. }) if language=="Unclassified"));
        post(&s, Ok(Answer::Page(SearchPage { offset:0, total_matches:1, has_more:false, titles:vec!["medisch".into()] })));
        ready(&mut s);
        let hit = s.item_id(0);
        update(&mut s, AppEvent::Action(hit));
        assert!(matches!(next(&s), Command::Request(_, Job::Lookup { title, language })
            if title=="medisch" && language=="Unclassified"));
        post(&s, Ok(Answer::Entry(Some(("medisch".into(),"medisch".into(),Article::from_entry(entry).unwrap())))));
        ready(&mut s);
        let serial = s.serial;
        let mut arrow = None;
        for _ in 0..s.visit.as_ref().unwrap().article.row_count() {
            let (caption, id) = shown(&s);
            if caption == "[↑" { arrow = id; break; }
            assert!(!update(&mut s, AppEvent::Action(crate::NEXT)).is_empty());
        }
        let arrow = arrow.expect("captured local arrow");
        assert!(!update(&mut s, AppEvent::Action(arrow)).is_empty());
        assert_eq!(shown(&s), ("Bieveugelik naamwaord".to_owned(), None));
        assert!(update(&mut s, AppEvent::Action(arrow)).is_empty(), "off-page arrow is inert");
        assert!(s.error.is_none() && !s.pending && s.history.is_empty());
        assert!(mailbox(&s).slots.lock().unwrap().queued.is_none());
        assert_eq!(s.serial, serial);
        s.back();
        assert!(s.route == Route::Search && s.visit.is_none());
        assert_eq!(s.page.as_ref().unwrap().titles, ["medisch"]);
    }

    #[test]
    fn blank_collection_survives_cancel_while_literal_misses_stay_misses() {
        let mut s = blank_page();
        body_is(&s, EMPTY);
        let original = s.serial;
        update(&mut s, AppEvent::Resized(WindowMetrics::new(420, 179)));
        body_is(&s, "More space is needed to display the list.");
        update(&mut s, AppEvent::Resized(WindowMetrics::new(420, 180)));
        body_is(&s, EMPTY);
        assert_eq!(s.serial, original);

        assert!(!s.set_query("cancel".into()).is_empty());
        take_search(&s, "cancel", 0);
        let serial = s.serial;
        assert!(!s.back().is_empty()); // No reply was published for the interrupted edit.
        assert!(s.route == Route::Search && s.query().is_empty());
        assert_eq!(s.serial, serial);
        assert!(matches!(next(&s), Command::Discard));
        let p = s.page.as_ref().unwrap();
        assert_eq!((p.offset, p.total_matches, p.titles.len(), p.has_more), (0, 0, 0, false));
        body_is(&s, EMPTY);

        for literal in [" ", "\u{feff}"] {
            assert!(!s.set_query(literal.into()).is_empty());
            take_search(&s, literal, 0);
            post(&s, page(0, 0));
            body_is(&s, "Loading…");
            ready(&mut s);
            assert_eq!(s.query(), literal);
            body_is(&s, MISS);
        }
        assert!(!s.set_query(String::new()).is_empty());
        take_search(&s, "", 0);
        body_is(&s, "Loading…");
        post(&s, Err("search failed".into()));
        ready(&mut s);
        body_is(&s, "Error: search failed");
        assert!(!s.back().is_empty());
        assert_eq!(s.query(), "\u{feff}");
        body_is(&s, MISS);
    }

    #[test]
    fn empty_tail_absent_page_and_empty_catalog_have_distinct_body_messages() {
        let mut s = blank_page();
        for total in [0, 2] {
            // An explicit offset, not a Next button on an empty page.
            assert!(!s.begin(Request::Search(19)).is_empty());
            take_search(&s, "", 19);
            post(&s, page(19, total));
            ready(&mut s);
            body_is(&s, MISS);
        }
        s.page = None; // Isolate the no-page declaration; not a worker result.
        body_is(&s, "No search results available.");
        assert!(!s.back().is_empty() && s.route == Route::Catalog);
        assert!(!s.begin(Request::Catalog).is_empty());
        assert!(matches!(next(&s), Command::Request(_, Job::Catalog)));
        post(&s, Ok(Answer::Catalog(EditionCatalog::Headings(vec![]))));
        ready(&mut s);
        body_is(&s, "No dictionary languages available.");
    }

    #[test]
    fn search_failure_allows_edits_but_lookup_and_random_keep_their_receipts() {
        for lookup in [false, true] {
            let mut s = blank_page();
            assert!(!s.set_query("\u{feff}pi ".into()).is_empty());
            take_search(&s, "\u{feff}pi ", 0);
            post(&s, Err("prefix unavailable".into()));
            ready(&mut s);
            assert!(s.can_edit_query());
            assert!(matches!(s.request, Some(Request::Search(0))));
            assert!(!s.set_query("pis".into()).is_empty());
            take_search(&s, "pis", 0);
            post(&s, page(0, 0));
            ready(&mut s);

            // Explicit model admission, not a fabricated mounted title click.
            let request = if lookup { Request::Lookup("pisany".into()) } else { Request::Random };
            assert!(!s.begin(request).is_empty());
            let serial = s.serial;
            let base = s.item_base;
            let refuse = |s: &mut WikiDict| {
                assert!(!s.can_edit_query());
                assert!(s.set_query("stray".into()).is_empty());
                assert_eq!((s.query(), s.serial, s.item_base), ("pis", serial, base));
                assert!(s.previous_query.is_none());
                assert!(if lookup { matches!(s.request, Some(Request::Lookup(_))) }
                    else { matches!(s.request, Some(Request::Random)) });
            };
            refuse(&mut s);
            match next(&s) {
                Command::Request(_, Job::Lookup { language, title }) if lookup => {
                    assert_eq!((language.as_str(), title.as_str()), ("Pol", "pisany"));
                }
                Command::Request(_, Job::Random { language }) if !lookup => assert_eq!(language, "Pol"),
                _ => panic!("wrong admitted operation"),
            }
            post(&s, Err("entry unavailable".into()));
            refuse(&mut s); // A published, unread receipt still belongs to the operation.
            assert_eq!(mailbox(&s).slots.lock().unwrap().reply.as_ref().unwrap().0, serial);
            ready(&mut s);
            refuse(&mut s); // Failure is not an implicit return to editing.
            assert_eq!(s.error.as_deref(), Some("entry unavailable"));
            assert!(!s.back().is_empty());
            assert!(s.can_edit_query());
            assert_eq!(s.query(), "pis");
            assert!(mailbox(&s).slots.lock().unwrap().queued.is_none());

            assert!(!s.set_query("next".into()).is_empty());
            take_search(&s, "next", 0);
            post(&s, Ok(Answer::Catalog(EditionCatalog::Headings(vec![])))); // Wrong response, not a valid empty page.
            ready(&mut s);
            assert!(s.request.is_none() && s.error.is_some());
            assert!(!s.can_edit_query() && s.set_query("not recovery".into()).is_empty());
            assert!(mailbox(&s).slots.lock().unwrap().queued.is_none());
        }
    }

    #[test]
    fn refused_search_admission_preserves_query_and_previous_page() {
        let mut s = blank_page();
        assert!(!s.set_query("admitted".into()).is_empty());
        take_search(&s, "admitted", 0);
        let serial = s.serial;
        let base = s.item_base;
        mailbox(&s).slots.lock().unwrap().closed = true;
        assert!(s.can_edit_query()); // Eligibility alone cannot guarantee queue admission.
        assert!(s.set_query("refused".into()).is_empty());
        assert_eq!((s.query(), s.serial, s.item_base), ("admitted", serial, base));
        assert_eq!(s.previous_query.as_deref(), Some(""));
        assert!(s.pending && matches!(s.request, Some(Request::Search(0))));
        assert!(s.page.as_ref().is_some_and(|p| p.offset == 0 && p.total_matches == 0));
        assert!(mailbox(&s).slots.lock().unwrap().queued.is_none());
    }
}

// Private worker.rs appendix. No executor/Reader or file operation.
#[cfg(all(test, target_os = "linux"))]
mod direct_catalog_receipts {
    use super::*;
    use crate::{update, Request, Route, WikiDict, FIRST_ITEM, RETRY, WORK_READY};
    use native_ui::app::{AppEvent, WindowMetrics};

    #[test]
    fn absent_failed_superseded_and_named_catalogs_do_not_mint_neutral_search() {
        let m = Arc::<Mailbox>::default();
        let mut s = WikiDict {
            typed_feedback: crate::TypedFeedback::Idle,
            worker: Some(Worker { mailbox: m.clone(), thread: None }), retired_reader: None,
            edition_dir: Some("parked-edition".into()), installed_at: None, contexts: None,
            metrics: WindowMetrics::new(420,800), route: Route::Catalog,
            catalog: EditionCatalog::Headings(Vec::new()), catalog_at: 0, language: None,
            query: String::new(), page: None, previous_query: None, visit: None, history: Default::default(),
            pending: false, error: None, request: None, serial: 0, item_base: FIRST_ITEM,
        };
        let catalog_job = |id| {
            assert!(matches!(m.slots.lock().unwrap().queued.as_ref(), Some(Command::Request(n, Job::Catalog)) if *n == id));
            assert!(matches!(m.next(), Some((Command::Request(n, Job::Catalog), _)) if n == id));
        };
        let ready = AppEvent::Action(WORK_READY);
        assert!(!s.begin(Request::Catalog).is_empty());
        catalog_job(s.serial);
        assert!(m.publish(s.serial, Ok(Answer::Catalog(EditionCatalog::Redirects))));
        assert!(!update(&mut s, ready).is_empty());
        assert_eq!(s.catalog.row(0), Some(("Redirects", "")));
        let old = s.item_id(0);

        // Unread success for the first rediscovery must not win over a newer request.
        assert!(!s.begin(Request::Catalog).is_empty());
        assert_eq!(s.catalog.len(), 0);
        catalog_job(s.serial);
        assert!(m.publish(s.serial, Ok(Answer::Catalog(EditionCatalog::Redirects))));
        assert!(!s.begin(Request::Catalog).is_empty());
        assert!(update(&mut s, ready).is_empty() && s.pending);
        catalog_job(s.serial); // drops the superseded publication
        assert!(m.publish(s.serial, Err("Select redirects: invalid_argument".into())));
        update(&mut s, ready);
        assert_eq!(s.error.as_deref(), Some("Select redirects: invalid_argument"));
        assert!(s.can_retry() && s.catalog.len() == 0 && s.language.is_none());
        assert!(update(&mut s, AppEvent::Action(old)).is_empty());

        assert!(!update(&mut s, AppEvent::Action(RETRY)).is_empty());
        catalog_job(s.serial);
        assert!(m.publish(s.serial, Ok(Answer::Catalog(EditionCatalog::Headings(vec![])))));
        update(&mut s, ready);
        assert!(s.error.is_none() && !s.pending && !s.can_retry());
        assert!(s.visible_count() == 0 && s.language.is_none() && m.slots.lock().unwrap().queued.is_none());

        // A literal heading can have precisely the neutral caption. Same ordinal, different authority.
        assert!(!s.begin(Request::Catalog).is_empty());
        catalog_job(s.serial);
        assert!(m.publish(s.serial, Ok(Answer::Catalog(EditionCatalog::Headings(vec!["Redirects".into(),"Pol".into()])))));
        update(&mut s, ready);
        assert_eq!(s.catalog.row(0), Some(("Redirects", "Redirects")));
        assert_eq!(s.catalog.row(1), Some(("Pol", "Pol")));
        assert!(update(&mut s, AppEvent::Action(old)).is_empty() && !s.pending);
        let current = s.item_id(0);
        assert_ne!(old, current);
        assert!(!update(&mut s, AppEvent::Action(current)).is_empty());
        assert!(matches!(m.slots.lock().unwrap().queued.as_ref(), Some(Command::Request(n,
            Job::Search { language, query, offset: 0, .. })) if *n == s.serial && language == "Redirects" && query.is_empty()));
    }
}

// Append to the mapped worker.rs on Linux for source qualification only.
// Drive actual admissions and serial-qualified takes. No worker thread or Reader.
#[cfg(all(test, target_os = "linux"))]
mod typed_search_receipts {
    use super::*;
    use crate::{update, Request, Route, TypedFeedback, TypedSearchStamp, WikiDict, FIRST_ITEM, NEXT, RETRY, WORK_READY};
    use native_ui::app::{AppEvent, WindowMetrics};

    const RAW: &str = " \u{feff}e\u{301} ";
    fn wide() -> WindowMetrics { WindowMetrics::new(420,800) }
    fn parked() -> WikiDict {
        let mut s = WikiDict {
            typed_feedback: TypedFeedback::Idle,
            worker: Some(Worker { mailbox: Arc::default(), thread: None }), retired_reader: None,
            edition_dir: Some("parked".into()), installed_at: None, contexts: None,
            metrics: wide(), route: Route::Catalog, catalog: EditionCatalog::Headings(vec![]), catalog_at: 0,
            language: None, query: String::new(), page: None, previous_query: None, visit: None,
            history: Default::default(), pending: false, error: None, request: None, serial: 0, item_base: FIRST_ITEM,
        };
        assert!(!s.begin(Request::Catalog).is_empty());
        assert!(matches!(job(&s), Job::Catalog));
        post(&s, Ok(Answer::Catalog(EditionCatalog::Headings(vec!["Pol".into()]))));
        ready(&mut s);
        search(&s, "", 0); publish_page(&s, 0, 0); ready(&mut s);
        assert!(s.can_edit_query() && s.accepted_typed_search().is_none());
        s
    }
    fn slots(s:&WikiDict) -> &Mailbox { &s.worker.as_ref().unwrap().mailbox }
    fn job(s:&WikiDict) -> Job {
        let m=slots(s); assert!(m.slots.lock().unwrap().queued.is_some());
        match m.next().unwrap().0 {
            Command::Request(id,job) => { assert_eq!(id,s.serial); job }
            _ => panic!("expected admitted job"),
        }
    }
    fn search(s:&WikiDict, prefix:&str, offset:usize) {
        assert!(matches!(job(s), Job::Search { language, query, offset:n, limit }
            if language=="Pol" && query==prefix && n==offset && limit==s.slots().max(1)));
    }
    fn post(s:&WikiDict, r:Reply) { assert!(slots(s).publish(s.serial,r)); }
    fn publish_page(s:&WikiDict, offset:usize, total:usize) {
        let end = total.min(offset+s.slots().max(1));
        post(s, Ok(Answer::Page(SearchPage { offset, total_matches:total, has_more:end<total,
            titles:(offset..end).map(|i|format!("{}x{i}",s.query())).collect() })));
    }
    fn ready(s:&mut WikiDict) { assert!(!update(s, AppEvent::Action(WORK_READY)).is_empty()); }
    fn typed(s:&mut WikiDict,q:&str) -> TypedSearchStamp {
        let (change,stamp)=s.submit_typed_query(q.into());
        assert!(!change.is_empty() && s.accepted_typed_search().is_none());
        search(s,q,0);
        stamp.expect("changed typed edit admitted")
    }

    #[test]
    fn typed_receipt_tracks_the_taken_page_not_the_visible_query_or_ready_signal() {
        let mut s=parked();
        let a=typed(&mut s,RAW); publish_page(&s,0,9);
        assert_eq!(s.query(),RAW);
        assert!(s.accepted_typed_search().is_none()); // published but not taken
        let tiny=WindowMetrics::new(420,160);
        update(&mut s, AppEvent::Resized(tiny)); // real reducer take; NOT a ready action
        assert_eq!(s.accepted_typed_search(),Some((a,9)));
        assert_eq!(s.page.as_ref().unwrap().titles.len(),6);
        assert!(!s.typed_search_body_fits(tiny) && !s.typed_search_body_fits(wide()));
        let zero=WindowMetrics::new(0,0); update(&mut s,AppEvent::Resized(zero));
        assert!(!s.typed_search_body_fits(zero));
        update(&mut s,AppEvent::Resized(wide()));
        assert!(s.typed_search_body_fits(wide()));
        assert!(!s.typed_search_body_fits(WindowMetrics::new(421,800)));
        assert_eq!(s.accepted_typed_search(),Some((a,9))); // SAME stamp, never a paint permission
        let (change,stamp)=s.submit_typed_query(RAW.into()); assert!(change.is_empty() && stamp.is_none());

        let b=typed(&mut s,"b"); assert_ne!(a,b);
        assert!(!s.back().is_empty()); // B dequeued, no reply; cancel restores A
        assert_eq!(s.query(),RAW);
        assert_eq!(s.page.as_ref().unwrap().total_matches,9);
        assert!(s.accepted_typed_search().is_none());
        assert!(matches!(slots(&s).slots.lock().unwrap().queued.as_ref(),Some(Command::Discard)));
        assert!(matches!(slots(&s).next(),Some((Command::Discard,_))));

        let c=typed(&mut s,"c"); publish_page(&s,0,1); // leave C unread
        let (change,d)=s.submit_typed_query("d".into()); let d=d.unwrap();
        assert!(!change.is_empty() && d!=c);
        assert!(update(&mut s,AppEvent::Action(WORK_READY)).is_empty()); // D queued, stale C not taken
        search(&s,"d",0); // discards C
        publish_page(&s,0,0); ready(&mut s); // undifferentiated signal now takes D
        assert_eq!(s.accepted_typed_search(),Some((d,0)));
        update(&mut s,AppEvent::Closed); assert!(s.accepted_typed_search().is_none());
    }

    #[test]
    fn refinement_paging_and_retry_do_not_inherit_an_edit_receipt() {
        let mut s=parked();
        assert!(!s.set_query("p".into()).is_empty());
        search(&s,"p",0); publish_page(&s,0,9); ready(&mut s);
        assert!(s.accepted_typed_search().is_none());
        let a=typed(&mut s,"pi"); publish_page(&s,0,9); ready(&mut s);
        assert_eq!(s.accepted_typed_search(),Some((a,9)));
        let prefix=s.prefix_id(0); // "pix0" under "pi": real first next-scalar run
        assert!(!update(&mut s,AppEvent::Action(prefix)).is_empty());
        search(&s,"pix",0); publish_page(&s,0,9); ready(&mut s);
        assert!(s.accepted_typed_search().is_none());
        let b=typed(&mut s,"page"); publish_page(&s,0,9); ready(&mut s);
        assert_eq!(s.accepted_typed_search(),Some((b,9)));
        assert!(!update(&mut s,AppEvent::Action(NEXT)).is_empty());
        search(&s,"page",6); publish_page(&s,6,9); ready(&mut s);
        assert!(s.accepted_typed_search().is_none());

        typed(&mut s,"retry"); post(&s,Err("supplied search failure".into())); ready(&mut s);
        assert!(s.accepted_typed_search().is_none());
        assert!(!update(&mut s,AppEvent::Action(RETRY)).is_empty());
        search(&s,"retry",0); publish_page(&s,0,1); ready(&mut s);
        assert!(s.accepted_typed_search().is_none());
    }

    #[test]
    fn wrapping_the_worker_serial_exhausts_only_feedback() {
        let mut s=parked(); s.serial=u64::MAX-1; // bounded endpoint setup on an idle mailbox
        let last=typed(&mut s,"last"); publish_page(&s,0,1); ready(&mut s);
        assert_eq!(s.accepted_typed_search(),Some((last,1)));
        for (q,n) in [("wrap",0),("last",1)] {
            let (change,stamp)=s.submit_typed_query(q.into());
            assert!(!change.is_empty() && stamp.is_none() && s.serial==n);
            search(&s,q,0); publish_page(&s,0,1); ready(&mut s);
            assert!(s.accepted_typed_search().is_none());
            assert_eq!(s.page.as_ref().unwrap().titles[0],format!("{q}x0"));
        }
    }
}
