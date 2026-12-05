//! Alternative to the normal scene for hosts that decline lossy article views.
use super::{BACK, Route, WikiDict, scene};
use native_ui::{IRect, app::{AppHost, Frame}, ui};
use wikidict_native_ui::Limitation;

fn refusal(state: &WikiDict) -> Option<(&str, &[Limitation])> {
    if state.route != Route::Entry || state.pending || state.error.is_some() || state.panel_open() {
        return None;
    }
    let visit = state.visit.as_ref()?;
    let reasons = visit.article.limitations();
    (!reasons.is_empty()).then_some((visit.title.as_str(), reasons))
}

/// Strict hosts must not route scroll input to an article they did not present.
pub fn strict_refusal(state: &WikiDict) -> bool {
    refusal(state).is_some()
}

/// Present the normal scene, or the title, unsupported reason and Back action.
pub fn strict_view<H: AppHost>(state: &WikiDict, frame: Frame<'_, H>) -> Result<(), H::Error> {
    let Some((title, reasons)) = refusal(state) else { return scene::view(state, frame) };
    let reason = if reasons.contains(&Limitation::Table) { Limitation::Table } else { reasons[0] };
    let status = format!("Unsupported: {reason:?}");
    let bounds = frame.metrics().bounds();
    let (w, h) = (bounds.width(), bounds.height());
    let line = (h / 3).min(48);
    let back = (h - 2 * line).min(48);
    let nodes = [
        ui!(text(IRect::from_xywh(0, 0, w, line), None, title)),
        ui!(text(IRect::from_xywh(0, line, w, line), None, &status)),
        ui!(button(IRect::from_xywh(0, h - back, w.min(120), back), None, "Back", BACK, state.can_back())),
    ];
    frame.present(&ui!(frame(bounds, None, &nodes)))
}
