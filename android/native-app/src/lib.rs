//! Shared reducer and native widget scene. All filesystem, decoder and article
//! preparation work belongs to the reader worker, never the window callback.
use std::{borrow::Cow, path::{Path, PathBuf}};

use native_ui::{
    app::{AppChanges, AppEvent, WindowMetrics},
    dsl::{ActionId, vertical_scroll::ScrollCommand},
};
use wikidict_native_reader::SearchPage;
use wikidict_native_ui::{Article, Link, SectionResolution, ViewOptions};
use worker::{Answer, Job, Worker};

#[cfg(any(all(target_os = "android", feature = "android-activity-wake"),
          all(test, not(target_os = "android"))))]
mod saved_ui;
#[cfg(all(target_os = "android", feature = "android-activity-wake"))]
mod panels;
mod scene;
mod strict;
mod worker;
pub use scene::view;
pub use strict::{strict_refusal, strict_view};

/// Private event destination. Hosts post this on the UI thread after a worker
/// reply; it must never be assigned to a control.
pub const WORK_READY: ActionId = ActionId(1);
pub const SEARCH_LABEL: &str = "Search dictionary";
const BACK: ActionId = ActionId(2);
const NEXT: ActionId = ActionId(3);
const PREV: ActionId = ActionId(4);
const RANDOM: ActionId = ActionId(5);
const CLEAR: ActionId = ActionId(6);
const RETRY: ActionId = ActionId(7);
const OPEN_SAVED: ActionId = ActionId(8);
const OPEN_HISTORY: ActionId = ActionId(9);
const OPEN_SETTINGS: ActionId = ActionId(10);
const DICTIONARY: ActionId = ActionId(11);
const CHECK_STATUS: ActionId = ActionId(12);
const FIRST_ITEM: u32 = 16;
const ARTICLE_BASE: u32 = 0x8000_0000;
const MAX_ROWS: usize = 1000; // dict_search_json limit

#[derive(PartialEq, Eq, Clone, Copy)]
enum Route {
    Installed,
    Catalog,
    Search,
    Entry,
}

enum Source {
    Edition(PathBuf),
    #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
    Android { files_dir: PathBuf, cache_dir: PathBuf },
}

// A neutral selection has no language heading. Never put its caption in a Reader job.
pub(crate) enum EditionCatalog {
    Headings(Vec<String>),
    Redirects,
}

impl EditionCatalog {
    const REDIRECTS: &'static str = "Redirects";

    fn len(&self) -> usize {
        match self { Self::Headings(names) => names.len(), Self::Redirects => 1 }
    }

    // (display label, literal Reader language selector)
    fn row(&self, index: usize) -> Option<(&str, &str)> {
        match self {
            Self::Headings(names) => names.get(index).map(|s| (s.as_str(), s.as_str())),
            Self::Redirects => (index == 0).then_some((Self::REDIRECTS, "")),
        }
    }
}

// History stores the original lookup key, not an alias's display title or a second article.
struct Location {
    lookup: String,
    first_row: usize,
}

struct Visit {
    title: String,
    article: Article,
    location: Location,
}

#[derive(Clone)]
enum Request {
    #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
    ReadLearning,
    #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
    EditLearning(saved_ui::Edit),
    #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
    OpenSaved(wikidict_native_state::SavedWord),
    #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
    Installed,
    #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
    Prepare(usize),
    Catalog,
    Search(usize),
    Lookup(String),
    Random,
    Restore,
}

/// Comparable only within the WikiDict instance which admitted the field edit.
#[cfg(target_os = "linux")]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TypedSearchStamp(u64);

#[cfg(target_os = "linux")]
#[derive(PartialEq, Eq)]
enum TypedFeedback { Idle, Waiting, Received, Exhausted }

#[cfg(target_os = "linux")]
impl TypedFeedback {
    fn retire(&mut self) {
        if *self != Self::Exhausted { *self = Self::Idle; }
    }
}

