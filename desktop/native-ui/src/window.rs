// The stock gtk::run has no text-edit event or external wake hook. Embed its
// typed App and GTK widget target; the shared app still owns every reader route.
use futures_channel::mpsc::{self, UnboundedSender};
use futures_util::StreamExt;
use gtk4::{glib, prelude::*};
use native_ui::{
    Backend, IPoint,
    app::{App, AppChanges, AppEvent, AppHost, Frame, WindowMetrics},
    dsl::{ActionId, Node, TextField, vertical_scroll::ScrollCommand},
    gtk::GtkTarget,
};
use std::{cell::{Cell, RefCell}, path::PathBuf, rc::Rc};

enum Input {
    Resize(WindowMetrics),
    Action(u64, ActionId),
    Edit(u64, String),
    Scroll(u64, ScrollCommand, Option<IPoint>),
    WorkReady,
    Close,
}

type Sender = UnboundedSender<Input>;
type MountError = native_ui::RenderError<native_ui::gtk::Error>;

fn post(tx: &Sender, event: Input) {
    // A late worker notification after the window has closed is not an error.
    let _ = tx.unbounded_send(event);
}

struct WidgetHost {
    area: gtk4::Overlay,
    mounted: Option<gtk4::Fixed>,
    generation: Rc<Cell<u64>>,
    metrics: WindowMetrics,
    tx: Sender,
}

fn find<T: IsA<gtk4::Widget>>(root: &gtk4::Widget, matches: &impl Fn(&T) -> bool) -> Option<T> {
    if let Some(widget) = root.downcast_ref::<T>().filter(|w| matches(w)) {
        return Some(widget.clone());
    }
    let mut child = root.first_child();
    while let Some(widget) = child {
        if let Some(found) = find(&widget, matches) {
            return Some(found);
        }
        child = widget.next_sibling();
    }
    None
}

fn focused_action(previous: &gtk4::Fixed) -> Option<(glib::Variant, glib::GString)> {
    let window = previous.root()?.downcast::<gtk4::Window>().ok()?;
    let button = GtkWindowExt::focus(&window)?.downcast::<gtk4::Button>().ok()?;
    if !button.is_ancestor(previous) {
        return None;
    }
    Some((button.action_target_value()?, button.label()?))
}

impl WidgetHost {
    fn accepts(&self, generation: u64, id: ActionId) -> bool {
        if self.generation.get() != generation || id == wikidict::WORK_READY {
            return false;
        }
        // The native-ui GTK action group also accepts direct u32 requests.
        // Resolve only an enabled, mapped control in this mounted widget tree.
        self.mounted.as_ref().is_some_and(|root| {
            find(root.upcast_ref(), &|b: &gtk4::Button| {
                b.is_mapped() && b.is_sensitive()
                    && b.action_target_value().and_then(|v| v.get::<u32>()) == Some(id.0)
            }).is_some()
        })
    }
}

impl AppHost for WidgetHost {
    type Error = MountError;

    fn present(&mut self, root: &Node<'_>) -> Result<(), Self::Error> {
        let extent = self.metrics.bounds();
        let generation = self.generation.get() + 1;
        let tx = self.tx.clone();
        let target = GtkTarget::new(extent.right, extent.bottom)
            .on_action(move |id| post(&tx, Input::Action(generation, id)));
        let next = Backend::Gtk4.render_to(root, target)?;
        let focus = self.mounted.as_ref().and_then(focused_action);
        if let Some(previous) = self.mounted.take() {
            self.area.remove_overlay(&previous);
        }
        self.area.add_overlay(&next);
        self.area.set_measure_overlay(&next, false);
        self.area.set_clip_overlay(&next, true);
        self.generation.set(generation);
        if let Some((action, label)) = focus
            && let Some(button) = find(next.upcast_ref(), &|button: &gtk4::Button| {
                button.is_mapped() && button.is_sensitive() && button.action_target_value().as_ref() == Some(&action)
                    && button.label().as_ref() == Some(&label)
            })
        {
            button.grab_focus();
        }
        self.mounted = Some(next);
        Ok(())
    }
}

// GtkEntry owns native selection, caret and IME composition. It stays mounted
// outside the results subtree; model notifications must not echo edits to GTK.
struct Editor {
    entry: gtk4::Entry,
    changed: glib::SignalHandlerId,
    version: Rc<Cell<u64>>,
    shown: bool,
    accepted: String,
}

