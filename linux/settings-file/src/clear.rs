//! Clearing learned choice memory (LINUX-W2-CLEAR-FCITX §3.1; docs/spec/linux.md §10.3):
//!
//! - Step A (online IPC): if `XDG_RUNTIME_DIR` is set, verifies `$XDG_RUNTIME_DIR` (absolute, `0700`, owned by `euid`),
//!   `bopomola/` (`O_NOFOLLOW`, `0700`/`mode & 0o077 == 0`, owned by `euid`), and `ibus.sock` / `engine.sock` (`S_IFSOCK`,
//!   owned by `euid`, `mode & 0o077 == 0`). Connects non-blocking (2s per-socket total deadline, `MSG_NOSIGNAL`), verifies
//!   peer uid (`SO_PEERCRED` on Linux, `getpeereid` on macOS; never stats `/proc/<pid>/root` because engines set
//!   `PR_SET_DUMPABLE=0`), sends `Hello` and `ClearLearning`, and validates `seq`, `Welcome`, `LEARNING_STATUS_UNAVAILABLE`,
//!   and `Cleared { ok }`. Any runtime-dir/socket safety failure or live-engine protocol/timeout/refusal error fails closed
//!   without falling back to offline deletion.
//! - Step B (offline hardened deletion, only when no live engine answered on either socket): walks `$XDG_DATA_HOME/bopomola`
//!   or `$HOME/.local/share/bopomola` step-by-step with `openat(O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)` without
//!   creating any directory; opens and verifies `learning/` BEFORE opening `engine.lock` (so missing `learning/` never creates
//!   `engine.lock`); locks `engine.lock` with `flock(LOCK_EX | LOCK_NB)`; re-verifies `learning/` `(st_dev, st_ino)` under the
//!   lock; unlinks only the exact 3 allowlisted regular single-link files owned by `euid` (`learning.tsv`, `learning.tsv.tmp`,
//!   `learning.tsv.corrupt`) and `fsync`s `learning/`. Never deletes, renames, or truncates `engine.lock`.
//!
//! R2: nothing here prints, and no error carries a path, file name, pid, or OS errno.

use crate::running_as_root;
use crate::write::{cstr, fstat, fstatat_nofollow, owned};
use shanjie_win_proto::{self as proto, ClientMsg, ServerMsg};
use std::ffi::{CStr, CString, OsStr};
use std::io;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::ffi::OsStrExt;
use std::path::Path;
use std::time::{Duration, Instant};

const RUNTIME_DIR_NAME: &str = "bopomola";
const SOCKETS: [&str; 2] = ["ibus.sock", "engine.sock"];
const DATA_DIR_NAME: &str = "bopomola";
const LEARNING_DIR_NAME: &str = "learning";
const LOCK_FILE_NAME: &str = "engine.lock";
/// Exact allowlist of files written by core `LearnStore::clear`.
const LEARNING_FILES: [&str; 3] = ["learning.tsv", "learning.tsv.tmp", "learning.tsv.corrupt"];
/// Total deadline per socket (connect + Hello/Welcome + ClearLearning/Cleared).
const SOCKET_DEADLINE: Duration = Duration::from_secs(2);

/// Why clearing learned choice memory failed. Fieldless (R2).
#[derive(Debug, PartialEq, Eq, Clone, Copy)]
pub enum ClearError {
    /// Running as root or set-uid.
    Root,
    /// `XDG_RUNTIME_DIR`, `bopomola/`, or a socket failed safety checks, or an online engine returned
    /// `NotReady` / protocol error / timeout / I/O error (fail-closed; never falls back to offline).
    OnlineFailed,
    /// At least one live engine answered, and clearing was refused (e.g. memory-only mode returning `ok: false`,
    /// or a store-holding engine returning `ok: false`).
    EngineRefused,
    /// Neither `XDG_DATA_HOME` nor `HOME` is usable for offline clearing.
    NoFolder,
    /// Data directory, `learning/`, `engine.lock`, or a target file failed safety checks.
    Unsafe,
    /// `engine.lock` is held by another process (`EWOULDBLOCK`).
    Busy,
    /// A system call failed.
    Io,
}

impl ClearError {
    /// Fixed zh-TW status line for the settings window (R2: no path or errno).
    pub fn message(self) -> &'static str {
        match self {
            ClearError::Busy => "輸入法正在使用中，請稍後再試。",
            _ => "有檔案沒有刪掉，請再試一次。",
        }
    }
}

/// Clears learned choice memory using the process environment (`XDG_RUNTIME_DIR`, `XDG_DATA_HOME`, `HOME`).
pub fn clear_learning() -> Result<(), ClearError> {
    let runtime = std::env::var_os("XDG_RUNTIME_DIR");
    let xdg_data = std::env::var_os("XDG_DATA_HOME");
    let home = std::env::var_os("HOME");
    // SAFETY: geteuid has no preconditions and cannot fail.
    let uid = unsafe { libc::geteuid() };
    clear_learning_with(runtime.as_deref(), xdg_data.as_deref(), home.as_deref(), uid)
}

/// [`clear_learning`] with explicit environment variables and expected owner `uid`.
pub fn clear_learning_with(
    xdg_runtime_dir: Option<&OsStr>,
    xdg_data_home: Option<&OsStr>,
    home: Option<&OsStr>,
    uid: u32,
) -> Result<(), ClearError> {
    clear_learning_inner(xdg_runtime_dir, xdg_data_home, home, uid, running_as_root(), SOCKET_DEADLINE)
}

fn clear_learning_inner(
    xdg_runtime_dir: Option<&OsStr>,
    xdg_data_home: Option<&OsStr>,
    home: Option<&OsStr>,
    uid: u32,
    is_root: bool,
    socket_deadline: Duration,
) -> Result<(), ClearError> {
    if is_root {
        return Err(ClearError::Root);
    }
    match try_clear_online(xdg_runtime_dir, uid, socket_deadline)? {
        OnlineOutcome::Cleared => Ok(()),
        OnlineOutcome::NoLiveEngine => clear_offline(xdg_data_home, home, uid),
    }
}

