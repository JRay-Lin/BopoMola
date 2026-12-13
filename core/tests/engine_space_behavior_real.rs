//! `set_space_behavior` (docs/spec/keys-and-composition.md §4.1.3) on the engine as the App builds it (`Engine::new` + `load_lm`, the real lexicon and
//! model): the entered prediction row and an open digit run keep their own Space, and the automatic English of docs/spec/english-mixed.md §16 (with
//! the synthetic table core/tests/fixtures/english-tiny.tsv) types the space in the press that made the token, Esc taking both back.
use core::engine::*;
use core::english_auto::Params;
use std::path::{Path, PathBuf};

fn root() -> PathBuf {
    std::env::var_os("SHANJIE_TEST_ROOT").map_or_else(|| Path::new(env!("CARGO_MANIFEST_DIR")).parent().unwrap().to_path_buf(), PathBuf::from)
}
fn app(scheme: u32, behavior: u32) -> Engine {
    let mut e = Engine::new(&root().join("data/lexicon"), Layout::Standard).unwrap();
    e.load_lm(&root().join("data/lm/bigram.sjlm")).unwrap();
    e.set_english(true).unwrap();
    e.set_english_overwrite(false).unwrap();
    e.set_auto_table(None);
    e.set_prediction(true).unwrap();
    assert!(e.set_key_scheme(scheme).unwrap().is_some());
    assert!(e.set_space_behavior(behavior).unwrap().is_some());
    e
}
fn key_of(tok: &str) -> Key {
    match tok {
        "_" => Key::new(KeyKind::Space),
        "S-_" => Key { kind: KeyKind::Space, ch: '\0', modifiers: MOD_SHIFT },
        "Esc" => Key::new(KeyKind::Esc),
        "Tab" => Key::new(KeyKind::Tab),
        t => Key::ch(t.chars().next().unwrap(), 0),
    }
}
/// Every key's (handled, preedit, commit, units, candidates shown).
fn trace(e: &mut Engine, script: &str) -> Vec<(bool, String, String, Vec<String>, usize)> {
    script.split_whitespace().map(|t| {
        let o = e.key(key_of(t)).unwrap();
        (o.handled, o.preedit.clone(), o.commit.clone(), e.syllables().to_vec(), o.candidates.len())
    }).collect()
}

/// docs/spec/prediction.md §4.2: Space on the entered row leaves it and goes on under the original rules, whatever the preference.
#[test]
fn the_entered_row_keeps_its_space() {
    for scheme in [0, 2] {
        let want = trace(&mut app(scheme, 0), "s u 3 Tab _");
        assert!(want.last().unwrap().4 > 0, "the original rules open the window");
        for b in [1, 2] {
            assert!(trace(&mut app(scheme, b), "s u 3 Tab _") == want, "scheme {scheme}, preference {b}");
        }
    }
}

/// docs/spec/english-mixed.md §7.4: the digit run's own Space (the digits win and the Space is sent on) is the original rules' in every mode, the
/// full-width state of key scheme 2 included.
#[test]
fn an_open_digit_run_keeps_its_space() {
    for (scheme, script) in [(0, "s u 3 2 0 2 6 _"), (2, "s u 3 2 0 2 6 _"), (2, "S-_ s u 3 2 0 2 6 _")] {
        let want = trace(&mut app(scheme, 0), script);
        for b in [1, 2] {
            assert!(trace(&mut app(scheme, b), script) == want, "scheme {scheme} {script:?}, preference {b}");
        }
    }
}

/// docs/spec/english-mixed.md §16: English at Space types the space in the same press; Esc right after takes the token and that space back to the
/// syllable, as Esc right after the token does under the original rules.
#[test]
fn automatic_english_types_the_space_and_esc_takes_both_back() {
    let auto = |b| {
        let mut e = app(0, b);
        assert!(e.load_auto_english(&root().join("core/tests/fixtures/english-tiny.tsv")));
        e.set_auto_params(Params { theta: -100.0, ..Params::default() });
        e
    };
    let mut o = auto(0);
    let orig = trace(&mut o, "s p e e c h _");
    assert!(o.english_reverted() == Some(Revert::Auto) && orig.last().unwrap().1 == "speech");
    let undone = trace(&mut o, "Esc");

    let mut c = auto(2);
    let t = trace(&mut c, "s p e e c h _");
    assert!(t.last().unwrap().1 == "speech " && c.syllables() == ["_punct_speech", "_punct_ "]);
    assert!(trace(&mut c, "Esc") == undone, "Esc takes the token and its space back to the syllable");

    let mut s = auto(1);
    let t = trace(&mut s, "s p e e c h _");
    assert!(t.last().unwrap().2 == "speech " && s.syllables().is_empty());
}
