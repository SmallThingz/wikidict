use std::{ffi::OsString, path::PathBuf, process::ExitCode};

#[cfg(target_os = "linux")]
use {
    native_ui::{
        IPoint,
        app::{App, AppChanges, AppEvent, Frame, WindowMetrics},
        dsl::{ActionId, TextField, vertical_scroll::ScrollCommand},
        qt::Application,
    },
    shell::Shell,
    std::cell::RefCell,
    widgets::Widgets,
};

#[cfg(target_os = "linux")]
mod shell;
#[cfg(target_os = "linux")]
mod widgets;

#[cfg(target_os = "linux")]
pub(crate) enum Event {
    Resize(WindowMetrics),
    Scroll(u64, ScrollCommand, IPoint),
    Action(u64, ActionId),
    Edit(u64, String),
    EditorRecheck,
    WorkReady,
    Close,
}

const USAGE: &str = "Usage: wikidict-qt [--] EDITION_DIRECTORY";

fn edition(args: impl IntoIterator<Item = OsString>) -> Result<Option<PathBuf>, &'static str> {
    let mut args = args.into_iter();
    let first = args.next().ok_or("an installed edition directory is required")?;
    let path = if first == "--" {
        args.next().ok_or("expected an edition directory after --")?
    } else if first == "--help" || first == "-h" {
        return if args.next().is_none() {
            Ok(None)
        } else {
            Err("unexpected arguments after help")
        };
    } else if first.as_encoded_bytes().starts_with(b"-") {
        return Err("unknown option; use -- before a path starting with -");
    } else {
        first
    };
    if args.next().is_some() {
        return Err("expected exactly one edition directory");
    }
    if path.to_str().is_none_or(str::is_empty) {
        return Err("the dictionary reader requires a nonempty UTF-8 edition path");
    }
    Ok(Some(path.into()))
}

#[cfg(target_os = "linux")]
type Model = RefCell<wikidict::WikiDict>;

#[cfg(target_os = "linux")]
fn reduce(state: &mut Model, event: AppEvent) -> AppChanges {
    wikidict::update(state.get_mut(), event)
}

#[cfg(target_os = "linux")]
fn draw(state: &Model, frame: Frame<'_, Widgets<'_, '_>>) -> Result<(), String> {
    wikidict::strict_view(&state.borrow(), frame)
}

#[cfg(target_os = "linux")]
fn run(edition: PathBuf) -> Result<(), String> {
    let application = Application::new().map_err(|error| error.to_string())?;
    // Construction refuses unless Qt dispatched the GLib fd probe on this thread.
    let shell = Shell::new(&application)?;
    let mut widgets = Widgets::new(&application, &shell);
    let mut app = App::new(
        RefCell::new(wikidict::WikiDict::open(edition, shell.worker_wake())),
        reduce,
        draw,
    );

    let result = (|| {
        // Open through the shared reducer using exactly the area available to the tree.
        let mut size = widgets.resize(shell.metrics());
        app.open(size, &mut widgets)?;
        shell.show();

        'events: while let Some(event) = shell.next_event() {
            let handled = 'dispatch: {
                match event {
                    Event::Close => break 'events,
                    Event::Resize(whole) => {
                        let next = widgets.resize(whole);
                        if next == size {
                            break 'dispatch false;
                        }
                        size = next;
                        app.resize(size, &mut widgets)?;
                    }
                    Event::Action(epoch, id)
                        if id != wikidict::WORK_READY && widgets.accepts_action(epoch, id) =>
                    {
                        app.action(id, &mut widgets)?;
                    }
                    Event::Edit(epoch, text)
                        if widgets.accepts_edit(epoch) && app.state().borrow().can_edit_query() =>
                    {
                        let changes = {
                            let mut state = app.state().borrow_mut();
                            let changes = state.set_query(text);
                            widgets.acknowledge_edit(state.query());
                            changes
                        };
                        app.invalidate(changes);
                        app.flush(&mut widgets)?;
                    }
                    Event::Scroll(epoch, command, point) => {
                        let Some(point) = widgets.scroll_point(epoch, point) else {
                            break 'dispatch false;
                        };
                        if wikidict::strict_refusal(&app.state().borrow()) {
                            break 'dispatch false;
                        }
                        app.scroll(command, Some(point), &mut widgets)?;
                    }
                    Event::WorkReady => {
                        // App::action suppresses input at zero extent. A real mailbox
                        // receipt must still reach the reducer; App defers its frame.
                        let changes = wikidict::update(
                            &mut app.state().borrow_mut(),
                            AppEvent::Action(wikidict::WORK_READY),
                        );
                        app.invalidate(changes);
                        app.flush(&mut widgets)?;
                    }
                    Event::EditorRecheck => {
                        widgets.took_editor_recheck();
                        break 'dispatch false;
                    }
                    Event::Action(..) | Event::Edit(..) => break 'dispatch false,
                }
                true
            };
            // Even an ignored FIFO input may follow a silent composition end.
            // It authorizes no action; only reconcile an outstanding editor bind.
            if !handled && !widgets.editor_waiting() { continue; }
            let state = app.state().borrow();
            let edit = size.width != 0 && size.height != 0 && state.can_edit_query();
            widgets.bind_editor(edit.then(|| TextField::new(state.query(), wikidict::SEARCH_LABEL)))?;
        }
        shell.check_dispatch()
    })();

    shell.set_generation(0);
    app.close();
    let retired = app.state().borrow_mut().take_retired_reader();
    drop(widgets);
    drop(shell);
    drop(application);
    drop(app);
    let joined = if retired.is_some_and(|reader| reader.join().is_err()) {
        Err("dictionary reader thread panicked".to_owned())
    } else {
        Ok(())
    };
    result.and(joined)
}

#[cfg(not(target_os = "linux"))]
fn run(_: PathBuf) -> Result<(), String> {
    Err("this Qt host requires Linux".to_owned())
}

fn main() -> ExitCode {
    let path = match edition(std::env::args_os().skip(1)) {
        Ok(Some(path)) => path,
        Ok(None) => {
            println!("{USAGE}");
            return ExitCode::SUCCESS;
        }
        Err(error) => {
            eprintln!("{error}\n{USAGE}");
            return ExitCode::from(2);
        }
    };
    match run(path) {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("wikidict-qt: {error}");
            ExitCode::FAILURE
        }
    }
}
