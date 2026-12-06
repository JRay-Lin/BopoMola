//! Pure cross-platform state machines for `WIN-CAND-NOLAYOUT`:
//! - Layer 1 (`DocEditPlan`, `plan_preedit_edit`): minimal TSF document writes when preedit/highlight/cursor are unchanged.
//! - Layer 2 (`CompAnchorCache`, `LayoutRetryGate`): per-composition last-known anchor cache with anti-ABA clearing
//!   and bounded `ITfTextLayoutSink::OnLayoutChange` retry gating.
//!
//! No Win32 types or imports: compiles and executes all unit tests on macOS, Linux, and Windows.
#![cfg_attr(not(windows), allow(dead_code))]

use crate::candlayout::{rect_usable, Rect};

/// Maximum `OnLayoutChange` -> `ASYNC_READ` anchor retry attempts per fallback presentation.
pub const MAX_LAYOUT_RETRY_ATTEMPTS: u8 = 3;

/// Layer 1 minimal document-write plan for `doc::apply`'s `!out.preedit.is_empty()` branch.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct DocEditPlan {
    pub set_text: bool,
    pub set_attrs: bool,
    pub set_caret: bool,
}

impl DocEditPlan {
    /// Forces full composition write (`SetText` + `apply_attrs` + `caret_at`), e.g. on new composition.
    pub const ALL: Self = Self { set_text: true, set_attrs: true, set_caret: true };
}

/// Computes the minimal TSF document writes needed to transition from `prev` (`(preedit, cursor_utf16, highlight_span)`)
/// to `next`.
///
/// Whenever there is no existing composition, the composition switched context, or `out.commit` is non-empty
/// (including partial commits followed by a new preedit), all three writes are required (`SetText` resets
/// attributes and selection). Otherwise only the actually changed fields are written.
pub fn plan_preedit_edit(
    had_existing_comp: bool,
    same_ctx: bool,
    has_commit: bool,
    prev: (&[u16], u32, Option<(u32, u32)>),
    next: (&[u16], u32, Option<(u32, u32)>),
) -> DocEditPlan {
    let set_text = !had_existing_comp || !same_ctx || has_commit || prev.0 != next.0;
    let set_attrs = set_text || prev.2 != next.2;
    let set_caret = set_text || prev.1 != next.1;
    DocEditPlan { set_text, set_attrs, set_caret }
}

/// Cached last-known usable screen anchor rectangle for a single open composition.
/// Stores only canonical `IUnknown` integer keys, integer coordinates, and raw `HWND` value:
/// zero COM references and zero document/candidate text (R2).
#[derive(Clone, Copy, PartialEq, Eq)]
struct CompAnchorEntry {
    comp_key: usize,
    ctx_key: usize,
    rect: Rect,
    owner_raw: usize,
}

/// Per-instance cache of the active composition's last usable anchor `(Rect, owner_raw)`.
#[derive(Clone, Copy, Default, PartialEq, Eq)]
pub struct CompAnchorCache {
    entry: Option<CompAnchorEntry>,
}

impl CompAnchorCache {
    /// Records `(rect, owner_raw)` for `(comp_key, ctx_key)` iff `rect` has usable vertical extent.
    pub fn record(&mut self, comp_key: usize, ctx_key: usize, rect: Rect, owner_raw: usize) {
        if !rect_usable(rect.left, rect.top, rect.right, rect.bottom) {
            return;
        }
        self.entry = Some(CompAnchorEntry { comp_key, ctx_key, rect, owner_raw });
    }

    /// Returns `(rect, owner_raw)` iff `(comp_key, ctx_key)` matches the cached entry and `rect_usable` holds.
    pub fn get(&self, comp_key: usize, ctx_key: usize) -> Option<(Rect, usize)> {
        let e = self.entry?;
        if e.comp_key == comp_key && e.ctx_key == ctx_key && rect_usable(e.rect.left, e.rect.top, e.rect.right, e.rect.bottom) {
            Some((e.rect, e.owner_raw))
        } else {
            None
        }
    }

    /// Clears the cached anchor (must be called on commit/empty preedit/end/focus/deactivate/error to prevent ABA reuse).
    pub fn clear(&mut self) {
        self.entry = None;
    }

    /// Returns `true` when no anchor is cached.
    pub fn is_empty(&self) -> bool {
        self.entry.is_none()
    }
}

