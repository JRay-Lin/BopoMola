//! `set_prediction_english_only` (the C ABI's `set_prediction(2)`, docs/spec/prediction.md §7): the macOS app shows no Chinese prediction row.
//! On the engine the app builds: the open English run keeps its row, nothing else has one, and what the keys write is the same.
use core::engine::*;
use core::eval::{parse_rows, usable};
use core::lm::Profile;
use std::path::{Path, PathBuf};

fn root() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).parent().unwrap().to_path_buf()
}

fn engine(english_only: bool) -> Engine {
    let mut e = Engine::new(&root().join("data/lexicon"), Layout::Standard).unwrap();
    e.load_lm(&root().join("data/lm/bigram.sjlm")).unwrap();
    e.set_english(true).unwrap();
    e.set_english_overwrite(false).unwrap();
    if english_only {
        e.set_prediction_english_only().unwrap();
    }
    e
}

fn typ(e: &mut Engine, keys: &str) -> Output {
    let mut o = None;
    for c in keys.chars() {
        let k = match c {
            ' ' => Key::new(KeyKind::Space),
            'A'..='Z' => Key::ch(c.to_ascii_lowercase(), MOD_SHIFT),
            _ => Key::ch(c, 0),
        };
        o = Some(e.key(k).unwrap());
    }
    o.unwrap()
}

#[test]
fn only_the_english_run_has_a_row() {
    let (mut on, mut only) = (engine(false), engine(true));
    only.set_pred_async(true); // a Chinese row would be owed to a job; the English one never is
    // 我, 我想, 我想ㄏ, behind digits (3 ㄉ), behind an English token.
    for keys in ["ji3", "ji3vu;3", "ji3vu;3c", "ji33 2", "Mac 2"] {
        for e in [&mut on, &mut only] {
            e.reset(ResetMode::Discard);
        }
        let (a, b) = (typ(&mut on, keys), typ(&mut only, keys));
        assert!(b.candidates.is_empty() && !only.pred_pending(), "{keys}");
        assert_eq!((a.preedit, a.commit), (b.preedit, b.commit), "{keys}");
    }
    for keys in ["K", "Ka", "Kar"] {
        for e in [&mut on, &mut only] {
            e.reset(ResetMode::Discard);
        }
        let (a, b) = (typ(&mut on, keys), typ(&mut only, keys));
        assert!(!b.candidates.is_empty(), "{keys}");
        assert_eq!(a.candidates, b.candidates, "{keys}");
    }
    let tab = only.key(Key::new(KeyKind::Tab)).unwrap();
    assert_eq!(tab.selected, Some(0), "Tab enters it");
    let word = tab.candidates[0].clone();
    assert_eq!(only.key(Key::new(KeyKind::Enter)).unwrap().preedit, word);
}

#[test]
fn an_unfinished_syllable_opens_no_window() {
    let mut e = engine(true);
    typ(&mut e, "ji3vu");
    let o = e.key(Key::new(KeyKind::Down)).unwrap();
    assert!(o.handled && o.candidates.is_empty() && o.commit.is_empty(), "an unfinished syllable has nothing to list");
    assert_eq!(o.preedit, "我ㄒㄧ");
}

/// The homophone window: without the row's items in front it is the same list in the same order, and choosing a word writes the same.
#[test]
fn the_window_is_the_lexicons_list() {
    fn walk(e: &mut Engine) -> Vec<String> {
        let mut o = e.key(Key::new(KeyKind::Down)).unwrap();
        let mut all = Vec::new();
        for _ in 0..o.total {
            all.push(o.candidates[o.selected.unwrap()].clone());
            o = e.key(Key::new(KeyKind::Right)).unwrap();
        }
        all
    }
    let (mut on, mut only) = (engine(false), engine(true));
    let mut rows = 0;
    for keys in ["ji3vu;3", "rup wu0 ", "su3cl3", "5j/ jp6", "ji3vu;3ck "] {
        for e in [&mut on, &mut only] {
            e.reset(ResetMode::Discard);
        }
        let row = typ(&mut on, keys).candidates;
        rows += row.len();
        typ(&mut only, keys);
        let (a, b) = (walk(&mut on), walk(&mut only));
        assert!(b.len() > 3, "{keys}");
        let rest = |l: &[String]| l.iter().filter(|w| !row.contains(w)).cloned().collect::<Vec<_>>();
        assert_eq!(rest(&a), rest(&b), "{keys}");
        let word = rest(&b)[1].clone();
        let mut sent = Vec::new();
        for e in [&mut on, &mut only] {
            e.key(Key::new(KeyKind::Esc)).unwrap();
            let mut o = e.key(Key::new(KeyKind::Down)).unwrap();
            while o.candidates[o.selected.unwrap()] != word {
                o = e.key(Key::new(KeyKind::Right)).unwrap();
            }
            let picked = e.key(Key::new(KeyKind::Enter)).unwrap();
            assert!(picked.preedit.contains(&word), "{keys}");
            sent.push(e.key(Key::new(KeyKind::Enter)).unwrap().commit);
        }
        assert_eq!(sent[0], sent[1], "{keys}");
    }
    assert!(rows > 0, "the control has rows");
}

#[test]
fn the_abbreviation_composer_needs_the_chinese_row() {
    let mut e = engine(true);
    e.set_abbreviation(true).unwrap();
    typ(&mut e, "su");
    typ(&mut e, "s");
    assert_eq!(e.pending_units().len(), 1, "no units nothing could turn into words");
    // Switched while units are open: they go, as when the row is turned off.
    let mut e = engine(false);
    e.set_abbreviation(true).unwrap();
    typ(&mut e, "st");
    assert_eq!(e.pending_units().len(), 2);
    e.set_prediction_english_only().unwrap();
    assert!(e.pending_units().is_empty());
}

/// Every key of the dev rows: the composition and what is sent do not depend on the row.
#[test]
fn what_is_written_is_the_same() {
    let lex = load_lexicon(&root().join("data/lexicon")).unwrap();
    let mut files: Vec<PathBuf> = std::fs::read_dir(root().join("eval/dev")).unwrap().filter_map(|f| f.ok().map(|f| f.path())).filter(|p| p.extension().is_some_and(|x| x == "txt")).collect();
    files.sort();
    let rows: Vec<_> = files.iter().flat_map(|f| parse_rows(&std::fs::read_to_string(f).unwrap()).unwrap()).collect();
    let mut rows = usable(&lex, rows);
    rows.truncate(302);
    for profile in [Profile::Chat, Profile::Formal] {
        let (mut on, mut only) = (engine(false), engine(true));
        on.set_profile(profile).unwrap();
        only.set_profile(profile).unwrap();
        for (i, r) in rows.iter().enumerate() {
            let syls = r.reading.clone().unwrap_or_else(|| lex.to_syllables(&r.sent).unwrap());
            let mut keys = Vec::new();
            for s in &syls {
                let mut tone = Key::new(KeyKind::Space);
                for c in s.chars() {
                    match Layout::Standard.key_of_tone(c) {
                        Some(t) => tone = Key::ch(t, 0),
                        None => keys.push(Key::ch(Layout::Standard.key_of_symbol(c).unwrap(), 0)),
                    }
                }
                keys.push(tone);
            }
            keys.push(Key::new(KeyKind::Enter));
            for k in keys {
                let (a, b) = (on.key(k).unwrap(), only.key(k).unwrap());
                assert!((a.handled, &a.preedit, a.cursor_utf16, &a.commit) == (b.handled, &b.preedit, b.cursor_utf16, &b.commit), "row {}", i + 1);
            }
        }
    }
}
