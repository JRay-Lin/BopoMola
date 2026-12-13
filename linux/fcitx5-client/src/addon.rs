//! The fcitx5 addon's client (LINUX-C5 §2.2; docs/spec/linux.md §7): one connection per fcitx5 process to the engine's socket,
//! the Windows text service's state machine (`client::ConnState`, `key_attempt_conn`, `reap_pending_key_conn`, `poll::Late`,
//! `poll::Poller`) over a socket `ClientPort`, the privacy gate (`privacy::Gate`, fed from fcitx5's capability flags and the
//! password manager list), the key mapping of the IBus entry (`keys::map_key`), the lone right-Shift toggle (`shift_tap`), and
//! starting the engine. The C++ side only converts between fcitx5 and these calls (`ffi`).
//!
//! Every call is bounded: whatever the state machine's own deadlines say, the port never waits past the call's own limit
//! (500 ms for a key or a pick, 40 ms for a poll, a release or a `SetApp`). R2: nothing typed, shown or named is kept beyond
//! the call except what the engine's answer needs on screen, and nothing reaches a log.

use crate::client::{self, ClientPort, ConnState, KeyAttempt, PeekFrameStatus, ReapResult, Reply, Step};
use crate::poll::{self, Asked, Poller, TickKind, WriteOutcome};
use crate::privacy::{self, Gate};
use crate::shift_tap::{self, ShiftEnv, ShiftSide, ShiftTap};
use crate::{keys, sys};
use bopomola_settings_file as sf;
use shanjie_win_proto::settings as ws;
use shanjie_win_proto::{self as proto, ClientConfig, ClientMsg, Out, ServerMsg};
use std::os::fd::{AsRawFd, OwnedFd, RawFd};
use std::path::PathBuf;
use std::sync::{Arc, Condvar, Mutex};
use std::thread::{JoinHandle, ThreadId};
use std::time::{Duration, Instant};

/// Let the key go on to fcitx5 and the app.
pub const PASS: u32 = 0;
/// The key is the engine's (`filterAndAccept`).
pub const EAT: u32 = 1;
/// An answer is attached: show it (commit, then preedit and candidates).
pub const APPLY: u32 = 2;
/// Drop the shown composition without committing anything (into a password field).
pub const CLEAR: u32 = 4;
/// The engine's state for the composition is gone: the composition ends, the text it showed is committed.
pub const END: u32 = 8;
/// Keep (or start) the poll timer.
pub const POLL: u32 = 16;
/// 中／英 changed.
pub const MODE: u32 = 32;
/// An engine was started: run the reap timer.
pub const REAP: u32 = 64;

/// One key or pick, whole (connect, Hello, Welcome and the key share it).
pub const KEY_MS: u64 = client::REPLY_MS;
/// One poll, release or `SetApp`.
pub const SHORT_MS: u64 = poll::POLL_MS;
/// Engines are started at most this often.
pub const SPAWN_GAP_MS: u64 = 10_000;
/// How long the reap timer looks for the started child.
pub const REAP_FOR_MS: u64 = 2_000;
/// The breaker and the cool-down of the Windows client.
const BREAKER_MS: u64 = 10_000;
const COOLDOWN_MS: u64 = 60_000;

/// fcitx5 `CapabilityFlag::Password` and `CapabilityFlag::Sensitive` (fcitx-utils `capabilityflags.h`; `Sensitive` is not in the
/// 5.0.14 header, the bit is the same).
pub const CAP_PASSWORD: u64 = 1 << 3;
pub const CAP_SENSITIVE: u64 = 1 << 36;

/// fcitx5 `KeyState` bits (fcitx-utils `keysym.h`, the same in 5.0.x and 5.1.x).
mod ks {
    pub const SHIFT: u32 = 1 << 0;
    pub const CAPS: u32 = 1 << 1;
    pub const CTRL: u32 = 1 << 2;
    pub const ALT: u32 = 1 << 3;
    pub const HYPER: u32 = 1 << 5;
    pub const SUPER: u32 = 1 << 6;
    pub const MOD5: u32 = 1 << 7;
    pub const MOUSE: u32 = 1 << 8;
    pub const SUPER2: u32 = 1 << 26;
    pub const HYPER2: u32 = 1 << 27;
    pub const META: u32 = 1 << 28;
    pub const REPEAT: u32 = 1 << 31;
}
const XK_SHIFT_L: u32 = 0xffe1;
const XK_SHIFT_R: u32 = 0xffe2;

/// fcitx5 key state (and release) as the IBus modifier bits `keys::map_key` reads.
pub fn ibus_state(states: u32, release: bool) -> u32 {
    let mut s = states & (ks::SHIFT | ks::CAPS | ks::CTRL | ks::ALT | ks::MOD5);
    if states & (ks::SUPER | ks::SUPER2) != 0 {
        s |= keys::IBUS_SUPER_MASK;
    }
    if states & (ks::HYPER | ks::HYPER2) != 0 {
        s |= keys::IBUS_HYPER_MASK;
    }
    if states & ks::META != 0 {
        s |= keys::IBUS_META_MASK;
    }
    if release {
        s |= keys::IBUS_RELEASE_MASK;
    }
    s
}

/// The `(purpose, hints)` the IBus gate would see for these fcitx5 capability flags and program name: `Password` or a password
/// manager is a password field (every key passes through); `Sensitive` is private (composes, never learns).
pub fn gate_bits(caps: u64, program: &[u8]) -> (u32, u32) {
    let manager = std::str::from_utf8(program).is_ok_and(privacy::is_password_manager);
    if caps & CAP_PASSWORD != 0 || manager {
        (privacy::PURPOSE_PASSWORD, 0)
    } else if caps & CAP_SENSITIVE != 0 {
        (0, privacy::HINT_PRIVATE)
    } else {
        (0, 0)
    }
}

/// `program()` as `SetApp.app_id` (§2.2 item 9): lossy UTF-8, no control characters, no U+2028 / U+2029, cut at a character
/// boundary to `APP_ID_MAX_UTF16` units, so the engine's `line_text_ok` never drops the connection over an odd name.
pub fn sanitize_app_id(raw: &[u8]) -> Vec<u16> {
    let mut out = Vec::new();
    for c in String::from_utf8_lossy(raw).chars().filter(|c| !c.is_control() && !matches!(c, '\u{2028}' | '\u{2029}')) {
        let mut b = [0u16; 2];
        let e = c.encode_utf16(&mut b);
        if out.len() + e.len() > proto::APP_ID_MAX_UTF16 {
            break;
        }
        out.extend_from_slice(e);
    }
    out
}

/// The server's uid must be this process's (`SO_PEERCRED` after connect); anything else, or no answer, closes the socket.
pub fn server_uid_ok(peer: Option<u32>, me: u32) -> bool {
    peer == Some(me)
}

/// One fcitx5 input context.
pub struct Ctx {
    /// The addon's own counter, never a pointer value (pointers are reused).
    pub id: u64,
    gate: Gate,
    composing: bool,
    window_open: bool,
    ascii: bool,
    poller: Poller,
}

impl Ctx {
    pub fn ascii(&self) -> bool {
        self.ascii
    }

    pub fn composing(&self) -> bool {
        self.composing
    }

