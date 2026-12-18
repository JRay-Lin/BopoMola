//! Testable settings-reload decision plan (LINUX-W2-PARITY §3.3): mirrors `Reloader::apply` with injectable callbacks so
//! `cargo test -p bopomola-engine` covers all four branches (unchanged, rebuild success, rebuild failure fallback, in-place)
//! and verifies that the Double Pinyin payload is loaded at most once outside `SHARED` and forwarded through every call site,
//! even though `[[bin]]` sets `test = false`.

use shanjie_win_proto::settings::Settings;

/// Which branch [`apply`] took.
#[derive(Debug, PartialEq, Eq)]
pub enum Applied {
    /// `affects_anything` returned `false`; payload was not loaded.
    Unchanged,
    /// `affects_rebuild` succeeded and the rebuilt engine was installed with `payload`.
    Rebuilt { gen: u64 },
    /// `affects_rebuild` failed; previous packs, layout, and (when `chewing_lists` changed) key/punct habits were kept,
    /// and the rest (including Double Pinyin `payload`) was applied in place.
    FallbackInPlace { gen: u64 },
    /// Non-rebuild settings were applied in place with `payload`.
    InPlace { gen: u64 },
}

/// Runs one settings-reload decision step and updates `*current` to the resulting active settings.
///
/// Guarantees:
/// - `load_payload(&next)` is never called when `affects_anything` is `false`.
/// - `load_payload(&next)` is called exactly once when `affects_anything` is `true`, before any rebuild or in-place apply,
///   and the exact same `&P` is passed to `rebuild` + `install_rebuilt` (or `rebuild` + fallback `apply_in_place`, or
///   direct `apply_in_place`).
#[allow(clippy::too_many_arguments)]
pub fn apply<P, E>(
    current: &mut Settings,
    next: Settings,
    affects_anything: impl FnOnce(&Settings, &Settings) -> bool,
    affects_rebuild: impl FnOnce(&Settings, &Settings) -> bool,
    chewing_lists: impl Fn(&Settings) -> bool,
    mut on_diag_log: impl FnMut(bool),
    load_payload: impl FnOnce(&Settings) -> P,
    wait_cooldown: impl FnOnce(),
    rebuild: impl FnOnce(&Settings, &P) -> Option<E>,
    install_rebuilt: impl FnOnce(E, &Settings, &P) -> u64,
    apply_in_place: impl FnOnce(&Settings, &P) -> u64,
) -> Applied {
    if !affects_anything(current, &next) {
        *current = next;
        return Applied::Unchanged;
    }
    if current.diag_log != next.diag_log {
        on_diag_log(next.diag_log);
    }
    let payload = load_payload(&next);
    if affects_rebuild(current, &next) {
        wait_cooldown();
        if let Some(new_eng) = rebuild(&next, &payload) {
            let gen = install_rebuilt(new_eng, &next, &payload);
            *current = next;
            return Applied::Rebuilt { gen };
        }
        // Rebuild failed: keep the live engine's nine packs and layout; apply everything else (including Double Pinyin).
        let mut kept = next;
        kept.copy_pack_flags_from(current);
        kept.layout = current.layout;
        // MEM-MODE-SWITCH-1: the live engine keeps its load mode, and the next settings change that reaches this pass retries the rebuild.
        kept.asset_mode = current.asset_mode;
        // The punctuation table goes with the engine that was built, so the key habits stay with it too.
        if chewing_lists(current) != chewing_lists(&kept) {
            kept.key_scheme = current.key_scheme;
            kept.punct_layout = current.punct_layout;
        }
        let gen = apply_in_place(&kept, &payload);
        *current = kept;
        return Applied::FallbackInPlace { gen };
    }
    let gen = apply_in_place(&next, &payload);
    *current = next;
    Applied::InPlace { gen }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::RefCell;

    fn chewing(s: &Settings) -> bool {
        s.key_scheme >= 2 && s.punct_layout >= 2
    }

    #[test]
    fn unchanged_skips_payload_load_and_updates_current() {
        let mut cur = Settings::default();
        let next = cur.clone();
        let loads = RefCell::new(0usize);
        let r = apply(
            &mut cur,
            next,
            |_, _| false,
            |_, _| panic!("affects_rebuild must not run"),
            chewing,
            |_| panic!("diag_log unchanged"),
            |_| {
                *loads.borrow_mut() += 1;
                "payload"
            },
            || panic!("no cooldown"),
            |_, _| -> Option<u32> { panic!("no rebuild") },
            |_, _, _| panic!("no install"),
            |_, _| panic!("no in-place"),
        );
        assert_eq!(r, Applied::Unchanged);
        assert_eq!(*loads.borrow(), 0);
    }

    #[test]
    fn rebuild_success_loads_payload_once_and_passes_to_rebuild_and_install() {
        let mut cur = Settings { layout: 2, shuangpin_scheme: 2, shuangpin_custom_gen: 1, pack_medical: false, ..Settings::default() };
        let mut next = cur.clone();
        // Switching PackMedical while ShuangpinScheme=2 stays unchanged still loads the custom payload for the rebuilt engine.
        next.pack_medical = true;
        let log = RefCell::new(Vec::<String>::new());
        let r = apply(
            &mut cur,
            next.clone(),
            |_, _| true,
            |a, b| a.pack_medical != b.pack_medical,
            chewing,
            |_| {},
            |s| {
                log.borrow_mut().push(format!("load:scheme={}:gen={}", s.shuangpin_scheme, s.shuangpin_custom_gen));
                "custom-bytes".to_string()
            },
            || log.borrow_mut().push("cooldown".into()),
            |s, p| {
                log.borrow_mut().push(format!("rebuild:med={}:{p}", s.pack_medical));
                Some(42u32)
            },
            |eng, s, p| {
                log.borrow_mut().push(format!("install:eng={eng}:med={}:{p}", s.pack_medical));
                7
            },
            |_, _| panic!("in-place must not run on rebuild success"),
        );
        assert_eq!(r, Applied::Rebuilt { gen: 7 });
        assert!(cur.pack_medical);
        assert_eq!(
            *log.borrow(),
            vec![
                "load:scheme=2:gen=1",
                "cooldown",
                "rebuild:med=true:custom-bytes",
                "install:eng=42:med=true:custom-bytes",
            ]
        );
    }

    #[test]
    fn rebuild_failure_keeps_packs_layout_and_habits_and_forwards_payload_in_place() {
        let mut cur = Settings {
            key_scheme: 2,
            punct_layout: 2,
            layout: 2,
            pack_medical: false,
            pack_legal: false,
            pack_astro: false,
            shuangpin_scheme: 0,
            shuangpin_custom_gen: 0,
            english_raw_preedit: false,
            ..Settings::default()
        };
        let mut next = cur.clone();
        next.pack_medical = true;
        next.pack_legal = true;
        next.pack_astro = true;
        next.layout = 3;
        next.key_scheme = 1; // flips chewing_lists(2,2) -> (1,2)
        next.punct_layout = 0;
        next.shuangpin_scheme = 2;
        next.shuangpin_custom_gen = 3;
        next.english_raw_preedit = true;

        let log = RefCell::new(Vec::<String>::new());
        let r = apply(
            &mut cur,
            next,
            |_, _| true,
            |_, _| true,
            chewing,
            |_| {},
            |s| {
                log.borrow_mut().push(format!("load:scheme={}:gen={}", s.shuangpin_scheme, s.shuangpin_custom_gen));
                "custom-bytes".to_string()
            },
            || log.borrow_mut().push("cooldown".into()),
            |_, p| -> Option<u32> {
                log.borrow_mut().push(format!("rebuild-fail:{p}"));
                None
            },
            |_, _, _| panic!("install must not run on rebuild failure"),
            |kept, p| {
                log.borrow_mut().push(format!(
                    "in-place:med={}:leg={}:ast={}:layout={}:ks={}:pl={}:sp={}:raw={}:{p}",
                    kept.pack_medical,
                    kept.pack_legal,
                    kept.pack_astro,
                    kept.layout,
                    kept.key_scheme,
                    kept.punct_layout,
                    kept.shuangpin_scheme,
                    kept.english_raw_preedit,
                ));
                9
            },
        );
        assert_eq!(r, Applied::FallbackInPlace { gen: 9 });
        assert!(!cur.pack_medical && !cur.pack_legal && !cur.pack_astro);
        assert_eq!((cur.layout, cur.key_scheme, cur.punct_layout), (2, 2, 2));
        assert_eq!((cur.shuangpin_scheme, cur.shuangpin_custom_gen, cur.english_raw_preedit), (2, 3, true));
        assert_eq!(
            *log.borrow(),
            vec![
                "load:scheme=2:gen=3",
                "cooldown",
                "rebuild-fail:custom-bytes",
                "in-place:med=false:leg=false:ast=false:layout=2:ks=2:pl=2:sp=2:raw=true:custom-bytes",
            ]
        );
    }

    /// MEME9-S3: a failed rebuild keeps the old `pack_acgmeme` in both directions (old on / new off, old off / new on).
    #[test]
    fn rebuild_failure_keeps_pack_acgmeme_both_ways() {
        for old in [false, true] {
            let mut cur = Settings { pack_acgmeme: old, ..Settings::default() };
            let mut next = cur.clone();
            next.pack_acgmeme = !old;
            next.rerank = !cur.rerank; // a non-pack change that must still go through
            let want_rerank = next.rerank;
            let seen = RefCell::new(None);
            let r = apply(
                &mut cur,
                next,
                |_, _| true,
                |_, _| true,
                chewing,
                |_| {},
                |_| (),
                || {},
                |_, _| -> Option<u32> { None },
                |_, _, _| panic!("install must not run on rebuild failure"),
                |kept, _| {
                    *seen.borrow_mut() = Some(kept.pack_acgmeme);
                    1
                },
            );
            assert_eq!(r, Applied::FallbackInPlace { gen: 1 });
            assert_eq!(*seen.borrow(), Some(old), "apply_in_place sees the old acgmeme flag (old={old})");
            assert_eq!(cur.pack_acgmeme, old, "current keeps the old acgmeme flag (old={old})");
            assert_eq!(cur.rerank, want_rerank, "the non-pack change is applied");
        }
    }

    #[test]
    fn in_place_loads_payload_once_and_forwards_it() {
        let mut cur = Settings { layout: 2, shuangpin_scheme: 0, diag_log: true, ..Settings::default() };
        let mut next = cur.clone();
        next.shuangpin_scheme = 2;
        next.shuangpin_custom_gen = 5;
        next.diag_log = false;
        let log = RefCell::new(Vec::<String>::new());
        let r = apply(
            &mut cur,
            next,
            |_, _| true,
            |_, _| false,
            chewing,
            |d| log.borrow_mut().push(format!("diag:{d}")),
            |s| {
                log.borrow_mut().push(format!("load:scheme={}:gen={}", s.shuangpin_scheme, s.shuangpin_custom_gen));
                "custom-v5".to_string()
            },
            || panic!("no cooldown for in-place"),
            |_, _| -> Option<u32> { panic!("no rebuild for in-place") },
            |_, _, _| panic!("no install for in-place"),
            |s, p| {
                log.borrow_mut().push(format!("in-place:scheme={}:gen={}:{p}", s.shuangpin_scheme, s.shuangpin_custom_gen));
                11
            },
        );
        assert_eq!(r, Applied::InPlace { gen: 11 });
        assert_eq!((cur.shuangpin_scheme, cur.shuangpin_custom_gen, cur.diag_log), (2, 5, false));
        assert_eq!(
            *log.borrow(),
            vec!["diag:false", "load:scheme=2:gen=5", "in-place:scheme=2:gen=5:custom-v5"]
        );
    }
}