enum OnlineOutcome {
    Cleared,
    NoLiveEngine,
}

// ---- Step A: online IPC ----

#[cfg(target_os = "linux")]
const SEND_FLAGS: libc::c_int = libc::MSG_NOSIGNAL | libc::MSG_DONTWAIT;
#[cfg(not(target_os = "linux"))]
const SEND_FLAGS: libc::c_int = libc::MSG_DONTWAIT;

fn last_errno() -> i32 {
    io::Error::last_os_error().raw_os_error().unwrap_or(0)
}

fn socket_nb() -> io::Result<OwnedFd> {
    #[cfg(target_os = "linux")]
    // SAFETY: plain socket(2).
    let fd = unsafe { libc::socket(libc::AF_UNIX, libc::SOCK_STREAM | libc::SOCK_NONBLOCK | libc::SOCK_CLOEXEC, 0) };
    #[cfg(not(target_os = "linux"))]
    // SAFETY: plain socket(2).
    let fd = unsafe { libc::socket(libc::AF_UNIX, libc::SOCK_STREAM, 0) };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: fresh descriptor owned from here on.
    let fd = unsafe { OwnedFd::from_raw_fd(fd) };
    #[cfg(not(target_os = "linux"))]
    {
        let one: libc::c_int = 1;
        // SAFETY: valid descriptor; fcntl/setsockopt with valid arguments.
        let ok = unsafe {
            libc::fcntl(fd.as_raw_fd(), libc::F_SETFD, libc::FD_CLOEXEC) == 0
                && libc::fcntl(fd.as_raw_fd(), libc::F_SETFL, libc::O_NONBLOCK) == 0
                && libc::setsockopt(
                    fd.as_raw_fd(),
                    libc::SOL_SOCKET,
                    libc::SO_NOSIGPIPE,
                    (&one as *const libc::c_int).cast(),
                    std::mem::size_of::<libc::c_int>() as libc::socklen_t,
                ) == 0
        };
        if !ok {
            return Err(io::Error::last_os_error());
        }
    }
    Ok(fd)
}

fn poll_wait(fd: RawFd, events: libc::c_short, deadline: Instant) -> bool {
    loop {
        let left = deadline.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return false;
        }
        let ms = left.as_millis().clamp(1, i32::MAX as u128) as libc::c_int;
        let mut p = libc::pollfd { fd, events, revents: 0 };
        // SAFETY: one valid pollfd.
        let rc = unsafe { libc::poll(&mut p, 1, ms) };
        if rc > 0 {
            return p.revents & (events | libc::POLLHUP | libc::POLLERR) != 0;
        }
        if rc == 0 || last_errno() != libc::EINTR {
            return false;
        }
    }
}

enum Connect {
    Connected(OwnedFd),
    Absent,
    Failed,
}

fn connect_nb(path: &Path, deadline: Instant) -> Connect {
    let bytes = path.as_os_str().as_bytes();
    // SAFETY: an all-zero sockaddr_un is valid.
    let mut addr: libc::sockaddr_un = unsafe { std::mem::zeroed() };
    if bytes.is_empty() || bytes[0] != b'/' || bytes.len() >= addr.sun_path.len() || bytes.contains(&0) {
        return Connect::Failed;
    }
    addr.sun_family = libc::AF_UNIX as libc::sa_family_t;
    for (d, s) in addr.sun_path.iter_mut().zip(bytes) {
        *d = *s as libc::c_char;
    }
    let Ok(fd) = socket_nb() else { return Connect::Failed };
    let len = std::mem::size_of::<libc::sockaddr_un>() as libc::socklen_t;
    // SAFETY: valid descriptor and address of `len` bytes.
    if unsafe { libc::connect(fd.as_raw_fd(), (&addr as *const libc::sockaddr_un).cast(), len) } == 0 {
        return Connect::Connected(fd);
    }
    match last_errno() {
        libc::ENOENT | libc::ECONNREFUSED => Connect::Absent,
        libc::EINPROGRESS => {
            if !poll_wait(fd.as_raw_fd(), libc::POLLOUT, deadline) {
                return Connect::Failed;
            }
            let mut err: libc::c_int = 0;
            let mut l = std::mem::size_of::<libc::c_int>() as libc::socklen_t;
            // SAFETY: valid descriptor and out pointers.
            let rc = unsafe { libc::getsockopt(fd.as_raw_fd(), libc::SOL_SOCKET, libc::SO_ERROR, (&mut err as *mut libc::c_int).cast(), &mut l) };
            match (rc, err) {
                (0, 0) => Connect::Connected(fd),
                (0, libc::ENOENT | libc::ECONNREFUSED) => Connect::Absent,
                _ => Connect::Failed,
            }
        }
        _ => Connect::Failed,
    }
}

/// Peer uid via `SO_PEERCRED` (Linux) or `getpeereid` (macOS). Never stats `/proc/<pid>/root`.
fn peer_uid(fd: RawFd) -> Option<u32> {
    #[cfg(target_os = "linux")]
    {
        // SAFETY: an all-zero ucred is valid.
        let mut c: libc::ucred = unsafe { std::mem::zeroed() };
        let mut len = std::mem::size_of::<libc::ucred>() as libc::socklen_t;
        // SAFETY: valid descriptor and out pointers.
        let rc = unsafe { libc::getsockopt(fd, libc::SOL_SOCKET, libc::SO_PEERCRED, (&mut c as *mut libc::ucred).cast(), &mut len) };
        (rc == 0 && len as usize == std::mem::size_of::<libc::ucred>()).then_some(c.uid)
    }
    #[cfg(not(target_os = "linux"))]
    {
        let (mut uid, mut gid): (libc::uid_t, libc::gid_t) = (0, 0);
        // SAFETY: valid descriptor and out pointers.
        (unsafe { libc::getpeereid(fd, &mut uid, &mut gid) } == 0).then_some(uid)
    }
}