    fn take_out(&mut self, o: &Out, now_ms: u64, now_us: u64) -> u32 {
        self.composing = !o.preedit.is_empty() || o.candidate_selected >= 0;
        self.window_open = o.candidate_selected >= 0 && !o.candidates.is_empty();
        if o.preedit.is_empty() {
            self.gate.composition_ended();
        }
        self.poller.key_answered(o.pending, o.pred_pending, now_ms, now_us, |_, _, _| {});
        APPLY | if self.poller.armed() { POLL } else { 0 }
    }

    fn end(&mut self) {
        self.composing = false;
        self.window_open = false;
        self.gate.composition_ended();
        self.poller.ended();
    }
}

#[derive(Default)]
struct Breaker {
    timeouts: u32,
    breaker_until: u64,
    cooldown_until: u64,
    /// `Refuse { 1 }`: an engine of another protocol version, until fcitx5 restarts.
    permanent: bool,
}

struct Conn {
    fd: OwnedFd,
    core: ConnState,
    /// The last `SetApp` sent on this connection.
    last_app: Option<(u64, Vec<u16>)>,
}

/// The `ClientPort` of one call: the socket, the call's hard limit, the breaker.
struct Port<'a> {
    fd: RawFd,
    base: Instant,
    hard_ms: u64,
    br: &'a mut Breaker,
}

impl Port<'_> {
    fn now(&self) -> u64 {
        self.base.elapsed().as_millis() as u64
    }

    fn read_exact(&mut self, buf: &mut [u8], by: u64, before: usize) -> Result<(), (u32, usize)> {
        let mut got = 0;
        while got < buf.len() {
            match sys::recv_some(self.fd, &mut buf[got..], false) {
                Ok(Some(n)) => got += n,
                Ok(None) => {
                    let now = self.now();
                    if now >= by || !sys::wait(self.fd, libc::POLLIN, by - now) {
                        return Err((client::ERR_TIMEOUT_CODE, before + got));
                    }
                }
                Err(_) => return Err((client::ERR_BROKEN_PIPE_CODE, before + got)),
            }
        }
        Ok(())
    }
}

impl ClientPort for Port<'_> {
    fn now_ms(&self) -> u64 {
        self.now()
    }
    fn now_us(&self) -> u64 {
        self.base.elapsed().as_micros() as u64
    }
    fn write_frame(&mut self, frame: &[u8], deadline_ms: u64) -> Result<(), u32> {
        let by = deadline_ms.min(self.hard_ms);
        let mut off = 0;
        while off < frame.len() {
            match sys::send_some(self.fd, &frame[off..]) {
                Ok(0) => {
                    let now = self.now();
                    if now >= by || !sys::wait(self.fd, libc::POLLOUT, by - now) {
                        return Err(client::ERR_TIMEOUT_CODE);
                    }
                }
                Ok(n) => off += n,
                Err(_) => return Err(client::ERR_BROKEN_PIPE_CODE),
            }
        }
        Ok(())
    }
    fn read_frame_counted(&mut self, deadline_ms: u64) -> Result<Vec<u8>, (u32, usize)> {
        let by = deadline_ms.min(self.hard_ms);
        let mut head = [0u8; 4];
        self.read_exact(&mut head, by, 0)?;
        let n = proto::frame_len(head).ok_or((client::ERR_BAD_DATA_CODE, 4))?;
        let mut f = vec![0u8; n];
        f[..4].copy_from_slice(&head);
        self.read_exact(&mut f[4..], by, 4)?;
        Ok(f)
    }
    fn peek_pipe(&mut self) -> Result<PeekFrameStatus, u32> {
        let mut h = [0u8; 4];
        let n = match sys::recv_some(self.fd, &mut h, true) {
            Ok(Some(n)) => n,
            Ok(None) => 0,
            Err(_) => return Err(client::ERR_BROKEN_PIPE_CODE),
        };
        let avail = sys::available(self.fd).map_err(|_| client::ERR_BROKEN_PIPE_CODE)?;
        Ok(client::classify_peek_bytes(n, avail, h))
    }
    fn sleep_ms(&mut self, ms: u64) {
        std::thread::sleep(Duration::from_millis(ms.min(self.hard_ms.saturating_sub(self.now()))));
    }
    fn mark_active(&mut self) {}
    fn record_timing(&mut self, _event: u32, _a: u64, _b: u64) {}
    fn diag_value(&mut self, _event: u32, _value: u64) {}
    fn on_timeouts_reset(&mut self) {
        self.br.timeouts = 0;
    }
    fn on_failed(&mut self, code: u32) {
        if code == client::ERR_TIMEOUT_CODE {
            self.br.timeouts += 1;
            if self.br.timeouts >= 2 {
                self.br.breaker_until = self.now() + BREAKER_MS;
                self.br.timeouts = 0;
            }
        } else {
            self.br.timeouts = 0;
        }
    }
    fn on_refused(&mut self, m: &ServerMsg) {
        self.br.timeouts = 0;
        match m {
            ServerMsg::Refuse { reason: proto::REFUSE_PROTO } => self.br.permanent = true,
            ServerMsg::Refuse { reason: proto::REFUSE_CLIENT } => self.br.cooldown_until = self.now() + COOLDOWN_MS,
            // NotReady, Busy, a limit or an unknown code: this key passes; the next one connects again.
            _ => {}
        }
    }
    fn on_config_updated(&mut self, _cfg: ClientConfig) {}
}

/// The rerank poll's view of one context (`poll::Poller::session`).
struct PollPort<'a> {
    core: &'a mut ConnState,
    sock: Port<'a>,
    ctx: u64,
    comp: Option<usize>,
    out: Option<Out>,
    gave_up: bool,
}

impl poll::Port for PollPort<'_> {
    fn comp(&self) -> Option<usize> {
        self.comp
    }
    fn now_us(&self) -> u64 {
        self.sock.now_us()
    }
    fn ask(&mut self, acked: u64) -> Asked {
        client::poll_conn(self.core, &mut self.sock, self.ctx, acked)
    }
    fn write(&mut self, out: &Out) -> WriteOutcome {
        self.out = Some(out.clone());
        WriteOutcome::Changed
    }
    fn on_snapshot(&mut self, _out: &Out) {}
    fn on_idle(&mut self, _pred_pending: bool) {}
    fn give_up(&mut self) {
        self.gave_up = true;
    }
    fn record(&mut self, _event: u32, _a: u64, _b: u64) {}
}

/// The four quick settings exposed in fcitx5's Configuration page (LINUX-W2-CLEAR-FCITX §3.2).
/// Matches `BopomolaQuickSettings` in `include/bopomola_client.h`.
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct QuickSettings {
    /// `0` Mac / `1` Microsoft / `2` Chewing.
    pub key_scheme: u32,
    /// `0` off / `1` on.
    pub prediction: u32,
    /// `0` off / `1` on.
    pub rerank: u32,
    /// `0` horizontal / `1` vertical.
    pub candidate_vertical: u32,
}

const QUICK_KEYS: [&str; 4] = [ws::VAL_KEY_SCHEME, ws::VAL_PREDICTION, ws::VAL_RERANK, ws::VAL_CANDIDATE_VERTICAL];

