// Display-dependent on purpose: this exercises the production GTK dispatcher,
// not a substitute AppHost. Run only under the admitted isolated GUI harness.
use super::*;
use futures_util::FutureExt;
use std::{fs, path::Path};

struct Fixture(PathBuf);

impl Fixture {
    fn copy(subdir: &str, language_member: &str) -> Self {
        let repo = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..").canonicalize().unwrap();
        let scratch = repo.join(".tmp");
        assert_eq!(scratch.canonicalize().unwrap(), scratch);
        // The launcher must set these before the process starts. Do not open GTK
        // or write a reader index under the user's session/default directories.
        let dirs = ["XDG_CONFIG_HOME", "XDG_CACHE_HOME", "XDG_DATA_HOME"].map(|key| {
            PathBuf::from(std::env::var_os(key).expect(key)).canonicalize().unwrap()
        });
        let isolation = dirs[0].parent().unwrap();
        assert_eq!(isolation.parent(), Some(scratch.as_path()));
        assert!(isolation.file_name().unwrap().to_str().unwrap().starts_with("native-desktop-test-"));
        assert!(dirs.iter().all(|dir| dir.is_dir() && dir.parent() == Some(isolation)));
        let path = isolation.join(format!("edition-{}", std::process::id()));
        fs::create_dir(&path).expect("reserve a fresh, exclusively owned test edition");
        let fixture = Self(path);
        let source = repo.join("desktop/tests/fixtures").join(subdir);
        fs::create_dir(fixture.0.join("languages")).unwrap();
        for name in ["languages.tsv", language_member] {
            fs::copy(source.join(name), fixture.0.join(name)).unwrap();
        }
        fixture
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        if let Err(err) = fs::remove_dir_all(&self.0) {
            eprintln!("could not clean up {}: {err}", self.0.display());
        }
    }
}

fn button(window: &Desktop, caption: &str) -> Option<gtk4::Button> {
    let tree = window.host.mounted.as_ref()?;
    find(tree.upcast_ref(), &|b: &gtk4::Button| b.label().as_deref() == Some(caption) && b.is_sensitive())
}

fn label(window: &Desktop, text: &str) -> bool {
    let tree = window.host.mounted.as_ref().unwrap();
    find(tree.upcast_ref(), &|l: &gtk4::Label| l.text().as_str() == text).is_some()
}

// A GTK clicked signal routes synchronously, though the reducer consumes its
// queued action later. Fail here if the signal was ignored rather than waiting
// for a lookup that was never requested.
fn click(window: &mut Desktop, rx: &mut mpsc::UnboundedReceiver<Input>, caption: &str) {
    click_then(window, rx, caption, || {});
}

fn click_then(window: &mut Desktop, rx: &mut mpsc::UnboundedReceiver<Input>, caption: &str, after_signal: impl FnOnce()) {
    let input = take_click(window, rx, caption, after_signal);
    assert!(window.dispatch(input).unwrap());
}

// Return the actual current generation/ID posted by this GTK signal. Ordinary
// clicks dispatch it immediately; one test deliberately delays a captured Back.
fn take_click(window: &mut Desktop, rx: &mut mpsc::UnboundedReceiver<Input>, caption: &str, after_signal: impl FnOnce()) -> Input {
    let button = button(window, caption).expect(caption);
    let expected = ActionId(button.action_target_value().unwrap().get::<u32>().unwrap());
    assert!(window.window.is_active() && button.is_mapped(), "isolated window must have focus");
    button.emit_clicked();
    after_signal();
    while let Some(Some(input)) = rx.next().now_or_never() {
        if matches!(&input, Input::Action(g, id) if *id == expected && window.host.accepts(*g, *id)) {
            return input;
        }
        assert!(window.dispatch(input).unwrap());
    }
    panic!("{caption:?} did not emit a current native action");
}

