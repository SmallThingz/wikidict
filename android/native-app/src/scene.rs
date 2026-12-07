use super::*;
use native_ui::{app::{AppHost, Frame}, dsl::Node, ui, IRect};
use smallthingz_native_ui::footer;
use std::borrow::Cow;

// Slot budgets in declaration pixels, not estimates of a shaped label's width.
const TARGET_H: i32 = 48;
const PAGE_W: u32 = 112;
const SIDE_BY_SIDE: i32 = 480;

struct Geometry {
    header: IRect,
    body: IRect,
    commands: IRect,
    paging: IRect,
    #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
    dock: IRect,
}

fn geometry(metrics: WindowMetrics) -> Geometry {
    let bounds = metrics.bounds();
    let (w, h) = (bounds.width(), bounds.height());
    let inset = (w / 32).min(12);
    let right = w - inset;
    // Keep the article viewport independent of whether this is the first/last
    // page. Otherwise enabling Previous could itself change the page boundary.
    let pager_rows = if right - inset < 2 * PAGE_W as i32 { 2 } else { 1 };
    let clearance = h.min(6);
    let dock_rows = i32::from(cfg!(all(target_os = "android", feature = "android-activity-wake")));
    let unit = TARGET_H.min((h - clearance) / (pager_rows + 3 + dock_rows));
    let header_end = unit.min(40);
    let pager_end = h - unit * dock_rows;
    let pager_top = pager_end - clearance - unit * pager_rows;
    let commands_top = pager_top - unit;
    let band = |top, bottom| IRect::new(inset, top, right, bottom);
    Geometry {
        header: band(0, header_end),
        body: band(header_end, commands_top),
        commands: band(commands_top, pager_top),
        paging: band(pager_top, pager_end),
        #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
        dock: band(pager_end, h),
    }
}

fn row_height(width: i32) -> i32 {
    if width < SIDE_BY_SIDE { 2 * TARGET_H } else { TARGET_H }
}

pub(super) fn slots(metrics: WindowMetrics) -> usize {
    list_slots(geometry(metrics).body)
}

fn list_slots(body: IRect) -> usize {
    if body.is_empty() || body.height() < TARGET_H { return 0; }
    (body.height() / row_height(body.width())).max(1) as usize
}

fn has_article_slot(body: IRect) -> bool {
    // The renderer pages complete slots; show a size hint when none can fit.
    !body.is_empty() && body.height() >= WikiDict::options(0).row_height
}

pub(super) fn body_bounds(metrics: WindowMetrics) -> IRect {
    geometry(metrics).body
}

fn button(bounds: IRect, label: &str, id: ActionId) -> Node<'_> {
    ui!(button(bounds, None, label, id, true))
}

#[cfg(all(target_os = "android", feature = "android-activity-wake"))]
fn dock(s: &WikiDict, bar: IRect, nodes: &mut Vec<Node<'_>>) {
    use super::saved_ui::Panel;
    if !s.has_library_panels() || bar.is_empty() { return; }
    let current = s.saved.as_ref().map(|ui| ui.panel);
    let dictionary = s.can_show_dictionary();
    let actions = [
        (Panel::Saved.title(), OPEN_SAVED, current != Some(Panel::Saved)),
        (Panel::History.title(), OPEN_HISTORY, current != Some(Panel::History)),
        (if dictionary { "Dictionary" } else { "Dictionary · current" }, DICTIONARY, dictionary),
        (Panel::Settings.title(), OPEN_SETTINGS, current != Some(Panel::Settings)),
    ];
    let edge = |i: usize| bar.left + (i64::from(bar.width()) * i as i64 / 4) as i32;
    for (i, (label, id, available)) in actions.into_iter().enumerate() {
        let bounds = IRect::new(edge(i), bar.top, edge(i + 1), bar.bottom);
        nodes.push(ui!(button(bounds, None, label, id, available && !s.pending)));
    }
}

