//! Cross-platform two-level symbol menu (`Engine::set_symbol_menu_enabled`, `shanjie_engine_set_symbol_menu`):
//! docs/spec/keys-and-composition.md §4.1.2.
use core::engine::*;
use core::ffi::*;
use core::learn::PUNCT_PREFIX;
use core::Lexicon;
use std::ptr;
use std::sync::Arc;

fn lex() -> Arc<Lexicon> {
    Arc::new(Lexicon::parse("ㄋㄧˇ 你 -1.0\nㄋㄧˇ 擬 -2.0\nㄨㄛˇ 我 -1.0\n").unwrap())
}

const MENU: &str = "⋯\n※\n常用=，、。．\n括號=（）「」〔〕\n數字=〇一二三\n";

fn eng(scheme: u32, layout: Layout) -> Engine {
    let mut e = Engine::with_lexicon(lex(), layout);
    assert!(e.set_key_scheme(scheme).unwrap().is_some());
    assert!(e.set_symbol_menu(MENU.as_bytes()));
    e
}

fn k(e: &mut Engine, key: Key) -> Output {
    e.key(key).unwrap()
}
fn ch(e: &mut Engine, c: char) -> Output {
    k(e, Key::ch(c, 0))
}
fn ctl(e: &mut Engine, c: char) -> Output {
    k(e, Key::ch(c, MOD_CONTROL))
}
fn kind(e: &mut Engine, kind: KeyKind) -> Output {
    k(e, Key::new(kind))
}
fn list(o: &Output) -> Vec<&str> {
    o.candidates.iter().map(String::as_str).collect()
}
fn is_punct_unit(e: &Engine, i: usize, mark: &str) -> bool {
    e.syllables().get(i).is_some_and(|s| s.strip_prefix(PUNCT_PREFIX) == Some(mark))
}

#[test]
fn defaults_and_scheme_0_1_enable_only_plain_backtick() {
    for scheme in [0u32, 1] {
        for layout in [Layout::Standard, Layout::Eten] {
            let mut e = eng(scheme, layout);
            assert!(!e.symbol_menu_enabled(), "scheme {scheme} defaults off");
            // Default off: plain backtick follows scheme 0 (·) or scheme 1 (backtick_leader `).
            let o = ch(&mut e, '`');
            assert!(o.handled && o.selected.is_none());
            if scheme == 0 {
                assert!(o.preedit == "·", "scheme 0 default backtick inserts ·");
            } else {
                assert!(o.preedit == "`", "scheme 1 default backtick opens leader");
            }

            // Enable symbol menu: plain backtick opens menu, Ctrl+0 and Ctrl+1 still pass through.
            let mut e = eng(scheme, layout);
            e.set_symbol_menu_enabled(true).unwrap();
            assert!(e.symbol_menu_enabled());
            for c in ['0', '1'] {
                let o = ctl(&mut e, c);
                assert!(!o.handled && o.selected.is_none(), "scheme {scheme} must never claim Ctrl+{c}");
            }
            let o = ch(&mut e, '`');
            assert!(o.handled && o.selected == Some(0) && o.preedit.is_empty());
            assert_eq!(list(&o), ["⋯", "※", "常用", "括號", "數字"]);

            // Descend into category and pick symbol -> inserted as punctuation unit (not learned).
            let o = ch(&mut e, '3'); // 常用
            assert!(o.handled && o.selected == Some(0));
            assert_eq!(list(&o), ["，", "、", "。", "．"]);
            let o = ch(&mut e, '2'); // 、
            assert!(o.handled && o.selected.is_none() && o.preedit == "、");
            assert!(is_punct_unit(&e, 0, "、"));

            // Second-level Esc and Backspace close the whole menu immediately.
            for close_key in [KeyKind::Esc, KeyKind::Backspace] {
                let o = ch(&mut e, '`');
                assert!(o.selected == Some(0));
                let o = ch(&mut e, '4'); // 括號
                assert_eq!(list(&o), ["（", "）", "「", "」", "〔", "〕"]);
                let o = kind(&mut e, close_key);
                assert!(o.handled && o.selected.is_none() && o.preedit == "、");
            }

            // Engine::reset preserves symbol_menu_override.
            let _ = e.reset(ResetMode::Discard);
            assert!(e.symbol_menu_enabled());
            let o = ch(&mut e, '`');
            assert!(o.handled && o.selected == Some(0));
        }
    }
}