fn startup(window: &mut Desktop, rx: &mut mpsc::UnboundedReceiver<Input>, first: &str) {
    let until = std::time::Instant::now() + std::time::Duration::from_secs(15);
    glib::MainContext::default().block_on(async {
        // On this fresh, single-heading edition Opened admits Catalog; taking
        // that reply admits exactly one blank Search. Either reply can already
        // have been consumed by Resize (or by the prior notification). Count
        // BOTH real producer notifications, not the number of visible pages.
        let mut startup_wakes = 0;
        loop {
            while let Some(next) = rx.next().now_or_never() {
                assert!(std::time::Instant::now() < until, "startup FIFO did not settle");
                let input = next.expect("startup channel closed");
                match &input {
                    Input::WorkReady => {
                        startup_wakes += 1;
                        assert!(startup_wakes <= 2, "unexpected third startup notification");
                    }
                    Input::Resize(_) => {}
                    _ => panic!("unexpected startup input"),
                }
                assert!(window.dispatch(input).unwrap());
            }
            if startup_wakes == 2 && window.host.metrics.width > 0 && window.host.metrics.height > 0
                && window.editor.entry.is_mapped() && window.editor.entry.height() > 0 && window.editor.version.get() != 0
                && window.app.state().borrow().can_edit_query() && window.app.state().borrow().query().is_empty()
                && button(window, first).is_some_and(|b| b.is_mapped())
            { break; }
            assert!(std::time::Instant::now() < until, "missing startup notification or mounted blank page");
            glib::timeout_future(std::time::Duration::from_millis(16)).await;
        }
    });
    // The default context may also have delivered an allocation in the final
    // iteration. No startup producer notification can still be owed here.
    while let Some(next) = rx.next().now_or_never() {
        assert!(std::time::Instant::now() < until, "startup allocations did not settle");
        let input = next.expect("channel closed before edit");
        assert!(matches!(input, Input::Resize(_)));
        assert!(window.dispatch(input).unwrap());
    }
    assert!(button(window, first).is_some());
    assert_eq!(window.app.state().borrow().query(), "");
    assert!(window.host.metrics.width > 0 && window.host.metrics.height > 0);
    assert!(window.editor.entry.is_mapped() && window.editor.entry.height() > 0
        && window.editor.version.get() != 0 && window.app.state().borrow().can_edit_query());
}

fn apply_settling_input(window: &mut Desktop, input: Input) -> bool {
    let ready = matches!(input, Input::WorkReady);
    if ready {
        // A PRIVATE reply may only be delivered out-of-band, not by a
        // native button, even if that button carries the current generation.
        let generation = window.host.generation.get();
        assert!(window.dispatch(Input::Action(generation, wikidict::WORK_READY)).unwrap());
        assert_eq!(window.host.generation.get(), generation);
    }
    assert!(window.dispatch(input).unwrap(), "unexpected close");
    ready
}

async fn settled(window: &mut Desktop, rx: &mut mpsc::UnboundedReceiver<Input>) {
    loop {
        let input = rx.next().await.expect("reader/GTK event channel closed");
        let ready = apply_settling_input(window, input);
        if ready && !label(window, "Loading…") { return; }
    }
}

// Query the real Accessible, not the visible GtkLabel or our publication cache.
// GTK returns an owned mismatch string; absence is not an empty description.
fn description(entry: &gtk4::Entry, expected: Option<&std::ffi::CStr>) {
    use glib::translate::{IntoGlib, ToGlibPtr};
    let property = gtk4::AccessibleProperty::Description;
    assert_eq!(gtk4::test_accessible_has_property(entry, property), expected.is_some());
    if let Some(text) = expected {
        // SAFETY: this is a live GtkAccessible and Description takes a NUL-terminated string.
        let mismatch = unsafe { gtk4::ffi::gtk_test_accessible_check_property(
            entry.upcast_ref::<gtk4::Accessible>().to_glib_none().0, property.into_glib(), text.as_ptr()) };
        if !mismatch.is_null() {
            let message: glib::GString = unsafe { glib::translate::from_glib_full(mismatch) };
            panic!("retained Entry Description: {message}");
        }
    }
}