impl QuickSettings {
    pub fn valid(&self) -> bool {
        self.key_scheme <= 2 && self.prediction <= 1 && self.rerank <= 1 && self.candidate_vertical <= 1
    }

    pub fn from_settings(s: &ws::Settings) -> Self {
        Self {
            key_scheme: u32::from(s.key_scheme),
            prediction: u32::from(s.prediction),
            rerank: u32::from(s.rerank),
            candidate_vertical: u32::from(s.candidate_vertical),
        }
    }

    fn as_array(&self) -> [u32; 4] {
        [self.key_scheme, self.prediction, self.rerank, self.candidate_vertical]
    }

    fn overlay(&mut self, slots: &[Option<u32>; 4]) {
        if let Some(v) = slots[0] {
            self.key_scheme = v;
        }
        if let Some(v) = slots[1] {
            self.prediction = v;
        }
        if let Some(v) = slots[2] {
            self.rerank = v;
        }
        if let Some(v) = slots[3] {
            self.candidate_vertical = v;
        }
    }
}

#[derive(Default)]
struct WriterState {
    pending: [Option<u32>; 4],
    in_flight: [Option<u32>; 4],
    /// Tracks per-slot keys whose background `sf::write` failed so a subsequent apply retries them even if
    /// another slot succeeds in the meantime or `prev == next`.
    failed_slots: [bool; 4],
    shutdown: bool,
}

#[cfg(test)]
#[derive(Default)]
struct WriterTestHooks {
    on_before_write: Mutex<Option<Box<dyn Fn() + Send + Sync>>>,
    on_after_write_before_clear: Mutex<Option<Box<dyn Fn() + Send + Sync>>>,
    on_after_read_before_overlay: Mutex<Option<Box<dyn Fn() + Send + Sync>>>,
    on_in_flight_cleared: Mutex<Option<Box<dyn Fn() + Send + Sync>>>,
}

#[cfg(test)]
impl WriterTestHooks {
    fn run(slot: &Mutex<Option<Box<dyn Fn() + Send + Sync>>>) {
        if let Some(f) = slot.lock().unwrap().as_ref() {
            f();
        }
    }
}

/// O(1) coalescing background settings writer bound strictly to `Client`'s lifetime (`Drop` shuts down and `join`s).
struct SettingsWriter {
    shared: Arc<(Mutex<WriterState>, Condvar)>,
    handle: Option<JoinHandle<()>>,
    #[cfg(test)]
    test_xdg: Option<PathBuf>,
    #[cfg(test)]
    hooks: Arc<WriterTestHooks>,
}

impl SettingsWriter {
    fn new() -> Self {
        Self {
            shared: Arc::new((Mutex::new(WriterState::default()), Condvar::new())),
            handle: None,
            #[cfg(test)]
            test_xdg: None,
            #[cfg(test)]
            hooks: Arc::new(WriterTestHooks::default()),
        }
    }

    fn settings_path(&self) -> Option<PathBuf> {
        #[cfg(test)]
        if let Some(ref xdg) = self.test_xdg {
            return Some(xdg.join(sf::DIR_NAME).join(sf::FILE_NAME));
        }
        sf::path()
    }

    fn ensure_started(&mut self) -> bool {
        if self.handle.is_some() {
            return true;
        }
        let shared = Arc::clone(&self.shared);
        #[cfg(test)]
        let test_xdg = self.test_xdg.clone();
        #[cfg(test)]
        let hooks = Arc::clone(&self.hooks);
        match std::thread::Builder::new().name("bopomola-cfg".into()).spawn(move || {
            writer_loop(
                shared,
                #[cfg(test)]
                test_xdg,
                #[cfg(test)]
                hooks,
            );
        }) {
            Ok(h) => {
                self.handle = Some(h);
                true
            }
            Err(_) => false,
        }
    }
}

impl Drop for SettingsWriter {
    fn drop(&mut self) {
        if let Some(handle) = self.handle.take() {
            let (lock, cv) = &*self.shared;
            {
                let mut g = lock.lock().unwrap_or_else(|e| e.into_inner());
                g.shutdown = true;
            }
            cv.notify_one();
            let _ = handle.join();
        }
    }
}

fn writer_loop(
    shared: Arc<(Mutex<WriterState>, Condvar)>,
    #[cfg(test)] test_xdg: Option<PathBuf>,
    #[cfg(test)] hooks: Arc<WriterTestHooks>,
) {
    let (lock, cv) = &*shared;
    loop {
        let batch = {
            let mut g = lock.lock().unwrap_or_else(|e| e.into_inner());
            while g.pending.iter().all(Option::is_none) && !g.shutdown {
                g = cv.wait(g).unwrap_or_else(|e| e.into_inner());
            }
            if g.pending.iter().all(Option::is_none) && g.shutdown {
                break;
            }
            let taken = g.pending;
            g.pending = [None; 4];
            g.in_flight = taken;
            taken
        };

        let mut changes: Vec<(&str, u32)> = Vec::with_capacity(4);
        for (i, val) in batch.iter().enumerate() {
            if let Some(v) = *val {
                changes.push((QUICK_KEYS[i], v));
            }
        }
        let mut write_failed = false;
        if !changes.is_empty() {
            #[cfg(test)]
            WriterTestHooks::run(&hooks.on_before_write);

            #[cfg(not(test))]
            let res = sf::write(&changes);

            #[cfg(test)]
            let res = if let Some(ref xdg) = test_xdg {
                sf::write_with(Some(xdg.as_os_str()), None, sys::euid(), &changes)
            } else {
                sf::write(&changes)
            };

            if let Err(_e) = res {
                write_failed = true;
                #[cfg(not(test))]
                eprintln!("bopomola: failed to save settings");
            }

            #[cfg(test)]
            WriterTestHooks::run(&hooks.on_after_write_before_clear);
        }

        {
            let mut g = lock.lock().unwrap_or_else(|e| e.into_inner());
            g.in_flight = [None; 4];
            for (i, val) in batch.iter().enumerate() {
                if val.is_some() {
                    g.failed_slots[i] = write_failed;
                }
            }
            #[cfg(test)]
            WriterTestHooks::run(&hooks.on_in_flight_cleared);
        }
    }
}

/// The addon's client: one per fcitx5 process (one engine instance), used only from the thread that made it.
pub struct Client {
    thread: ThreadId,
    base: Instant,
    path: Option<PathBuf>,
    engine: PathBuf,
    dev: bool,
    conn: Option<Conn>,
    br: Breaker,
    last_spawn_ms: Option<u64>,
    child: Option<(libc::pid_t, u64)>,
    next_ctx: u64,
    shift: ShiftTap,
    shift_down: (bool, bool),
    /// The latest `ClientConfig` seen (kept across reconnects for the Shift toggle).
    config: ClientConfig,
    /// Background settings writer; joined in `Drop` before `dlclose`.
    writer: SettingsWriter,
}