pub struct WikiDict {
    #[cfg(target_os = "linux")]
    typed_feedback: TypedFeedback,
    worker: Option<Worker>,
    retired_reader: Option<std::thread::JoinHandle<()>>,
    edition_dir: Option<PathBuf>,
    #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
    inventory: wikidict_native_library::Inventory,
    #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
    saved: Option<saved_ui::SavedUi>,
    #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
    learning: Option<wikidict_native_state::Learning>,
    #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
    parked: Option<(Option<String>, Option<Request>)>,
    installed_at: Option<usize>,
    // When an alias has several scoped owners, offer only real owner IDs.
    contexts: Option<Vec<usize>>,
    metrics: WindowMetrics,
    route: Route,
    catalog: EditionCatalog,
    catalog_at: usize,
    language: Option<String>,
    query: String,
    page: Option<SearchPage>,
    // Some only while the editor differs from the last successful result.
    previous_query: Option<String>,
    visit: Option<Visit>,
    history: Vec<Location>,
    pending: bool,
    error: Option<String>,
    request: Option<Request>,
    serial: u64,
    item_base: u32,
}

impl WikiDict {
    /// Open a directory chosen by the caller, not a blob file or a language
    /// code. The first open event reads its real language catalog.
    pub fn open(edition_dir: PathBuf, wake: impl Fn() + Send + 'static) -> Self {
        Self::new(Source::Edition(edition_dir), move || { wake(); true })
    }

    fn new(source: Source, wake: impl Fn() -> bool + Send + 'static) -> Self {
        let (edition_dir, route) = match &source {
            Source::Edition(dir) => (Some(dir.clone()), Route::Catalog),
            #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
            Source::Android { .. } => (None, Route::Installed),
        };
        let (worker, error) = match Worker::start(source, wake) {
            Ok(worker) => (Some(worker), None),
            Err(e) => (None, Some(format!("Could not start dictionary reader: {e}"))),
        };
        Self {
            #[cfg(target_os = "linux")]
            typed_feedback: TypedFeedback::Idle,
            worker, retired_reader: None, error, edition_dir, metrics: WindowMetrics::new(0, 0),
            route, installed_at: None, contexts: None, catalog: EditionCatalog::Headings(Vec::new()), catalog_at: 0, language: None,
            #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
            inventory: Default::default(),
            #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
            saved: None,
            #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
            learning: None,
            #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
            parked: None,
            query: String::new(), page: None, previous_query: None, visit: None, history: Vec::new(),
            pending: false, request: None, serial: 0, item_base: FIRST_ITEM,
        }
    }

    /// Actual decoder root. An installed item has no root until preparation succeeds.
    pub fn edition_dir(&self) -> Option<&Path> { self.edition_dir.as_deref() }

    /// After Closed, a desktop host can join this handle *after window teardown*
    /// so a terminating process does not interrupt an outstanding reader write.
    /// Also revokes an unopened reader if the window closed before first layout.
    /// Never wait on an in-flight decoder during Android Activity teardown.
    pub fn take_retired_reader(&mut self) -> Option<std::thread::JoinHandle<()>> {
        #[cfg(target_os = "linux")]
        self.typed_feedback.retire();
        self.pending = false;
        self.request = None;
        self.retired_reader.take().or_else(|| self.worker.take().and_then(Worker::retire))
    }

    fn installed_len(&self) -> usize {
        #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
        {
            self.contexts.as_ref().map_or_else(
                || self.inventory.dictionaries.len() + self.inventory.empty_editions.len(), Vec::len)
        }
        #[cfg(not(all(target_os = "android", feature = "android-activity-wake")))]
        { 0 }
    }

    #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
    fn installed_index(&self, slot: usize) -> Option<usize> {
        let i = self.catalog_at.checked_add(slot)?;
        match &self.contexts {
            Some(contexts) => contexts.get(i).copied(),
            None => (i < self.installed_len()).then_some(i),
        }
    }