fn send_all_by(fd: RawFd, buf: &[u8], deadline: Instant) -> bool {
    let mut off = 0;
    while off < buf.len() {
        // SAFETY: valid descriptor and buffer slice.
        let n = unsafe { libc::send(fd, buf[off..].as_ptr().cast(), buf.len() - off, SEND_FLAGS) };
        if n > 0 {
            off += n as usize;
        } else if n < 0 && matches!(last_errno(), libc::EAGAIN | libc::EINTR) {
            if !poll_wait(fd, libc::POLLOUT, deadline) {
                return false;
            }
        } else {
            return false;
        }
    }
    true
}

fn recv_exact_by(fd: RawFd, buf: &mut [u8], deadline: Instant) -> bool {
    let mut got = 0;
    while got < buf.len() {
        // SAFETY: valid descriptor and buffer slice.
        let n = unsafe { libc::recv(fd, buf[got..].as_mut_ptr().cast(), buf.len() - got, libc::MSG_DONTWAIT) };
        if n > 0 {
            got += n as usize;
        } else if n == 0 {
            return false;
        } else if matches!(last_errno(), libc::EAGAIN | libc::EINTR) {
            if !poll_wait(fd, libc::POLLIN, deadline) {
                return false;
            }
        } else {
            return false;
        }
    }
    true
}

fn read_frame_by(fd: RawFd, deadline: Instant) -> Option<Vec<u8>> {
    let mut head = [0u8; 4];
    if !recv_exact_by(fd, &mut head, deadline) {
        return None;
    }
    let n = proto::frame_len(head)?;
    let mut frame = vec![0u8; n];
    frame[..4].copy_from_slice(&head);
    if !recv_exact_by(fd, &mut frame[4..], deadline) {
        return None;
    }
    Some(frame)
}

/// Sends `Hello` + `ClearLearning` over one verified connected socket. Returns `(has_store, ok)`.
fn clear_on_socket(fd: RawFd, uid: u32, deadline: Instant) -> Result<(bool, bool), ClearError> {
    if peer_uid(fd) != Some(uid) {
        return Err(ClearError::OnlineFailed);
    }
    let hello = proto::encode_client(
        1,
        &ClientMsg::Hello { build_hash: proto::BUILD_HASH, pid: std::process::id(), tid: 0, app_id: Vec::new() },
    )
    .ok_or(ClearError::OnlineFailed)?;
    if !send_all_by(fd, &hello, deadline) {
        return Err(ClearError::OnlineFailed);
    }
    let welcome_frame = read_frame_by(fd, deadline).ok_or(ClearError::OnlineFailed)?;
    let has_store = match proto::decode_server(&welcome_frame) {
        Some((1, ServerMsg::Welcome { config, .. })) => (config.learning_status_flags & proto::LEARNING_STATUS_UNAVAILABLE) == 0,
        _ => return Err(ClearError::OnlineFailed),
    };
    let clear_msg = proto::encode_client(2, &ClientMsg::ClearLearning).ok_or(ClearError::OnlineFailed)?;
    if !send_all_by(fd, &clear_msg, deadline) {
        return Err(ClearError::OnlineFailed);
    }
    let cleared_frame = read_frame_by(fd, deadline).ok_or(ClearError::OnlineFailed)?;
    let ok = match proto::decode_server(&cleared_frame) {
        Some((2, ServerMsg::Cleared { ok })) => ok,
        _ => return Err(ClearError::OnlineFailed),
    };
    Ok((has_store, ok))
}

fn try_clear_online(xdg_runtime_dir: Option<&OsStr>, uid: u32, socket_deadline: Duration) -> Result<OnlineOutcome, ClearError> {
    let Some(rt) = xdg_runtime_dir else {
        return Ok(OnlineOutcome::NoLiveEngine);
    };
    if rt.as_bytes().first() != Some(&b'/') {
        return Err(ClearError::OnlineFailed);
    }
    let crt = CString::new(rt.as_bytes()).map_err(|_| ClearError::OnlineFailed)?;
    // SAFETY: valid NUL-terminated path.
    let rt_fd = owned(unsafe { libc::open(crt.as_ptr(), libc::O_RDONLY | libc::O_DIRECTORY | libc::O_CLOEXEC) })
        .map_err(|_| ClearError::OnlineFailed)?;
    let rt_st = fstat(rt_fd.as_raw_fd()).map_err(|_| ClearError::OnlineFailed)?;
    if (rt_st.st_mode & libc::S_IFMT) != libc::S_IFDIR || rt_st.st_uid != uid || (rt_st.st_mode as u32 & 0o777) != 0o700 {
        return Err(ClearError::OnlineFailed);
    }

    let cdir = cstr(RUNTIME_DIR_NAME);
    // SAFETY: `rt_fd` is an open directory descriptor; `cdir` is NUL-terminated.
    let dir_fd = match owned(unsafe {
        libc::openat(rt_fd.as_raw_fd(), cdir.as_ptr(), libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC)
    }) {
        Ok(fd) => fd,
        Err(e) if e.raw_os_error() == Some(libc::ENOENT) => return Ok(OnlineOutcome::NoLiveEngine),
        Err(_) => return Err(ClearError::OnlineFailed),
    };
    let dir_st = fstat(dir_fd.as_raw_fd()).map_err(|_| ClearError::OnlineFailed)?;
    if (dir_st.st_mode & libc::S_IFMT) != libc::S_IFDIR || dir_st.st_uid != uid || (dir_st.st_mode as u32 & 0o077) != 0 {
        return Err(ClearError::OnlineFailed);
    }

    let base_path = Path::new(rt).join(RUNTIME_DIR_NAME);
    let mut results: Vec<(bool, bool)> = Vec::with_capacity(SOCKETS.len());
    for name in SOCKETS {
        let cname = cstr(name);
        match fstatat_nofollow(&dir_fd, &cname) {
            Err(e) if e.raw_os_error() == Some(libc::ENOENT) => continue,
            Err(_) => return Err(ClearError::OnlineFailed),
            Ok(st) => {
                if (st.st_mode & libc::S_IFMT) != libc::S_IFSOCK || st.st_uid != uid || (st.st_mode as u32 & 0o077) != 0 {
                    return Err(ClearError::OnlineFailed);
                }
            }
        }
        let deadline = Instant::now() + socket_deadline;
        let sock_path = base_path.join(name);
        let fd = match connect_nb(&sock_path, deadline) {
            Connect::Connected(fd) => fd,
            Connect::Absent => continue,
            Connect::Failed => return Err(ClearError::OnlineFailed),
        };
        let (has_store, ok) = clear_on_socket(fd.as_raw_fd(), uid, deadline)?;
        results.push((has_store, ok));
    }

    if results.is_empty() {
        return Ok(OnlineOutcome::NoLiveEngine);
    }
    let all_store_ok = results.iter().filter(|&&(has_store, _)| has_store).all(|&(_, ok)| ok);
    let any_ok = results.iter().any(|&(_, ok)| ok);
    if all_store_ok && any_ok {
        Ok(OnlineOutcome::Cleared)
    } else {
        Err(ClearError::EngineRefused)
    }
}