#[test]
#[ignore = "requires admitted ABI-10 library, isolated XDG paths and an active GTK display"]
fn gtk_edit_filters_real_edition_and_button_opens_compiled_article() {
    fn edit_turn(w: &mut Desktop, rx: &mut mpsc::UnboundedReceiver<Input>, literal: &str) {
        // The real changed signal has posted synchronously. Preserve any earlier FIFO turns.
        for _ in 0..64 {
            let input = rx.next().now_or_never().flatten().expect("missing GtkEditable edit");
            let last = matches!(&input, Input::Edit(v, n, s) if *v == w.editor.version.get() && *n != 0 && s == literal);
            assert!(matches!(input, Input::Edit(..) | Input::WorkReady | Input::Resize(_)));
            assert!(w.dispatch(input).unwrap());
            if last { assert_eq!(w.app.state().borrow().query(), literal); return; }
        }
        panic!("missing final committed edit");
    }
    async fn incoming(rx: &mut mpsc::UnboundedReceiver<Input>, until: std::time::Instant) -> Input {
        let now = std::time::Instant::now();
        assert!(now < until, "GTK/reader FIFO timed out");
        match futures_util::future::select(rx.next(), Box::pin(glib::timeout_future(until - now))).await {
            futures_util::future::Either::Left((Some(i), _)) => i,
            _ => panic!("missing receipt or allocation"),
        }
    }
    async fn receipt(w: &mut Desktop, rx: &mut mpsc::UnboundedReceiver<Input>, count: usize)
        -> wikidict::TypedSearchStamp {
        let until = std::time::Instant::now() + std::time::Duration::from_secs(15);
        loop {
            if let Some((stamp,n)) = w.app.state().borrow().accepted_typed_search() {
                assert_eq!(n, count);
                return stamp;
            }
            let input = incoming(rx, until).await;
            assert!(matches!(input, Input::Resize(_) | Input::WorkReady));
            assert!(w.dispatch(input).unwrap());
        }
    }
    let fixture = Fixture::copy("", "languages/ba118bf7fc9c1aedc1edb28a0aa86e0b43b681f222af6616e13c43be87815b06.wikblb");
    let (mut window, mut rx) = open(fixture.0.clone()).unwrap();
    startup(&mut window, &mut rx, "cat");
    let editor = window.editor.entry.clone();
    let buffer = editor.buffer();
    // Result buttons are remounted normally. Only an already-focused editor
    // or its delegate is a stable focus operand across result publication.
    let field_focus = |w: &Desktop| GtkWindowExt::focus(&w.window).filter(|f|
        f == editor.upcast_ref::<gtk4::Widget>() || f.is_ancestor(&editor));
    glib::MainContext::default().block_on(async {
        assert!(button(&window, "cat").is_some());
        assert!(WidgetExt::is_visible(&editor));
        let parent = editor.parent().unwrap();
        let epoch = window.editor.version.get();
        description(&editor, None);
        assert!(window.app.state().borrow().accepted_typed_search().is_none());
        const MISS: &str = "見つからない";
        editor.set_text(MISS);
        edit_turn(&mut window, &mut rx, MISS);
        description(&editor, None);

        // This initial edit started on an empty Entry after both startup wakes. Hold
        // its genuine notification AND any earlier allocations, without taking its reply.
        let mut held = Vec::new();
        let until = std::time::Instant::now() + std::time::Duration::from_secs(15);
        loop {
            let input = incoming(&mut rx, until).await;
            let ready = matches!(input, Input::WorkReady);
            assert!(held.len() < 64 && (ready || matches!(input, Input::Resize(_))));
            held.push(input);
            if ready { break; }
        }
        assert!(window.app.state().borrow().accepted_typed_search().is_none());
        let end = MISS.chars().count() as i32;
        let mut at = end;
        editor.insert_text("x", &mut at);
        editor.delete_text(end, at);
        assert_eq!(editor.text().as_str(), MISS);
        let selection = || (editor.position(), editor.selection_bounds());
        let before = selection();
        let focus = field_focus(&window);
        let pending_frame = window.host.generation.get();
        for input in held {
            assert!(window.dispatch(input).unwrap());
            description(&editor, None); // old A must NOT describe the newer equal draft
        }
        let (old,n) = window.app.state().borrow().accepted_typed_search().expect("old A not consumed");
        assert_eq!(n, 0);
        assert_ne!(window.host.generation.get(), pending_frame);
        assert!(label(&window, "No matching entries."));
        assert_eq!(selection(), before);
        assert_eq!(editor.buffer(), buffer);
        if focus.is_some() { assert_eq!(field_focus(&window), focus); }
        edit_turn(&mut window, &mut rx, "見つからないx");
        assert_eq!(editor.text().as_str(), MISS); // B reduced, not projected into newer A
        edit_turn(&mut window, &mut rx, MISS);
        assert!(window.app.state().borrow().accepted_typed_search().is_none());
        description(&editor, None);
        let pending_frame = window.host.generation.get();
        assert_ne!(receipt(&mut window, &mut rx, 0).await, old);
        assert_ne!(window.host.generation.get(), pending_frame);
        description(&editor, Some(c"No matching entries."));
        assert_eq!(selection(), before);
        assert_eq!(editor.buffer(), buffer);
        if focus.is_some() { assert_eq!(field_focus(&window), focus); }
        assert_eq!(window.app.state().borrow().query(), MISS);
        assert!(button(&window, "cat").is_none());
        assert!(label(&window, "No matching entries."));

        editor.set_text("page00");
        description(&editor, None); // capture retires feedback before reducer dispatch
        edit_turn(&mut window, &mut rx, "page00");
        let before = selection();
        let focus = field_focus(&window);
        receipt(&mut window, &mut rx, 9).await;
        description(&editor, Some(c"9 matching entries.")); // page001..009, not a count of buttons
        assert_eq!(window.editor.entry, editor);
        assert_eq!(editor.parent().as_ref(), Some(&parent));
        assert_eq!(window.editor.version.get(), epoch);
        assert_eq!(editor.text().as_str(), "page00");
        assert_eq!(selection(), before);
        assert_eq!(editor.buffer(), buffer);
        if focus.is_some() { assert_eq!(field_focus(&window), focus); }
        assert!(button(&window, "page001").is_some());
        let back = button(&window, "Back").unwrap().action_target_value().unwrap();
        let stale_back = Input::Action(window.host.generation.get(), ActionId(back.get::<u32>().unwrap()));
        click(&mut window, &mut rx, "page002");
        description(&editor, None); // Lookup, not a one-hit typed search
        settled(&mut window, &mut rx).await;
        // Back exists on both screens. The old button must NOT act on the article.
        assert!(window.dispatch(stale_back).unwrap());
        assert!(!WidgetExt::is_visible(&editor));
        assert!(label(&window, "page002"));
        let tree = window.host.mounted.as_ref().unwrap();
        assert!(find(tree.upcast_ref(), &|l: &gtk4::Label| l.text().contains("compiled presentation")).is_some());

        // A toolkit action-group activation can supply an ID without a click.
        // Even a valid current Back ID must not act for a disabled/hidden widget.
        let back = button(&window, "Back").unwrap();
        let id = ActionId(back.action_target_value().unwrap().get::<u32>().unwrap());
        let g = window.host.generation.get();
        back.set_sensitive(false);
        assert!(window.dispatch(Input::Action(g, id)).unwrap());
        assert_eq!(window.host.generation.get(), g);
        back.set_sensitive(true);
        back.set_visible(false);
        assert!(window.dispatch(Input::Action(g, id)).unwrap());
        assert_eq!(window.host.generation.get(), g);
        back.set_visible(true);
        click(&mut window, &mut rx, "Back");
        assert!(WidgetExt::is_visible(&editor));
        assert_eq!(editor.text().as_str(), "page00");
        assert!(button(&window, "page002").is_some());
        assert_eq!(window.editor.entry, editor);
        assert!(window.app.state().borrow().accepted_typed_search().is_none());
        description(&editor, None); // restored page00 really has rows; Back did not receive it anew

    });

    // Only this synthetic allocation case uses a private context on the SAME
    // thread. Do not iterate GTK's default frame clock while waiting for the
    // real worker; an actual full-size allocation would legitimately supersede
    // our no-fit report. The FIFO may ALREADY contain real allocations/wakes.
    glib::MainContext::new().block_on(async {
        // Positive ordered host allocation, not a compositor resize.
        let allocate = |w: &mut Desktop, rx: &mut mpsc::UnboundedReceiver<Input>, metrics| {
            post(&w.host.tx, Input::Resize(metrics));
            for _ in 0..64 {
                let i = rx.next().now_or_never().flatten().expect("missing allocation");
                let arrived = matches!(i, Input::Resize(m) if m == metrics);
                assert!(matches!(i, Input::Resize(_) | Input::WorkReady));
                assert!(w.dispatch(i).unwrap());
                if arrived { return; }
            }
            panic!("allocation FIFO budget exceeded");
        };
        let full = window.host.metrics;
        let tiny = WindowMetrics::new(full.width, 1);
        allocate(&mut window, &mut rx, tiny);
        assert!(!window.app.state().borrow().typed_search_body_fits(tiny));
        let mut at = 6;
        editor.insert_text("2", &mut at);
        edit_turn(&mut window, &mut rx, "page002");
        let stamp = receipt(&mut window, &mut rx, 1).await;
        assert_eq!(window.host.metrics, tiny);
        description(&editor, None);
        allocate(&mut window, &mut rx, full);
        assert!(window.app.state().borrow().typed_search_body_fits(full));
        assert_eq!(window.app.state().borrow().accepted_typed_search(), Some((stamp, 1)));
        assert!(button(&window, "page002").is_some());
        description(&editor, None); // the unpaintable receipt was spent, not deferred
    });
}