impl Client {
    /// `path`: the engine's socket; `engine`: the file `--socket` is started from; `dev`: a development build (the engine file may
    /// be owned by the user, `BOPOMOLA_DATA` passes).
    pub fn new(path: Option<PathBuf>, engine: PathBuf, dev: bool) -> Self {
        Client {
            thread: std::thread::current().id(),
            base: Instant::now(),
            path,
            engine,
            dev,
            conn: None,
            br: Breaker::default(),
            last_spawn_ms: None,
            child: None,
            next_ctx: 1,
            shift: ShiftTap::default(),
            shift_down: (false, false),
            // Linux keeps ShiftToggle off by default until Welcome delivers the engine's settings (docs/spec/linux.md §4.1).
            config: ClientConfig { shift_toggle: false, ..ClientConfig::default() },
            writer: SettingsWriter::new(),
        }
    }

    /// Reads the four quick settings from `settings.conf` while holding the worker `Mutex` across `read_hardened`, `parse`,
    /// and overlaying `in_flight` then `pending`. The worker never holds this `Mutex` during `write`/`fsync`, so this call
    /// never blocks on `fsync`, while mathematically preventing the stale-read TOCTOU race against `in_flight` clearing.
    pub fn settings_read(&mut self) -> QuickSettings {
        let (lock, _cv) = &*self.writer.shared;
        let g = lock.lock().unwrap_or_else(|e| e.into_inner());
        let parsed = self
            .writer
            .settings_path()
            .and_then(|p| sf::read_hardened(&p).ok())
            .map(|(text, _)| sf::parse(&text))
            .unwrap_or_else(|| sf::parse(""));
        let mut out = QuickSettings::from_settings(&parsed);
        #[cfg(test)]
        WriterTestHooks::run(&self.writer.hooks.on_after_read_before_overlay);
        out.overlay(&g.in_flight);
        out.overlay(&g.pending);
        out
    }

    /// Validates `next`, extracts only `next != prev` diffs, and enqueues them into the O(1) coalescing background writer.
    pub fn settings_apply_async(&mut self, prev: QuickSettings, next: QuickSettings) -> bool {
        if !next.valid() {
            return false;
        }
        let p = prev.as_array();
        let n = next.as_array();
        let mut diffs = [None; 4];
        let mut any = false;
        for i in 0..4 {
            if n[i] != p[i] {
                diffs[i] = Some(n[i]);
                any = true;
            }
        }
        let needs_retry = {
            let g = self.writer.shared.0.lock().unwrap_or_else(|e| e.into_inner());
            g.failed_slots.iter().any(|&f| f)
        };
        if !any && !needs_retry {
            return true;
        }
        if !self.writer.ensure_started() {
            return false;
        }
        let (lock, cv) = &*self.writer.shared;
        {
            let mut g = lock.lock().unwrap_or_else(|e| e.into_inner());
            for i in 0..4 {
                if let Some(v) = diffs[i] {
                    g.pending[i] = Some(v);
                    g.failed_slots[i] = false;
                } else if g.failed_slots[i] {
                    if g.pending[i].is_none() {
                        g.pending[i] = Some(n[i]);
                    }
                    g.failed_slots[i] = false;
                }
            }
        }
        cv.notify_one();
        true
    }

    /// Called from the thread that made this client.
    pub fn on_own_thread(&self) -> bool {
        std::thread::current().id() == self.thread
    }

    pub fn new_ctx(&mut self) -> Ctx {
        let id = self.next_ctx;
        self.next_ctx += 1;
        Ctx { id, gate: Gate::default(), composing: false, window_open: false, ascii: false, poller: Poller::default() }
    }

    fn now(&self) -> u64 {
        self.base.elapsed().as_millis() as u64
    }

    /// Every key passes through: the breaker, `Refuse { 1 }` or the `Refuse { 3 }` cool-down.
    pub fn blocked(&self) -> bool {
        let now = self.now();
        self.br.permanent || now < self.br.breaker_until || now < self.br.cooldown_until
    }

    pub fn connected(&self) -> bool {
        self.conn.is_some()
    }

    /// Drops the connection (after a caught panic: an exchange may have been cut in the middle).
    pub fn disconnect(&mut self) {
        self.conn = None;
    }

    fn port(&mut self, hard_ms: u64) -> Option<(&mut Conn, Port<'_>)> {
        let base = self.base;
        let conn = self.conn.as_mut()?;
        let fd = conn.fd.as_raw_fd();
        Some((conn, Port { fd, base, hard_ms, br: &mut self.br }))
    }

    /// Starts the engine, at most once per [`SPAWN_GAP_MS`], when its file passes the packaging check. True when a child was
    /// started (the caller runs the reap timer).
    fn spawn_engine(&mut self) -> bool {
        let now = self.now();
        if self.last_spawn_ms.is_some_and(|t| now.saturating_sub(t) < SPAWN_GAP_MS) || self.child.is_some() {
            return false;
        }
        self.last_spawn_ms = Some(now);
        if !sys::engine_file_ok(&self.engine, self.dev) {
            return false;
        }
        match sys::spawn(&self.engine, &sys::engine_env(self.dev)) {
            Some(pid) => {
                self.child = Some((pid, now));
                true
            }
            None => false,
        }
    }

    /// The pid of a started engine not yet reaped (tests).
    #[doc(hidden)]
    pub fn child(&self) -> Option<i32> {
        self.child.map(|(p, _)| p)
    }

    /// The reap timer (every 50 ms, up to [`REAP_FOR_MS`]): true while it should run again. Only the started pid is waited for.
    pub fn reap(&mut self) -> bool {
        let Some((pid, started)) = self.child else { return false };
        if sys::reaped(pid) || self.now().saturating_sub(started) >= REAP_FOR_MS {
            self.child = None;
            return false;
        }
        true
    }

    /// Connects, checks the server's uid and says Hello within the call's limit. On `ENOENT` / `ECONNREFUSED` starts the engine
    /// (`REAP` in `flags`); every failure leaves no connection (the key passes through).
    fn ensure(&mut self, hard_ms: u64, flags: &mut u32) -> bool {
        if self.conn.is_some() {
            return true;
        }
        let Some(path) = self.path.clone() else { return false };
        let base = self.base;
        let fd = match sys::connect(&path, || base.elapsed().as_millis() as u64, hard_ms) {
            sys::Connect::Ok(fd) => fd,
            sys::Connect::Absent => {
                if self.spawn_engine() {
                    *flags |= REAP;
                }
                return false;
            }
            sys::Connect::Failed => return false,
        };
        if !server_uid_ok(sys::peer_uid(fd.as_raw_fd()), sys::euid()) {
            return false;
        }
        let mut core = ConnState::new();
        let mut port = Port { fd: fd.as_raw_fd(), base, hard_ms, br: &mut self.br };
        // SAFETY: getpid cannot fail.
        let pid = unsafe { libc::getpid() } as u32;
        // One connection serves every app: Hello names none (each context's app goes in SetApp).
        let hello = ClientMsg::Hello { build_hash: proto::BUILD_HASH, pid, tid: 0, app_id: Vec::new() };
        match core.send(&mut port, &hello, hard_ms).map_err(|e| (e, 0)).and_then(|seq| core.answer_counted(&mut port, seq, hard_ms)) {
            Ok(ServerMsg::Welcome { build_hash, config }) => {
                let (cfg, mismatch) = client::apply_welcome(build_hash, config);
                core.config = cfg;
                core.version_mismatch = mismatch;
                self.config = cfg;
            }
            Ok(m) => {
                port.on_refused(&m);
                return false;
            }
            Err((code, _)) => {
                port.on_failed(code);
                return false;
            }
        }
        self.conn = Some(Conn { fd, core, last_app: None });
        true
    }

