//! `bopomola-engine --socket` (LINUX-C4 §2.1; docs/spec/linux.md §7): the engine for the fcitx5 addon, over a Unix socket with
//! the `windows/proto` wire format. No IBus. The transport and its checks are `bopomola_engine::socket`; this module is what a
//! message does, through the shared `engine.rs` as on Windows and IBus. The only authority is the peer's uid (`SO_PEERCRED`,
//! checked at accept with the sandbox check); `allow_learning` of `Key`, `Pick` and `SetAscii` narrows learning, never widens
//! it; no left context is used.
//! R2: no frame, composition, candidate, key or app name reaches stderr; errors are fixed English lines.

use crate::engine::{self, Answer, LearnAuth};
use crate::profile::{AppIdentity, ClientPolicy};
use crate::rerank::Owner;
use bopomola_engine::{chat_apps, config, keys, socket};
use shanjie_win_proto::{self as proto, Accept, ClientMsg, HostSession, PollResult, ServerMsg};
use std::collections::{HashMap, HashSet};
use std::io::Write;
use std::os::fd::AsRawFd;
use std::os::unix::net::{UnixListener, UnixStream};
use std::sync::atomic::{AtomicU32, AtomicU64, Ordering};
use std::sync::OnceLock;
use std::time::{Duration, Instant};

/// Connections open now (taken at accept, given back when the connection's thread ends).
static LIVE: AtomicU32 = AtomicU32::new(0);
/// `Owner.conn` of the next connection (never the IBus entry's fixed 1: that entry is not in this process).
static NEXT_CONN: AtomicU64 = AtomicU64::new(1);
/// Milliseconds since [`start`] when the number of connections last changed.
static LAST_CHANGE_MS: AtomicU64 = AtomicU64::new(0);
/// Contexts with a known app per connection; past this the table starts over.
/// ponytail: clear-all at the cap; an addon has far fewer live contexts, and a context whose entry went resends on its next focus.
const APPS_MAX: usize = 4096;

fn start() -> Instant {
    static T: OnceLock<Instant> = OnceLock::new();
    *T.get_or_init(Instant::now)
}

fn touch() {
    LAST_CHANGE_MS.store(start().elapsed().as_millis() as u64, Ordering::Relaxed);
}

/// The app identity of a `SetApp` (§2.2 item 9): hashed with the per-boot key at once, the plaintext dropped on return; on the
/// Linux chat list it counts as a built-in chat app. Only the profile is chosen from it.
fn identity_of(app_id: &[u16]) -> AppIdentity {
    let name = String::from_utf16_lossy(app_id);
    let mut id = AppIdentity::from_name(&name);
    id.is_builtin_chat = id.app_id_hash.is_some() && chat_apps::is_chat_app(&name);
    id
}

fn policy(identity: Option<AppIdentity>) -> ClientPolicy {
    // §2.1 item 7: no left context, ever; no AppContainer on Linux (sandboxed peers never get this far).
    ClientPolicy { allow_left_context: false, is_app_container: false, identity: identity.unwrap_or_default() }
}

/// Updates per-connection `full_width` after `engine::key_with_full_width` returns `(a, fw)`.
/// Every `KeyScheme` or `Layout` hot-reload bumps `config_gen` atomically inside `SHARED`, and the core
/// only flips `fw` from `false -> true` when the live engine runs `KeyScheme == 2 && Layout <= 1`.
/// Keying strictly on `config_gen` (without out-of-band `ibus::SCHEME2`) eliminates any post-`SHARED`
/// reload race: if a hot-reload advanced `Out.config_gen` after the pre-key check, clears `full_width`,
/// realigns `fw_cfg_gen`, and computes `post_fw = fw != fw_in` relative to the post-clear `false`
/// baseline so server and client agree across all `(fw_in, toggled)` combinations.
#[allow(clippy::too_many_arguments)]
fn apply_post_key_full_width(
    full_width: &mut HashSet<u64>,
    fw_cfg_gen: &mut u64,
    ctx: u64,
    fw_in: bool,
    fw: bool,
    layout_ok: bool,
    out_config_gen: Option<u64>,
    post_layout_ok: impl FnOnce() -> bool,
) {
    let mut post_fw_ok = layout_ok;
    let mut post_fw = fw;
    if let Some(out_gen) = out_config_gen {
        if out_gen != 0 && out_gen != *fw_cfg_gen {
            full_width.clear();
            *fw_cfg_gen = out_gen;
            post_fw_ok = post_layout_ok();
            post_fw = fw != fw_in;
        }
    }
    if post_fw_ok && post_fw {
        if full_width.len() >= APPS_MAX && !full_width.contains(&ctx) {
            full_width.clear();
        }
        full_width.insert(ctx);
    } else {
        full_width.remove(&ctx);
    }
}