/// Pure outcome of `LayoutRetryGate::try_begin`.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum BeginRetry {
    /// Gate checks passed; `attempts` was incremented and `in_flight` set to `true`.
    Start,
    /// Another `ASYNC_READ` is already in flight or `MAX_LAYOUT_RETRY_ATTEMPTS` was reached.
    BusyOrExhausted,
    /// `ui_gen` or `(comp_key, ctx_key)` no longer matches; caller must drop and zero `LayoutRetry`.
    Stale,
}

/// Portable representation of `TfLayoutCode` events handled by `OnLayoutChange`.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum LayoutEvent {
    Change,
    Destroy,
    Other,
}

/// Pure state machine guarding `OnLayoutChange` -> `ASYNC_READ` retries for a single `cand::Show`.
#[derive(Clone, Copy, PartialEq, Eq)]
pub struct LayoutRetryGate {
    pub ui_gen: u64,
    pub comp_key: usize,
    pub ctx_key: usize,
    pub attempts: u8,
    pub in_flight: bool,
    pub shown_rect: Option<Rect>,
}

impl LayoutRetryGate {
    /// Creates a new armed gate for `(ui_gen, comp_key, ctx_key)` and the rectangle already drawn (if any).
    pub fn new(ui_gen: u64, comp_key: usize, ctx_key: usize, shown_rect: Option<Rect>) -> Self {
        Self { ui_gen, comp_key, ctx_key, attempts: 0, in_flight: false, shown_rect }
    }

    /// Returns `true` iff this gate still belongs to the active `(ui_gen, comp_key, ctx_key)`.
    pub fn matches(&self, ui_gen: u64, comp_key: usize, ctx_key: usize) -> bool {
        self.ui_gen == ui_gen && self.comp_key == comp_key && self.ctx_key == ctx_key
    }

    /// Validates an `OnLayoutChange(TF_LC_CHANGE)` event and, if eligible, marks a new attempt in flight.
    pub fn try_begin(&mut self, ui_gen: u64, comp_key: usize, ctx_key: usize) -> BeginRetry {
        if !self.matches(ui_gen, comp_key, ctx_key) {
            return BeginRetry::Stale;
        }
        if self.in_flight || self.attempts >= MAX_LAYOUT_RETRY_ATTEMPTS {
            return BeginRetry::BusyOrExhausted;
        }
        self.attempts += 1;
        self.in_flight = true;
        BeginRetry::Start
    }

    /// Clears `in_flight` after `doc::request` returns `Err` or `ASYNC_READ` still gets no usable rect.
    /// Returns `true` iff `attempts >= MAX_LAYOUT_RETRY_ATTEMPTS` (caller must drop and zero `LayoutRetry`).
    pub fn finish_failed_attempt(&mut self) -> bool {
        self.in_flight = false;
        self.attempts >= MAX_LAYOUT_RETRY_ATTEMPTS
    }

    /// Returns `true` iff `new_rect` is usable and differs from `shown_rect` (avoids redundant redraws).
    pub fn should_redraw(&self, new_rect: Rect) -> bool {
        rect_usable(new_rect.left, new_rect.top, new_rect.right, new_rect.bottom) && self.shown_rect != Some(new_rect)
    }
}

