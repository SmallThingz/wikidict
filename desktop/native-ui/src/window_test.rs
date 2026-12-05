// Display-dependent on purpose: this exercises the production GTK dispatcher,
// not a substitute AppHost. Run only under the admitted isolated GUI harness.
use super::*;
use futures_util::FutureExt;
use std::{fs, path::Path};

struct Fixture(PathBuf);

impl Fixture {
    fn copy() -> Self {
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
        let source = repo.join("desktop/tests/fixtures");
        fs::create_dir(fixture.0.join("languages")).unwrap();
        for name in [
            "languages.tsv",
            "languages/ba118bf7fc9c1aedc1edb28a0aa86e0b43b681f222af6616e13c43be87815b06.wikblb",
        ] {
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
    let button = button(window, caption).expect(caption);
    let expected = ActionId(button.action_target_value().unwrap().get::<u32>().unwrap());
    assert!(window.window.is_active() && button.is_mapped(), "isolated window must have focus");
    button.emit_clicked();
    while let Some(Some(input)) = rx.next().now_or_never() {
        let clicked = matches!(input, Input::Action(g, id) if id == expected && window.host.accepts(g, id));
        assert!(window.dispatch(input).unwrap());
        if clicked { return; }
    }
    panic!("{caption:?} did not emit a current native action");
}

async fn settled(window: &mut Desktop, rx: &mut mpsc::UnboundedReceiver<Input>) {
    loop {
        let input = rx.next().await.expect("reader/GTK event channel closed");
        let ready = matches!(input, Input::WorkReady);
        if ready {
            // A PRIVATE reply may only be delivered out-of-band, not by a
            // native button, even if that button carries the current generation.
            let generation = window.host.generation.get();
            assert!(window.dispatch(Input::Action(generation, wikidict::WORK_READY)).unwrap());
            assert_eq!(window.host.generation.get(), generation);
        }
        assert!(window.dispatch(input).unwrap(), "unexpected close");
        if ready && !label(window, "Loading…") { return; }
    }
}

#[test]
#[ignore = "requires admitted ABI-10 library, isolated XDG paths and an active GTK display"]
fn gtk_edit_filters_real_edition_and_button_opens_compiled_article() {
    let fixture = Fixture::copy();
    let (mut window, mut rx) = open(fixture.0.clone()).unwrap();
    glib::MainContext::default().block_on(async {
        settled(&mut window, &mut rx).await; // catalog -> sole heading -> first result page
        assert!(button(&window, "cat").is_some());
        let editor = window.editor.entry.clone();
        assert!(WidgetExt::is_visible(&editor));
        editor.set_text("見つからない");
        settled(&mut window, &mut rx).await;
        assert_eq!(window.app.state().borrow().query(), "見つからない");
        assert!(button(&window, "cat").is_none());
        assert!(label(&window, "No matching entries."));

        editor.set_text("page00");
        settled(&mut window, &mut rx).await;
        assert_eq!(window.editor.entry, editor);
        assert!(button(&window, "page001").is_some());
        let back = button(&window, "Back").unwrap().action_target_value().unwrap();
        let stale_back = Input::Action(window.host.generation.get(), ActionId(back.get::<u32>().unwrap()));
        click(&mut window, &mut rx, "page002");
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
    });
}