/// One key into the core. `Busy` (another holder of `SHARED`, such as the idle trim) is answered before the key reaches the core:
/// retry it as IBus does, instead of letting the client pass the key to the app.
fn key_retrying_busy(owner: Owner, key: proto::Key, policy: ClientPolicy, auth: LearnAuth, full_width: bool) -> (Answer, bool) {
    keys::retry_busy(crate::ibus::KEY_BUSY_BUDGET, crate::ibus::KEY_BUSY_BACKOFF, |a| matches!(a, Answer::Busy), || {
        engine::key_with_full_width(owner, key, policy, &[], auth, full_width)
    })
}

fn reply(a: Answer) -> ServerMsg {
    match a {
        Answer::Out(o) => ServerMsg::Out(o),
        Answer::Busy => ServerMsg::Busy,
        Answer::NotReady => ServerMsg::NotReady,
    }
}

fn send(s: &mut UnixStream, seq: u64, m: &ServerMsg) -> bool {
    proto::encode_server(seq, m).is_some_and(|f| s.write_all(&f).is_ok())
}

/// One connection after the peer checks: one `Hello` within [`socket::HELLO`], then the white-listed messages until the peer
/// leaves or breaks a rule (which drops it without an answer).
fn serve(mut s: UnixStream, conn: u64, accepted: Instant) {
    if s.set_write_timeout(Some(socket::WRITE)).is_err() {
        return;
    }
    let hello_by = accepted + socket::HELLO;
    let Ok(first) = socket::read_frame(&mut s, Some(hello_by), Some(hello_by)) else { return };
    let mut session = HostSession::default();
    // Hello.app_id is ignored: one addon connection serves every app, each context names its own with SetApp.
    let seq = match session.accept(&first) {
        Accept::Msg(seq, ClientMsg::Hello { .. }) => seq,
        Accept::VersionMismatch(seq) => {
            let _ = send(&mut s, seq, &ServerMsg::Refuse { reason: proto::REFUSE_PROTO });
            return;
        }
        _ => return,
    };
    if !engine::ready() {
        let _ = send(&mut s, seq, &ServerMsg::NotReady);
        return;
    }
    let welcome_cfg = engine::client_config();
    if !send(&mut s, seq, &ServerMsg::Welcome { build_hash: proto::BUILD_HASH, config: welcome_cfg }) {
        return;
    }
    // The same uid is the whole authority (§2.1 item 7): learning may be read. Writing is the flag of the message itself: Key,
    // Pick and SetAscii each carry the client's gate sampled with that action (`allow_learning`), and `engine.rs` ANDs it with
    // the composition's own `ctx_allow_learning`, so it only narrows. Page never writes learning and carries no flag.
    let full = LearnAuth { write: true, read: true };
    let mut apps: HashMap<u64, AppIdentity> = HashMap::new();
    let mut full_width: HashSet<u64> = HashSet::new();
    let mut fw_cfg_gen = welcome_cfg.config_gen;
    let mut composing_ctx: Option<u64> = None;
    loop {
        // No deadline between frames (a connection may idle), but a frame once begun must be in within a second.
        let Ok(f) = socket::read_frame(&mut s, None, None) else { return };
        let (seq, m) = match session.accept(&f) {
            Accept::Msg(seq, ClientMsg::Key { ctx, key, allow_learning, mut left_context }) => {
                // §2.1 item 7: a non-empty left context is never used, and zeroed.
                left_context.fill(0);
                std::hint::black_box(&left_context);
                drop(left_context);
                let composing_before = composing_ctx == Some(ctx);
                let k = proto::Key { modifiers: crate::startup::sanitize_modifiers(key.modifiers), ..key };
                let auth = LearnAuth { write: allow_learning, read: true };
                let cfg = engine::client_config();
                let (core_key, commit_only) = keys::shift_enter_prepare(
                    k,
                    composing_before,
                    cfg.layout,
                    crate::ibus::shift_enter_commit_only(),
                );
                let layout_ok = cfg.layout <= 1;
                if cfg.config_gen != fw_cfg_gen || !layout_ok {
                    full_width.clear();
                    fw_cfg_gen = cfg.config_gen;
                }
                let fw_in = layout_ok && full_width.contains(&ctx);
                crate::ibus::spawn_idle_trim_thread();
                let (mut a, fw) = key_retrying_busy(Owner { conn, ctx }, core_key, policy(apps.get(&ctx).copied()), auth, fw_in);
                let out_cfg_gen = match &mut a {
                    Answer::Out(o) => {
                        keys::shift_enter_apply(o, commit_only);
                        keys::update_composing_ctx(&mut composing_ctx, ctx, o, true, false);
                        Some(o.config_gen)
                    }
                    Answer::NotReady => {
                        composing_ctx = None;
                        None
                    }
                    Answer::Busy => None,
                };
                apply_post_key_full_width(
                    &mut full_width,
                    &mut fw_cfg_gen,
                    ctx,
                    fw_in,
                    fw,
                    layout_ok,
                    out_cfg_gen,
                    || engine::client_config().layout <= 1,
                );
                (seq, reply(a))
            }
            Accept::Msg(seq, ClientMsg::Pick { ctx, index, allow_learning }) => {
                let a = engine::pick_with_auth(Owner { conn, ctx }, index, LearnAuth { write: allow_learning, read: true });
                match &a {
                    Answer::Out(o) => keys::update_composing_ctx(&mut composing_ctx, ctx, o, false, true),
                    Answer::NotReady => composing_ctx = None,
                    Answer::Busy => {}
                }
                (seq, reply(a))
            }
            Accept::Msg(seq, ClientMsg::Page { ctx, delta }) => {
                let a = engine::page_with_auth(Owner { conn, ctx }, delta, full);
                match &a {
                    Answer::Out(o) => keys::update_composing_ctx(&mut composing_ctx, ctx, o, false, true),
                    Answer::NotReady => composing_ctx = None,
                    Answer::Busy => {}
                }
                (seq, reply(a))
            }
            Accept::Msg(seq, ClientMsg::SetAscii { ctx, on, allow_learning }) => {
                let a = engine::set_ascii_with_auth(Owner { conn, ctx }, on, LearnAuth { write: allow_learning, read: true });
                match &a {
                    Answer::Out(o) => {
                        keys::update_composing_ctx(&mut composing_ctx, ctx, o, false, false);
                        if !o.took_over && !o.core_error {
                            crate::diag::record_ascii(if on { "ascii_on" } else { "ascii_off" });
                        }
                    }
                    Answer::NotReady => composing_ctx = None,
                    Answer::Busy => {}
                }
                (seq, reply(a))
            }
            Accept::Msg(seq, ClientMsg::Poll { ctx, snap }) => {
                let p = engine::poll(Owner { conn, ctx }, snap);
                if let PollResult::Snapshot { ref out, .. } = p.what {
                    keys::update_composing_ctx(&mut composing_ctx, ctx, out, false, false);
                }
                (seq, ServerMsg::Polled(p))
            }
            Accept::Msg(seq, ClientMsg::GetConfig) => (seq, ServerMsg::Config(engine::client_config())),
            Accept::Msg(seq, ClientMsg::GetDiag) => {
                let (clear_gen, empty, text) = crate::diag::export();
                (seq, ServerMsg::Diag { clear_gen, empty, text })
            }
            Accept::Msg(seq, ClientMsg::ClearLearning) => (seq, ServerMsg::Cleared { ok: engine::clear_learning() }),
            Accept::Msg(_, ClientMsg::Release { ctx }) => {
                engine::release(Owner { conn, ctx });
                if composing_ctx == Some(ctx) {
                    composing_ctx = None;
                }
                continue;
            }
            Accept::Msg(_, ClientMsg::Reset { .. }) => {
                engine::drop_connection(conn);
                full_width.clear();
                composing_ctx = None;
                continue;
            }
            Accept::Msg(_, ClientMsg::SetApp { ctx, app_id }) => {
                if app_id.is_empty() {
                    apps.remove(&ctx);
                } else {
                    if apps.len() >= APPS_MAX && !apps.contains_key(&ctx) {
                        apps.clear();
                    }
                    apps.insert(ctx, identity_of(&app_id));
                }
                continue;
            }
            // MenuAction, a second Hello, anything malformed: dropped without an answer (§2.1 item 6).
            _ => return,
        };
        if !send(&mut s, seq, &m) {
            return;
        }
    }
}