    fn list_label(&self, slot: usize) -> Option<Cow<'_, str>> {
        match self.route {
            #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
            Route::Installed => {
                let i = self.installed_index(slot)?;
                if let Some(d) = self.inventory.dictionaries.get(i) {
                    // ID distinguishes registrations even when their labels coincide.
                    return Some(format!("{} · {} · {} · {} entries · {}", d.language, d.edition, d.kind, d.count, d.id).into());
                }
                let e = self.inventory.empty_editions.get(i - self.inventory.dictionaries.len())?;
                Some(format!("{} · {} source pages · no entries · {}", e.edition, e.source_pages, e.source_uri).into())
            }
            Route::Catalog => self.catalog.row(self.catalog_at.checked_add(slot)?).map(|(label, _)| label.into()),
            _ => None,
        }
    }

    fn row_enabled(&self, _slot: usize) -> bool {
        #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
        if self.route == Route::Installed {
            return self.installed_index(_slot).is_some_and(|i| i < self.inventory.dictionaries.len());
        }
        true
    }

    fn collection_label(&self) -> &str {
        #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
        if let Some(d) = self.installed_at.and_then(|i| self.inventory.dictionaries.get(i)) {
            return if d.language.is_empty() { &d.kind } else { &d.language };
        }
        match (&self.catalog, self.language.as_deref()) {
            (EditionCatalog::Redirects, Some("")) => EditionCatalog::REDIRECTS,
            (_, language) => language.unwrap_or(""),
        }
    }

    pub fn query(&self) -> &str { &self.query }

    // A selected result can own the worker while the route still says Search.
    // Inspect the admitted operation, never take a receipt to enable editing.
    fn search_owns_input(&self) -> bool {
        match &self.request {
            Some(Request::Search(_)) => true,
            Some(_) => false,
            None => !self.pending && self.error.is_none(),
        }
    }

    /// Model eligibility; the host must also reject a retired editor binding.
    pub fn can_edit_query(&self) -> bool {
        self.route == Route::Search && self.worker.is_some()
            && !self.panel_open() && self.search_owns_input()
    }

    fn panel_open(&self) -> bool {
        #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
        { self.saved.is_some() }
        #[cfg(not(all(target_os = "android", feature = "android-activity-wake")))]
        { false }
    }

    fn has_library_panels(&self) -> bool {
        cfg!(all(target_os = "android", feature = "android-activity-wake")) && self.worker.is_some()
    }

    /// The host's retained editor owns composition, selection and IME state.
    /// Supply the actual prefix unchanged; there is no title normalization here.
    pub fn set_query(&mut self, query: String) -> AppChanges {
        if !self.can_edit_query() || self.query == query {
            return AppChanges::NONE;
        }
        let prior = std::mem::replace(&mut self.query, query);
        let changes = self.begin(Request::Search(0));
        if changes.is_empty() {
            self.query = prior;
            return changes;
        }
        if self.previous_query.is_none() && self.page.is_some() {
            self.previous_query = Some(prior);
        }
        changes
    }

    /// Submit an actual, current editor change. Same text or refused input mints no stamp.
    /// A host must still track its own widget visit and the originating change notification.
    #[cfg(target_os = "linux")]
    pub fn submit_typed_query(&mut self, query: String) -> (AppChanges, Option<TypedSearchStamp>) {
        let changes = self.set_query(query);
        let stamp = if !changes.is_empty() && self.typed_feedback == TypedFeedback::Idle
            && matches!(self.request, Some(Request::Search(0))) {
            self.typed_feedback = TypedFeedback::Waiting;
            Some(TypedSearchStamp(self.serial))
        } else { None };
        (changes, stamp)
    }

    /// Model receipt only, not evidence of presentation. Reading never consumes a reply.
    #[cfg(target_os = "linux")]
    pub fn accepted_typed_search(&self) -> Option<(TypedSearchStamp, usize)> {
        if self.typed_feedback != TypedFeedback::Received || self.request.is_some() || !self.can_edit_query() {
            return None;
        }
        Some((TypedSearchStamp(self.serial), self.page.as_ref()?.total_matches))
    }

    /// For a host qualifying that receipt against its actual ordinary Search frame.
    #[cfg(target_os = "linux")]
    pub fn typed_search_body_fits(&self, metrics: WindowMetrics) -> bool {
        self.route == Route::Search && metrics == self.metrics && self.slots() != 0
    }

    fn slots(&self) -> usize { scene::slots(self.metrics).min(MAX_ROWS) }

    fn visible_count(&self) -> usize {
        match self.route {
            Route::Installed => self.installed_len().saturating_sub(self.catalog_at),
            Route::Catalog => self.catalog.len().saturating_sub(self.catalog_at),
            Route::Search => self.page.as_ref().map_or(0, |p| p.titles.len()),
            Route::Entry => 0,
        }.min(self.slots())
    }

    fn item_id(&self, slot: usize) -> ActionId { ActionId(self.item_base + 2 * slot as u32) }
    fn prefix_id(&self, slot: usize) -> ActionId { ActionId(self.item_id(slot).0 + 1) }

    fn invalidate_items(&mut self) {
        // Retire the previous page's action IDs, including after a successful
        // lookup and Back. A queued activation cannot open another row by index.
        let next = self.item_base + 2 * MAX_ROWS as u32;
        self.item_base = if next + 2 * MAX_ROWS as u32 >= ARTICLE_BASE { FIRST_ITEM } else { next };
    }

    fn next_prefix(&self, slot: usize) -> Option<&str> {
        let title = self.page.as_ref()?.titles.get(slot)?;
        let next = title.strip_prefix(&self.query)?.chars().next()?;
        title.get(..self.query.len() + next.len_utf8())
    }

    fn begin(&mut self, request: Request) -> AppChanges {
        let Some(worker) = &self.worker else { return AppChanges::NONE };
        let job = match &request {
            #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
            Request::ReadLearning => Job::ReadLearning,
            #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
            Request::EditLearning(edit) => Job::EditLearning(edit.clone()),
            #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
            Request::OpenSaved(row) => Job::OpenSaved(row.clone()),
            #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
            Request::Installed => Job::Installed,
            #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
            Request::Prepare(index) => {
                let Some(row) = self.inventory.dictionaries.get(*index) else {
                    return AppChanges::NONE;
                };
                Job::Prepare(row.id.clone())
            }
            Request::Catalog => Job::Catalog,
            Request::Search(offset) => {
                let Some(language) = self.language.clone() else { return AppChanges::NONE };
                Job::Search { language, query: self.query.clone(), offset: *offset, limit: self.slots().max(1) }
            }
            Request::Lookup(title) => {
                let Some(language) = self.language.clone() else { return AppChanges::NONE };
                Job::Lookup { language, title: title.clone() }
            }
            Request::Restore => {
                let (Some(language), Some(last)) = (self.language.clone(), self.history.last()) else {
                    return AppChanges::NONE;
                };
                Job::Lookup { language, title: last.lookup.clone() }
            }
            Request::Random => {
                let Some(language) = self.language.clone() else { return AppChanges::NONE };
                Job::Random { language }
            }
        };
        let serial = self.serial.wrapping_add(1);
        // An admitted state mutation owns its receipt until acknowledgement.
        if !worker.request(serial, job) { return AppChanges::NONE }
        if matches!(request, Request::Catalog) {
            self.catalog = EditionCatalog::Headings(Vec::new());
            self.catalog_at = 0;
        }
        #[cfg(target_os = "linux")]
        {
            // The existing request counter wraps. Never recycle a feedback stamp.
            if serial == 0 { self.typed_feedback = TypedFeedback::Exhausted; }
            else { self.typed_feedback.retire(); }
        }
        self.serial = serial;
        self.pending = true;
        self.request = Some(request);
        self.error = None;
        self.invalidate_items();
        AppChanges::ALL
    }

    fn choose_language(&mut self, index: usize) -> AppChanges {
        let Some((_, selector)) = self.catalog.row(index) else { return AppChanges::NONE };
        self.language = Some(selector.to_owned());
        self.page = None;
        self.query.clear();
        self.route = Route::Search;
        self.begin(Request::Search(0))
    }

    fn receive(&mut self) -> AppChanges {
        if !self.pending { return AppChanges::NONE }
        let Some((_id, result)) = self.worker.as_ref().and_then(|w| w.take(self.serial)) else {
            return AppChanges::NONE;
        };
        self.pending = false;
        let Some(request) = self.request.take() else { return AppChanges::NONE };
        #[cfg(target_os = "linux")]
        let typed_first_page = {
            let waiting = self.typed_feedback == TypedFeedback::Waiting && matches!(request, Request::Search(0));
            self.typed_feedback.retire(); // including error, miss and unexpected payload
            waiting
        };
        match (result, &request) {
            #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
            (Err(error), Request::EditLearning(_) | Request::ReadLearning) => {
                // The store can report an uncertain post-rename failure. Reopen
                // and read what was committed; never retry a toggle implicitly.
                self.error = Some(error);
                self.learning = None;
                self.request = Some(Request::ReadLearning);
            }
            #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
            (Err(error), Request::OpenSaved(_)) => self.error = Some(error),
            #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
            (Ok(Answer::Learning(learning)), Request::EditLearning(_) | Request::ReadLearning) => {
                self.learning = Some(learning);
            }
            (Err(error), _) => {
                self.error = Some(error);
                self.request = Some(request);
            }
            #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
            (Ok(Answer::Installed(inventory)), Request::Installed) => {
                self.inventory = inventory;
                self.contexts = None;
                self.catalog_at = 0;
            }
            #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
            (Ok(Answer::Prepared { root, language }), Request::Prepare(index)) => {
                self.edition_dir = Some(root);
                self.installed_at = Some(*index);
                self.language = Some(language);
                self.page = None;
                self.query.clear();
                self.route = Route::Search;
                return self.begin(Request::Search(0));
            }
            (Ok(Answer::Catalog(catalog)), Request::Catalog) => {
                self.catalog = catalog;
                self.catalog_at = 0;
                if matches!(&self.catalog, EditionCatalog::Headings(names) if names.len() == 1) {
                    return self.choose_language(0);
                }
            }
            (Ok(Answer::Page(page)), Request::Search(_)) => {
                #[cfg(target_os = "linux")]
                if typed_first_page && page.offset == 0 { self.typed_feedback = TypedFeedback::Received; }
                self.previous_query = None;
                self.page = Some(page);
            }
            (Ok(Answer::Entry(Some(entry))), Request::Lookup(_) | Request::Random | Request::Restore) => {
                let (lookup, title, article) = entry;
                let location = match request {
                    Request::Restore => self.history.pop().expect("outstanding restore"),
                    _ => {
                        if let Some(visit) = self.visit.take() {
                            self.history.push(visit.location);
                        }
                        Location { lookup, first_row: 0 }
                    }
                };
                self.visit = Some(Visit { title, article, location });
                self.route = Route::Entry;
            }
            (Ok(Answer::Entry(None)), _) => {
                self.error = Some(match &request {
                    Request::Random => "This dictionary has no entries.".to_owned(),
                    Request::Lookup(key) => format!("Entry not found in this dictionary: {key}"),
                    Request::Restore => "The previous entry is no longer in this dictionary.".to_owned(),
                    _ => "Entry not found.".to_owned(),
                });
                self.request = Some(request);
            }
            _ => self.error = Some("Dictionary reader returned an unexpected response.".into()),
        }
        AppChanges::ALL
    }

    fn options(first_row: usize) -> ViewOptions<'static> {
        ViewOptions { first_row, ..ViewOptions::default() }
    }

    fn can_next(&self) -> bool {
        if self.pending || self.error.is_some() || self.slots() == 0 { return false }
        match self.route {
            Route::Installed => self.catalog_at + self.visible_count() < self.installed_len(),
            Route::Catalog => self.catalog_at + self.visible_count() < self.catalog.len(),
            Route::Search => self.page.as_ref().is_some_and(|p| self.visible_count() < p.titles.len() || p.has_more),
            Route::Entry => self.visit.as_ref().is_some_and(|v| {
                let range = v.article.visible_rows(scene::body_bounds(self.metrics), Self::options(v.location.first_row));
                !range.is_empty() && range.end < v.article.row_count()
            }),
        }
    }

    fn can_prev(&self) -> bool {
        !self.pending && self.error.is_none() && self.slots() > 0 && match self.route {
            Route::Installed | Route::Catalog => self.catalog_at > 0,
            Route::Search => self.page.as_ref().is_some_and(|p| p.offset > 0),
            Route::Entry => self.visit.as_ref().is_some_and(|v| v.location.first_row > 0),
        }
    }

    fn page_step(&mut self, forward: bool) -> AppChanges {
        if self.panel_open() { return AppChanges::NONE }
        if (forward && !self.can_next()) || (!forward && !self.can_prev()) { return AppChanges::NONE }
        let slots = self.slots();
        match self.route {
            Route::Installed | Route::Catalog => self.catalog_at = if forward {
                self.catalog_at + self.visible_count()
            } else { self.catalog_at.saturating_sub(slots) },
            Route::Search => {
                let at = self.page.as_ref().expect("has rows").offset;
                return self.begin(Request::Search(if forward { at + self.visible_count() } else { at.saturating_sub(slots) }));
            }
            Route::Entry => {
                let v = self.visit.as_mut().expect("active article");
                let range = v.article.visible_rows(scene::body_bounds(self.metrics), Self::options(v.location.first_row));
                v.location.first_row = if forward { range.end } else {
                    let first_page = v.article.visible_rows(scene::body_bounds(self.metrics), Self::options(0));
                    v.location.first_row.saturating_sub(first_page.len())
                };
            }
        }
        self.invalidate_items();
        AppChanges::ALL
    }

    fn can_retry(&self) -> bool { self.error.is_some() && self.request.is_some() && self.worker.is_some() }
    pub fn can_back(&self) -> bool {
        #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
        if self.saved.is_some() {
            return !matches!((&self.request, self.pending), (Some(Request::EditLearning(_)), true));
        }
        if self.route == Route::Installed {
            return self.contexts.is_some() || (self.installed_len() > 0 && (self.pending || self.error.is_some()));
        }
        self.route != Route::Catalog ||
            (self.error.is_some() && self.request.is_none() && self.worker.is_some())
    }

    /// Dispatch Back through the same receipt and mounted-input checks as a
    /// native Back button or a host-routed Back action.
    pub fn back(&mut self) -> AppChanges {
        update(self, AppEvent::Action(BACK))
    }

    fn navigate_back(&mut self) -> AppChanges {
        if !self.can_back() { return AppChanges::NONE }
        #[cfg(target_os = "linux")]
        self.typed_feedback.retire();
        #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
        if self.saved.is_some() {
            if self.error.take().is_some() && self.learning.is_some() {
                self.request = None;
                self.invalidate_items();
                return AppChanges::ALL;
            }
            if !self.pending && self.saved.as_mut().is_some_and(saved_ui::SavedUi::dismiss_prompt) {
                self.invalidate_items();
                return AppChanges::ALL;
            }
            return self.leave_panel();
        }
        let interrupted = self.pending || self.error.is_some();
        if self.pending && let Some(worker) = &self.worker { worker.cancel(); }
        self.request = None;
        self.error = None;
        self.pending = false;
        self.invalidate_items();
        // Failed, cancelled or superseded work never appends or pops a visit.
        if interrupted && let Some(previous) = self.previous_query.take() {
            self.query = previous;
        }
        if interrupted && (self.visit.is_some() || self.page.is_some() || self.route == Route::Installed) {
            return AppChanges::ALL;
        }
        match self.route {
            Route::Entry if !self.history.is_empty() => return self.begin(Request::Restore),
            Route::Entry => {
                self.visit = None;
                self.route = Route::Search;
            }
            Route::Search => {
                self.language = None;
                self.query.clear();
                self.page = None;
                #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
                if self.installed_at.take().is_some() {
                    self.edition_dir = None;
                    self.route = Route::Installed;
                    self.contexts = None;
                    return self.begin(Request::Installed);
                }
                self.route = Route::Catalog;
            }
            Route::Installed => {
                self.contexts = None;
                self.catalog_at = 0;
            }
            Route::Catalog => {}
        }
        AppChanges::ALL
    }

    fn action(&mut self, id: ActionId) -> AppChanges {
        match id {
            BACK => return self.navigate_back(),
            RETRY if self.can_retry() => return self.begin(self.request.clone().expect("retry request")),
            CLEAR if self.can_edit_query() => return self.set_query(String::new()),
            _ => {}
        }
        #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
        if let Some(change) = self.panel_action(id) { return change; }
        if self.pending || self.error.is_some() { return AppChanges::NONE }
        match id {
            PREV => return self.page_step(false),
            NEXT => return self.page_step(true),
            RANDOM if self.route == Route::Search => return self.begin(Request::Random),
            _ => {}
        }
        if id.0 >= ARTICLE_BASE {
            let body = scene::body_bounds(self.metrics);
            if self.route == Route::Entry && let Some(visit) = self.visit.as_mut()
                && let Some(link) = visit.article.visible_action(id, body, Self::options(visit.location.first_row))
            {
                // Like the stock reader's local jump, reposition this visit; do not
                // look up the title again or append an entry to navigation history.
                if let Some(SectionResolution::Found(heading)) = visit.article.local_section_destination(link) {
                    let start = heading.first_row();
                    if visit.article.visible_rows(body, Self::options(start)).end >= heading.end_row() {
                        if visit.location.first_row == start { return AppChanges::NONE }
                        visit.location.first_row = start;
                        self.invalidate_items();
                        return AppChanges::ALL;
                    }
                }
                match link {
                    Link::Internal { target, fragment } => {
                        let (title, anchor) = destination(target, fragment);
                        if !title.is_empty() && anchor.is_empty() {
                            let request = Request::Lookup(title.into_owned());
                            return self.begin(request);
                        }
                        self.error = Some(format!("Cannot open section in this view: {title}#{anchor}"));
                    }
                    Link::External { target } => {
                        self.error = Some(format!("External link not opened: {target}"));
                    }
                }
                return AppChanges::ALL;
            }
            return AppChanges::NONE;
        }
        let Some(index) = id.0.checked_sub(self.item_base) else { return AppChanges::NONE };
        let slot = (index / 2) as usize;
        if slot >= self.visible_count() { return AppChanges::NONE }
        match (self.route, index % 2) {
            #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
            (Route::Installed, 0) if self.row_enabled(slot) => {
                let i = self.installed_index(slot).expect("visible installed row");
                let row = &self.inventory.dictionaries[i];
                if row.kind == "alias" && !row.edition.is_empty() {
                    let owners: Vec<_> = self.inventory.dictionaries.iter().enumerate()
                        .filter(|(_, d)| d.edition == row.edition && d.kind == "language")
                        .map(|(i, _)| i).collect();
                    if !owners.is_empty() {
                        self.contexts = Some(owners);
                        self.catalog_at = 0;
                        self.invalidate_items();
                        return AppChanges::ALL;
                    }
                }
                self.begin(Request::Prepare(i))
            }
            (Route::Catalog, 0) => self.choose_language(self.catalog_at + slot),
            (Route::Search, 0) => {
                let title = self.page.as_ref().expect("visible search row").titles[slot].clone();
                self.begin(Request::Lookup(title))
            }
            (Route::Search, 1) => {
                let Some(query) = self.next_prefix(slot).map(str::to_owned) else { return AppChanges::NONE };
                self.set_query(query)
            }
            _ => AppChanges::NONE,
        }
    }
}