    /// Sends `SetApp` when this context's app differs from the last one sent on this connection (no answer; a failed write
    /// closes the connection).
    fn sync_app(&mut self, ctx: u64, program: &[u8], hard_ms: u64) {
        let app = sanitize_app_id(program);
        let Some((conn, mut port)) = self.port(hard_ms) else { return };
        if conn.last_app.as_ref().is_some_and(|(c, a)| *c == ctx && *a == app) {
            return;
        }
        let m = ClientMsg::SetApp { ctx, app_id: app.clone() };
        if conn.core.send(&mut port, &m, hard_ms).is_ok() {
            conn.last_app = Some((ctx, app));
        } else {
            self.conn = None;
        }
    }

    /// The context took the focus: its app is named to the engine when connected (never connects by itself).
    pub fn focus_in(&mut self, ctx: &Ctx, program: &[u8]) {
        let hard = self.now() + SHORT_MS;
        self.sync_app(ctx.id, program, hard);
    }

    /// `deactivate`, `reset`, focus out, or into a password field: the engine drops the context's composition (`Release`, 40 ms,
    /// never sent again); a key still owed becomes late (dropped by its seq).
    pub fn release(&mut self, ctx: &mut Ctx) {
        ctx.end();
        let hard = self.now() + SHORT_MS;
        let Some((conn, mut port)) = self.port(hard) else { return };
        let mut close = client::transfer_pending_to_late_conn(&mut conn.core, &mut port);
        conn.core.composing = false;
        close |= conn.core.send(&mut port, &ClientMsg::Release { ctx: ctx.id }, hard).is_err();
        if close {
            self.conn = None;
        }
    }

    /// The capability flags or the program changed: entering a password field mid-composition (or with a key's answer still
    /// owed, which would otherwise land in the field) drops it (`CLEAR`).
    pub fn update(&mut self, ctx: &mut Ctx, caps: u64, program: &[u8]) -> u32 {
        let (purpose, hints) = gate_bits(caps, program);
        let was_composing = ctx.composing || ctx.poller.in_pending_key();
        // A key whose answer is still owed already reached the core, so it counts as composing (marks the composition private).
        if ctx.gate.set_content_type(purpose, hints, was_composing) && was_composing {
            self.release(ctx);
            return CLEAR;
        }
        PASS
    }

    /// One fcitx5 key event (`sym` keysym, `code` X keycode = evdev + 8, `states` fcitx5 `KeyStates`).
    #[allow(clippy::too_many_arguments)]
    pub fn key(&mut self, ctx: &mut Ctx, sym: u32, code: u32, states: u32, release: bool, caps: u64, program: &[u8]) -> (u32, Option<Out>) {
        // The gate is sampled on every key, never cached.
        let mut flags = self.update(ctx, caps, program);
        if ctx.gate.passthrough() {
            self.shift.interrupt();
            return (flags, None);
        }
        if sym == XK_SHIFT_L || sym == XK_SHIFT_R {
            let (f, o) = self.shift_key(ctx, sym == XK_SHIFT_R, states, release);
            return (flags | f, o);
        }
        if release {
            return (flags, None);
        }
        self.shift.interrupt();
        if ctx.ascii && !ctx.composing {
            return (flags, None);
        }
        let Some(k) = keys::map_key(sym, code.saturating_sub(8), ibus_state(states, false), ctx.window_open) else { return (flags, None) };
        // Ctrl+; with nothing composing is fcitx5's (the clipboard).
        if k.kind == keys::KIND_CHAR && k.ch == u32::from(';') && k.modifiers & keys::MOD_CONTROL != 0 && !ctx.composing && !ctx.window_open {
            return (flags, None);
        }
        if self.blocked() {
            return (flags, None);
        }
        let now = self.now();
        let hard = now + KEY_MS;
        let mut owed: Option<Out> = None;
        if self.conn.as_ref().is_some_and(|c| c.core.pending_key.is_some()) {
            // A key still owed from a timeout: take its answer if it is in, else eat this key (it would land on a composition the
            // engine has not shown yet).
            match self.reap_owed(ctx, None) {
                (f, Some(o)) => {
                    flags |= f;
                    owed = Some(o);
                }
                (f, None) => return (flags | f | EAT, None),
            }
        }
        if !self.ensure(hard, &mut flags) {
            if ctx.composing {
                ctx.end();
                flags |= END;
            }
            return finish(flags, owed);
        }
        let (allow_learning, _) = ctx.gate.sample();
        let composing = ctx.composing;
        let mut reply = Reply::Pass;
        for again in [false, true] {
            if !self.ensure(hard, &mut flags) {
                break;
            }
            // Every connection, including one made again inside this key, hears the context's app before its key (§7.6).
            self.sync_app(ctx.id, program, hard);
            let Some((conn, mut port)) = self.port(hard) else {
                // The SetApp write failed: the same rule as the key's own failed write (never again while composing).
                if composing || again {
                    break;
                }
                continue;
            };
            let (attempt, close) = client::key_attempt_conn(&mut conn.core, &mut port, ctx.id, k, composing, allow_learning, &[], again);
            if close {
                self.conn = None;
            }
            match attempt {
                KeyAttempt::Done(r) => {
                    reply = r;
                    break;
                }
                KeyAttempt::RetryReconnect => continue,
            }
        }
        ctx.poller.key();
        match reply {
            Reply::Out(mut o) => {
                flags |= ctx.take_out(&o, self.now(), self.base.elapsed().as_micros() as u64);
                if o.handled {
                    flags |= EAT;
                }
                if let Some(prev) = owed {
                    // The owed key committed first.
                    let mut c = prev.commit;
                    c.extend_from_slice(&o.commit);
                    o.commit = c;
                }
                (flags, Some(o))
            }
            Reply::Pending => {
                ctx.poller.enter_pending_key(self.now());
                finish(flags | EAT | POLL, owed)
            }
            Reply::Pass => {
                if composing {
                    ctx.end();
                    flags |= END;
                }
                finish(flags, owed)
            }
        }
    }

    /// A mouse click on candidate `index`. Never connects: with no connection the click does nothing.
    pub fn pick(&mut self, ctx: &mut Ctx, index: u32, caps: u64, program: &[u8]) -> (u32, Option<Out>) {
        let mut flags = self.update(ctx, caps, program);
        if ctx.gate.passthrough() || self.blocked() || self.conn.as_ref().is_none_or(|c| c.core.pending_key.is_some()) {
            return (flags, None);
        }
        // The gate, updated above from this call's capability flags, sampled with the click (§2.2 item 5): a composition that
        // was private at any point, or a field that is private now, picks without learning. The engine also ANDs it with the
        // composition's own flag.
        let (allow_learning, _) = ctx.gate.sample();
        let hard = self.now() + KEY_MS;
        ctx.poller.key();
        let Some((conn, mut port)) = self.port(hard) else { return (flags, None) };
        match conn.core.call_msg(&mut port, ClientMsg::Pick { ctx: ctx.id, index, allow_learning }) {
            Ok((o, keep)) => {
                if !keep {
                    self.conn = None;
                }
                flags |= ctx.take_out(&o, self.now(), self.base.elapsed().as_micros() as u64);
                (flags, Some(o))
            }
            Err(step) => {
                match step {
                    Step::Write(e) | Step::Read { code: e, .. } => port.on_failed(e),
                    Step::Answer(m) => port.on_refused(&m),
                }
                self.conn = None;
                if ctx.composing {
                    ctx.end();
                    flags |= END;
                }
                (flags, None)
            }
        }
    }