fn controls(s: &WikiDict, g: &Geometry, nodes: &mut Vec<Node<'_>>) {
    #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
    let (dictionary, allow_retry) = (s.saved.is_none(), s.saved.is_none() || s.learning.is_none());
    #[cfg(not(all(target_os = "android", feature = "android-activity-wake")))]
    let (dictionary, allow_retry) = (true, true);
    let ready = !s.pending && s.error.is_none();
    let search = dictionary && ready && s.route == Route::Search;
    let actions = [
        (s.can_back(), "Back", BACK),
        // Optional recovery if the UI event transport declined notification;
        // this merely drains a receipt and can never resubmit an operation.
        (s.pending, "Check status", CHECK_STATUS),
        (!s.pending && allow_retry && s.can_retry(), "Retry", RETRY),
        (search && !s.query.is_empty(), "Clear search", CLEAR),
        (search && s.visible_count() != 0, "Random entry", RANDOM),
    ];
    let count = actions.iter().filter(|a| a.0).count() as i64;
    let bar = g.commands;
    if !bar.is_empty() {
        let simplified = dictionary && ready && s.route == Route::Entry
            && s.visit.as_ref().is_some_and(|v| !v.article.limitations().is_empty());
        // Back is the only command on a ready entry. Leave the remaining
        // command-strip width for the notice, not a row of article content.
        let width = if simplified { (bar.width() / 2).min(96) } else { bar.width() };
        for (i, (_, label, id)) in actions.into_iter().filter(|a| a.0).enumerate() {
            let edge = |n: usize| bar.left + (i64::from(width) * n as i64 / count) as i32;
            nodes.push(button(IRect::new(edge(i), bar.top, edge(i + 1), bar.bottom), label, id));
        }
        if simplified {
            let left = if count == 0 { bar.left } else { bar.left + width };
            nodes.push(ui!(text(IRect::new(left, bar.top, bar.right, bar.bottom), None, "Simplified article view")));
        }
    }

    if !dictionary || !ready || g.commands.is_empty() { return; }
    let has_space = match s.route {
        Route::Entry => has_article_slot(g.body),
        _ => list_slots(g.body) != 0,
    };
    if !has_space { return; }
    let actions = [(s.can_prev(), "Previous", PREV), (s.can_next(), "Next", NEXT)];
    let n = actions.iter().filter(|a| a.0).count();
    if n == 0 { return; }
    let bar = g.paging;
    let width = bar.width() as u32;
    let height = g.commands.height() as u32;
    let bounds = footer::Constraints { width, height_limit: None, density: 1.0, rtl: false };
    // These are fixed control targets. AtMost negotiates the target width;
    // Exact accepts the footer's final assignment. Neither shapes text.
    let minimums = [PAGE_W.min(width); 2];
    let Some(layout) = footer::layout(bounds, &minimums[..n], |_, constraint| {
        let width = match constraint {
            footer::Width::AtMost(max) => PAGE_W.min(max),
            footer::Width::Exact(assigned) => assigned,
        };
        Some(footer::Size { width, height })
    }) else { return };
    for ((_, label, id), rect) in actions.into_iter().filter(|a| a.0).zip(layout.actions) {
        let target = IRect::from_xywh(bar.left + rect.x as i32, bar.top + rect.y as i32,
            rect.width as i32, rect.height as i32);
        nodes.push(button(target, label, id));
    }
}

fn heading(s: &WikiDict) -> Cow<'_, str> {
    #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
    if let Some(ui) = &s.saved { return ui.panel.title().into(); }
    match s.route {
        Route::Installed if s.contexts.is_some() => "Choose the dictionary for this redirect overlay".into(),
        Route::Installed => "Installed dictionaries".into(),
        Route::Catalog => "Dictionary languages".into(),
        Route::Search => {
            let collection = if s.installed_at.is_some() { s.collection_label() }
                else { s.language.as_deref().unwrap_or("") };
            if s.query.is_empty() { format!("{SEARCH_LABEL} · {collection}") }
            else { format!("{SEARCH_LABEL} · {collection} · Prefix: {}", s.query) }.into()
        }
        Route::Entry => s.visit.as_ref().map_or("Dictionary entry", |v| v.title.as_str()).into(),
    }
}