// ---- Step B: offline hardened deletion ----

fn open_dir_follow(path: &CStr) -> Result<Option<OwnedFd>, ClearError> {
    // SAFETY: valid NUL-terminated path.
    match owned(unsafe { libc::open(path.as_ptr(), libc::O_RDONLY | libc::O_DIRECTORY | libc::O_CLOEXEC) }) {
        Ok(fd) => Ok(Some(fd)),
        Err(e) => match e.raw_os_error() {
            Some(libc::ENOENT) => Ok(None),
            Some(libc::ELOOP) | Some(libc::ENOTDIR) => Err(ClearError::Unsafe),
            _ => Err(ClearError::Io),
        },
    }
}

fn open_sub_dir_nofollow(parent: &OwnedFd, name: &str) -> Result<Option<OwnedFd>, ClearError> {
    let cname = cstr(name);
    let flags = libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC;
    // SAFETY: `parent` is an open directory descriptor; `cname` is NUL-terminated.
    match owned(unsafe { libc::openat(parent.as_raw_fd(), cname.as_ptr(), flags) }) {
        Ok(fd) => Ok(Some(fd)),
        Err(e) => match e.raw_os_error() {
            Some(libc::ENOENT) => Ok(None),
            Some(libc::ELOOP) | Some(libc::ENOTDIR) => Err(ClearError::Unsafe),
            _ => Err(ClearError::Io),
        },
    }
}

fn open_data_base_ro(xdg_data_home: Option<&OsStr>, home: Option<&OsStr>, uid: u32) -> Result<Option<OwnedFd>, ClearError> {
    let absolute = |v: &&OsStr| v.as_bytes().first() == Some(&b'/');
    let cpath = |v: &OsStr| CString::new(v.as_bytes()).map_err(|_| ClearError::NoFolder);
    let base = match (xdg_data_home.filter(absolute), home.filter(absolute)) {
        (Some(x), _) => {
            let Some(parent) = open_dir_follow(&cpath(x)?)? else {
                return Ok(None);
            };
            let Some(base) = open_sub_dir_nofollow(&parent, DATA_DIR_NAME)? else {
                return Ok(None);
            };
            base
        }
        (None, Some(h)) => {
            let Some(home_fd) = open_dir_follow(&cpath(h)?)? else {
                return Ok(None);
            };
            let hst = fstat(home_fd.as_raw_fd()).map_err(|_| ClearError::Io)?;
            if (hst.st_mode & libc::S_IFMT) != libc::S_IFDIR || hst.st_uid != uid {
                return Err(ClearError::Unsafe);
            }
            let Some(local) = open_sub_dir_nofollow(&home_fd, ".local")? else {
                return Ok(None);
            };
            let lst = fstat(local.as_raw_fd()).map_err(|_| ClearError::Io)?;
            if (lst.st_mode & libc::S_IFMT) != libc::S_IFDIR || lst.st_uid != uid {
                return Err(ClearError::Unsafe);
            }
            let Some(share) = open_sub_dir_nofollow(&local, "share")? else {
                return Ok(None);
            };
            let sst = fstat(share.as_raw_fd()).map_err(|_| ClearError::Io)?;
            if (sst.st_mode & libc::S_IFMT) != libc::S_IFDIR || sst.st_uid != uid {
                return Err(ClearError::Unsafe);
            }
            let Some(base) = open_sub_dir_nofollow(&share, DATA_DIR_NAME)? else {
                return Ok(None);
            };
            base
        }
        (None, None) => return Err(ClearError::NoFolder),
    };
    let bst = fstat(base.as_raw_fd()).map_err(|_| ClearError::Io)?;
    if (bst.st_mode & libc::S_IFMT) != libc::S_IFDIR || bst.st_uid != uid || (bst.st_mode as u32 & 0o022) != 0 {
        return Err(ClearError::Unsafe);
    }
    Ok(Some(base))
}