// Enumerate the actual mounted buttons: finding the *first* matching caption
// alone would miss duplicate titles/refinements and unexpected extra results.
fn search_buttons(widget: &gtk4::Widget, buttons: &mut Vec<String>) {
    if let Some(b) = widget.downcast_ref::<gtk4::Button>() {
        let caption = b.label().expect("unlabelled search control");
        assert!(b.is_mapped() && b.is_sensitive(), "{caption} not actionable");
        buttons.push(caption.to_string());
        return;
    }
    let mut child = widget.first_child();
    while let Some(w) = child {
        search_buttons(&w, buttons);
        child = w.next_sibling();
    }
}

// Hosted signal on the production install, not a new controller or hardware key.
fn search_preserve_keys(window: &Desktop) -> gtk4::EventControllerKey {
    let list = window.window.observe_controllers();
    let mut named = (0..list.n_items()).filter_map(|i| list.item(i)?.downcast::<gtk4::EventController>().ok())
        .filter(|c| c.name().as_deref() == Some("wikidict-search-preserve"));
    let keys = named.next().expect("installed search controller")
        .downcast::<gtk4::EventControllerKey>().expect("not a key controller");
    assert!(named.next().is_none(), "ambiguous search controller");
    assert_eq!(keys.widget().as_ref(), Some(window.window.upcast_ref::<gtk4::Widget>()));
    assert_eq!(keys.propagation_phase(), gtk4::PropagationPhase::Capture);
    assert_eq!(keys.propagation_limit(), gtk4::PropagationLimit::SameNative);
    keys
}