#[test]
fn scheme_2_default_on_and_disable_closes_all_three_keys_and_open_menu() {
    let mut e = eng(2, Layout::Standard);
    assert!(e.symbol_menu_enabled(), "scheme 2 defaults on");

    // Turning off while open closes the menu immediately in the snapshot.
    let o = ch(&mut e, '`');
    assert!(o.selected == Some(0));
    let o = e.set_symbol_menu_enabled(false).unwrap();
    assert!(o.handled && o.selected.is_none() && o.candidates.is_empty());
    assert!(!e.symbol_menu_enabled());

    // All three keys are disabled when off under scheme 2.
    for c in ['0', '1'] {
        let o = ctl(&mut e, c);
        assert!(!o.handled && o.selected.is_none(), "scheme 2 off: Ctrl+{c} passes through");
    }
    let o = ch(&mut e, '`');
    assert!(o.handled && o.selected.is_none() && o.preedit == "·", "scheme 2 off: backtick falls back to ·");
}

#[test]
fn set_key_scheme_closes_open_symbol_menu_when_enabled_becomes_false() {
    // SEC-SM-04: without an explicit override, switching scheme 2 -> 0 or 1 makes symbol_menu_enabled() false and closes c.sym != 0.
    for target in [0u32, 1] {
        let mut e = eng(2, Layout::Standard);
        let o = ch(&mut e, '`');
        assert!(o.selected == Some(0));
        let o = e.set_key_scheme(target).unwrap().unwrap();
        assert!(o.handled && o.selected.is_none() && o.candidates.is_empty(), "switch 2 -> {target} closes open symbol menu");
    }
    // With an explicit override = true, switching scheme 2 -> 0 keeps symbol menu enabled (and open).
    let mut e = eng(2, Layout::Standard);
    e.set_symbol_menu_enabled(true).unwrap();
    let o = ch(&mut e, '`');
    assert!(o.selected == Some(0));
    let o = e.set_key_scheme(0).unwrap().unwrap();
    assert!(o.handled && o.selected == Some(0), "explicit override=true keeps symbol menu open across scheme switch");
}

#[test]
fn open_symbol_menu_rule1_passthrough_matches_may_eat() {
    // SEC-SM-02: Rule 1 modifiers pass through without closing c.sym != 0, except scheme-1 Zhuyin CapsLock+Shift+letter which is eaten.
    for scheme in [0u32, 1, 2] {
        for layout in [Layout::Standard, Layout::Eten] {
            let mut e = eng(scheme, layout);
            e.set_symbol_menu_enabled(true).unwrap();
            let opened = ch(&mut e, '`');
            assert!(opened.selected == Some(0));

            let passthrough_keys = [
                Key::ch('c', MOD_COMMAND),
                Key { kind: KeyKind::Backspace, ch: '\0', modifiers: MOD_COMMAND }, // ⌘⌫ must pass through, not forget/close
                Key::ch('a', MOD_OPTION),
                Key::ch(',', MOD_OPTION | MOD_SHIFT),
                Key { kind: KeyKind::Backspace, ch: '\0', modifiers: MOD_OPTION },
                Key::ch('a', MOD_CAPSLOCK),
                Key::ch('1', MOD_SHIFT | MOD_CAPSLOCK), // non-letter with Caps+Shift
                Key::ch('a', MOD_CONTROL | MOD_CAPSLOCK),
                Key::keypad('1', MOD_CONTROL),
                Key::keypad('+', MOD_CONTROL),
            ];
            for key in passthrough_keys {
                let o = k(&mut e, key);
                assert!(!o.handled && o.selected == Some(0) && o.total == 5, "scheme {scheme}: Rule 1 key must pass through and keep menu open");
            }

            // CapsLock+Shift+letter: eaten ONLY in scheme 1 Zhuyin, passed through in scheme 0 and 2.
            let csl = k(&mut e, Key::ch('a', MOD_SHIFT | MOD_CAPSLOCK));
            if scheme == 1 {
                assert!(csl.handled && csl.selected == Some(0) && csl.total == 5, "scheme 1 Zhuyin Caps+Shift+letter is eaten");
            } else {
                assert!(!csl.handled && csl.selected == Some(0) && csl.total == 5, "scheme {scheme} Caps+Shift+letter passes through");
            }

            // Regular eaten keys stay eaten and keep menu open.
            for eaten in [
                Key::ch('a', 0),
                Key::ch('a', MOD_SHIFT),
                Key::ch(',', MOD_CONTROL),
                Key::ch('1', MOD_CONTROL | MOD_SHIFT),
                Key::new(KeyKind::Tab),
                Key::new(KeyKind::Home),
                Key::ch('`', 0),
            ] {
                let o = k(&mut e, eaten);
                assert!(o.handled && o.selected == Some(0) && o.total == 5);
            }
        }
    }
}

