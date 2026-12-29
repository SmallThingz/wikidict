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