fn key_turn(window: &Desktop, entry: &gtk4::Entry, keys: &gtk4::EventControllerKey,
    key: gtk4::gdk::Key, state: gtk4::gdk::ModifierType, stop: bool)
{
    // Compare BEFORE dispatching any queued input: equal strings alone do not
    // prove retention of focus, the buffer, its oriented selection or the tree.
    assert_eq!(&window.editor.entry, entry);
    let snapshot = || {
        let model = window.app.state().borrow();
        let focus = GtkWindowExt::focus(&window.window);
        ((focus.as_ref().map(|w| w.allocation()), focus, entry.buffer(), entry.text(),
          entry.selection_bound(), entry.position(), entry.allocation()),
         (window.host.generation.get(), window.editor.version.get(), window.host.metrics,
          window.host.mounted.clone(), model.query().to_owned(), model.can_edit_query()))
    };
    let before = snapshot();
    let handled = keys.emit_by_name::<bool>("key-pressed", &[&key, &0u32, &state]);
    assert_eq!(handled, stop, "wrong propagation result for {key:?} {state:?}");
    assert_eq!(snapshot(), before);
}

fn only_ready_allocations(rx: &mut mpsc::UnboundedReceiver<Input>, mut apply: impl FnMut(Input)) {
    let mut count = 0;
    while let Some(item) = rx.next().now_or_never() {
        let input = item.expect("GTK channel closed");
        assert!(matches!(input, Input::Resize(_)), "unexpected queued shortcut input");
        assert!(count < 64, "allocation bound exceeded");
        count += 1;
        apply(input);
    }
}

fn focus_current_button(window: &Desktop, name: &str) {
    let b = button(window, name).expect(name);
    let id = ActionId(b.action_target_value().unwrap().get::<u32>().unwrap());
    assert!(window.window.is_active() && b.is_mapped() && b.is_sensitive());
    assert!(window.host.accepts(window.host.generation.get(), id));
    assert!(b.grab_focus()); // source setup only; never focus the Entry to create a pass
    assert_eq!(GtkWindowExt::focus(&window.window).as_ref(), Some(b.upcast_ref::<gtk4::Widget>()));
}

