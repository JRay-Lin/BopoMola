//! `Engine::unfinished_matches`: whether a text could be what the unfinished syllable is about to become. The macOS shell keeps the model's
//! ghost text while it holds (docs/spec/privacy.md §12).
use core::engine::*;
use std::sync::Arc;

fn engine() -> Engine {
    let lex = core::Lexicon::parse("ㄏㄞˊ 還 -1\nㄏㄨㄢˊ 還 -1\nㄗㄠˇ 早 -1\nㄓㄠˇ 找 -1\n˙ㄅㄚ 吧 -1\nㄋㄧˇ 你 -1\nㄉㄧㄢˇ 點 -1\n").unwrap();
    Engine::with_lexicon(Arc::new(lex), Layout::Standard)
}

fn typed(symbols: &str) -> Engine {
    let mut e = engine();
    for c in symbols.chars() {
        e.key(Key::ch(Layout::Standard.key_of_symbol(c).unwrap(), 0)).unwrap();
    }
    e
}

#[test]
fn the_symbols_typed_so_far_begin_a_reading_of_the_first_character() {
    for (symbols, text, want) in [
        ("ㄗ", "早點回家", true),
        ("ㄗㄠ", "早", true),
        ("ㄗㄡ", "早", false),
        ("ㄓ", "早", false),
        ("ㄏ", "還", true),
        ("ㄏㄞ", "還", true),
        ("ㄏㄨ", "還", true),
        ("ㄅ", "吧", true), // the neutral tone's mark comes first in the reading
        ("ㄉㄧ", "早點", false), // the first character, not a later one
        ("ㄗ", "魑", false),
        ("ㄗ", "，早", false),
        ("ㄗ", "", false),
    ] {
        assert_eq!(typed(symbols).unfinished_matches(text), want, "{symbols} {text}");
    }
}

#[test]
fn nothing_unfinished_matches_nothing() {
    let mut e = typed("ㄋㄧ");
    assert!(e.unfinished_matches("你"));
    e.key(Key::ch('3', 0)).unwrap();
    assert!(!e.unfinished_matches("你"), "finished");
    assert!(!engine().unfinished_matches("你"), "nothing typed");
}