impl Editor {
    fn new(tx: Sender) -> Self {
        let entry = gtk4::Entry::new();
        WidgetExt::set_visible(&entry, false);
        let version = Rc::new(Cell::new(0u64));
        let current = version.clone();
        let changed = entry.connect_changed(move |entry| {
            // Snapshot the committed edit at its position in the input queue.
            // A subsequent keystroke must not reorder it past another action.
            post(&tx, Input::Edit(current.get(), entry.text().to_string()));
        });
        Self { entry, changed, version, shown: false, accepted: String::new() }
    }

    fn bind(&mut self, field: Option<TextField<'_>>) {
        let visible = field.is_some();
        let changed_route = visible != self.shown;
        if changed_route {
            self.version.set(self.version.get() + 1);
            self.shown = visible;
            if let Some(field) = field {
                self.entry.set_placeholder_text(Some(field.accessible_name));
                self.entry.update_property(&[gtk4::accessible::Property::Label(field.accessible_name)]);
                self.entry.set_sensitive(field.enabled);
                self.entry.set_editable(!field.read_only);
            }
            WidgetExt::set_visible(&self.entry, visible);
        }
        let Some(field) = field else { return };
        if changed_route || self.accepted != field.value {
            self.accepted.clear();
            self.accepted.push_str(field.value);
            // The owner changed the accepted query. Leave an identical native
            // draft (and its caret/IME state) alone. Never echo a bind as input.
            self.version.set(self.version.get() + 1);
            if self.entry.text().as_str() != field.value {
                self.entry.block_signal(&self.changed);
                self.entry.set_text(field.value);
                self.entry.unblock_signal(&self.changed);
            }
        }
    }
}