#[test]
#[ignore = "requires admitted ABI-10 library, isolated XDG paths and an active GTK display"]
fn gtk_pol_refinements_preserve_title_and_lookup_owns_pending_edit() {
    use gtk4::gdk::{Key, ModifierType as M};
    let fixture = Fixture::copy("bew-pisany", "languages/8370565179f520e7911be82a20f5e9817c307a83d330332c53b040f077991f94.wikblb");
    let (mut window, mut rx) = open(fixture.0.clone()).unwrap();
    startup(&mut window, &mut rx, "pisany");
    let keys = search_preserve_keys(&window);
    let editor = window.editor.entry.clone();
    glib::MainContext::default().block_on(async {
        for (query, next) in [("", "p"), ("p", "pi"), ("pi", "pis"), ("pis", "pisa")] {
            if !query.is_empty() { settled(&mut window, &mut rx).await; }
            let heading = if query.is_empty() { "Search dictionary · Pol".into() }
                else { format!("Search dictionary · Pol · Prefix: {query}") };
            assert!(label(&window, &heading), "missing {heading}");
            assert!(window.app.state().borrow().can_edit_query());
            assert_eq!(window.app.state().borrow().query(), query);
            assert_eq!(window.editor.entry, editor);
            assert!(editor.is_mapped());
            assert_eq!(window.editor.entry.text().as_str(), query);

            let refine = format!("Search prefix: {next}");
            let mut buttons = Vec::new();
            search_buttons(window.host.mounted.as_ref().unwrap().upcast_ref(), &mut buttons);
            let mut expected = vec!["Back", "Random entry", refine.as_str(), "pisany"];
            if !query.is_empty() { expected.push("Clear search"); }
            buttons.sort_unstable();
            expected.sort_unstable();
            assert_eq!(buttons, expected, "all controls on ready prefix {query:?}");
            let target = |s: &str| button(&window, s).unwrap().action_target_value().unwrap();
            assert_ne!(target("pisany"), target(&refine));
            if query != "pis" { click(&mut window, &mut rx, &refine); }
        }

        focus_current_button(&window, "pisany");
        let ctrl = M::CONTROL_MASK;
        for (key, mods, stop) in [
            (Key::l, ctrl, true), (Key::l, ctrl | M::LOCK_MASK, true),
            (Key::L, ctrl | M::LOCK_MASK, true), (Key::L, ctrl, false),
            (Key::L, ctrl | M::SHIFT_MASK, false), (Key::l, ctrl | M::ALT_MASK, false),
            (Key::l, ctrl | M::BUTTON1_MASK, false), (Key::l, M::empty(), false),
            (Key::k, ctrl, false),
        ] {
            key_turn(&window, &editor, &keys, key, mods, stop);
        }
        // A key that posted an unexpected input must not have it drained by
        // take_click as if it were unrelated. Only already-ready allocations.
        only_ready_allocations(&mut rx, |input| assert!(window.dispatch(input).unwrap()));

        // Save a genuine Back delivery from the outgoing mounted Search tree.
        // Its delayed delivery below is a stale-input challenge, not GTK FIFO ordering.
        let source_back = take_click(&mut window, &mut rx, "Back", || {});
        let (source_epoch, back_id) = match &source_back {
            Input::Action(g, id) => (*g, *id),
            _ => unreachable!("not an action from the mounted Back"),
        };

        // Enqueue a real GtkEntry change *behind* the clicked signal but still
        // on its old editor binding. No fabricated Input, worker delay or reordering.
        let old = window.editor.version.get();
        const STRAY: &str = "not the selected Pol entry";
        click_then(&mut window, &mut rx, "pisany", || editor.set_text(STRAY));
        assert!(label(&window, "Loading…")); // clicked, lookup reply not dispatched
        assert!(!window.app.state().borrow().can_edit_query());
        assert!(!WidgetExt::is_visible(&editor));
        assert_ne!(window.editor.version.get(), old);
        loop {
            let input = rx.next().now_or_never().flatten().expect("missing queued editor signal");
            let Input::Edit(version, _, text) = &input else { panic!("expected edit before lookup wake") };
            assert_eq!(*version, old);
            let last = text == STRAY;
            assert!(window.dispatch(input).unwrap());
            assert_eq!(window.app.state().borrow().query(), "pis");
            if last { break; }
        }
        // Wait for the ONE real Lookup notification without reducing Resize
        // or readiness. The reply is now published but untaken. Preserve FIFO.
        let mut owed = Vec::new();
        loop {
            let input = rx.next().await.expect("missing lookup publication");
            let ready = matches!(input, Input::WorkReady);
            assert!(ready || matches!(input, Input::Resize(_)), "unexpected lookup input");
            assert!(owed.len() < 64, "lookup FIFO bound exceeded");
            owed.push(input);
            if ready { break; }
        }
        assert!(label(&window, "Loading…") && !window.app.state().borrow().can_edit_query());
        focus_current_button(&window, "Back");
        key_turn(&window, &editor, &keys, Key::l, ctrl, false);
        assert!(label(&window, "Loading…"));
        // Nothing posted by refusal can hide behind the genuine notification.
        // Keep subsequently observed allocations AFTER that notification.
        only_ready_allocations(&mut rx, |input| owed.push(input));
        for input in owed { apply_settling_input(&mut window, input); }
        assert!(!window.app.state().borrow().can_edit_query());
        assert!(button(&window, "Search prefix: pisa").is_none());
        assert!(label(&window, "pisany") && label(&window, "Basa Pol"),
                "expected the selected article including its original section, not a search result");

        focus_current_button(&window, "Back");
        key_turn(&window, &editor, &keys, Key::l, ctrl, false);
        only_ready_allocations(&mut rx, |input| assert!(window.dispatch(input).unwrap()));
        let article_epoch = window.host.generation.get();
        let back = button(&window, "Back").expect("article Back");
        assert_eq!(back.action_target_value().unwrap().get::<u32>(), Some(back_id.0));
        assert_ne!(article_epoch, source_epoch);
        assert!(window.host.accepts(article_epoch, back_id));
        assert!(window.dispatch(source_back).unwrap());
        assert_eq!(window.host.generation.get(), article_epoch);
        assert!(!window.app.state().borrow().can_edit_query() && !WidgetExt::is_visible(&editor));
        assert!(label(&window, "pisany") && label(&window, "Basa Pol"));

        // First direct title lookup, no article trail: Back reveals the retained
        // Search page. No new Search job or readiness wait belongs on this leg.
        click(&mut window, &mut rx, "Back");
        assert!(window.app.state().borrow().can_edit_query());
        assert_eq!(window.app.state().borrow().query(), "pis");
        assert_eq!(window.editor.entry, editor);
        assert!(editor.is_mapped() && editor.is_sensitive() && editor.is_editable());
        assert!(window.editor.version.get() != 0 && window.editor.version.get() != old);
        assert_eq!(editor.text().as_str(), "pis");
        assert!(label(&window, "Search dictionary · Pol · Prefix: pis"));
        for name in ["pisany", "Search prefix: pisa"] {
            assert!(button(&window, name).is_some_and(|b| b.is_mapped()), "missing {name}");
        }
        assert!(!label(&window, "Basa Pol"));

        // Inspect only events ready now. In particular, restoring "pis" must
        // not have posted an Edit behind Back. Do not wait for future input.
        let mut allocations = 0;
        while let Some(item) = rx.next().now_or_never() {
            let input = item.expect("GTK input closed after Back");
            assert!(matches!(&input, Input::Resize(_)), "unexpected queued input after Back");
            assert!(allocations < 64, "post-Back allocation drain exceeded its bound");
            allocations += 1;
            assert!(window.dispatch(input).unwrap());
        }

        // Fresh synchronous decision after Back. There is no focus request
        // from the former Search publication to deliver or replay.
        focus_current_button(&window, "pisany");
        key_turn(&window, &editor, &keys, Key::l, ctrl, true);
        only_ready_allocations(&mut rx, |input| assert!(window.dispatch(input).unwrap()));
    });
}