// Old records put a fragment after '#' in the target. When a separate
// fragment exists, the entire title (including a literal '#') is authoritative.
fn destination<'a>(target: &'a str, fragment: Option<&'a str>) -> (Cow<'a, str>, &'a str) {
    if let Some(fragment) = fragment { return (target.into(), fragment); }
    let (title, anchor) = target.split_once('#').unwrap_or((target, ""));
    // Legacy acquisition converted underscores only for the undivided target format.
    if title.contains('_') { (title.replace('_', " ").into(), anchor) } else { (title.into(), anchor) }
}

/// Shared reducer for all native window adapters.
pub fn update(state: &mut WikiDict, event: AppEvent) -> AppChanges {
    if matches!(event, AppEvent::Closed) {
        #[cfg(target_os = "linux")]
        state.typed_feedback.retire();
        // The private mailbox belongs to this instance. Do not deliver a
        // retired receipt (particularly a completed write) to a closing view.
        if let Some(worker) = state.worker.take() { state.retired_reader = worker.retire(); }
        state.request = None;
        state.pending = false;
        return AppChanges::NONE;
    }
    // Posting a wake can fail even on a live Activity. The durable result
    // remains authoritative. Every genuine event is also a chance to drain it.
    let receipt = state.receive();
    if event == AppEvent::Action(WORK_READY) || event == AppEvent::Action(CHECK_STATUS) {
        return receipt;
    }
    if !receipt.is_empty() && !matches!(event, AppEvent::Opened(_) | AppEvent::Resized(_)) {
        // This activation/scroll was produced by the outgoing declaration.
        // Never retarget a click or committed checkbox to a newly visible row.
        return receipt;
    }
    receipt | match event {
        AppEvent::Opened(metrics) => {
            state.metrics = metrics;
            #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
            if state.route == Route::Installed { return state.begin(Request::Installed); }
            state.begin(Request::Catalog)
        }
        AppEvent::Resized(metrics) => {
            state.metrics = metrics;
            state.invalidate_items();
            AppChanges::ALL
        }
        AppEvent::Action(id) => state.action(id),
        #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
        AppEvent::Checkbox(change) => state.panel_checkbox(change),
        AppEvent::Scroll { command, position } => {
            if position.is_some_and(|p| !scene::body_bounds(state.metrics).contains(p.x, p.y)) {
                return AppChanges::NONE;
            }
            match command {
                ScrollCommand::PageDown => state.page_step(true),
                ScrollCommand::PageUp => state.page_step(false),
                ScrollCommand::WheelSteps(n) if n != 0 => state.page_step(n > 0),
                _ => AppChanges::NONE,
            }
        }
        _ => AppChanges::NONE,
    }
}