/// Applies a `LayoutEvent` to an optional `LayoutRetryGate` slot, returning `true` iff an `ASYNC_READ` attempt should start.
pub fn step_gate_on_event(gate: &mut Option<LayoutRetryGate>, event: LayoutEvent, ui_gen: u64, comp_key: usize, ctx_key: usize) -> bool {
    match event {
        LayoutEvent::Destroy => {
            *gate = None;
            false
        }
        LayoutEvent::Other => false,
        LayoutEvent::Change => {
            let Some(g) = gate.as_mut() else {
                return false;
            };
            match g.try_begin(ui_gen, comp_key, ctx_key) {
                BeginRetry::Start => true,
                BeginRetry::BusyOrExhausted => false,
                BeginRetry::Stale => {
                    *gate = None;
                    false
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn u16s(s: &str) -> Vec<u16> {
        s.encode_utf16().collect()
    }

    #[test]
    fn plan_preedit_edit_covers_all_six_cases_including_partial_commit_and_hl_plus_cursor() {
        let p_abc = u16s("abc");
        let p_abd = u16s("abd");

        // 1. !had_existing_comp || !same_ctx || has_commit -> all three true, even when preedit/cursor/hl are identical.
        assert_eq!(
            plan_preedit_edit(false, true, false, (&p_abc, 3, Some((0, 1))), (&p_abc, 3, Some((0, 1)))),
            DocEditPlan { set_text: true, set_attrs: true, set_caret: true }
        );
        assert_eq!(
            plan_preedit_edit(true, false, false, (&p_abc, 3, Some((0, 1))), (&p_abc, 3, Some((0, 1)))),
            DocEditPlan { set_text: true, set_attrs: true, set_caret: true }
        );
        // Partial commit with identical preedit/cursor/hl MUST still set all three flags!
        assert_eq!(
            plan_preedit_edit(true, true, true, (&p_abc, 3, Some((0, 1))), (&p_abc, 3, Some((0, 1)))),
            DocEditPlan { set_text: true, set_attrs: true, set_caret: true }
        );

        // 2. text_changed == true -> all three true (SetText clears attrs and resets selection).
        assert_eq!(
            plan_preedit_edit(true, true, false, (&p_abc, 3, Some((0, 1))), (&p_abd, 3, Some((0, 1)))),
            DocEditPlan { set_text: true, set_attrs: true, set_caret: true }
        );

        // 3. text_changed == false && hl_changed == true && cursor_changed == false -> attrs only.
        assert_eq!(
            plan_preedit_edit(true, true, false, (&p_abc, 3, Some((0, 1))), (&p_abc, 3, Some((1, 2)))),
            DocEditPlan { set_text: false, set_attrs: true, set_caret: false }
        );

        // 4. text_changed == false && hl_changed == false && cursor_changed == true -> caret only.
        assert_eq!(
            plan_preedit_edit(true, true, false, (&p_abc, 3, Some((0, 1))), (&p_abc, 2, Some((0, 1)))),
            DocEditPlan { set_text: false, set_attrs: false, set_caret: true }
        );

        // 5. text_changed == false && hl_changed == true && cursor_changed == true -> attrs + caret, NO SetText.
        assert_eq!(
            plan_preedit_edit(true, true, false, (&p_abc, 3, Some((0, 1))), (&p_abc, 1, Some((1, 1)))),
            DocEditPlan { set_text: false, set_attrs: true, set_caret: true }
        );

        // 6. text_changed == false && hl_changed == false && cursor_changed == false -> zero TSF document writes.
        assert_eq!(
            plan_preedit_edit(true, true, false, (&p_abc, 3, Some((0, 1))), (&p_abc, 3, Some((0, 1)))),
            DocEditPlan { set_text: false, set_attrs: false, set_caret: false }
        );
    }

    #[test]
    fn comp_anchor_cache_hit_miss_aba_clear_and_unusable_rect_rejection() {
        let mut cache = CompAnchorCache::default();
        assert!(cache.is_empty());
        assert_eq!(cache.get(10, 20), None);

        // Degenerate rects (bottom <= top) are rejected by record.
        let bad_zero = Rect { left: 0, top: 0, right: 0, bottom: 0 };
        let bad_inverted = Rect { left: 100, top: 220, right: 120, bottom: 200 };
        cache.record(10, 20, bad_zero, 0x1111);
        assert!(cache.is_empty());
        cache.record(10, 20, bad_inverted, 0x1111);
        assert!(cache.is_empty());

        // Valid rect hits iff BOTH comp_key and ctx_key match.
        let r1 = Rect { left: 100, top: 200, right: 116, bottom: 222 };
        cache.record(10, 20, r1, 0xABCD);
        assert!(!cache.is_empty());
        assert_eq!(cache.get(10, 20), Some((r1, 0xABCD)));
        assert_eq!(cache.get(11, 20), None, "different comp_key must miss");
        assert_eq!(cache.get(10, 21), None, "different ctx_key must miss");

        // Anti-ABA clear on partial commit / end composition prevents colliding with a newly allocated ITfComposition at same address.
        cache.clear();
        assert!(cache.is_empty());
        assert_eq!(cache.get(10, 20), None, "cleared cache must miss even when comp_key == 10 is reused");
    }

    #[test]
    fn layout_retry_gate_gen_mismatch_in_flight_rollback_cap_destroy_and_same_rect_skip() {
        let r_fallback = Rect { left: 100, top: 200, right: 116, bottom: 222 };
        let r_moved = Rect { left: 100, top: 240, right: 116, bottom: 262 };

        // 1. Same-rect check vs moved-rect vs None (Fallback C) vs degenerate rect.
        let g_shown = LayoutRetryGate::new(5, 1, 2, Some(r_fallback));
        assert!(!g_shown.should_redraw(r_fallback), "identical rect must skip redraw");
        assert!(g_shown.should_redraw(r_moved), "different usable rect must redraw");
        assert!(!g_shown.should_redraw(Rect { left: 0, top: 0, right: 0, bottom: 0 }), "unusable rect must not redraw");
        let g_none = LayoutRetryGate::new(5, 1, 2, None);
        assert!(g_none.should_redraw(r_fallback), "Fallback C (None) must draw on first usable rect");

        // 2. Generation mismatch or comp/ctx mismatch clears stale gate.
        let mut slot = Some(LayoutRetryGate::new(5, 1, 2, Some(r_fallback)));
        assert!(!step_gate_on_event(&mut slot, LayoutEvent::Change, 6, 1, 2), "stale ui_gen must fail and clear");
        assert!(slot.is_none());

        let mut slot = Some(LayoutRetryGate::new(5, 1, 2, Some(r_fallback)));
        assert!(!step_gate_on_event(&mut slot, LayoutEvent::Change, 5, 99, 2), "mismatched comp_key must clear");
        assert!(slot.is_none());

        // 3. in_flight guard prevents concurrent re-entry; Err rollback restores in_flight=false; 3-attempt cap exhausts & clears.
        let mut slot = Some(LayoutRetryGate::new(5, 1, 2, None));
        // Attempt 1 starts.
        assert!(step_gate_on_event(&mut slot, LayoutEvent::Change, 5, 1, 2));
        assert!(slot.as_ref().unwrap().in_flight);
        assert_eq!(slot.as_ref().unwrap().attempts, 1);
        // Second TF_LC_CHANGE while in_flight is ignored (does not increment attempts).
        assert!(!step_gate_on_event(&mut slot, LayoutEvent::Change, 5, 1, 2));
        assert_eq!(slot.as_ref().unwrap().attempts, 1);
        // Request Err rolls back in_flight=false without exhausting (< 3).
        assert!(!slot.as_mut().unwrap().finish_failed_attempt());
        assert!(!slot.as_ref().unwrap().in_flight);

        // Attempt 2 starts and fails inside ASYNC_READ.
        assert!(step_gate_on_event(&mut slot, LayoutEvent::Change, 5, 1, 2));
        assert_eq!(slot.as_ref().unwrap().attempts, 2);
        assert!(!slot.as_mut().unwrap().finish_failed_attempt());

        // Attempt 3 starts and fails -> reaches MAX_LAYOUT_RETRY_ATTEMPTS = 3 and exhausts.
        assert_eq!(MAX_LAYOUT_RETRY_ATTEMPTS, 3);
        assert!(step_gate_on_event(&mut slot, LayoutEvent::Change, 5, 1, 2));
        assert_eq!(slot.as_ref().unwrap().attempts, 3);
        assert!(slot.as_mut().unwrap().finish_failed_attempt(), "3rd failure hits cap");
        slot = None;
        assert!(slot.is_none());

        // Also verify try_begin directly blocks a 4th attempt if gate wasn't cleared yet.
        let mut capped = LayoutRetryGate::new(5, 1, 2, None);
        capped.attempts = MAX_LAYOUT_RETRY_ATTEMPTS;
        assert_eq!(capped.try_begin(5, 1, 2), BeginRetry::BusyOrExhausted);

        // 4. TF_LC_DESTROY clears gate immediately; LayoutEvent::Other is ignored without clearing.
        let mut slot = Some(LayoutRetryGate::new(5, 1, 2, Some(r_fallback)));
        assert!(!step_gate_on_event(&mut slot, LayoutEvent::Other, 5, 1, 2));
        assert!(slot.is_some());
        assert!(!step_gate_on_event(&mut slot, LayoutEvent::Destroy, 5, 1, 2));
        assert!(slot.is_none(), "TF_LC_DESTROY must clear gate");
    }
}