/// The accept loop (§2.1 items 4-5): peer uid, then the sandbox check, then a slot, then the connection's own thread (the
/// `Hello` wait never runs here).
fn accept_loop(listener: UnixListener) {
    for stream in listener.incoming() {
        let s = match stream {
            Ok(s) => s,
            Err(_) => {
                // EMFILE and the like: do not spin.
                std::thread::sleep(Duration::from_millis(10));
                continue;
            }
        };
        let accepted = Instant::now();
        let fd = s.as_raw_fd();
        // SAFETY: geteuid cannot fail.
        let me = unsafe { libc::geteuid() };
        match socket::peer(fd) {
            Some(p) if p.uid == me && socket::sandbox(fd, p.pid) == socket::Sandbox::No => {}
            // Another uid, a sandboxed or unknown peer: closed without a word.
            _ => continue,
        }
        if LIVE.fetch_add(1, Ordering::AcqRel) >= socket::MAX_CONNS {
            LIVE.fetch_sub(1, Ordering::AcqRel);
            continue;
        }
        touch();
        let conn = NEXT_CONN.fetch_add(1, Ordering::Relaxed);
        let spawned = std::thread::Builder::new().spawn(move || {
            crate::guard::run((), || serve(s, conn, accepted));
            engine::drop_connection(conn);
            LIVE.fetch_sub(1, Ordering::AcqRel);
            touch();
        });
        if spawned.is_err() {
            LIVE.fetch_sub(1, Ordering::AcqRel);
        }
    }
}

