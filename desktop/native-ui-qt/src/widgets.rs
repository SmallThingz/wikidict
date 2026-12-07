//! GUI-thread adapter for the shared WikiDict scene and its separate query editor.
use crate::{Event, shell::Shell};
use native_ui::{
    Backend, IPoint, IRect,
    app::{AppHost, WindowMetrics},
    dsl::{ActionId, Content, Node, TextField, TextFieldChange, TextFieldDeclaration},
    qt::{Application, QtTarget, QtTextField, QtTree},
};
use native_ui_qt_sys as ffi;
use std::{cell::Cell, ptr::NonNull, rc::Rc};

mod editor_route;
use editor_route::EditRoute;

const EDITOR_BAND: u32 = 40;
// A destination local to the typed editor. Never dispatched as an App action.
const EDIT_QUERY: ActionId = ActionId(0);

type Activate = Box<dyn Fn(ActionId)>;
type Edit = Box<dyn for<'a> Fn(TextFieldChange<'a>)>;

struct Routes {
    post: Rc<dyn Fn(Event)>,
    scene: Cell<u64>,
}

struct Editor<'app> {
    field: QtTextField<'app, Edit>,
    // Unique to this QLineEdit. Only an explicit native revision barrier may
    // rearm the same control after revocation; another control never uses it.
    route: Rc<EditRoute>,
    shown: bool,
    // This is the reducer's last accepted proposal, NOT the current Qt draft.
    accepted: String,
    name: Box<str>,
    enabled: bool,
    read_only: bool,
}

pub(crate) struct Widgets<'s, 'app> {
    app: &'app Application,
    shell: &'s Shell<'app>,
    routes: Rc<Routes>,
    tree: Option<QtTree<'app, Activate>>,
    editor: Option<Editor<'app>>,
    actions: Vec<ActionId>,
    whole: WindowMetrics,
    last_epoch: u64,
}

// QtTarget accepts a programmatic click even for a fully clipped button.
// The host owns the tree exclusively and does not reparent/hide individual
// children. This is not an attestation against external native mutations.
// Retain only enabled actions inside every ancestor's clip, not the Node or
// borrowed labels. Called after render_to has validated the Qt geometry.
fn collect_actions(node: &Node<'_>, clip: IRect, actions: &mut Vec<ActionId>) {
    let Some(visible) = clip.intersect(&node.bounds) else { return };
    match node.content {
        Content::Button { enabled: true, action, .. } if action != wikidict::WORK_READY => {
            actions.push(action);
        }
        Content::Frame { children } | Content::PassThroughFrame { children } => {
            let local = IRect::new(
                visible.left - node.bounds.left, visible.top - node.bounds.top,
                visible.right - node.bounds.left, visible.bottom - node.bounds.top,
            );
            for child in children {
                collect_actions(child, local, actions);
            }
        }
        _ => {}
    }
}

impl<'s, 'app> Widgets<'s, 'app> {
    pub(crate) fn new(app: &'app Application, shell: &'s Shell<'app>) -> Self {
        Self {
            app,
            shell,
            routes: Rc::new(Routes {
                post: shell.sender(), scene: Cell::new(0),
            }),
            tree: None, editor: None, actions: Vec::new(),
            whole: WindowMetrics::new(0, 0), last_epoch: 0,
        }
    }

    fn viewport(&self) -> WindowMetrics {
        WindowMetrics { height: self.whole.height.saturating_sub(EDITOR_BAND), ..self.whole }
    }

    fn fresh_epoch(&mut self) -> Result<u64, String> {
        self.last_epoch = self.last_epoch.checked_add(1).ok_or("Qt publication epoch exhausted")?;
        Ok(self.last_epoch)
    }

    fn disarm_scene(&mut self) {
        self.routes.scene.set(0);
        self.shell.set_generation(0);
        self.actions.clear();
    }

    pub(crate) fn resize(&mut self, whole: WindowMetrics) -> WindowMetrics {
        if whole != self.whole {
            self.disarm_scene();
            self.whole = whole;
            let bounds = self.viewport().bounds();
            if bounds.is_empty() {
                self.hide_editor();
            } else if let Some(editor) = &self.editor {
                // SAFETY: field and shell are live on this GUI thread. Changing
                // geometry does not replace the retained editor or its draft.
                unsafe { ffi::widget_geometry(editor.field.as_ptr().cast().as_ptr(),
                    0, 0, bounds.width(), EDITOR_BAND as i32) };
            }
            self.tree = None;
        }
        self.viewport()
    }