fn clear_offline(xdg_data_home: Option<&OsStr>, home: Option<&OsStr>, uid: u32) -> Result<(), ClearError> {
    let Some(base_fd) = open_data_base_ro(xdg_data_home, home, uid)? else {
        return Ok(());
    };
    // Verify `learning/` exists and is safe BEFORE opening/creating `engine.lock`.
    let Some(learning_fd) = open_sub_dir_nofollow(&base_fd, LEARNING_DIR_NAME)? else {
        return Ok(());
    };
    let learning_st = fstat(learning_fd.as_raw_fd()).map_err(|_| ClearError::Io)?;
    if (learning_st.st_mode & libc::S_IFMT) != libc::S_IFDIR
        || learning_st.st_uid != uid
        || (learning_st.st_mode as u32 & 0o022) != 0
    {
        return Err(ClearError::Unsafe);
    }
    let learning_id = (learning_st.st_dev, learning_st.st_ino);

    // Acquire exclusive non-blocking flock on `engine.lock`. Never delete, rename, or truncate `engine.lock`.
    let lock_name = cstr(LOCK_FILE_NAME);
    let lock_flags = libc::O_RDWR | libc::O_CREAT | libc::O_NOFOLLOW | libc::O_CLOEXEC;
    // SAFETY: `base_fd` is an open directory descriptor; `lock_name` is NUL-terminated; mode is variadic third arg.
    let lock_fd = match owned(unsafe { libc::openat(base_fd.as_raw_fd(), lock_name.as_ptr(), lock_flags, 0o600 as libc::c_uint) }) {
        Ok(fd) => fd,
        Err(e) if matches!(e.raw_os_error(), Some(libc::ELOOP) | Some(libc::ENXIO) | Some(libc::EISDIR)) => {
            return Err(ClearError::Unsafe);
        }
        Err(_) => return Err(ClearError::Io),
    };
    let lock_st = fstat(lock_fd.as_raw_fd()).map_err(|_| ClearError::Io)?;
    if (lock_st.st_mode & libc::S_IFMT) != libc::S_IFREG || lock_st.st_uid != uid || lock_st.st_nlink != 1 {
        return Err(ClearError::Unsafe);
    }
    // SAFETY: `lock_fd` is an open descriptor owned here.
    if unsafe { libc::flock(lock_fd.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
        return Err(if last_errno() == libc::EWOULDBLOCK {
            ClearError::Busy
        } else {
            ClearError::Io
        });
    }

    // Re-verify `learning/` `(st_dev, st_ino)` under the lock to defeat pre-lock directory swap.
    let recheck = fstatat_nofollow(&base_fd, &cstr(LEARNING_DIR_NAME)).map_err(|_| ClearError::Unsafe)?;
    if (recheck.st_mode & libc::S_IFMT) != libc::S_IFDIR || (recheck.st_dev, recheck.st_ino) != learning_id {
        return Err(ClearError::Unsafe);
    }

    // Preflight all 3 allowlisted files before unlinking any of them.
    let mut to_unlink: Vec<CString> = Vec::with_capacity(LEARNING_FILES.len());
    for name in LEARNING_FILES {
        let cname = cstr(name);
        match fstatat_nofollow(&learning_fd, &cname) {
            Err(e) if e.raw_os_error() == Some(libc::ENOENT) => {}
            Err(_) => return Err(ClearError::Io),
            Ok(st) => {
                if (st.st_mode & libc::S_IFMT) != libc::S_IFREG || st.st_uid != uid || st.st_nlink != 1 {
                    return Err(ClearError::Unsafe);
                }
                to_unlink.push(cname);
            }
        }
    }

    for cname in &to_unlink {
        // SAFETY: `learning_fd` is an open directory descriptor; `cname` is NUL-terminated.
        if unsafe { libc::unlinkat(learning_fd.as_raw_fd(), cname.as_ptr(), 0) } != 0 && last_errno() != libc::ENOENT {
            return Err(ClearError::Io);
        }
    }
    // Always sync the opened `learning/` directory after preflight + unlink under `engine.lock`,
    // so retrying after a prior `fsync` failure still guarantees durability before returning `Ok(())`.
    // SAFETY: `learning_fd` is an open directory descriptor.
    if unsafe { libc::fsync(learning_fd.as_raw_fd()) } != 0 {
        return Err(ClearError::Io);
    }
    // `lock_fd` drops here, releasing `flock` while keeping `engine.lock` intact.
    drop(lock_fd);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use shanjie_win_proto::ClientConfig;
    use std::io::{Read, Write};
    use std::os::unix::fs::{MetadataExt, PermissionsExt};
    use std::os::unix::net::UnixListener;
    use std::path::PathBuf;
    use std::sync::atomic::{AtomicU32, Ordering};

    fn scratch(tag: &str) -> PathBuf {
        static N: AtomicU32 = AtomicU32::new(0);
        // Keep path short so Unix socket paths stay well within sun_path (104 on macOS, 107 on Linux).
        let d = PathBuf::from("/tmp").join(format!("bpm-clr-{tag}-{}-{}", std::process::id(), N.fetch_add(1, Ordering::Relaxed)));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir(&d).unwrap();
        std::fs::set_permissions(&d, std::fs::Permissions::from_mode(0o700)).unwrap();
        d
    }

    fn euid() -> u32 {
        // SAFETY: no preconditions.
        unsafe { libc::geteuid() }
    }

    fn make_learning_tree(data: &Path) -> PathBuf {
        let base = data.join("bopomola");
        let learn = base.join("learning");
        std::fs::create_dir_all(&learn).unwrap();
        std::fs::set_permissions(&base, std::fs::Permissions::from_mode(0o700)).unwrap();
        std::fs::set_permissions(&learn, std::fs::Permissions::from_mode(0o700)).unwrap();
        for f in LEARNING_FILES {
            let p = learn.join(f);
            std::fs::write(&p, b"data").unwrap();
            std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o600)).unwrap();
        }
        learn
    }

    fn bind_mock(rt: &Path, name: &str) -> UnixListener {
        let dir = rt.join("bopomola");
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700)).unwrap();
        let sock = dir.join(name);
        let _ = std::fs::remove_file(&sock);
        let listener = UnixListener::bind(&sock).unwrap();
        std::fs::set_permissions(&sock, std::fs::Permissions::from_mode(0o700)).unwrap();
        listener
    }

    fn recv_frame(s: &mut std::os::unix::net::UnixStream) -> Vec<u8> {
        let mut head = [0u8; 4];
        s.read_exact(&mut head).unwrap();
        let n = proto::frame_len(head).unwrap();
        let mut buf = vec![0u8; n];
        buf[..4].copy_from_slice(&head);
        s.read_exact(&mut buf[4..]).unwrap();
        buf
    }

    #[derive(Clone, Copy)]
    enum MockReply {
        Normal { has_store: bool, cleared_ok: bool },
        NotReady,
        BadWelcomeSeq,
        BadClearedSeq,
        HangAfterAccept,
    }

    fn spawn_mock(listener: UnixListener, mode: MockReply) -> std::thread::JoinHandle<()> {
        std::thread::spawn(move || {
            let (mut s, _) = listener.accept().unwrap();
            if matches!(mode, MockReply::HangAfterAccept) {
                std::thread::sleep(Duration::from_millis(600));
                return;
            }
            let f1 = recv_frame(&mut s);
            let (seq1, m1) = proto::decode_client(&f1).unwrap();
            assert!(matches!(m1, ClientMsg::Hello { .. }));
            match mode {
                MockReply::NotReady => {
                    let resp = proto::encode_server(seq1, &ServerMsg::NotReady).unwrap();
                    let _ = s.write_all(&resp);
                    return;
                }
                MockReply::BadWelcomeSeq => {
                    let cfg = ClientConfig { learning_status_flags: 0, ..ClientConfig::default() };
                    let resp = proto::encode_server(seq1 + 99, &ServerMsg::Welcome { build_hash: 0, config: cfg }).unwrap();
                    let _ = s.write_all(&resp);
                    return;
                }
                MockReply::Normal { has_store, cleared_ok } => {
                    let flags = if has_store { 0 } else { proto::LEARNING_STATUS_UNAVAILABLE };
                    let cfg = ClientConfig { learning_status_flags: flags, ..ClientConfig::default() };
                    let resp = proto::encode_server(seq1, &ServerMsg::Welcome { build_hash: 0, config: cfg }).unwrap();
                    s.write_all(&resp).unwrap();
                    let f2 = recv_frame(&mut s);
                    let (seq2, m2) = proto::decode_client(&f2).unwrap();
                    assert!(matches!(m2, ClientMsg::ClearLearning));
                    let resp2 = proto::encode_server(seq2, &ServerMsg::Cleared { ok: cleared_ok }).unwrap();
                    let _ = s.write_all(&resp2);
                }
                MockReply::BadClearedSeq => {
                    let cfg = ClientConfig { learning_status_flags: 0, ..ClientConfig::default() };
                    let resp = proto::encode_server(seq1, &ServerMsg::Welcome { build_hash: 0, config: cfg }).unwrap();
                    s.write_all(&resp).unwrap();
                    let f2 = recv_frame(&mut s);
                    let (seq2, m2) = proto::decode_client(&f2).unwrap();
                    assert!(matches!(m2, ClientMsg::ClearLearning));
                    let resp2 = proto::encode_server(seq2 + 42, &ServerMsg::Cleared { ok: true }).unwrap();
                    let _ = s.write_all(&resp2);
                }
                MockReply::HangAfterAccept => unreachable!(),
            }
        })
    }

    #[test]
    fn offline_missing_dirs_never_create_anything_or_engine_lock() {
        let d = scratch("miss");
        let gone = d.join("gone");
        assert_eq!(clear_learning_with(None, Some(gone.as_os_str()), None, euid()), Ok(()));
        assert!(!gone.exists());

        // Base exists without `learning/`: returns Ok(()) and must NOT create `engine.lock`.
        let base = d.join("bopomola");
        std::fs::create_dir(&base).unwrap();
        std::fs::set_permissions(&base, std::fs::Permissions::from_mode(0o700)).unwrap();
        assert_eq!(clear_learning_with(None, Some(d.as_os_str()), None, euid()), Ok(()));
        assert!(!base.join("engine.lock").exists(), "engine.lock must not be created when learning/ is absent");
        assert!(!base.join("learning").exists());

        // Unset/relative XDG_DATA_HOME and HOME -> NoFolder.
        assert_eq!(clear_learning_with(None, None, None, euid()), Err(ClearError::NoFolder));
        assert_eq!(clear_learning_with(None, Some(OsStr::new("rel")), Some(OsStr::new("rel")), euid()), Err(ClearError::NoFolder));

        // Root / set-uid refused.
        assert_eq!(clear_learning_inner(None, Some(d.as_os_str()), None, euid(), true, SOCKET_DEADLINE), Err(ClearError::Root));

        std::fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn offline_symlinks_refused_without_creating_engine_lock() {
        // `.local` symlink under HOME.
        let h = scratch("sym-home");
        let real = h.join("real");
        std::fs::create_dir(&real).unwrap();
        std::os::unix::fs::symlink(&real, h.join(".local")).unwrap();
        assert_eq!(clear_learning_with(None, None, Some(h.as_os_str()), euid()), Err(ClearError::Unsafe));
        assert!(!real.join("share/bopomola/engine.lock").exists());
        std::fs::remove_dir_all(&h).unwrap();

        // `learning` symlink under base: must refuse BEFORE creating `engine.lock`.
        let d = scratch("sym-lrn");
        let base = d.join("bopomola");
        let target = d.join("target");
        std::fs::create_dir_all(&base).unwrap();
        std::fs::create_dir_all(&target).unwrap();
        std::fs::set_permissions(&base, std::fs::Permissions::from_mode(0o700)).unwrap();
        std::fs::write(target.join("learning.tsv"), b"keep").unwrap();
        std::os::unix::fs::symlink(&target, base.join("learning")).unwrap();
        assert_eq!(clear_learning_with(None, Some(d.as_os_str()), None, euid()), Err(ClearError::Unsafe));
        assert!(!base.join("engine.lock").exists(), "engine.lock must not be created when learning is a symlink");
        assert!(target.join("learning.tsv").exists(), "target file must stay untouched");
        std::fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn offline_busy_lock_and_exact_three_file_allowlist_and_lock_preserved() {
        let d = scratch("ok");
        let learn = make_learning_tree(&d);
        let userwords = learn.join("userwords.tsv");
        let extra = learn.join("other.txt");
        std::fs::write(&userwords, b"keep-userwords").unwrap();
        std::fs::write(&extra, b"keep-extra").unwrap();

        let lock_path = d.join("bopomola/engine.lock");
        let lock_file = std::fs::OpenOptions::new().read(true).write(true).create(true).truncate(false).open(&lock_path).unwrap();
        std::fs::set_permissions(&lock_path, std::fs::Permissions::from_mode(0o600)).unwrap();
        let lock_md_before = std::fs::symlink_metadata(&lock_path).unwrap();
        // Hold flock -> Busy and no files deleted.
        assert_eq!(unsafe { libc::flock(lock_file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) }, 0);
        assert_eq!(clear_learning_with(None, Some(d.as_os_str()), None, euid()), Err(ClearError::Busy));
        assert!(learn.join("learning.tsv").exists());
        drop(lock_file);

        // Release flock -> succeeds, deletes exact 3 files, preserves userwords.tsv, other.txt, and engine.lock (dev, ino).
        assert_eq!(clear_learning_with(None, Some(d.as_os_str()), None, euid()), Ok(()));
        for f in LEARNING_FILES {
            assert!(!learn.join(f).exists(), "{f} should be removed");
        }
        assert_eq!(std::fs::read(&userwords).unwrap(), b"keep-userwords");
        assert_eq!(std::fs::read(&extra).unwrap(), b"keep-extra");
        let lock_md_after = std::fs::symlink_metadata(&lock_path).unwrap();
        assert_eq!((lock_md_after.dev(), lock_md_after.ino()), (lock_md_before.dev(), lock_md_before.ino()));
        std::fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn offline_refuses_symlink_hardlink_fifo_dir_and_bad_dir_perms() {
        // 1. Symlink target file.
        let d = scratch("f-sym");
        let learn = make_learning_tree(&d);
        let outside = d.join("outside.tsv");
        std::fs::write(&outside, b"secret").unwrap();
        std::fs::remove_file(learn.join("learning.tsv")).unwrap();
        std::os::unix::fs::symlink(&outside, learn.join("learning.tsv")).unwrap();
        assert_eq!(clear_learning_with(None, Some(d.as_os_str()), None, euid()), Err(ClearError::Unsafe));
        assert!(std::fs::symlink_metadata(learn.join("learning.tsv")).unwrap().file_type().is_symlink());
        assert!(outside.exists());
        std::fs::remove_dir_all(&d).unwrap();

        // 2. Hard link (nlink == 2).
        let d = scratch("f-hl");
        let learn = make_learning_tree(&d);
        let hard = d.join("hard.tsv");
        std::fs::hard_link(learn.join("learning.tsv.tmp"), &hard).unwrap();
        assert_eq!(clear_learning_with(None, Some(d.as_os_str()), None, euid()), Err(ClearError::Unsafe));
        assert!(learn.join("learning.tsv.tmp").exists());
        std::fs::remove_dir_all(&d).unwrap();

        // 3. FIFO.
        let d = scratch("f-fifo");
        let learn = make_learning_tree(&d);
        std::fs::remove_file(learn.join("learning.tsv.corrupt")).unwrap();
        let cfifo = CString::new(learn.join("learning.tsv.corrupt").as_os_str().as_bytes()).unwrap();
        // SAFETY: valid NUL-terminated path.
        assert_eq!(unsafe { libc::mkfifo(cfifo.as_ptr(), 0o600) }, 0);
        assert_eq!(clear_learning_with(None, Some(d.as_os_str()), None, euid()), Err(ClearError::Unsafe));
        assert!(learn.join("learning.tsv.corrupt").exists());
        std::fs::remove_dir_all(&d).unwrap();

        // 4. Directory in place of learning.tsv.
        let d = scratch("f-dir");
        let learn = make_learning_tree(&d);
        std::fs::remove_file(learn.join("learning.tsv")).unwrap();
        std::fs::create_dir(learn.join("learning.tsv")).unwrap();
        assert_eq!(clear_learning_with(None, Some(d.as_os_str()), None, euid()), Err(ClearError::Unsafe));
        assert!(learn.join("learning.tsv").is_dir());
        std::fs::remove_dir_all(&d).unwrap();

        // 5. Group-writable learning/ dir or wrong uid.
        let d = scratch("f-perm");
        let learn = make_learning_tree(&d);
        std::fs::set_permissions(&learn, std::fs::Permissions::from_mode(0o770)).unwrap();
        assert_eq!(clear_learning_with(None, Some(d.as_os_str()), None, euid()), Err(ClearError::Unsafe));
        assert!(learn.join("learning.tsv").exists());
        std::fs::set_permissions(&learn, std::fs::Permissions::from_mode(0o700)).unwrap();
        assert_eq!(clear_learning_with(None, Some(d.as_os_str()), None, euid() + 1), Err(ClearError::Unsafe));
        std::fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn runtime_dir_safety_failures_fail_closed_without_offline_fallback() {
        let rt = scratch("rt-bad");
        let data = scratch("rt-bad-d");
        let learn = make_learning_tree(&data);

        // XDG_RUNTIME_DIR with mode 0755 -> fail-closed OnlineFailed, disk untouched.
        std::fs::set_permissions(&rt, std::fs::Permissions::from_mode(0o755)).unwrap();
        assert_eq!(clear_learning_with(Some(rt.as_os_str()), Some(data.as_os_str()), None, euid()), Err(ClearError::OnlineFailed));
        assert!(learn.join("learning.tsv").exists());

        // Restore 0700, put a regular file where `engine.sock` belongs -> fail-closed OnlineFailed, disk untouched.
        std::fs::set_permissions(&rt, std::fs::Permissions::from_mode(0o700)).unwrap();
        let bdir = rt.join("bopomola");
        std::fs::create_dir(&bdir).unwrap();
        std::fs::set_permissions(&bdir, std::fs::Permissions::from_mode(0o700)).unwrap();
        std::fs::write(bdir.join("engine.sock"), b"not-a-socket").unwrap();
        std::fs::set_permissions(bdir.join("engine.sock"), std::fs::Permissions::from_mode(0o600)).unwrap();
        assert_eq!(clear_learning_with(Some(rt.as_os_str()), Some(data.as_os_str()), None, euid()), Err(ClearError::OnlineFailed));
        assert!(learn.join("learning.tsv").exists());

        std::fs::remove_dir_all(&rt).unwrap();
        std::fs::remove_dir_all(&data).unwrap();
    }

    #[test]
    fn online_mock_servers_cover_ok_notready_seq_timeout_memory_and_dual_socket() {
        // 1. Normal single engine (has_store=true, ok=true) -> Ok(()), does not run offline delete.
        {
            let rt = scratch("m-ok");
            let data = scratch("m-ok-d");
            let learn = make_learning_tree(&data);
            let h = spawn_mock(bind_mock(&rt, "engine.sock"), MockReply::Normal { has_store: true, cleared_ok: true });
            assert_eq!(clear_learning_with(Some(rt.as_os_str()), Some(data.as_os_str()), None, euid()), Ok(()));
            h.join().unwrap();
            // Mock didn't touch disk; proves offline path was NOT entered.
            assert!(learn.join("learning.tsv").exists());
            std::fs::remove_dir_all(&rt).unwrap();
            std::fs::remove_dir_all(&data).unwrap();
        }

        // 2. NotReady / bad Welcome seq / bad Cleared seq / timeout -> OnlineFailed, never touches disk.
        for (tag, mode) in [
            ("m-nr", MockReply::NotReady),
            ("m-ws", MockReply::BadWelcomeSeq),
            ("m-cs", MockReply::BadClearedSeq),
            ("m-to", MockReply::HangAfterAccept),
        ] {
            let rt = scratch(tag);
            let data = scratch(&format!("{tag}-d"));
            let learn = make_learning_tree(&data);
            let h = spawn_mock(bind_mock(&rt, "ibus.sock"), mode);
            let res = clear_learning_inner(
                Some(rt.as_os_str()),
                Some(data.as_os_str()),
                None,
                euid(),
                false,
                Duration::from_millis(200),
            );
            assert_eq!(res, Err(ClearError::OnlineFailed), "{tag}");
            assert!(learn.join("learning.tsv").exists(), "{tag} must not fall back to offline");
            h.join().unwrap();
            std::fs::remove_dir_all(&rt).unwrap();
            std::fs::remove_dir_all(&data).unwrap();
        }

        // 3. Single memory-only engine (has_store=false, ok=false) -> EngineRefused, never touches disk.
        {
            let rt = scratch("m-mem");
            let data = scratch("m-mem-d");
            let learn = make_learning_tree(&data);
            let h = spawn_mock(bind_mock(&rt, "engine.sock"), MockReply::Normal { has_store: false, cleared_ok: false });
            assert_eq!(clear_learning_with(Some(rt.as_os_str()), Some(data.as_os_str()), None, euid()), Err(ClearError::EngineRefused));
            h.join().unwrap();
            assert!(learn.join("learning.tsv").exists());
            std::fs::remove_dir_all(&rt).unwrap();
            std::fs::remove_dir_all(&data).unwrap();
        }

        // 4. Dual sockets: ibus.sock memory-only (has_store=false, ok=false) + engine.sock store-holder (has_store=true, ok=true) -> Ok(()).
        {
            let rt = scratch("m-dual");
            let data = scratch("m-dual-d");
            let learn = make_learning_tree(&data);
            let h1 = spawn_mock(bind_mock(&rt, "ibus.sock"), MockReply::Normal { has_store: false, cleared_ok: false });
            let h2 = spawn_mock(bind_mock(&rt, "engine.sock"), MockReply::Normal { has_store: true, cleared_ok: true });
            assert_eq!(clear_learning_with(Some(rt.as_os_str()), Some(data.as_os_str()), None, euid()), Ok(()));
            h1.join().unwrap();
            h2.join().unwrap();
            assert!(learn.join("learning.tsv").exists());
            std::fs::remove_dir_all(&rt).unwrap();
            std::fs::remove_dir_all(&data).unwrap();
        }

        // 5. Stale socket (listener dropped -> ECONNREFUSED) falls back to offline and clears disk.
        {
            let rt = scratch("m-stale");
            let data = scratch("m-stale-d");
            let learn = make_learning_tree(&data);
            let listener = bind_mock(&rt, "engine.sock");
            drop(listener); // leaves socket inode behind -> ECONNREFUSED
            assert_eq!(clear_learning_with(Some(rt.as_os_str()), Some(data.as_os_str()), None, euid()), Ok(()));
            assert!(!learn.join("learning.tsv").exists());
            std::fs::remove_dir_all(&rt).unwrap();
            std::fs::remove_dir_all(&data).unwrap();
        }
    }
}