    /// The poll timer of a context: a rerank / prediction poll (40 ms), or the owed key's answer.
    pub fn tick(&mut self, ctx: &mut Ctx) -> (u32, Option<Out>) {
        let now = self.now();
        let comp = ctx.composing.then_some(ctx.id as usize);
        let Some(req) = ctx.poller.tick(now, comp, ctx.window_open) else {
            return (if ctx.poller.armed() { POLL } else { PASS }, None);
        };
        if req.kind != TickKind::Poll {
            if !ctx.poller.begin_pending_key_session(&req, comp) {
                return (if ctx.poller.armed() { POLL } else { PASS }, None);
            }
            return self.reap_owed(ctx, None);
        }
        let hard = now + SHORT_MS;
        let base = self.base;
        let Some(conn) = self.conn.as_mut() else {
            ctx.poller.ended();
            return (PASS, None);
        };
        let fd = conn.fd.as_raw_fd();
        let mut p = PollPort { core: &mut conn.core, sock: Port { fd, base, hard_ms: hard, br: &mut self.br }, ctx: ctx.id, comp, out: None, gave_up: false };
        ctx.poller.session(req, &mut p);
        let (out, gave_up) = (p.out.take(), p.gave_up);
        if gave_up {
            self.conn = None;
            ctx.end();
            return (END, None);
        }
        let mut flags = if ctx.poller.armed() { POLL } else { PASS };
        if let Some(o) = &out {
            ctx.composing = !o.preedit.is_empty() || o.candidate_selected >= 0;
            ctx.window_open = o.candidate_selected >= 0 && !o.candidates.is_empty();
            flags |= APPLY;
        }
        (flags, out)
    }

    /// The answer of the key that timed out with nothing read (`PendingKey`), without waiting (`wait_ms` `None`).
    fn reap_owed(&mut self, ctx: &mut Ctx, wait_ms: Option<u64>) -> (u32, Option<Out>) {
        let hard = self.now() + wait_ms.unwrap_or(0).min(KEY_MS) + 50;
        let Some((conn, mut port)) = self.port(hard) else {
            ctx.poller.clear_pending_key();
            return (PASS, None);
        };
        let (res, close) = client::reap_pending_key_conn(&mut conn.core, &mut port, wait_ms);
        if close {
            self.conn = None;
        }
        match res {
            ReapResult::Out(o) => {
                ctx.poller.clear_pending_key();
                let f = ctx.take_out(&o, self.now(), self.base.elapsed().as_micros() as u64);
                (f, Some(o))
            }
            ReapResult::StillPending => (POLL, None),
            ReapResult::NoPending => {
                ctx.poller.clear_pending_key();
                (PASS, None)
            }
            ReapResult::Failed { .. } => {
                let was = ctx.composing;
                ctx.end();
                (if was { END } else { CLEAR }, None)
            }
        }
    }

    /// A Shift key event: only a clean lone tap of the right Shift toggles 中／英 (`ShiftToggle` on, `ShiftSide` both or right;
    /// fcitx5 keeps the left Shift for its own). Shift itself always goes on to fcitx5.
    fn shift_key(&mut self, ctx: &mut Ctx, right: bool, states: u32, release: bool) -> (u32, Option<Out>) {
        let side = if right { ShiftSide::Right } else { ShiftSide::Left };
        let now = self.now();
        let others = ks::CTRL | ks::ALT | ks::SUPER | ks::SUPER2 | ks::HYPER | ks::HYPER2 | ks::META | ks::MOD5;
        let env = |down: (bool, bool)| ShiftEnv {
            other_mods: states & others != 0,
            caps_lock: states & ks::CAPS != 0,
            mouse_down: states & ks::MOUSE != 0,
            left_down: down.0,
            right_down: down.1,
        };
        if !release {
            self.shift.on_shift_down(side, states & ks::REPEAT != 0, env(self.shift_down), now);
            if right {
                self.shift_down.1 = true;
            } else {
                self.shift_down.0 = true;
            }
            return (PASS, None);
        }
        if right {
            self.shift_down.1 = false;
        } else {
            self.shift_down.0 = false;
        }
        let tapped = self.shift.on_shift_up(side, env(self.shift_down), now);
        let cfg = self.conn.as_ref().map_or(self.config, |c| c.core.config);
        if tapped != Some(ShiftSide::Right) || !cfg.shift_toggle || !shift_tap::side_allowed(cfg.shift_side, ShiftSide::Right) {
            return (PASS, None);
        }
        ctx.ascii = !ctx.ascii;
        if !ctx.composing || self.blocked() {
            return (MODE, None);
        }
        // `key` updated the gate from this event's capability flags before calling here; sampled now, with the toggle.
        let (allow_learning, _) = ctx.gate.sample();
        let hard = now + KEY_MS;
        let Some((conn, mut port)) = self.port(hard) else { return (MODE, None) };
        match conn.core.call_msg(&mut port, ClientMsg::SetAscii { ctx: ctx.id, on: ctx.ascii, allow_learning }) {
            Ok((o, keep)) => {
                if !keep {
                    self.conn = None;
                }
                let f = ctx.take_out(&o, self.now(), self.base.elapsed().as_micros() as u64);
                (MODE | f, Some(o))
            }
            Err(_) => {
                self.conn = None;
                ctx.end();
                (MODE | END, None)
            }
        }
    }
}