    fn mounted(&self, widget: NonNull<ffi::Widget>) -> bool {
        let window = self.shell.window();
        // SAFETY: callers borrow a live Rust-owned QtTree or QtTextField. The
        // borrowed shell outlives both; its native parent is not delete-on-close.
        unsafe {
            ffi::widget_is_ancestor(window.as_ptr(), widget.as_ptr())
                && ffi::widget_is_visible(widget.as_ptr()) && ffi::widget_is_enabled(widget.as_ptr())
        }
    }

    fn current_scene(&self, epoch: u64) -> bool {
        epoch != 0 && self.routes.scene.get() == epoch
            && self.shell.metrics() == self.whole
            && self.tree.as_ref().is_some_and(|tree| self.mounted(tree.as_ptr().cast()))
    }

    pub(crate) fn accepts_action(&self, epoch: u64, id: ActionId) -> bool {
        self.current_scene(epoch) && id != wikidict::WORK_READY && self.actions.contains(&id)
    }

    pub(crate) fn scroll_point(&self, epoch: u64, window: IPoint) -> Option<IPoint> {
        if !self.current_scene(epoch) { return None }
        let y = window.y.checked_sub(EDITOR_BAND as i32)?;
        self.viewport().bounds().contains(window.x, y).then(|| IPoint::new(window.x, y))
    }

    pub(crate) fn accepts_edit(&self, epoch: u64) -> bool {
        // A committed edit precedes a later real Resize in the FIFO. The
        // scene's current epoch/physical dimensions are not its edit route.
        epoch != 0 && !self.viewport().bounds().is_empty()
            && self.editor.as_ref().is_some_and(|e| e.route.live() == epoch
                && e.shown && e.enabled && !e.read_only && self.mounted(e.field.as_ptr().cast()))
    }

    pub(crate) fn reset_editor(&mut self) {
        if let Some(e) = &self.editor { e.route.retire(); }
    }

    pub(crate) fn editor_waiting(&self) -> bool {
        self.editor.as_ref().is_some_and(|e| e.route.waiting())
    }

    pub(crate) fn took_editor_recheck(&self) {
        if let Some(e) = &self.editor { e.route.took_recheck(); }
    }

    fn hide_editor(&mut self) {
        self.reset_editor();
        if let Some(e) = &mut self.editor && e.shown {
            e.shown = false;
            // SAFETY: the shell outlives this handle. Disarm before focusOut.
            unsafe { ffi::widget_hide(e.field.as_ptr().cast().as_ptr()) };
        }
    }

    pub(crate) fn acknowledge_edit(&mut self, accepted: &str) {
        if let Some(editor) = &mut self.editor && editor.accepted != accepted {
            editor.accepted.clear();
            editor.accepted.push_str(accepted);
        }
    }

