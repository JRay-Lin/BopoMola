//! docs/spec/keys-and-composition.md §4.1.3: the Space preference (`set_space_behavior`). Every key scheme, the Zhuyin layouts only (Double Pinyin and
//! Hanyu Pinyin keep Space as their choosing key and never reach these paths). An unfinished syllable, an open window, the entered row, the symbol
//! menu and an open digit run keep their own Space; so do a modified Space and an empty composition.
use super::*;

/// 0 the rules as they are (default), 1 at the end of the composition commit it and one space, 2 type a space unit in the composition.
pub(super) const SPACE_ORIGINAL: u8 = 0;
pub(super) const SPACE_COMMIT: u8 = 1;
pub(super) const SPACE_COMPOSE: u8 = 2;

impl Engine {
    /// Any value above 2 changes nothing (`None`, the C ABI's 2). The setting is read when Space arrives; changing it commits nothing and
    /// leaves an open window as it is, so the snapshot equals the output before the call.
    pub fn set_space_behavior(&mut self, behavior: u32) -> Result<Option<Output>, EngineError> {
        let Ok(b) = u8::try_from(behavior) else { return Ok(None) };
        if b > SPACE_COMPOSE {
            return Ok(None);
        }
        self.setting_changed();
        self.space_behavior = b;
        self.handled().map(Some)
    }

    /// The preference, for tests and the shells (0, 1 or 2).
    pub fn space_behavior(&self) -> u8 {
        self.space_behavior
    }

    /// The space this preference types: a full-width one in key scheme 2's full-width state (§4.1.2), else a half-width one.
    fn pref_space(&self) -> char {
        if self.fw() { '\u{3000}' } else { ' ' }
    }

    /// Whether a plain Space at the cursor commits (commit mode and the cursor at the end of the composition).
    pub(super) fn space_commits(&self) -> bool {
        self.space_behavior == SPACE_COMMIT && self.cursor == self.syls.len()
    }

    /// Space with no unfinished syllable, no window, no run, on a composition that is not empty: `None` under the original rules (the caller
    /// goes on to rule 15, 15m or 16a). Commit mode at the end sends what is shown, as Enter does (rule 12a: no decode again, so an applied
    /// rerank stays), then the space; anywhere else both modes type a space unit at the cursor.
    pub(super) fn pref_space_key(&mut self) -> Option<Result<Output, EngineError>> {
        if self.space_behavior == SPACE_ORIGINAL {
            return None;
        }
        if self.space_commits() {
            let mut commit = self.take_commit();
            commit.push(self.pref_space());
            return Some(Ok(self.view(true, commit)));
        }
        self.pred_dirty = true;
        let p = self.pref_space();
        Some(self.insert_token(format!("{PUNCT_PREFIX}{p}"), Some(p.to_string()), None))
    }

    /// Space on an open English run (Chinese mode, docs/spec/english-mixed.md §4.1, or the ASCII state, §9.3): `None` under the original rules.
    /// Commit mode at the end sends what is shown with the run as typed (no token, no decode again), then the space; otherwise the run ends as a
    /// token and a space unit follows, in one press (the original rules in Chinese mode take two).
    pub(super) fn pref_space_after_run(&mut self) -> Option<Result<Output, EngineError>> {
        if self.space_behavior == SPACE_ORIGINAL {
            return None;
        }
        if self.space_commits() {
            let mut commit = self.take_commit();
            commit.push(self.pref_space());
            return Some(Ok(self.view(true, commit)));
        }
        Some((|| {
            let sent = self.end_run()?;
            self.clear_pred();
            self.pred_dirty = true;
            let p = self.pref_space();
            let mut o = self.insert_token(format!("{PUNCT_PREFIX}{p}"), Some(p.to_string()), None)?;
            o.commit.insert_str(0, &sent);
            Ok(o)
        })())
    }
}
