//! The owner commits routes; dock activation only requests navigation.

use js_sys::{Error, Function};
use native_ui::{
    IRect,
    dsl::{ActionId, Node},
    ui,
    web_dom::{MountedDom, WebDomTarget},
};
use std::{cell::RefCell, rc::Rc};
use wasm_bindgen::prelude::*;
use web_sys::{Event, HtmlElement};

const ITEMS: [(&str, &str); 5] = [
    ("saved", "Saved"),
    ("history", "History"),
    ("search", "Search"),
    ("learn", "Learn"),
    ("settings", "Settings"),
];
const HEIGHT: i32 = 48;
const MIN_WIDTH: i32 = HEIGHT * ITEMS.len() as i32;

fn error(message: &str) -> JsValue {
    Error::new(message).into()
}

fn destination(page: &str) -> Result<usize, JsValue> {
    let route = match page {
        "reading" => "search",
        "dictionaries" => "settings",
        route => route,
    };
    ITEMS
        .iter()
        .position(|&(item, _)| item == route)
        .ok_or_else(|| error("Unknown application route"))
}

fn with_scene<T>(width: f64, render: impl FnOnce(Node<'_>) -> T) -> Result<T, JsValue> {
    if !(f64::from(MIN_WIDTH)..=f64::from(i32::MAX)).contains(&width)
        || width.fract() != 0.0
    {
        return Err(error("Dock requires an integral width of at least 240 CSS pixels"));
    }

    let width = width as i32;
    let edge = |i: usize| (i64::from(width) * i as i64 / ITEMS.len() as i64) as i32;
    let children: [_; ITEMS.len()] = std::array::from_fn(|i| {
        ui!(button(
            IRect::new(edge(i), 0, edge(i + 1), HEIGHT),
            None,
            ITEMS[i].1,
            ActionId(i as u32 + 1),
            true
        ))
    });
    Ok(render(ui!(frame(
        IRect::new(0, 0, width, HEIGHT),
        None,
        &children
    ))))
}

struct Dock {
    host: HtmlElement,
    dom: MountedDom,
}

impl Dock {
    fn is_attached(&self) -> bool {
        let root = self.dom.root();
        root.is_connected() && root.parent_element().as_ref() == Some(self.host.as_ref())
    }

    fn require_attached(&self) -> Result<(), JsValue> {
        if self.is_attached() {
            Ok(())
        } else {
            Err(error("Dock is no longer mounted in its connected host"))
        }
    }

    fn route_for_click(&self, event: &Event) -> Option<&'static str> {
        if !self.is_attached() {
            return None;
        }
        let ActionId(id) = self.dom.published_action(event)?;
        let index = id.checked_sub(1)? as usize;
        ITEMS.get(index).map(|&(route, _)| route)
    }

    fn select(&self, selected: usize) -> Result<(), JsValue> {
        self.require_attached()?;
        for i in 0..ITEMS.len() {
            let button = self
                .dom
                .root()
                .query_selector(&format!("button[data-native-ui-action='{}']", i + 1))?
                .ok_or_else(|| error("Published dock button missing"))?;
            if i == selected {
                if button.get_attribute("aria-current").as_deref() != Some("page") {
                    button.set_attribute("aria-current", "page")?;
                }
            } else if button.has_attribute("aria-current") {
                button.remove_attribute("aria-current")?;
            }
        }
        Ok(())
    }
}

type Click = Closure<dyn Fn(Event) -> Result<(), JsValue>>;

/// Retained dock. Call the generated `free()` before reusing its host.
#[wasm_bindgen]
pub struct MainNavigation {
    dock: Rc<RefCell<Dock>>,
    click: Click,
}

/// Mounts the dock in an empty, connected, named HTML navigation landmark.
/// The callback receives the requested route; it does not commit the selection.
#[wasm_bindgen(js_name = mountMainNavigation)]
pub fn mount_main_navigation(
    host: &HtmlElement,
    width: f64,
    page: &str,
    navigate: Function,
) -> Result<MainNavigation, JsValue> {
    if !host.is_connected()
        || host.has_child_nodes()
        || host.tag_name() != "NAV"
        || host.get_attribute("aria-label").is_none_or(|s| s.trim().is_empty())
    {
        return Err(error("Expected an empty connected named nav landmark"));
    }

    let selected = destination(page)?;
    let dom = with_scene(width, |root| WebDomTarget::new(host).mount_retained(&root))?
        .map_err(|cause| error(&cause.to_string()))?;
    let dock = Dock { host: host.clone(), dom };
    dock.select(selected)?;
    let dock = Rc::new(RefCell::new(dock));
    let source = Rc::downgrade(&dock);

    // An immutable closure supports nested clicks. Resolve to a static route
    // and release both the borrow and the upgraded Rc before calling JS:
    // the owner may select, resize, or free (and remount) synchronously.
    let click = Click::wrap(Box::new(move |event: Event| {
        let route = source.upgrade().and_then(|dock| {
            dock.try_borrow().ok()?.route_for_click(&event)
        });
        if let Some(route) = route {
            navigate.call1(&JsValue::UNDEFINED, &JsValue::from_str(route))?;
        }
        Ok(())
    }));
    let shell = MainNavigation { dock, click };
    shell.dock.borrow().dom.root().add_event_listener_with_callback(
        "click",
        shell.click.as_ref().unchecked_ref(),
    )?;
    Ok(shell)
}

#[wasm_bindgen]
impl MainNavigation {
    /// Publishes the owner's committed route without dispatching an activation.
    pub fn select(&self, page: &str) -> Result<(), JsValue> {
        self.dock.borrow().select(destination(page)?)
    }

    /// Updates the existing elements without replacing focused buttons.
    pub fn resize(&self, width: f64) -> Result<(), JsValue> {
        let mut dock = self.dock.borrow_mut();
        dock.require_attached()?;
        with_scene(width, |root| dock.dom.update(&root))?
            .map_err(|cause| error(&cause.to_string()))
    }
}

impl Drop for MainNavigation {
    fn drop(&mut self) {
        // Unregister before MountedDom detaches this root and before the
        // generated JS listener is invalidated.
        let _ = self.dock.borrow().dom.root().remove_event_listener_with_callback(
            "click",
            self.click.as_ref().unchecked_ref(),
        );
    }
}