/// The whole `--socket` life; returns the exit code.
pub fn run() -> i32 {
    if let Err(code) = socket::detach_and_harden() {
        eprintln!("bopomola-engine: the socket entry does not run as root or setuid, or could not set itself up");
        return code;
    }
    let bound = match socket::bind(std::env::var_os("XDG_RUNTIME_DIR").as_deref()) {
        Ok(b) => b,
        Err(f) => {
            eprintln!("{}", f.message());
            return f.code();
        }
    };
    let Ok(listener) = bound.listener.try_clone() else {
        eprintln!("bopomola-engine: cannot use the socket");
        return socket::EXIT_BIND;
    };
    touch();
    // Accepting starts before the models load: until `engine::ready()` a Hello is answered NotReady and keys pass through.
    if std::thread::Builder::new().spawn(move || accept_loop(listener)).is_err() {
        return socket::EXIT_BIND;
    }
    std::thread::spawn(|| {
        // Development builds: hold the load back so a test can see NotReady (§3).
        #[cfg(feature = "dev")]
        if let Some(ms) = std::env::var("BOPOMOLA_TEST_LOAD_DELAY_MS").ok().and_then(|v| v.parse::<u64>().ok()) {
            std::thread::sleep(Duration::from_millis(ms.min(60_000)));
        }
        // The settings file decides the key habit the engine is built with (LINUX-C8: Linux defaults to KeyScheme 2).
        let (s, extras, stamp) = config::load();
        crate::ibus::load_and_install(s, extras, stamp, None);
    });
    loop {
        std::thread::sleep(socket::STALE_CHECK);
        #[cfg(target_os = "linux")]
        let lock_ok = bopomola_engine::learnlock::still_held() != Some(false);
        #[cfg(not(target_os = "linux"))]
        let lock_ok = true;
        // §2.1 item 8: the socket path or the learning lock no longer ours (for example the runtime folder went at logout).
        if !bound.still_ours() || !lock_ok {
            eprintln!("bopomola-engine: the socket or the learning lock is gone; ending");
            return 0;
        }
        let idle = start().elapsed().saturating_sub(Duration::from_millis(LAST_CHANGE_MS.load(Ordering::Relaxed)));
        if LIVE.load(Ordering::Acquire) == 0 && idle >= socket::IDLE_EXIT {
            bound.unlink_if_ours();
            return 0;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A key that arrives while another thread holds `SHARED` briefly (as the idle trim does) is retried, not answered `Busy`.
    #[test]
    fn a_key_waits_out_a_short_hold_of_the_engine_lock() {
        let (held_tx, held_rx) = std::sync::mpsc::channel();
        let holder = std::thread::spawn(move || {
            let _held = engine::probe::hold();
            held_tx.send(()).unwrap();
            std::thread::sleep(Duration::from_millis(30));
        });
        held_rx.recv().unwrap();
        let key = proto::Key { kind: 1, ch: u32::from('s'), modifiers: 0 };
        let auth = LearnAuth { write: false, read: true };
        let started = Instant::now();
        let (a, _) = key_retrying_busy(Owner { conn: 1, ctx: 1 }, key, policy(None), auth, false);
        holder.join().unwrap();
        assert!(!matches!(a, Answer::Busy), "the key was retried past the hold");
        assert!(started.elapsed() >= Duration::from_millis(20), "it waited for the hold to end");
    }
}