// Never produce a loadable but inert stock-pin NativeActivity. Packaging opts
// in only when the actual host API and matching generated listener are available.
#[cfg(all(target_os = "android", not(feature = "android-activity-wake")))]
compile_error!("WikiDict NativeActivity requires android-activity-wake and a reconciled native-ui host pin");

#[cfg(all(target_os = "android", feature = "android-activity-wake"))]
fn start() -> Result<(), native_ui::android::LaunchError> {
    let files_dir = native_ui::android::activity_files_dir()?;
    let cache_dir = native_ui::android::activity_cache_dir()?;
    native_ui::android::run_with_wake(WORK_READY, move |wake| {
        WikiDict::new(Source::Android { files_dir, cache_dir }, move || wake.wake())
    }, update, view)
}

#[cfg(all(target_os = "android", feature = "android-activity-wake"))]
native_ui::android_activity!(start);

#[cfg(test)]
mod tests {
    use super::destination;

    #[test]
    fn internal_links_respect_explicit_empty_fragments_and_literal_title_characters() {
        for (raw, fragment, title, anchor) in [
            ("Literal#title", Some(""), "Literal#title", ""),
            ("Literal#title#tail", None, "Literal", "title#tail"),
            ("#Basa_Pol", None, "", "Basa_Pol"),
            ("Two_words", None, "Two words", ""),
            ("Two_words", Some(""), "Two_words", ""),
            ("ā", Some("é"), "ā", "é"),
        ] {
            let result = destination(raw, fragment);
            assert_eq!(result.0, title);
            assert_eq!(result.1, anchor);
        }
    }
}