#[test]
fn set_ascii_closes_symbol_menu_even_when_ascii_on_is_false() {
    // Eten (!ascii_on()) and Standard+abbreviation (!ascii_on()) must still close an open symbol menu on set_ascii(true).
    for (layout, abbr) in [(Layout::Eten, false), (Layout::Standard, true), (Layout::Standard, false)] {
        let mut e = eng(0, layout);
        e.set_abbreviation(abbr).unwrap();
        e.set_symbol_menu_enabled(true).unwrap();
        let o = ch(&mut e, '`');
        assert!(o.selected == Some(0));
        let o = e.set_ascii(true).unwrap();
        assert!(o.handled && o.selected.is_none() && o.candidates.is_empty(), "abbr={abbr}: set_ascii(true) closes symbol menu");
    }
}

#[test]
fn flypy_and_pinyin_keep_punct_popup_leader_when_symbol_menu_enabled() {
    for layout in [Layout::Flypy, Layout::Pinyin] {
        for scheme in [0u32, 1, 2] {
            let mut e = eng(scheme, layout);
            e.set_symbol_menu_enabled(true).unwrap();
            let o = ch(&mut e, '`');
            assert!(o.handled && o.selected.is_none() && o.preedit == "`", "scheme {scheme}: backtick opens PunctPopup::Leader, not symbol menu");
        }
    }
}

#[test]
fn c_abi_set_symbol_menu_toggles_and_closes_open_menu() {
    let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../data/lexicon");
    let c_dir = std::ffi::CString::new(dir.to_str().unwrap()).unwrap();
    let mut e: *mut ShanjieEngine = ptr::null_mut();
    let rc = unsafe { shanjie_engine_new(c_dir.as_ptr(), 0, &mut e) };
    assert_eq!(rc, 0, "shanjie_engine_new with data/lexicon succeeds");
    assert!(!e.is_null());
    let mut o: *mut ShanjieOutput = ptr::null_mut();
    assert_eq!(unsafe { shanjie_engine_set_symbol_menu(e, 1, &mut o) }, 0);
    assert!(!o.is_null());
    unsafe { shanjie_output_free(o) };

    let backtick = ShanjieKey { kind: 1, ch: '`' as u32, modifiers: 0 };
    assert_eq!(unsafe { shanjie_engine_key(e, backtick, &mut o) }, 0);
    assert!(unsafe { (*o).handled == 1 && (*o).candidate_selected == 0 && (*o).candidate_count > 0 });
    unsafe { shanjie_output_free(o) };

    // Turning off closes the open symbol menu immediately in the returned snapshot.
    assert_eq!(unsafe { shanjie_engine_set_symbol_menu(e, 0, &mut o) }, 0);
    assert!(unsafe { (*o).handled == 1 && (*o).candidate_selected == -1 && (*o).candidate_count == 0 });
    unsafe { shanjie_output_free(o) };

    unsafe { shanjie_engine_free(e) };
}