    pub(crate) fn bind_editor(&mut self, field: Option<TextField<'_>>) -> Result<(), String> {
        // Qt may already have latched close while earlier FIFO inputs drain.
        if self.shell.stopped() {
            self.reset_editor();
            return Ok(());
        }
        let Some(field) = field.filter(|_| !self.viewport().bounds().is_empty()) else {
            self.hide_editor();
            return Ok(());
        };
        if let Some(e) = &self.editor
            && e.route.live() != 0 && e.accepted == field.value && e.name.as_ref() == field.accessible_name
            && e.enabled == field.enabled && e.read_only == field.read_only
            && !field.invalid && field.direction == Default::default()
        {
            // No owner projection on an echo: a later committed edit or
            // a native preedit may already be present.
            return Ok(());
        }

        // Re-read ONLY the current declaration at each real opportunity. Do
        // not cache a desired value or let an A→B→A compare rearm a retired route.
        if let Some(e) = &self.editor && !e.route.ready_to_bind(|| {
            // SAFETY: the retained widget is live on this exclusive GUI thread.
            unsafe { ffi::line_edit_composing(e.field.as_ptr().cast::<ffi::Widget>().as_ptr()) }
        }) {
            return Ok(()); // leave the widget, draft and composition untouched
        }
        let epoch = self.fresh_epoch()?;
        let declaration = TextFieldDeclaration { action: EDIT_QUERY, field };
        if let Some(e) = &mut self.editor {
            let widget = e.field.as_ptr().cast::<ffi::Widget>();
            // Outside composition explicit bind advances the native revision
            // even for equal text. Old deferred captures cannot cross rearm.
            e.field.bind(&declaration).map_err(|err| err.to_string())?;
            if !e.shown {
                unsafe { ffi::widget_show(widget.as_ptr()) };
                e.shown = true;
            }
            if e.accepted != field.value {
                e.accepted.clear();
                e.accepted.push_str(field.value);
            }
            if e.name.as_ref() != field.accessible_name { e.name = field.accessible_name.into(); }
            e.enabled = field.enabled;
            e.read_only = field.read_only;
            e.route.publish(epoch);
            return Ok(());
        }

        let route = Rc::new(EditRoute::default());
        let token = route.clone();
        let post = self.routes.post.clone();
        let edit: Edit = Box::new(move |change| token.change(change, post.as_ref()));
        let control = QtTextField::new(self.app, &declaration, edit).map_err(|err| err.to_string())?;
        let widget = control.as_ptr().cast::<ffi::Widget>();
        let parent = self.shell.window();
        // SAFETY: this Rust-owned editor is reparented exactly once, to the
        // stable shell, never to a replaceable scene tree. No nested Qt pump.
        unsafe {
            ffi::app_reparent(widget.as_ptr(), parent.as_ptr());
            ffi::widget_geometry(widget.as_ptr(), 0, 0, self.viewport().bounds().width(), EDITOR_BAND as i32);
            ffi::widget_show(widget.as_ptr());
        }
        route.publish(epoch);
        self.editor = Some(Editor {
            field: control, route, shown: true, accepted: field.value.to_owned(),
            name: field.accessible_name.into(), enabled: field.enabled, read_only: field.read_only,
        });
        Ok(())
    }

    fn mount(&mut self, root: &Node<'_>) -> Result<(), String> {
        let bounds = self.viewport().bounds();
        if bounds.is_empty() { return Err("Qt scene has no drawable viewport".into()) }
        let epoch = self.fresh_epoch()?;
        let routes = self.routes.clone();
        let activate: Activate = Box::new(move |id| {
            if routes.scene.get() == epoch && id != wikidict::WORK_READY {
                (routes.post)(Event::Action(epoch, id));
            }
        });
        let target = QtTarget::new(self.app, bounds.width(), bounds.height()).on_action(activate);
        let tree = Backend::QtWidgets.render_to(root, target).map_err(|err| err.to_string())?;
        collect_actions(root, bounds, &mut self.actions);
        let widget = tree.as_ptr().cast::<ffi::Widget>();
        let parent = self.shell.window();
        // SAFETY: both widgets are owned on this thread. Parenting the
        // unshown viewport before show prevents an extra top-level window.
        unsafe {
            ffi::app_reparent(widget.as_ptr(), parent.as_ptr());
            ffi::widget_geometry(widget.as_ptr(), 0, EDITOR_BAND as i32, bounds.width(), bounds.height());
        }
        tree.show();
        // Publish the *passed* geometry even when another Resize is queued.
        // Never acknowledge a frame without a tree. current_scene rejects a
        // live-metrics mismatch; the ordered Resize supersedes this mount.
        self.tree = Some(tree);
        self.routes.scene.set(epoch);
        self.shell.set_generation(epoch);
        Ok(())
    }
}

impl AppHost for Widgets<'_, '_> {
    type Error = String;

    fn present(&mut self, root: &Node<'_>) -> Result<(), String> {
        self.disarm_scene();
        self.tree = None;
        let result = self.mount(root);
        if result.is_err() { self.hide_editor(); }
        result
    }
}

impl Drop for Widgets<'_, '_> {
    fn drop(&mut self) {
        self.disarm_scene();
        self.reset_editor();
        // QtTree::drop disarms its native route and hides/deletes later.
        // Both Rust handles must finish dropping before shell destruction.
    }
}