/// The owed key's answer, if any, goes out with this key's flags. `END` never travels with an answer: the owed answer is the
/// engine's later state of the composition, applied before it ends (§7.4), so its preedit is committed after its commit and
/// nothing it drew stays (the C++ side would otherwise commit the preedit shown before the answer and keep its window).
fn finish(flags: u32, owed: Option<Out>) -> (u32, Option<Out>) {
    let Some(mut o) = owed else { return (flags, None) };
    if flags & END == 0 {
        return (flags | APPLY, Some(o));
    }
    let preedit = std::mem::take(&mut o.preedit);
    o.commit.extend_from_slice(&preedit);
    o.cursor_utf16 = 0;
    o.candidates.clear();
    o.candidate_selected = -1;
    o.candidate_total = 0;
    o.pending = false;
    o.pred_pending = false;
    ((flags & !(END | POLL)) | APPLY, Some(o))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn app_ids_are_cleaned_to_one_line_within_the_cap() {
        assert_eq!(String::from_utf16(&sanitize_app_id(b"org.telegram.desktop")).unwrap(), "org.telegram.desktop");
        assert_eq!(String::from_utf16(&sanitize_app_id(b"a\nb\tc\x00d\x7f")).unwrap(), "abcd");
        assert_eq!(String::from_utf16(&sanitize_app_id("a\u{2028}b\u{2029}c\u{85}".as_bytes())).unwrap(), "abc");
        assert_eq!(String::from_utf16(&sanitize_app_id(b"ok\xffok")).unwrap(), "ok\u{fffd}ok");
        let long = "字".repeat(300);
        assert_eq!(sanitize_app_id(long.as_bytes()).len(), proto::APP_ID_MAX_UTF16);
        // A pair is never cut in half.
        let pairs = format!("a{}", "😀".repeat(200));
        let s = sanitize_app_id(pairs.as_bytes());
        assert_eq!(s.len(), proto::APP_ID_MAX_UTF16 - 1);
        assert!(proto::line_text_ok(&s));
        assert!(sanitize_app_id(b"").is_empty());
    }

    #[test]
    fn capability_flags_and_program_give_the_gate_level() {
        assert_eq!(gate_bits(0, b"kate"), (0, 0));
        assert_eq!(gate_bits(CAP_PASSWORD, b"kate"), (privacy::PURPOSE_PASSWORD, 0));
        assert_eq!(gate_bits(CAP_SENSITIVE, b"kate"), (0, privacy::HINT_PRIVATE));
        assert_eq!(gate_bits(CAP_SENSITIVE | CAP_PASSWORD, b"kate"), (privacy::PURPOSE_PASSWORD, 0));
        assert_eq!(gate_bits(0, b"org.keepassxc.KeePassXC"), (privacy::PURPOSE_PASSWORD, 0));
        assert_eq!(gate_bits(1 << 37, b""), (0, 0));
    }

    #[test]
    fn fcitx_states_map_to_the_ibus_bits() {
        assert_eq!(ibus_state(ks::SHIFT | ks::CTRL | ks::CAPS, false), keys::IBUS_SHIFT_MASK | keys::IBUS_CONTROL_MASK | keys::IBUS_LOCK_MASK);
        assert_eq!(ibus_state(ks::ALT, false), keys::IBUS_MOD1_MASK);
        assert_eq!(ibus_state(ks::SUPER, false), keys::IBUS_SUPER_MASK);
        assert_eq!(ibus_state(ks::SUPER2 | ks::META | ks::HYPER, true), keys::IBUS_SUPER_MASK | keys::IBUS_META_MASK | keys::IBUS_HYPER_MASK | keys::IBUS_RELEASE_MASK);
        assert_eq!(ibus_state(ks::MOD5, false), keys::IBUS_MOD5_MASK);
        // NumLock (Mod2) and Repeat change nothing.
        assert_eq!(ibus_state((1 << 4) | ks::REPEAT, false), 0);
        // h on the X keycode of KEY_H (35 + 8).
        let k = keys::map_key(u32::from('h'), 43 - 8, ibus_state(0, false), false).unwrap();
        assert_eq!((k.kind, k.ch), (keys::KIND_CHAR, u32::from('h')));
    }

    #[test]
    fn the_server_must_be_this_uid() {
        assert!(server_uid_ok(Some(1000), 1000));
        assert!(!server_uid_ok(Some(0), 1000));
        assert!(!server_uid_ok(Some(1001), 1000));
        assert!(!server_uid_ok(None, 1000));
    }

    #[test]
    fn engine_environment_is_the_short_list() {
        for n in ["HOME", "XDG_RUNTIME_DIR", "XDG_DATA_HOME", "XDG_CONFIG_HOME", "LANG", "LC_ALL", "LC_CTYPE"] {
            assert!(sys::engine_env_allowed(n.as_bytes(), false), "{n}");
        }
        for n in ["PATH", "LD_PRELOAD", "LD_LIBRARY_PATH", "XDG_CURRENT_DESKTOP", "LC_", "BOPOMOLA_DATA", "DBUS_SESSION_BUS_ADDRESS", "IBUS_ADDRESS"] {
            assert!(!sys::engine_env_allowed(n.as_bytes(), false), "{n}");
        }
        assert!(sys::engine_env_allowed(b"BOPOMOLA_DATA", true));
    }

    #[test]
    fn client_starts_with_shift_toggle_off_for_linux() {
        let mut c = Client::new(None, PathBuf::from("/nonexistent"), false);
        assert!(!c.config.shift_toggle);
        let mut x = c.new_ctx();
        let (f_down, _) = c.key(&mut x, XK_SHIFT_R, 54 + 8, 0, false, 0, b"kate");
        let (f_up, _) = c.key(&mut x, XK_SHIFT_R, 54 + 8, 0, true, 0, b"kate");
        assert_eq!(f_down, PASS);
        assert_eq!(f_up, PASS);
        assert!(!x.ascii);
    }

    fn temp_xdg(tag: &str) -> PathBuf {
        use std::os::unix::fs::PermissionsExt;
        use std::sync::atomic::{AtomicU32, Ordering};
        static N: AtomicU32 = AtomicU32::new(0);
        let d = std::env::temp_dir().join(format!("bpm-fcitx-cfg-{tag}-{}-{}", std::process::id(), N.fetch_add(1, Ordering::Relaxed)));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        std::fs::set_permissions(&d, std::fs::Permissions::from_mode(0o700)).unwrap();
        d
    }

    fn client_with_xdg(xdg: &PathBuf) -> Client {
        let mut c = Client::new(None, PathBuf::from("/nonexistent"), false);
        c.writer.test_xdg = Some(xdg.clone());
        c
    }

    #[test]
    fn settings_apply_rejects_out_of_range_and_reads_pending_immediately() {
        let xdg = temp_xdg("range");
        let mut c = client_with_xdg(&xdg);
        let def = c.settings_read();
        assert_eq!(def, QuickSettings { key_scheme: 2, prediction: 1, rerank: 1, candidate_vertical: 1 });

        for bad in [
            QuickSettings { key_scheme: 3, ..def },
            QuickSettings { prediction: 2, ..def },
            QuickSettings { rerank: 2, ..def },
            QuickSettings { candidate_vertical: 2, ..def },
        ] {
            assert!(!c.settings_apply_async(def, bad));
        }
        assert!(!xdg.join("bopomola/settings.conf").exists(), "out-of-range values must not create settings.conf");

        // Enqueue a change and immediately read back before worker necessarily flushes: must see new value at once.
        let next = QuickSettings { key_scheme: 1, prediction: 0, rerank: 1, candidate_vertical: 0 };
        assert!(c.settings_apply_async(def, next));
        assert_eq!(c.settings_read(), next);
        drop(c);

        // After Drop::join(), disk holds the exact written values.
        let text = std::fs::read_to_string(xdg.join("bopomola/settings.conf")).unwrap();
        let parsed = sf::parse(&text);
        assert_eq!(QuickSettings::from_settings(&parsed), next);
        std::fs::remove_dir_all(&xdg).unwrap();
    }

    #[test]
    fn settings_read_holds_worker_mutex_against_in_flight_clear_race() {
        use std::sync::atomic::{AtomicBool, Ordering};
        use std::sync::mpsc;

        // Deterministic interleaving proof (LINUX-W2-CLEAR-FCITX §4 item 3):
        // 1) Disk starts at V0 (KeyScheme=0). apply_async enqueues V1 (KeyScheme=1).
        //    Worker moves V1 into `in_flight` and pauses BEFORE disk rename.
        // 2) Main thread calls `settings_read()`, reads stale V0 from disk, and pauses in
        //    `on_after_read_before_overlay` (holding worker Mutex).
        // 3) Hook releases worker to complete disk rename to V1 and reach `lock.lock()` before clearing `in_flight`.
        //    Assert `in_flight_cleared` remains `false` while main holds Mutex.
        // 4) Hook returns; `settings_read()` overlays `in_flight` and must return V1 (never stale V0).
        // 5) After `settings_read()` releases Mutex, worker acquires it and sets `in_flight_cleared = true`.
        let xdg = temp_xdg("race");
        sf::write_with(Some(xdg.as_os_str()), None, sys::euid(), &[(ws::VAL_KEY_SCHEME, 0)]).unwrap();

        let mut c = client_with_xdg(&xdg);
        let (tx_before_write, rx_before_write) = mpsc::channel::<()>();
        let (tx_allow_write, rx_allow_write) = mpsc::channel::<()>();
        let (tx_after_rename, rx_after_rename) = mpsc::channel::<()>();
        let (tx_cleared, rx_cleared) = mpsc::channel::<()>();
        let in_flight_cleared = Arc::new(AtomicBool::new(false));

        let rx_allow_write = Mutex::new(rx_allow_write);
        let tx_before_write = Mutex::new(tx_before_write);
        let tx_after_rename = Mutex::new(tx_after_rename);
        let tx_cleared = Mutex::new(tx_cleared);
        let tx_allow_write = Mutex::new(tx_allow_write);
        let rx_after_rename = Mutex::new(rx_after_rename);

        *c.writer.hooks.on_before_write.lock().unwrap() = Some(Box::new(move || {
            let _ = tx_before_write.lock().unwrap().send(());
            let _ = rx_allow_write.lock().unwrap().recv();
        }));
        *c.writer.hooks.on_after_write_before_clear.lock().unwrap() = Some(Box::new(move || {
            let _ = tx_after_rename.lock().unwrap().send(());
        }));
        let cleared_flag = Arc::clone(&in_flight_cleared);
        *c.writer.hooks.on_in_flight_cleared.lock().unwrap() = Some(Box::new(move || {
            cleared_flag.store(true, Ordering::Release);
            let _ = tx_cleared.lock().unwrap().send(());
        }));
        let cleared_check = Arc::clone(&in_flight_cleared);
        *c.writer.hooks.on_after_read_before_overlay.lock().unwrap() = Some(Box::new(move || {
            // Release worker to finish atomic rename to V1 and attempt to lock Mutex to clear `in_flight`.
            let _ = tx_allow_write.lock().unwrap().send(());
            rx_after_rename.lock().unwrap().recv_timeout(Duration::from_secs(5)).expect("worker finished rename");
            // Give worker time to hit `lock.lock()`; because we hold Mutex, it MUST NOT clear `in_flight` yet.
            std::thread::sleep(Duration::from_millis(50));
            assert!(
                !cleared_check.load(Ordering::Acquire),
                "worker cleared in_flight while settings_read was between read_hardened and overlay (missing Mutex)"
            );
        }));

        let v0 = QuickSettings { key_scheme: 0, prediction: 1, rerank: 1, candidate_vertical: 1 };
        let v1 = QuickSettings { key_scheme: 1, ..v0 };
        assert!(c.settings_apply_async(v0, v1));
        rx_before_write.recv_timeout(Duration::from_secs(5)).expect("worker paused before rename");

        // Disk is still V0, in_flight is V1.
        let disk_before = sf::parse(&std::fs::read_to_string(xdg.join("bopomola/settings.conf")).unwrap());
        assert_eq!(disk_before.key_scheme, 0);

        let read_res = c.settings_read();
        assert_eq!(read_res, v1, "settings_read must return V1, never stale V0");

        // Now that settings_read released Mutex, worker must acquire it and finish clearing `in_flight`.
        rx_cleared.recv_timeout(Duration::from_secs(5)).expect("worker cleared in_flight after read released Mutex");
        assert!(in_flight_cleared.load(Ordering::Acquire));

        drop(c);
        std::fs::remove_dir_all(&xdg).unwrap();
    }

    #[test]
    fn settings_1000_alternating_writes_then_immediate_drop_finishes_cleanly() {
        let xdg = temp_xdg("burst");
        let mut c = client_with_xdg(&xdg);
        let mut prev = c.settings_read();
        let mut final_val = prev;
        for i in 0..1000u32 {
            let next = QuickSettings {
                key_scheme: i % 3,
                prediction: (i / 2) % 2,
                rerank: (i / 3) % 2,
                candidate_vertical: (i / 5) % 2,
            };
            assert!(c.settings_apply_async(prev, next));
            prev = next;
            final_val = next;
        }
        // Immediate drop must join the background worker cleanly and leave final state with zero `.tmp` files.
        drop(c);

        let bdir = xdg.join("bopomola");
        let text = std::fs::read_to_string(bdir.join("settings.conf")).unwrap();
        assert_eq!(QuickSettings::from_settings(&sf::parse(&text)), final_val);
        let tmps: Vec<_> = std::fs::read_dir(&bdir)
            .unwrap()
            .filter_map(|e| e.ok())
            .filter(|e| e.file_name().to_string_lossy().ends_with(".tmp"))
            .collect();
        assert!(tmps.is_empty(), "leftover tmp files: {tmps:?}");
        std::fs::remove_dir_all(&xdg).unwrap();
    }

    #[test]
    fn settings_write_failure_is_recorded_and_retried_on_same_next() {
        use std::os::unix::fs::PermissionsExt;
        let root = temp_xdg("retry");
        let missing = root.join("not-yet-created");
        let mut c = client_with_xdg(&missing);
        let (tx_cleared, rx_cleared) = std::sync::mpsc::channel();
        *c.writer.hooks.on_in_flight_cleared.lock().unwrap() = Some(Box::new(move || {
            let _ = tx_cleared.send(());
        }));

        let prev = c.settings_read();
        let next = QuickSettings { key_scheme: 0, prediction: 0, rerank: 1, candidate_vertical: 0 };
        // First write fails because `missing` does not exist (`WriteError::NoFolder`).
        assert!(c.settings_apply_async(prev, next));
        rx_cleared.recv_timeout(Duration::from_secs(5)).unwrap();
        assert!(!missing.join("bopomola/settings.conf").exists());

        // Create the config root, then retry with prev == next (as C++ does when `last_sent_` already advanced).
        std::fs::create_dir_all(&missing).unwrap();
        std::fs::set_permissions(&missing, std::fs::Permissions::from_mode(0o700)).unwrap();
        assert!(c.settings_apply_async(next, next));
        rx_cleared.recv_timeout(Duration::from_secs(5)).unwrap();
        drop(c);

        let text = std::fs::read_to_string(missing.join("bopomola/settings.conf")).unwrap();
        assert_eq!(QuickSettings::from_settings(&sf::parse(&text)), next);
        std::fs::remove_dir_all(&root).unwrap();
    }
}
