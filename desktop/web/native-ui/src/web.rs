//! The JS owner supplies a visible, empty host, delegates bubbling clicks,
//! and frees the handle before reusing the host. Connected box measurements
//! do not establish paint visibility, typography, or visual parity.
use crate::{BridgeError, article_from_decoded, row_window};
use js_sys::{Error, Object, Reflect};
use native_ui::{
    IRect,
    web_dom::{MountError, MountedDom, WebDomTarget},
};
use std::ops::Range;
use wasm_bindgen::prelude::*;
use web_sys::{Element, Event, HtmlElement};
use wikidict_native_ui::{Article, Link, ViewOptions};

fn error(message: &str) -> JsValue {
    Error::new(message).into()
}

fn named_error(name: &str, message: &str) -> JsValue {
    let error = Error::new(message);
    error.set_name(name);
    error.into()
}

fn bridge_error(cause: BridgeError) -> JsValue {
    match cause {
        BridgeError::Unsupported(..) => named_error("UnsupportedEntry", &cause.to_string()),
        _ => error(&cause.to_string()),
    }
}

fn mount_error(cause: MountError) -> JsValue {
    match cause {
        MountError::Browser(_) | MountError::MissingDocument | MountError::InvalidDurationLabels => {
            error(&cause.to_string())
        }
        // All other variants at this pin are capability failures. Their set
        // varies with native-ui's unified Cargo features.
        _ => named_error("UnsupportedEntry", &cause.to_string()),
    }
}

// Take JS numbers rather than integer ABI parameters: the latter silently
// truncate fractions and wrap large values before Rust can check them.
fn dimension(px: f64) -> Result<i32, JsValue> {
    if (1.0..=f64::from(i32::MAX)).contains(&px) && px.fract() == 0.0 {
        Ok(px as i32)
    } else {
        Err(error("Page dimensions must be positive i32 CSS pixels"))
    }
}

fn row_index(row: f64) -> Result<usize, JsValue> {
    if (0.0..=f64::from(u32::MAX)).contains(&row) && row.fract() == 0.0 {
        Ok(row as usize)
    } else {
        Err(error("First row must be a u32"))
    }
}

// Native UI clips its frames. Check actual connected boxes, not estimated
// character widths. This catches measurable overflow, not paint/font parity.
fn check_boxes(element: &Element) -> Result<(), JsValue> {
    let (width, height) = (element.client_width(), element.client_height());
    if width <= 0 || height <= 0 || element.scroll_width() > width || element.scroll_height() > height
    {
        return Err(named_error(
            "ArticleLayoutError",
            "Article page has a zero-sized or overflowing box",
        ));
    }
    let mut child = element.first_element_child();
    while let Some(current) = child {
        check_boxes(&current)?;
        child = current.next_element_sibling();
    }
    Ok(())
}

struct Page {
    // MountedDom::drop detaches precisely this root, including on error.
    dom: MountedDom,
    bounds: IRect,
    rows: Range<usize>,
}

impl Page {
    fn options(first_row: usize) -> ViewOptions<'static> {
        ViewOptions { first_row, ..ViewOptions::default() }
    }

    fn mount(
        article: &Article,
        host: &HtmlElement,
        width: f64,
        height: f64,
        first_row: f64,
    ) -> Result<Self, JsValue> {
        let bounds = IRect::new(0, 0, dimension(width)?, dimension(height)?);
        let first_row = row_index(first_row)?;
        let rows = row_window(article, bounds, first_row).map_err(bridge_error)?;
        if rows.is_empty() {
            return Err(error("Article has no rows in the requested page"));
        }
        let dom = article
            .with_view(bounds, Self::options(rows.start), |root| {
                WebDomTarget::new(host).mount_retained(&root)
            })
            .map_err(mount_error)?;
        if !dom.root().is_connected()
            || dom.root().parent_element().as_ref() != Some(host.as_ref())
            || dom.root().client_width() != bounds.right
            || dom.root().client_height() != bounds.bottom
        {
            return Err(named_error(
                "ArticleLayoutError",
                "Article page did not mount at the requested CSS dimensions",
            ));
        }
        check_boxes(dom.root())?;
        Ok(Self { dom, bounds, rows })
    }
}

#[wasm_bindgen]
pub struct MountedArticle {
    article: Article,
    host: HtmlElement,
    page: Page,
}

#[wasm_bindgen(js_name = mountArticle)]
pub fn mount_article(
    host: &HtmlElement,
    decoded_entry_json: &str,
    width: f64,
    height: f64,
    first_row: f64,
) -> Result<MountedArticle, JsValue> {
    if !host.is_connected() || host.has_child_nodes() {
        return Err(error("Article host must be empty and connected"));
    }
    let article = {
        let entry = serde_json::from_str(decoded_entry_json)
            .map_err(|cause| error(&cause.to_string()))?;
        article_from_decoded(&entry).map_err(bridge_error)?
    };
    let page = Page::mount(&article, host, width, height, first_row)?;
    Ok(MountedArticle {
        article,
        host: host.clone(),
        page,
    })
}

impl MountedArticle {
    fn owns_host(&self) -> bool {
        let root = self.page.dom.root();
        self.host.is_connected()
            && self.host.first_child().is_some_and(|first| first.is_same_node(Some(root)))
            && root.next_sibling().is_none()
    }
}

#[wasm_bindgen]
impl MountedArticle {
    #[wasm_bindgen(getter, js_name = firstRow)]
    pub fn first_row(&self) -> usize {
        self.page.rows.start
    }

    #[wasm_bindgen(getter, js_name = endRow)]
    pub fn end_row(&self) -> usize {
        self.page.rows.end
    }

    #[wasm_bindgen(getter, js_name = rowCount)]
    pub fn row_count(&self) -> usize {
        self.article.row_count()
    }

    #[wasm_bindgen(js_name = showPage)]
    pub fn show_page(&mut self, width: f64, height: f64, first_row: f64) -> Result<(), JsValue> {
        if !self.owns_host() {
            return Err(error("Article no longer owns the connected host"));
        }
        // A fresh tree keeps old click targets out of the new page and keeps
        // the old page usable if construction or connected layout fails.
        let next = Page::mount(&self.article, &self.host, width, height, first_row)?;
        self.page = next;
        Ok(())
    }

    #[wasm_bindgen(js_name = actionForClick)]
    pub fn action_for_click(&self, event: &Event) -> Result<JsValue, JsValue> {
        if !self.owns_host() || event.current_target().as_ref() != Some(self.host.as_ref()) {
            return Ok(JsValue::NULL);
        }
        let Some(id) = self.page.dom.published_action(event) else {
            return Ok(JsValue::NULL);
        };
        let Some(link) = self.article.visible_action(
            id,
            self.page.bounds,
            Page::options(self.page.rows.start),
        ) else {
            return Ok(JsValue::NULL);
        };
        let result = Object::new();
        let (kind, target) = match link {
            Link::Internal { target, fragment } => {
                let fragment = fragment.map(JsValue::from_str).unwrap_or(JsValue::NULL);
                field(&result, "fragment", &fragment)?;
                ("internal", target)
            }
            Link::External { target } => ("external", target),
        };
        field(&result, "kind", &kind.into())?;
        field(&result, "target", &target.into())?;
        Ok(result.into())
    }
}

fn field(object: &Object, name: &str, value: &JsValue) -> Result<(), JsValue> {
    if Reflect::set(object, &name.into(), value)? {
        Ok(())
    } else {
        Err(error("Could not publish article link"))
    }
}