#[test]
#[ignore = "requires admitted ABI-10 library, isolated XDG paths and an active GTK display"]
fn gtk_committed_edit_precedes_content_suspension_and_only_fresh_epoch_resumes() {
    // Same production FIFO as run(). Never wait for a rejected edit or for Silence.
    fn now(rx: &mut mpsc::UnboundedReceiver<Input>) -> Input {
        rx.next().now_or_never().flatten().expect("expected an already queued input")
    }
    fn work(window: &mut Desktop, rx: &mut mpsc::UnboundedReceiver<Input>) {
        // Only after an admitted, distinct positive search. Park for its real worker
        // notification without iterating the display's default context: a later real
        // allocation must not be substituted for one of our synthetic resize reports.
        let input = glib::MainContext::new().block_on(async {
            let deadline = Box::pin(glib::timeout_future(std::time::Duration::from_secs(15)));
            match futures_util::future::select(rx.next(), deadline).await {
                futures_util::future::Either::Left((Some(i), _)) => i,
                _ => panic!("no worker notification for admitted query"),
            }
        });
        assert!(matches!(input, Input::WorkReady), "unexpected input, including a setter echo");
        assert!(window.dispatch(input).unwrap());
    }

    let fixture = Fixture::copy("", "languages/ba118bf7fc9c1aedc1edb28a0aa86e0b43b681f222af6616e13c43be87815b06.wikblb");
    let (mut window, mut rx) = open(fixture.0.clone()).unwrap();
    let entry = window.editor.entry.clone();
    startup(&mut window, &mut rx, "cat");
    let tx = window.host.tx.clone();
    let full = window.host.metrics;
    let zero = WindowMetrics::new(full.width, 0);
    let old = window.editor.version.get();
    assert!(full.width > 0 && full.height > 0 && old != 0 && entry.is_editable());
    let parent = entry.parent().unwrap();

    // GtkEditable's committed changed signal is real; only the following metrics
    // report is synthetic. No compositor resize, key injection or IME claim.
    entry.set_text("page00");
    post(&tx, Input::Resize(zero));
    let edit = now(&mut rx);
    assert!(matches!(&edit, Input::Edit(v, _, s) if *v == old && s == "page00"));
    assert!(window.dispatch(edit).unwrap());
    assert_eq!(window.app.state().borrow().query(), "page00");
    let resize = now(&mut rx);
    assert!(matches!(resize, Input::Resize(m) if m == zero));
    assert!(window.dispatch(resize).unwrap());
    assert_eq!(window.editor.version.get(), 0);
    assert_eq!(window.editor.entry, entry);
    assert_eq!(entry.parent().unwrap(), parent);
    assert!(WidgetExt::is_visible(&entry) && entry.is_mapped() && entry.height() > 0);
    assert!(!entry.is_editable() && !entry.is_sensitive());
    work(&mut window, &mut rx); // Resize is itself allowed to drain an already published reply.

    // A real programmatic GTK changed notification on a suspended buffer is
    // not a user edit. Model replacement below is explicit, not via GtkEditable.
    entry.set_text("suspended-native-only");
    assert_eq!(entry.text().as_str(), "suspended-native-only");
    // Independently challenge dispatch: even a supplied zero ticket cannot
    // submit while the scalar version is zero and Search still owns the model.
    assert!(window.app.state().borrow().can_edit_query());
    post(&tx, Input::Edit(0, 0, "zero-ticket".into()));
    let blocked = now(&mut rx);
    assert!(matches!(&blocked, Input::Edit(0, 0, s) if s == "zero-ticket"), "native edit posted while suspended");
    assert!(window.dispatch(blocked).unwrap());
    assert_eq!(window.app.state().borrow().query(), "page00");
    let changes = window.app.state().borrow_mut().set_query("page001".into());
    assert!(!changes.is_empty());
    window.app.invalidate(changes);
    window.app.flush(&mut window.host).unwrap();
    work(&mut window, &mut rx);
    // No Resize or subsequent user input could have drained THIS second reply.
    // A second data-free readiness poll must have nothing to consume.
    assert!(wikidict::update(&mut window.app.state().borrow_mut(),
        AppEvent::Action(wikidict::WORK_READY)).is_empty());
    assert_eq!(window.app.state().borrow().query(), "page001");
    assert_eq!(window.editor.version.get(), 0);
    entry.set_text("not-the-restored-query");
    post(&tx, Input::Resize(full));
    let regain = now(&mut rx);
    assert!(matches!(regain, Input::Resize(m) if m == full), "suspended change posted input");
    assert!(window.dispatch(regain).unwrap());
    let fresh = window.editor.version.get();
    assert!(fresh != 0 && fresh != old);
    assert_eq!(window.editor.entry, entry);
    assert_eq!(entry.parent().unwrap(), parent);
    assert!(entry.is_mapped() && entry.is_sensitive() && entry.is_editable());
    assert_eq!(entry.text().as_str(), "page001");

    // Labeled stale captured signal, not another live GTK mutation. Post it
    // AHEAD of a real fresh signal. Deliberately distinct text makes both the
    // stale decline and the fresh acceptance observable, without a denied job.
    post(&tx, Input::Edit(old, 0, "retired-edit".into()));
    entry.delete_text(6, 7); // page001 -> page00
    let stale = now(&mut rx);
    assert!(matches!(&stale, Input::Edit(v, _, s) if *v == old && s == "retired-edit"), "regain posted input");
    assert!(window.dispatch(stale).unwrap());
    assert_eq!(window.app.state().borrow().query(), "page001");
    let edit = now(&mut rx);
    assert!(matches!(&edit, Input::Edit(v, _, s) if *v == fresh && s == "page00"));
    assert!(window.dispatch(edit).unwrap());
    assert_eq!(window.app.state().borrow().query(), "page00");
    work(&mut window, &mut rx);
    assert!(button(&window, "page002").is_some());

    post(&tx, Input::Close);
    post(&tx, Input::Edit(fresh, 0, "after-close".into()));
    let close = now(&mut rx);
    assert!(matches!(close, Input::Close) && !window.dispatch(close).unwrap());
    assert_eq!(window.editor.version.get(), 0);
    // Production breaks here: inspect FIFO evidence, never dispatch past Close.
    assert!(matches!(now(&mut rx), Input::Edit(v, _, s) if v == fresh && s == "after-close"));
    assert_eq!(window.app.state().borrow().query(), "page00");
}
