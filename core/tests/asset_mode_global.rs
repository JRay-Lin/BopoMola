//! MEM-MODE-SWITCH-1 (docs/spec/c-abi.md §5.6): the process-wide load mode and the engine's own. The only test file that calls
//! `shanjie_set_asset_mode`: cargo runs each `tests/*.rs` as its own process, so the value cannot leak into another test binary. The tests
//! here share one lock and put the value back to 0 when they end, even on a failed assertion.
use core::ffi::*;
#[cfg(not(target_os = "ios"))]
use std::ffi::CString;
#[cfg(not(target_os = "ios"))]
use std::path::PathBuf;
use std::ptr;
use std::sync::{Mutex, MutexGuard, PoisonError};

static LOCK: Mutex<()> = Mutex::new(());

/// Holds the lock; puts the process-wide mode back to 0 when dropped.
struct Global(#[allow(dead_code)] MutexGuard<'static, ()>);

impl Global {
    fn take() -> Global {
        let g = LOCK.lock().unwrap_or_else(PoisonError::into_inner);
        assert_eq!(shanjie_set_asset_mode(0), 0);
        Global(g)
    }
}

impl Drop for Global {
    fn drop(&mut self) {
        shanjie_set_asset_mode(0);
    }
}

#[cfg(not(target_os = "ios"))]
fn repo_root() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).parent().unwrap().to_path_buf()
}

#[test]
fn set_and_read_the_process_wide_mode() {
    let _g = Global::take();
    assert_eq!(shanjie_asset_mode(), 0, "starts memory first");
    assert_eq!(shanjie_set_asset_mode(2), 2, "out of range");
    assert_eq!(shanjie_set_asset_mode(u32::MAX), 2, "out of range");
    assert_eq!(shanjie_asset_mode(), 0, "a refused value leaves it unchanged");
    assert_eq!(unsafe { shanjie_engine_asset_mode(ptr::null()) }, 0, "NULL reads as 0");
    if cfg!(target_os = "ios") {
        // iOS is memory first only.
        assert_eq!(shanjie_set_asset_mode(1), 2, "iOS refuses speed first");
        assert_eq!(shanjie_asset_mode(), 0, "and stays memory first");
        return;
    }
    assert_eq!(shanjie_set_asset_mode(1), 0);
    assert_eq!(shanjie_asset_mode(), 1);
    assert_eq!(shanjie_set_asset_mode(7), 2);
    assert_eq!(shanjie_asset_mode(), 1, "a refused value leaves it unchanged");
    assert_eq!(shanjie_set_asset_mode(0), 0);
    assert_eq!(shanjie_asset_mode(), 0);
}

/// docs/spec/c-abi.md §5.6: an engine takes the process-wide mode when it is created and keeps it through later loads and changes of the
/// process-wide value; an engine built with `new_shared` keeps its source's, not the process-wide one. Not on iOS, which has only mode 0.
#[cfg(not(target_os = "ios"))]
#[test]
fn asset_mode_is_fixed_at_engine_creation() {
    let root = repo_root();
    let lm_path = root.join("data/lm/bigram.sjlm");
    let tl_path = root.join("data/lm/tinylm.sjtl");
    if !lm_path.exists() || !tl_path.exists() {
        return;
    }
    let _g = Global::take();
    let dir = CString::new(root.join("data/lexicon").to_str().unwrap()).unwrap();
    let lm = CString::new(lm_path.to_str().unwrap()).unwrap();
    let tl = CString::new(tl_path.to_str().unwrap()).unwrap();

    for (created, flipped) in [(0u32, 1u32), (1, 0)] {
        assert_eq!(shanjie_set_asset_mode(created), 0);
        let mut e: *mut ShanjieEngine = ptr::null_mut();
        assert_eq!(unsafe { shanjie_engine_new(dir.as_ptr(), 0, &mut e) }, 0);
        assert_eq!(unsafe { shanjie_engine_asset_mode(e) }, created);
        assert_eq!(shanjie_set_asset_mode(flipped), 0);
        assert_eq!(unsafe { shanjie_engine_load_lm(e, lm.as_ptr()) }, 0);
        assert_eq!(unsafe { shanjie_engine_load_tinylm(e, tl.as_ptr()) }, 0);
        assert_eq!(unsafe { shanjie_engine_asset_mode(e) }, created, "loads after a change keep the engine's mode");

        let mut s: *mut ShanjieShared = ptr::null_mut();
        assert_eq!(unsafe { shanjie_engine_share(e, &mut s) }, 0);
        let mut e2: *mut ShanjieEngine = ptr::null_mut();
        assert_eq!(unsafe { shanjie_engine_new_shared(s, 0, ptr::null(), 0, &mut e2) }, 0);
        assert_eq!(shanjie_asset_mode(), flipped);
        assert_eq!(unsafe { shanjie_engine_asset_mode(e2) }, created, "new_shared keeps the source engine's mode");

        let mut e3: *mut ShanjieEngine = ptr::null_mut();
        assert_eq!(unsafe { shanjie_engine_new(dir.as_ptr(), 0, &mut e3) }, 0);
        assert_eq!(unsafe { shanjie_engine_asset_mode(e3) }, flipped, "a new engine takes the value at its creation");
        unsafe {
            shanjie_engine_free(e3);
            shanjie_engine_free(e2);
            shanjie_shared_free(s);
            shanjie_engine_free(e);
        }
    }
}