type Model = RefCell<wikidict::WikiDict>;
type Reduce = fn(&mut Model, AppEvent) -> AppChanges;
type View = fn(&Model, Frame<'_, WidgetHost>) -> Result<(), MountError>;

fn reduce(state: &mut Model, event: AppEvent) -> AppChanges {
    wikidict::update(state.get_mut(), event)
}

fn view(state: &Model, frame: Frame<'_, WidgetHost>) -> Result<(), MountError> {
    wikidict::view(&state.borrow(), frame)
}

struct Desktop {
    app: App<Model, Reduce, View>,
    editor: Editor,
    host: WidgetHost,
    window: gtk4::Window,
}

// GTK reports wheel positions relative to the native surface, not the
// declaration viewport (which begins below the retained editor).
fn wheel_position(scroll: &gtk4::EventControllerScroll) -> Option<IPoint> {
    let viewport = scroll.widget()?;
    let native = viewport.native()?;
    let surface = native.surface()?;
    let event = scroll.current_event()?;
    if event.surface().as_ref() != Some(&surface) {
        return None;
    }
    let (x, y) = event.position().or_else(|| {
        let (x, y, _) = surface.device_position(&event.seat()?.pointer()?)?;
        Some((x, y))
    })?;
    let (tx, ty) = native.surface_transform();
    let owner = native.dynamic_cast::<gtk4::Widget>().ok()?;
    #[allow(deprecated)] // GTK 4.10 compatible, double-precision coordinates
    let (x, y) = owner.translate_coordinates(&viewport, x + tx, y + ty)?;
    (x >= 0.0 && x < f64::from(viewport.width()) && y >= 0.0 && y < f64::from(viewport.height()))
        .then(|| IPoint::new(x as i32, y as i32))
}

fn unmodified(mods: gtk4::gdk::ModifierType) -> bool {
    use gtk4::gdk::ModifierType as M;
    !mods.intersects(M::SHIFT_MASK | M::CONTROL_MASK | M::ALT_MASK | M::SUPER_MASK | M::META_MASK | M::HYPER_MASK)
}

fn open(edition: PathBuf) -> Result<(Desktop, mpsc::UnboundedReceiver<Input>), glib::BoolError> {
    gtk4::init()?;
    let (tx, rx) = mpsc::unbounded();
    let editor = Editor::new(tx.clone());
    let window = gtk4::Window::builder()
        .title("WikiDict")
        .default_width(800)
        .default_height(600)
        .build();
    let column = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
    column.append(&editor.entry);
    let area = gtk4::Overlay::new();
    area.set_vexpand(true);
    // Only the freely allocated area determines viewport size. A wide/long
    // declaration in the old tree cannot impose a minimum on the next frame.
    let viewport = gtk4::DrawingArea::new();
    area.set_child(Some(&viewport));
    column.append(&area);
    window.set_child(Some(&column));
    let sizes = tx.clone();
    viewport.connect_resize(move |_, w, h| {
        post(&sizes, Input::Resize(WindowMetrics::new(w.max(0) as u32, h.max(0) as u32)));
    });

    let generation = Rc::new(Cell::new(0));
    let key_generation = generation.clone();
    let keys = gtk4::EventControllerKey::new();
    let pages = tx.clone();
    keys.connect_key_pressed(move |_, key, _, modifiers| {
        use gtk4::gdk::Key;
        let page = match key {
            Key::Page_Up | Key::KP_Page_Up => ScrollCommand::PageUp,
            Key::Page_Down | Key::KP_Page_Down => ScrollCommand::PageDown,
            _ => return glib::Propagation::Proceed,
        };
        if unmodified(modifiers) {
            post(&pages, Input::Scroll(key_generation.get(), page, None));
            glib::Propagation::Stop
        } else {
            glib::Propagation::Proceed
        }
    });
    window.add_controller(keys);
    let wheel = gtk4::EventControllerScroll::new(
        gtk4::EventControllerScrollFlags::VERTICAL | gtk4::EventControllerScrollFlags::DISCRETE,
    );
    let wheels = tx.clone();
    let wheel_generation = generation.clone();
    wheel.connect_scroll(move |controller, _, dy| {
        if unmodified(controller.current_event_state()) && dy.fract() == 0.0 && dy != 0.0
            && let Some(point) = wheel_position(controller)
        {
            post(&wheels, Input::Scroll(wheel_generation.get(), ScrollCommand::WheelSteps(dy as i32), Some(point)));
            glib::Propagation::Stop
        } else {
            glib::Propagation::Proceed
        }
    });
    area.add_controller(wheel);
    let closing = tx.clone();
    window.connect_close_request(move |_| {
        post(&closing, Input::Close);
        glib::Propagation::Stop
    });
    let destroyed = tx.clone();
    window.connect_unrealize(move |_| post(&destroyed, Input::Close));

    let worker = tx.clone();
    let model = wikidict::WikiDict::open(edition, move || post(&worker, Input::WorkReady));
    let app = App::new(RefCell::new(model), reduce as Reduce, view as View);
    let host = WidgetHost {
        area,
        mounted: None,
        generation,
        metrics: WindowMetrics::new(0, 0),
        tx,
    };
    window.present();
    Ok((Desktop { app, editor, host, window }, rx))
}

impl Desktop {
    fn dispatch(&mut self, input: Input) -> Result<bool, MountError> {
        let Self { app, editor, host, .. } = self;
        match input {
            Input::Resize(metrics) => {
                host.metrics = metrics;
                // First real allocation opens the model; subsequent calls resize.
                app.open(metrics, host)?;
            }
            Input::Action(generation, id) if host.accepts(generation, id) => {
                app.action(id, host)?;
            }
            Input::Edit(version, text)
                if editor.version.get() == version && app.state().borrow().can_edit_query() =>
            {
                let changes = app.state().borrow_mut().set_query(text);
                // Acceptance acknowledges this signal, not a later live draft.
                editor.accepted.clear();
                editor.accepted.push_str(app.state().borrow().query());
                app.invalidate(changes);
                app.flush(host)?;
            }
            Input::WorkReady => {
                // A completion is not widget input. App::action drops user
                // input at zero extent, but the real reply must still be drained.
                let changes = wikidict::update(
                    &mut app.state().borrow_mut(), AppEvent::Action(wikidict::WORK_READY),
                );
                app.invalidate(changes);
                app.flush(host)?;
            }
            Input::Scroll(generation, command, position) if generation == host.generation.get() => {
                app.scroll(command, position, host)?;
            }
            Input::Close => return Ok(false),
            Input::Action(..) | Input::Edit(..) | Input::Scroll(..) => return Ok(true),
        }
        let model = app.state().borrow();
        editor.bind(model.can_edit_query().then(|| TextField::new(model.query(), wikidict::SEARCH_LABEL)));
        Ok(true)
    }
}

impl Drop for Desktop {
    fn drop(&mut self) {
        self.app.close();
        self.window.destroy();
        // After the window is gone, allow an in-flight index write and the
        // thread-confined libdictffi handle to finish before process exit.
        if let Some(reader) = self.app.state().borrow_mut().take_retired_reader()
            && reader.join().is_err()
        {
            eprintln!("wikidict-native-desktop: dictionary reader thread panicked");
        }
    }
}

pub(super) fn run(edition: PathBuf) -> Result<(), Box<dyn std::error::Error>> {
    let (mut desktop, mut rx) = open(edition)?;
    glib::MainContext::default().block_on(async {
        while let Some(input) = rx.next().await {
            if !desktop.dispatch(input)? {
                break;
            }
        }
        Ok::<(), MountError>(())
    })?;
    Ok(())
}

#[cfg(test)]
#[path = "window_test.rs"]
mod tests;