pub fn view<H: AppHost>(s: &WikiDict, frame: Frame<'_, H>) -> Result<(), H::Error> {
    let metrics = frame.metrics();
    let g = geometry(metrics);
    let heading = heading(s);
    // Consume the renderer's root inside its callback, while its row nodes
    // are live. No copies of article rows or retained borrowed declarations.
    let present = |content: Node<'_>| {
        let mut nodes = Vec::with_capacity(7 + 4 * usize::from(cfg!(
            all(target_os = "android", feature = "android-activity-wake")
        )));
        nodes.push(ui!(text(g.header, None, heading.as_ref())));
        nodes.push(content);
        controls(s, &g, &mut nodes);
        #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
        dock(s, g.dock, &mut nodes);
        frame.present(&ui!(frame(metrics.bounds(), None, &nodes)))
    };
    let body = g.body;
    #[cfg(all(target_os = "android", feature = "android-activity-wake"))]
    if let Some(ui) = &s.saved {
        if s.pending {
            let status = if matches!(&s.request, Some(Request::EditLearning(_))) { "Saving…" } else { "Loading…" };
            return present(ui!(text(body, None, status)));
        }
        if let Some(error) = &s.error {
            // Panel actions are blocked on error. Back dismisses the error
            // first when a committed snapshot exists; do not mount inert rows.
            let message = format!("Error: {error}");
            return present(ui!(text(body, None, &message)));
        }
        if let Some(learning) = &s.learning {
            return ui.with_view(body_bounds(metrics), learning, s.item_base, present);
        }
        return present(ui!(text(body, None, "Library data unavailable.")));
    }
    if s.pending { return present(ui!(text(body, None, "Loading…"))); }
    if let Some(error) = &s.error {
        let message = format!("Error: {error}");
        return present(ui!(text(body, None, &message)));
    }
    if s.route == Route::Entry {
        return match &s.visit {
            Some(v) if has_article_slot(body) =>
                v.article.with_view(body, WikiDict::options(v.location.first_row), present),
            Some(_) => present(ui!(text(body, None, "More space is needed to display this entry."))),
            None => present(ui!(text(body, None, "No entry is open."))),
        };
    }

    let capacity = list_slots(body);
    if capacity == 0 {
        return present(ui!(text(body, None, "More space is needed to display the list.")));
    }
    let count = s.visible_count().min(capacity);
    if count == 0 {
        let message = match s.route {
            Route::Installed if s.contexts.is_some() => "No dictionaries available for this redirect overlay.",
            Route::Installed => "No installed dictionaries.",
            Route::Catalog => "No dictionary languages available.",
            Route::Search if s.page.is_none() => "No search results available.",
            #[cfg(target_os = "linux")]
            Route::Search if s.request.is_none() && s.query.is_empty() && s.page.as_ref().is_some_and(|p|
                p.offset == 0 && p.total_matches == 0 && p.titles.is_empty() && !p.has_more) =>
                "This collection is empty.",
            Route::Search => "No matching entries.",
            Route::Entry => unreachable!(),
        };
        return present(ui!(text(body, None, message)));
    }

    let w = body.width();
    let rh = row_height(w).min(body.height());
    let row = |i: usize| IRect::from_xywh(0, i as i32 * rh, w, rh);
    if s.route != Route::Search {
        let Some(labels): Option<Vec<Cow<'_, str>>> =
            (0..count).map(|i| s.list_label(i)).collect()
        else { return present(ui!(text(body, None, "Dictionary list unavailable."))) };
        let children: Vec<_> = labels.iter().enumerate().map(|(i, label)| {
            if s.row_enabled(i) { button(row(i), label.as_ref(), s.item_id(i)) }
            else { ui!(text(row(i), None, label.as_ref())) }
        }).collect();
        return present(ui!(frame(body, None, &children)));
    }

    let Some(page) = &s.page else { return present(ui!(text(body, None, "No search results available."))) };
    // Titles arrive in index order. Only the first visible title in a run
    // needs a refinement action; every exact title remains selectable.
    let mut previous = None;
    let prefixes: Vec<_> = (0..count).map(|i| {
        let next = s.next_prefix(i);
        if next == previous { return None; }
        previous = next;
        next.map(|p| format!("Search prefix: {p}"))
    }).collect();
    let mut children = Vec::with_capacity(count);
    for (i, (title, prefix)) in page.titles.iter().zip(&prefixes).enumerate() {
        let mut target = row(i);
        if let Some(label) = prefix {
            let mut refinement = target;
            if w >= SIDE_BY_SIDE {
                refinement.left = w / 2;
                target.right = refinement.left;
            } else {
                refinement.top += rh / 2;
                target.bottom = refinement.top;
            }
            children.push(button(target, title, s.item_id(i)));
            children.push(button(refinement, label, s.prefix_id(i)));
        } else {
            children.push(button(target, title, s.item_id(i)));
        }
    }
    present(ui!(frame(body, None, &children)))
}
