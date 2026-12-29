//! The reader publishes to its mailbox before ringing the fd. Only Qt's GUI
//! thread turns that edge (or a native control callback) into a reducer input.
use crate::Event;
use native_ui::{
    IPoint, app::{Rotation, WindowMetrics}, dsl::vertical_scroll::ScrollCommand, qt::Application,
};
use native_ui_qt_sys as qt;
use std::{
    cell::{Cell, RefCell}, collections::VecDeque, ffi::{c_int, c_uint, c_void},
    io::{ErrorKind, Read, Write}, net::Shutdown, os::{fd::AsRawFd, unix::net::UnixStream},
    ptr::NonNull, rc::Rc,
    sync::{Arc, Mutex, MutexGuard, atomic::{AtomicU8, AtomicU64, Ordering}},
};

const IN: c_uint = 1; // G_IO_IN
const BAD_FD: c_uint = 8 | 16 | 32; // G_IO_ERR | G_IO_HUP | G_IO_NVAL
type FdFunc = unsafe extern "C" fn(c_int, c_uint, *mut c_void) -> c_int;

#[link(name = "libglib-2.0.so.0", kind = "dylib", modifiers = "+verbatim")]
unsafe extern "C" {
    fn g_main_context_default() -> *mut c_void;
    fn g_main_context_ref(ctx: *mut c_void) -> *mut c_void;
    fn g_main_context_unref(ctx: *mut c_void);
    fn g_main_context_acquire(ctx: *mut c_void) -> c_int;
    fn g_main_context_release(ctx: *mut c_void);
    fn g_unix_fd_add_full(priority: c_int, fd: c_int, condition: c_uint, callback: FdFunc,
                          data: *mut c_void, notify: Option<unsafe extern "C" fn(*mut c_void)>) -> c_uint;
    fn g_source_remove(id: c_uint) -> c_int;
}

struct Context(*mut c_void);
impl Context {
    fn acquire() -> Result<Self, String> {
        // GLib's global default is non-null and borrowed. Ownership is
        // recursive on this thread; Qt can iterate it, other threads cannot.
        unsafe {
            let ctx = g_main_context_ref(g_main_context_default());
            if g_main_context_acquire(ctx) == 0 {
                g_main_context_unref(ctx);
                return Err("GLib default context is owned by another thread".into());
            }
            Ok(Self(ctx))
        }
    }
}
impl Drop for Context {
    fn drop(&mut self) {
        unsafe { g_main_context_release(self.0); g_main_context_unref(self.0); }
    }
}

const IDLE: u8 = 0;
const POSTED: u8 = 1;
const REVOKED: u8 = 2;
const BROKEN: u8 = 3; // terminal; must survive close even before GLib observes EOF
const WRITE_FAILURE: &str = "could not notify Qt of reader work";

struct WakeFd {
    tx: Mutex<Option<UnixStream>>,
    edge: AtomicU8,
}
impl WakeFd {
    fn writer(&self) -> MutexGuard<'_, Option<UnixStream>> {
        self.tx.lock().unwrap_or_else(|poison| poison.into_inner())
    }

    fn revoke(&self) {
        // Serialize close with the actual nonblocking write: a failure in
        // flight is committed before close can report an orderly exit.
        let _writer = self.writer();
        self.edge.fetch_max(REVOKED, Ordering::AcqRel);
    }

    fn signal(&self) {
        if self.edge.compare_exchange(IDLE, POSTED, Ordering::AcqRel, Ordering::Acquire).is_err() {
            return;
        }
        let mut writer = self.writer();
        if self.edge.load(Ordering::Acquire) != POSTED { return; } // close won
        // Linux std UnixStream writes with MSG_NOSIGNAL. write_all retries
        // EINTR, but EAGAIN or a zero write by this sole winner is terminal.
        if writer.as_mut().is_some_and(|tx| tx.write_all(b"W").is_ok()) { return; }
        let _ = self.edge.compare_exchange(POSTED, BROKEN, Ordering::AcqRel, Ordering::Acquire);
        if let Some(tx) = writer.take() {
            // Latch first, then wake a blocked GUI via EOF. Drop the only
            // writer even if shutdown fails; no clone can keep the peer open.
            let _ = tx.shutdown(Shutdown::Write);
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Gate { Probe([u8; 8], usize), Verified, Live, Failed(&'static str) }
struct Gui {
    source_id: Cell<c_uint>,
    rx: UnixStream,
    wake: Arc<WakeFd>,
    gate: Cell<Gate>,
    window: Cell<Option<NonNull<qt::Widget>>>,
    generation: Cell<u64>,
    events: RefCell<VecDeque<Event>>,
    stopped: Cell<bool>,
}

impl Gui {
    fn detach(&self) {
        let id = self.source_id.replace(0);
        if id != 0 { unsafe { g_source_remove(id) }; }
    }

    fn fail(&self, reason: &'static str) {
        if !matches!(self.gate.get(), Gate::Failed(_)) {
            self.gate.set(Gate::Failed(reason));
        }
        self.stop();
        self.events.borrow_mut().clear();
    }

    fn stop(&self) {
        self.wake.revoke();
        self.stopped.set(true);
    }

    fn push(&self, event: Event) {
        if self.stopped.get() { return; }
        if matches!(event, Event::Close) { self.stop(); }
        let mut q = self.events.borrow_mut();
        if let Event::Resize(size) = &event
            && matches!(q.back(), Some(Event::Resize(last)) if last == size)
        { return; }
        // Refuse an overloaded session rather than losing a typed edit or
        // action and then continuing with later events out of sequence.
        if q.len() == 4096 {
            drop(q);
            self.fail("Qt input queue exhausted");
            return;
        }
        q.push_back(event);
    }

    fn wake_window(&self) {
        if let Some(w) = self.window.get() {
            // Only on the GUI thread, with the queue borrow already released.
            unsafe { qt::app_window_wake(w.as_ptr()) };
        }
    }
}

// Drain only from the fd's readiness callback. Check each probe fragment at
// its offset; once the nonce is complete even a single trailing byte fails.
fn receive(g: &Gui) -> Result<bool, &'static str> {
    let mut rx = &g.rx;
    let mut buf = [0; 9];
    let mut work = false;
    loop {
        match rx.read(&mut buf) {
            Ok(0) => return Err("Qt wake stream closed"),
            Ok(n) => match g.gate.get() {
                Gate::Probe(token, offset) if token[offset..].starts_with(&buf[..n]) => {
                    let end = offset + n;
                    g.gate.set(if end == token.len() { Gate::Verified } else { Gate::Probe(token, end) });
                }
                Gate::Live if !work && &buf[..n] == b"W" => {
                    match g.wake.edge.load(Ordering::Acquire) {
                        POSTED | REVOKED => work = true, // push ignores late input after close
                        _ => return Err("unexpected worker wake"),
                    }
                }
                _ => return Err("unexpected bytes on Qt wake stream"),
            },
            Err(e) if e.kind() == ErrorKind::Interrupted => continue,
            Err(e) if e.kind() == ErrorKind::WouldBlock => return Ok(work),
            Err(_) => return Err("Qt wake stream read failed"),
        }
    }
}

unsafe extern "C" fn readable(fd: c_int, condition: c_uint, data: *mut c_void) -> c_int {
    // Only this GUI thread can dispatch the acquired default context. The Rc
    // and its fd outlive the registration, including any callback in progress.
    let g = unsafe { &*data.cast::<Gui>() };
    let result = if fd != g.rx.as_raw_fd() || condition & BAD_FD != 0 || condition & IN == 0 {
        Err("lost GLib worker wake source")
    } else {
        receive(g)
    };
    match result {
        Ok(work) => {
            if work {
                g.push(Event::WorkReady);
                g.wake_window();
            }
            1
        }
        Err(reason) => {
            g.source_id.set(0); // REMOVE below; never remove a recycled ID
            g.fail(reason);
            g.wake_window();
            0
        }
    }
}

fn metrics(w: i32, h: i32, angle: i32) -> WindowMetrics {
    let mut size = WindowMetrics::new(w.max(0) as u32, h.max(0) as u32);
    size.rotation = match angle {
        0 => Some(Rotation::Degrees0), 90 => Some(Rotation::Degrees90),
        180 => Some(Rotation::Degrees180), 270 => Some(Rotation::Degrees270), _ => None,
    };
    size
}

// AppWindow borrows the stable Gui allocation, including during construction
// and synchronous deletion. Its three override thunks call wake() themselves.
unsafe extern "C" fn resized(data: *const c_void, w: i32, h: i32, angle: i32) {
    unsafe { &*data.cast::<Gui>() }.push(Event::Resize(metrics(w, h, angle)));
}
unsafe extern "C" fn scrolled(data: *const c_void, pixels: bool, delta: i32, x: i32, y: i32) {
    let g = unsafe { &*data.cast::<Gui>() };
    let d = delta.saturating_neg();
    let cmd = if pixels { ScrollCommand::By(d) } else { ScrollCommand::WheelSteps(d) };
    g.push(Event::Scroll(g.generation.get(), cmd, IPoint::new(x, y)));
}
unsafe extern "C" fn closed(data: *const c_void) {
    unsafe { &*data.cast::<Gui>() }.push(Event::Close);
}

impl Drop for Gui {
    // In particular, unwind a partial registration on startup refusal.
    fn drop(&mut self) { self.detach(); }
}

pub(crate) struct Shell<'app> {
    window: NonNull<qt::Widget>,
    gui: Rc<Gui>,
    _context: Context,
    _application: &'app Application,
}
impl<'app> Shell<'app> {
    pub(crate) fn new(app: &'app Application) -> Result<Self, String> {
        static NONCE: AtomicU64 = AtomicU64::new(1);
        let context = Context::acquire()?;
        let (tx, rx) = UnixStream::pair().map_err(|e| e.to_string())?;
        tx.set_nonblocking(true).and_then(|()| rx.set_nonblocking(true)).map_err(|e| e.to_string())?;
        let token = NONCE.fetch_add(1, Ordering::Relaxed).to_ne_bytes();
        let gui = Rc::new(Gui {
            source_id: Cell::new(0), rx,
            wake: Arc::new(WakeFd { tx: Mutex::new(Some(tx)), edge: AtomicU8::new(IDLE) }),
            gate: Cell::new(Gate::Probe(token, 0)), window: Cell::new(None), generation: Cell::new(0),
            events: RefCell::new(VecDeque::new()), stopped: Cell::new(false),
        });
        let data = Rc::as_ptr(&gui).cast::<c_void>();
        // This API attaches to the global default, which we already own.
        // It cannot dispatch concurrently with attaching or storing the ID.
        let id = unsafe { g_unix_fd_add_full(0, gui.rx.as_raw_fd(), IN | BAD_FD,
                                            readable, data.cast_mut(), None) };
        if id == 0 { return Err("cannot attach GLib fd source".into()); }
        gui.source_id.set(id);
        gui.wake.writer().as_mut().ok_or("no Qt probe writer")?
            .write_all(&token).map_err(|e| format!("Qt dispatch probe: {e}"))?;
        app.process_events();
        match gui.gate.get() {
            Gate::Verified => {}
            Gate::Failed(reason) => return Err(reason.into()),
            _ => return Err("Qt did not dispatch the startup token on its GLib default context".into()),
        }

        // Establish synchronous window teardown before inspecting any error
        // reported by a callback during construction.
        let window = NonNull::new(unsafe { qt::app_window_new(data, resized, scrolled, closed) })
            .ok_or("cannot create Qt window")?;
        gui.window.set(Some(window));
        let shell = Self { window, gui, _context: context, _application: app };
        shell.check_dispatch()?;
        shell.gui.gate.set(Gate::Live);
        Ok(shell)
    }

    pub(crate) fn window(&self) -> NonNull<qt::Widget> { self.window }
    pub(crate) fn metrics(&self) -> WindowMetrics {
        let w = self.window.as_ptr();
        unsafe { metrics(qt::app_window_width(w), qt::app_window_height(w), qt::app_window_rotation(w)) }
    }
    pub(crate) fn show(&self) { unsafe { qt::widget_show(self.window.as_ptr()) } }
    pub(crate) fn set_generation(&self, generation: u64) { self.gui.generation.set(generation); }

    pub(crate) fn sender(&self) -> Rc<dyn Fn(Event)> {
        let weak = Rc::downgrade(&self.gui);
        Rc::new(move |event| {
            // Only an actual byte from the reader may enqueue/rearm its edge.
            if matches!(event, Event::WorkReady) { return; }
            if let Some(gui) = weak.upgrade() && !gui.stopped.get() {
                gui.push(event);
                gui.wake_window();
            }
        })
    }
    pub(crate) fn worker_wake(&self) -> impl Fn() + Send + 'static + use<> {
        let fd = Arc::downgrade(&self.gui.wake);
        move || { if let Some(fd) = fd.upgrade() { fd.signal(); } }
    }

    pub(crate) fn stopped(&self) -> bool { self.gui.stopped.get() }

    pub(crate) fn check_dispatch(&self) -> Result<(), String> {
        if self.gui.wake.edge.load(Ordering::Acquire) == BROKEN {
            return Err(WRITE_FAILURE.to_owned());
        }
        match self.gui.gate.get() {
            Gate::Failed(reason) => Err(reason.to_owned()),
            _ => Ok(()),
        }
    }

    pub(crate) fn next_event(&self) -> Option<Event> {
        // The caller is outside Qt signal stacks. Retired QtTree/QtTextField
        // widgets use deleteLater; drain DeferredDelete only, not queued edits.
        unsafe { qt::app_flush_deferred() };
        loop {
            if self.gui.wake.edge.load(Ordering::Acquire) == BROKEN {
                self.gui.fail(WRITE_FAILURE);
                self.gui.detach();
                return None;
            }
            if let Some(event) = self.gui.events.borrow_mut().pop_front() {
                if matches!(event, Event::WorkReady) {
                    // Coalesce until dequeue, then rearm before the reducer
                    // checks its mailbox. Never revive a revoked endpoint.
                    let _ = self.gui.wake.edge.compare_exchange(
                        POSTED, IDLE, Ordering::AcqRel, Ordering::Acquire);
                }
                return Some(event);
            }
            if self.gui.stopped.get() { return None; }
            // waitForInput enters a native QEventLoop. Only exit(1) is a wake;
            // on native exit still drain any input queued by the final callback.
            if !unsafe { qt::app_window_wait(self.window.as_ptr()) } { self.gui.stop(); }
        }
    }
}
impl Drop for Shell<'_> {
    fn drop(&mut self) {
        self.gui.stop();
        self.gui.window.set(None);
        self.gui.detach();
        // WA_DeleteOnClose is false. All child handles have retired; no
        // callback can reach a stale window, even during synchronous deletion.
        unsafe { qt::app_window_delete(self.window.as_ptr()) };
    }
}
