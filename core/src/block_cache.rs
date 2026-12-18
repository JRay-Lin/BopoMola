//! Fixed-capacity sharded 4 KiB block cache for read-only bundled model and index files
//! (RSS-BLOCK-CACHE-2, docs/spec/decoder.md §3.5, docs/spec/privacy.md §5.2/§10).
//!
//! Pure safe Rust using synchronous stdlib positioned I/O (`FileExt::read_at` on Unix,
//! `FileExt::seek_read` on Windows). Caches immutable static bundled model/index bytes only
//! (zero user input, learner state, or schemes).
//!
//! Lock hierarchy invariants:
//! - `with_block` is strictly private to this module (lock nesting depth <= 1 per thread).
//! - Disk I/O always runs unlocked into a zero-initialized stack `[0u8; 4096]` buffer.
//! - `purge_all()` locks shards `0..SHARDS` one at a time.
//! - Runtime I/O errors fail closed without publishing partial/zero-filled blocks.

use std::cmp::Ordering;
use std::fs::File;
use std::sync::atomic::{AtomicU64, Ordering as AtomicOrdering};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock};

pub(crate) const BLOCK_SHIFT: usize = 12;
pub(crate) const BLOCK_SIZE: usize = 1 << BLOCK_SHIFT;
pub(crate) const SHARDS: usize = 32;

#[cfg(not(target_os = "ios"))]
pub(crate) const SLOTS_PER_SHARD: usize = 64;
#[cfg(target_os = "ios")]
pub(crate) const SLOTS_PER_SHARD: usize = 32;

const HT_LEN: usize = SLOTS_PER_SHARD * 2;
const HT_MASK: usize = HT_LEN - 1;
const EMPTY: u8 = 0xFF;

pub(crate) const IO_PANIC_MSG: &str = "read-only model file I/O failed";

const _: () = {
    assert!(BLOCK_SIZE == 4096);
    assert!(SHARDS.is_power_of_two());
    assert!(SLOTS_PER_SHARD > 0 && SLOTS_PER_SHARD <= 64);
    assert!(SLOTS_PER_SHARD <= 254);
    assert!(HT_LEN.is_power_of_two());
    assert!(BLOCK_SIZE <= u16::MAX as usize);
};

/// Pathless kind-only I/O error for read-only model/index block reads (Privacy R2).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum BlockError {
    Io,
}

#[inline]
fn splitmix64(mut x: u64) -> u64 {
    x = x.wrapping_add(0x9e37_79b9_7f4a_7c15);
    x = (x ^ (x >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
    x = (x ^ (x >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
    x ^ (x >> 31)
}

#[inline]
fn hash_key_with_file_hash(file_hash: u64, block_idx: u64) -> u64 {
    splitmix64(block_idx ^ file_hash)
}

#[inline]
fn hash_key(file_id: u64, block_idx: u64) -> u64 {
    hash_key_with_file_hash(splitmix64(file_id), block_idx)
}

#[inline]
fn shard_of(h: u64) -> usize {
    (h as usize) & (SHARDS - 1)
}

#[inline]
fn bucket_of(h: u64) -> usize {
    ((h >> 32) as usize) & HT_MASK
}

struct Shard {
    keys: [(u64, u64); SLOTS_PER_SHARD],
    valid_len: [u16; SLOTS_PER_SHARD],
    ht: [u8; HT_LEN],
    /// 2-bit scan-resistant CLOCK counters (`0..=3` per slot): miss inserts at 0, hits saturate up to 3.
    ref_lo: u64,
    ref_hi: u64,
    hand: u8,
    used: u8,
    data: Option<crate::mmap::AnonBuf<u8>>,
}

impl Shard {
    fn new() -> Self {
        Self {
            keys: [(0, 0); SLOTS_PER_SHARD],
            valid_len: [0; SLOTS_PER_SHARD],
            ht: [EMPTY; HT_LEN],
            ref_lo: 0,
            ref_hi: 0,
            hand: 0,
            used: 0,
            data: None,
        }
    }

    fn clear(&mut self) {
        self.keys.fill((0, 0));
        self.valid_len.fill(0);
        self.ht.fill(EMPTY);
        self.ref_lo = 0;
        self.ref_hi = 0;
        self.hand = 0;
        self.used = 0;
        self.data = None;
    }

    #[inline]
    fn touch(&mut self, slot: usize) {
        let bit = 1u64 << slot;
        let lo = self.ref_lo & bit;
        let hi = self.ref_hi & bit;
        if hi == 0 {
            if lo == 0 {
                self.ref_lo |= bit;
            } else {
                self.ref_lo &= !bit;
                self.ref_hi |= bit;
            }
        } else if lo == 0 {
            self.ref_lo |= bit;
        }
    }

    #[inline]
    fn ht_find(&self, key: (u64, u64), h: u64) -> Option<usize> {
        let mut b = bucket_of(h);
        loop {
            let s = self.ht[b];
            if s == EMPTY {
                return None;
            }
            let slot = s as usize;
            if self.keys[slot] == key {
                return Some(slot);
            }
            b = (b + 1) & HT_MASK;
        }
    }

    #[inline]
    fn ht_insert(&mut self, slot: usize, h: u64) {
        let mut b = bucket_of(h);
        while self.ht[b] != EMPTY {
            b = (b + 1) & HT_MASK;
        }
        self.ht[b] = slot as u8;
    }

    /// Knuth Algorithm R backward-shift deletion preserving linear-probing chains.
    fn ht_remove(&mut self, slot: usize, old_key: (u64, u64)) {
        let mut i = bucket_of(hash_key(old_key.0, old_key.1));
        loop {
            let s = self.ht[i];
            if s == EMPTY {
                debug_assert!(false, "evicted slot missing from hash table");
                return;
            }
            if s as usize == slot {
                break;
            }
            i = (i + 1) & HT_MASK;
        }
        let mut j = i;
        loop {
            j = (j + 1) & HT_MASK;
            let s = self.ht[j];
            if s == EMPTY {
                self.ht[i] = EMPTY;
                return;
            }
            let k = self.keys[s as usize];
            let r = bucket_of(hash_key(k.0, k.1));
            if (i.wrapping_sub(r) & HT_MASK) < (j.wrapping_sub(r) & HT_MASK) {
                self.ht[i] = s;
                i = j;
            }
        }
    }

    fn insert_or_evict(&mut self, key: (u64, u64), h: u64, buf: &[u8; BLOCK_SIZE], valid: u16) -> Option<usize> {
        // Re-probe in case another thread populated this exact block while we performed disk I/O.
        if let Some(slot) = self.ht_find(key, h) {
            self.touch(slot);
            return Some(slot);
        }

        // Allocate the shard's backing buffer BEFORE mutating `used`, `hand`, or `ht` so an OOM /
        // `mmap` failure leaves the shard untouched and lets the caller serve directly from `buf`
        // while keeping future misses free to retry allocation.
        if self.data.is_none() {
            let mem = crate::mmap::AnonBuf::try_new_zeroed(SLOTS_PER_SHARD * BLOCK_SIZE)?;
            self.data = Some(mem);
        }

        let slot = if (self.used as usize) < SLOTS_PER_SHARD {
            let s = self.used as usize;
            self.used += 1;
            s
        } else {
            let mut hand = self.hand as usize;
            let victim = loop {
                let bit = 1u64 << hand;
                let lo = self.ref_lo & bit;
                let hi = self.ref_hi & bit;
                if lo == 0 && hi == 0 {
                    break hand;
                }
                if lo != 0 {
                    self.ref_lo &= !bit;
                } else {
                    self.ref_hi &= !bit;
                    self.ref_lo |= bit;
                }
                hand = (hand + 1) % SLOTS_PER_SHARD;
            };
            self.hand = ((victim + 1) % SLOTS_PER_SHARD) as u8;
            let old_key = self.keys[victim];
            self.ht_remove(victim, old_key);
            victim
        };

        let slab = self.data.as_mut().expect("shard slab allocated above");
        let off = slot * BLOCK_SIZE;
        slab[off..off + BLOCK_SIZE].copy_from_slice(buf);
        self.keys[slot] = key;
        self.valid_len[slot] = valid;
        // Scan-resistant insert at counter 0: survives one full shard sweep to earn a second hit,
        // without displacing hot multi-hit blocks on one-shot leaves.
        let bit = 1u64 << slot;
        self.ref_lo &= !bit;
        self.ref_hi &= !bit;
        self.ht_insert(slot, h);
        Some(slot)
    }
}

#[repr(align(128))]
struct AlignedShard(Mutex<Shard>);

struct BlockCache {
    shards: [AlignedShard; SHARDS],
    #[cfg(any(test, feature = "block-cache-probe"))]
    hits: AtomicU64,
    #[cfg(any(test, feature = "block-cache-probe"))]
    misses: AtomicU64,
}

impl BlockCache {
    fn new() -> Self {
        Self {
            shards: std::array::from_fn(|_| AlignedShard(Mutex::new(Shard::new()))),
            #[cfg(any(test, feature = "block-cache-probe"))]
            hits: AtomicU64::new(0),
            #[cfg(any(test, feature = "block-cache-probe"))]
            misses: AtomicU64::new(0),
        }
    }
}

static CACHE: OnceLock<BlockCache> = OnceLock::new();
static NEXT_FILE_ID: AtomicU64 = AtomicU64::new(1);

fn global_cache() -> &'static BlockCache {
    CACHE.get_or_init(BlockCache::new)
}

fn alloc_file_id() -> u64 {
    let id = NEXT_FILE_ID.fetch_add(1, AtomicOrdering::Relaxed);
    assert!(id != 0 && id != u64::MAX, "BlockFile id space exhausted");
    id
}

fn lock_shard(m: &Mutex<Shard>) -> MutexGuard<'_, Shard> {
    match m.lock() {
        Ok(g) => g,
        Err(poison) => {
            let mut g = poison.into_inner();
            g.clear();
            m.clear_poison();
            g
        }
    }
}

/// Drops all cached blocks and releases all shard data slabs, locking shards `0..SHARDS` one at a time.
#[allow(dead_code)]
pub(crate) fn purge_all() {
    if let Some(cache) = CACHE.get() {
        for shard in &cache.shards {
            let mut g = lock_shard(&shard.0);
            g.clear();
        }
    }
}

#[cfg(any(test, feature = "block-cache-probe"))]
pub(crate) fn resident_bytes() -> usize {
    let Some(cache) = CACHE.get() else { return 0 };
    let mut total = 0usize;
    for shard in &cache.shards {
        let g = lock_shard(&shard.0);
        if let Some(slab) = &g.data {
            total += slab.len();
        }
    }
    total
}

#[cfg(any(test, feature = "block-cache-probe"))]
pub(crate) fn cap_bytes() -> usize {
    SHARDS * SLOTS_PER_SHARD * BLOCK_SIZE
}

#[cfg(any(test, feature = "block-cache-probe"))]
pub(crate) fn stats() -> (u64, u64) {
    let Some(cache) = CACHE.get() else { return (0, 0) };
    (
        cache.hits.load(AtomicOrdering::Relaxed),
        cache.misses.load(AtomicOrdering::Relaxed),
    )
}

/// Positioned read loop handling `EINTR` and short reads; fails closed on unexpected EOF (`n == 0`),
/// out-of-bounds kernel return (`n > remaining`), or any non-`Interrupted` error.
fn read_exact_loop<F>(offset: u64, dst: &mut [u8], mut read_fn: F) -> Result<(), BlockError>
where
    F: FnMut(&mut [u8], u64) -> std::io::Result<usize>,
{
    let expected = dst.len();
    let mut got = 0usize;
    while got < expected {
        let rem = expected - got;
        let off = offset.checked_add(got as u64).ok_or(BlockError::Io)?;
        match read_fn(&mut dst[got..expected], off) {
            Ok(0) => return Err(BlockError::Io),
            Ok(n) if n > rem => return Err(BlockError::Io),
            Ok(n) => got += n,
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(_) => return Err(BlockError::Io),
        }
    }
    Ok(())
}

#[cfg(unix)]
fn read_exact_pos(file: &File, offset: u64, dst: &mut [u8]) -> Result<(), BlockError> {
    use std::os::unix::fs::FileExt;
    read_exact_loop(offset, dst, |buf, off| file.read_at(buf, off))
}

#[cfg(windows)]
fn read_exact_pos(file: &File, offset: u64, dst: &mut [u8]) -> Result<(), BlockError> {
    use std::os::windows::fs::FileExt;
    read_exact_loop(offset, dst, |buf, off| file.seek_read(buf, off))
}

/// Where a `BlockFile`'s bytes come from (SPEEDFIRST-FULLMAP §1.1, docs/spec/c-abi.md §5.6).
#[derive(Clone)]
enum Src {
    /// Memory first: the exact open `File` validated at load time, read on demand through the global `BlockCache`.
    File(Arc<File>),
    /// Speed first: the whole file mapped read-only for the handle's life (validated on the staged mapping, then sealed). Reads copy
    /// straight out of the mapping: no `BlockCache` slot, no lock, no hit or miss counted.
    Map(Arc<crate::mmap::Mapped>),
}

/// Handle to an immutable regular file: read on demand through the global fixed-capacity 4 KiB `BlockCache` (memory first), or
/// straight out of a whole-file read-only mapping (speed first). Keeps the exact open `File` descriptor/handle validated at load time
/// (anti-TOCTOU), or the mapping made from it.
#[derive(Clone)]
pub(crate) struct BlockFile {
    src: Src,
    len: usize,
    file_id: u64,
    file_hash: u64,
}

impl BlockFile {
    pub(crate) fn from_open_file(file: Arc<File>, len: usize) -> BlockFile {
        let file_id = alloc_file_id();
        BlockFile {
            src: Src::File(file),
            len,
            file_id,
            file_hash: splitmix64(file_id),
        }
    }

    /// Speed first (SPEEDFIRST-FULLMAP §1.1): a handle over a sealed whole-file mapping. Every read API returns what it returns for the
    /// same bytes behind `from_open_file`, with the same bounds checks and the same `IO_PANIC_MSG`, without touching `BlockCache`.
    pub(crate) fn from_mapped(map: crate::mmap::Mapped) -> BlockFile {
        let file_id = alloc_file_id();
        BlockFile {
            len: map.len(),
            src: Src::Map(Arc::new(map)),
            file_id,
            file_hash: splitmix64(file_id),
        }
    }

    /// The whole file when it is mapped (speed first), for one-shot startup sweeps that borrow a slice instead of mapping the file again.
    #[inline]
    pub(crate) fn mapped_slice(&self) -> Option<&[u8]> {
        match &self.src {
            Src::Map(m) => Some(m),
            Src::File(_) => None,
        }
    }

    /// The whole-file mapping itself (speed first), for a startup view that keeps it alive (`TempMapped::from_block_file`).
    #[inline]
    pub(crate) fn mapped_arc(&self) -> Option<&Arc<crate::mmap::Mapped>> {
        match &self.src {
            Src::Map(m) => Some(m),
            Src::File(_) => None,
        }
    }

    /// Whether the bytes are a whole-file mapping (speed first) rather than read through `BlockCache`.
    #[cfg(test)]
    pub(crate) fn is_mapped(&self) -> bool {
        matches!(self.src, Src::Map(_))
    }

    /// The open file of a memory-first handle. Callers check `mapped_slice()` first: a mapped handle has no file to give (it fails closed).
    #[inline]
    pub(crate) fn file_ref(&self) -> &File {
        match &self.src {
            Src::File(f) => f,
            Src::Map(_) => {
                debug_assert!(false, "file_ref on a mapped BlockFile");
                panic!("{IO_PANIC_MSG}")
            }
        }
    }

    #[inline]
    pub(crate) fn len(&self) -> usize {
        self.len
    }

    /// Reads `dst.len()` bytes starting at `off` directly via positioned I/O without touching `BlockCache`.
    /// Intended for large streaming scans that would otherwise evict hot working-set blocks.
    pub(crate) fn try_read_direct_exact_at(&self, off: usize, dst: &mut [u8]) -> Result<(), BlockError> {
        let end = off.checked_add(dst.len()).ok_or(BlockError::Io)?;
        if end > self.len {
            return Err(BlockError::Io);
        }
        if dst.is_empty() {
            return Ok(());
        }
        match &self.src {
            Src::File(f) => read_exact_pos(f, off as u64, dst),
            Src::Map(m) => {
                dst.copy_from_slice(&m[off..end]);
                Ok(())
            }
        }
    }

    #[inline]
    pub(crate) fn read_direct_exact_at(&self, off: usize, dst: &mut [u8]) {
        if self.try_read_direct_exact_at(off, dst).is_err() {
            panic!("{IO_PANIC_MSG}");
        }
    }

    /// Strictly private to `block_cache.rs` (SEC-BC-02): lock nesting depth is guaranteed <= 1.
    #[inline]
    fn with_block<R>(&self, block_idx: u64, f: impl FnOnce(&[u8]) -> R) -> Result<R, BlockError> {
        let block_off = block_idx.checked_mul(BLOCK_SIZE as u64).ok_or(BlockError::Io)?;
        let file_len = self.len as u64;
        if block_off >= file_len {
            return Err(BlockError::Io);
        }
        let expected = (file_len - block_off).min(BLOCK_SIZE as u64) as usize;
        let file = match &self.src {
            Src::File(f) => f,
            Src::Map(m) => {
                let start = block_off as usize;
                return Ok(f(&m[start..start + expected]));
            }
        };
        let key = (self.file_id, block_idx);
        let h = hash_key_with_file_hash(self.file_hash, block_idx);
        let cache = global_cache();
        let shard_mutex = &cache.shards[shard_of(h)].0;

        {
            let mut g = lock_shard(shard_mutex);
            if let Some(slot) = g.ht_find(key, h) {
                let valid = g.valid_len[slot] as usize;
                if valid == expected && g.data.is_some() {
                    g.touch(slot);
                    #[cfg(any(test, feature = "block-cache-probe"))]
                    cache.hits.fetch_add(1, AtomicOrdering::Relaxed);
                    let slab = g.data.as_deref().unwrap();
                    let start = slot * BLOCK_SIZE;
                    return Ok(f(&slab[start..start + valid]));
                }
            }
        }

        self.with_block_miss(file, block_off, expected, key, h, cache, shard_mutex, f)
    }

    #[cold]
    #[inline(never)]
    #[allow(clippy::too_many_arguments)]
    fn with_block_miss<R>(
        &self,
        file: &File,
        block_off: u64,
        expected: usize,
        key: (u64, u64),
        h: u64,
        _cache: &'static BlockCache,
        shard_mutex: &Mutex<Shard>,
        f: impl FnOnce(&[u8]) -> R,
    ) -> Result<R, BlockError> {
        #[cfg(any(test, feature = "block-cache-probe"))]
        _cache.misses.fetch_add(1, AtomicOrdering::Relaxed);

        let mut buf = [0u8; BLOCK_SIZE];
        read_exact_pos(file, block_off, &mut buf[..expected])?;

        let mut g = lock_shard(shard_mutex);
        if let Some(slot) = g.insert_or_evict(key, h, &buf, expected as u16) {
            let valid = g.valid_len[slot] as usize;
            if valid != expected {
                return Err(BlockError::Io);
            }
            let slab = g.data.as_deref().ok_or(BlockError::Io)?;
            let start = slot * BLOCK_SIZE;
            Ok(f(&slab[start..start + valid]))
        } else {
            // Shard allocation failed (e.g. ENOMEM): serve the already-read block directly without
            // panicking or poisoning cache state; subsequent misses will retry shard allocation.
            drop(g);
            Ok(f(&buf[..expected]))
        }
    }

    /// Reads `dst.len()` bytes starting at `off`, failing closed on overflow, out-of-bounds (including
    /// empty reads with `off > self.len`), or underlying I/O / unexpected-EOF error.
    pub(crate) fn try_read_exact_at(&self, off: usize, dst: &mut [u8]) -> Result<(), BlockError> {
        let end = off.checked_add(dst.len()).ok_or(BlockError::Io)?;
        if end > self.len {
            return Err(BlockError::Io);
        }
        if dst.is_empty() {
            return Ok(());
        }
        let mut pos = off;
        let mut written = 0usize;
        while written < dst.len() {
            let block_idx = (pos as u64) >> BLOCK_SHIFT;
            let in_blk = pos & (BLOCK_SIZE - 1);
            let take = (BLOCK_SIZE - in_blk).min(dst.len() - written);
            let out = &mut dst[written..written + take];
            self.with_block(block_idx, |blk| {
                let slice_end = in_blk.checked_add(take).ok_or(BlockError::Io)?;
                if slice_end > blk.len() {
                    return Err(BlockError::Io);
                }
                out.copy_from_slice(&blk[in_blk..slice_end]);
                Ok(())
            })??;
            pos += take;
            written += take;
        }
        Ok(())
    }

    #[inline]
    pub(crate) fn read_exact_at(&self, off: usize, dst: &mut [u8]) {
        if self.try_read_exact_at(off, dst).is_err() {
            panic!("{IO_PANIC_MSG}");
        }
    }

    /// Lock-releasing copy-out of up to the remainder of the current 4 KiB block (for sequential iterators).
    #[allow(dead_code)]
    pub(crate) fn read_chunk(&self, off: usize, dst: &mut [u8]) -> usize {
        if off > self.len {
            panic!("{IO_PANIC_MSG}");
        }
        if off == self.len || dst.is_empty() {
            return 0;
        }
        let avail = self.len - off;
        let in_blk = off & (BLOCK_SIZE - 1);
        let take = (BLOCK_SIZE - in_blk).min(avail).min(dst.len());
        let block_idx = (off as u64) >> BLOCK_SHIFT;
        let res = self.with_block(block_idx, |blk| {
            let slice_end = in_blk.checked_add(take).ok_or(BlockError::Io)?;
            if slice_end > blk.len() {
                return Err(BlockError::Io);
            }
            dst[..take].copy_from_slice(&blk[in_blk..slice_end]);
            Ok(take)
        });
        match res {
            Ok(Ok(n)) => n,
            _ => panic!("{IO_PANIC_MSG}"),
        }
    }

    #[inline]
    pub(crate) fn read_array<const N: usize>(&self, off: usize) -> [u8; N] {
        let in_blk = off & (BLOCK_SIZE - 1);
        if in_blk + N <= BLOCK_SIZE && off.checked_add(N).is_some_and(|end| end <= self.len) {
            let block_idx = (off as u64) >> BLOCK_SHIFT;
            let res = self.with_block(block_idx, |blk| {
                let slice_end = in_blk + N;
                if slice_end > blk.len() {
                    return Err(BlockError::Io);
                }
                let mut b = [0u8; N];
                b.copy_from_slice(&blk[in_blk..slice_end]);
                Ok(b)
            });
            match res {
                Ok(Ok(b)) => return b,
                _ => panic!("{IO_PANIC_MSG}"),
            }
        }
        let mut b = [0u8; N];
        self.read_exact_at(off, &mut b);
        b
    }

    #[inline]
    pub(crate) fn read_u8(&self, off: usize) -> u8 {
        self.read_array::<1>(off)[0]
    }

    #[inline]
    pub(crate) fn read_u16_le(&self, off: usize) -> u16 {
        u16::from_le_bytes(self.read_array::<2>(off))
    }

    #[inline]
    pub(crate) fn read_u24_le(&self, off: usize) -> u32 {
        let b = self.read_array::<3>(off);
        u32::from_le_bytes([b[0], b[1], b[2], 0])
    }

    #[inline]
    pub(crate) fn read_u32_le(&self, off: usize) -> u32 {
        u32::from_le_bytes(self.read_array::<4>(off))
    }

    #[inline]
    pub(crate) fn read_u64_le(&self, off: usize) -> u64 {
        u64::from_le_bytes(self.read_array::<8>(off))
    }

    #[inline]
    pub(crate) fn read_f64_le(&self, off: usize) -> f64 {
        f64::from_bits(self.read_u64_le(off))
    }

    /// Lexicographically compares `self[off..off + len]` against `target` without heap allocation or nested locks.
    pub(crate) fn cmp_bytes_at(&self, off: usize, len: usize, target: &[u8]) -> Ordering {
        let end = off.checked_add(len).unwrap_or_else(|| panic!("{IO_PANIC_MSG}"));
        if end > self.len {
            panic!("{IO_PANIC_MSG}");
        }
        let cmp_len = len.min(target.len());
        let mut done = 0usize;
        while done < cmp_len {
            let pos = off + done;
            let block_idx = (pos as u64) >> BLOCK_SHIFT;
            let in_blk = pos & (BLOCK_SIZE - 1);
            let take = (BLOCK_SIZE - in_blk).min(cmp_len - done);
            let rhs = &target[done..done + take];
            let ord = self
                .with_block(block_idx, |blk| {
                    let slice_end = in_blk.checked_add(take).ok_or(BlockError::Io)?;
                    if slice_end > blk.len() {
                        return Err(BlockError::Io);
                    }
                    Ok(blk[in_blk..slice_end].cmp(rhs))
                })
                .and_then(|r| r)
                .unwrap_or_else(|_| panic!("{IO_PANIC_MSG}"));
            if ord != Ordering::Equal {
                return ord;
            }
            done += take;
        }
        len.cmp(&target.len())
    }

    fn check_table_range(&self, base_off: usize, n: usize, elem: usize) {
        let bytes = n.checked_mul(elem).unwrap_or_else(|| panic!("{IO_PANIC_MSG}"));
        let end = base_off.checked_add(bytes).unwrap_or_else(|| panic!("{IO_PANIC_MSG}"));
        if end > self.len {
            panic!("{IO_PANIC_MSG}");
        }
    }

    /// Binary search over `n` sorted little-endian 24-bit unsigned integers at `base_off`.
    /// Enters the single-lock in-block fast path only when the entire remaining `[lo, hi)` byte span
    /// (including the inclusive last byte of `hi - 1`) lies within one 4 KiB block.
    pub(crate) fn binary_search_u24_le(&self, base_off: usize, n: usize, target: u32) -> Result<usize, usize> {
        const ELEM: usize = 3;
        self.check_table_range(base_off, n, ELEM);
        let (mut lo, mut hi) = (0usize, n);
        while lo < hi {
            let lo_byte = base_off + lo * ELEM;
            let last_byte = base_off + hi * ELEM - 1;
            if (lo_byte >> BLOCK_SHIFT) == (last_byte >> BLOCK_SHIFT) {
                let block_idx = (lo_byte as u64) >> BLOCK_SHIFT;
                let start_in_blk = lo_byte & (BLOCK_SIZE - 1);
                let end_in_blk = (last_byte & (BLOCK_SIZE - 1)) + 1;
                return self
                    .with_block(block_idx, |blk| {
                        if end_in_blk > blk.len() {
                            return Err(BlockError::Io);
                        }
                        let chunks = blk[start_in_blk..end_in_blk].as_chunks::<3>().0;
                        let r = chunks.binary_search_by_key(&target, |&c| u32::from_le_bytes([c[0], c[1], c[2], 0]));
                        Ok(match r {
                            Ok(i) => Ok(lo + i),
                            Err(i) => Err(lo + i),
                        })
                    })
                    .and_then(|r| r)
                    .unwrap_or_else(|_| panic!("{IO_PANIC_MSG}"));
            }
            let mid = lo + (hi - lo) / 2;
            match self.read_u24_le(base_off + mid * ELEM).cmp(&target) {
                Ordering::Less => lo = mid + 1,
                Ordering::Greater => hi = mid,
                Ordering::Equal => return Ok(mid),
            }
        }
        Err(lo)
    }

    /// Binary search over `n` sorted little-endian `u32` values at `base_off`.
    pub(crate) fn binary_search_u32_le(&self, base_off: usize, n: usize, target: u32) -> Result<usize, usize> {
        const ELEM: usize = 4;
        self.check_table_range(base_off, n, ELEM);
        let (mut lo, mut hi) = (0usize, n);
        while lo < hi {
            let lo_byte = base_off + lo * ELEM;
            let last_byte = base_off + hi * ELEM - 1;
            if (lo_byte >> BLOCK_SHIFT) == (last_byte >> BLOCK_SHIFT) {
                let block_idx = (lo_byte as u64) >> BLOCK_SHIFT;
                let start_in_blk = lo_byte & (BLOCK_SIZE - 1);
                let end_in_blk = (last_byte & (BLOCK_SIZE - 1)) + 1;
                return self
                    .with_block(block_idx, |blk| {
                        if end_in_blk > blk.len() {
                            return Err(BlockError::Io);
                        }
                        let chunks = blk[start_in_blk..end_in_blk].as_chunks::<4>().0;
                        let r = chunks.binary_search_by_key(&target, |&c| u32::from_le_bytes(c));
                        Ok(match r {
                            Ok(i) => Ok(lo + i),
                            Err(i) => Err(lo + i),
                        })
                    })
                    .and_then(|r| r)
                    .unwrap_or_else(|_| panic!("{IO_PANIC_MSG}"));
            }
            let mid = lo + (hi - lo) / 2;
            match self.read_u32_le(base_off + mid * ELEM).cmp(&target) {
                Ordering::Less => lo = mid + 1,
                Ordering::Greater => hi = mid,
                Ordering::Equal => return Ok(mid),
            }
        }
        Err(lo)
    }

    /// Binary search over `n` packed little-endian `u32` entries (`low24 | (high8 << 24)`) at `base_off`,
    /// sorted by their low 24 bits. Safe for arbitrary byte offsets and 4 KiB cross-block straddles; returns
    /// `Ok((index, high8))` on match.
    pub(crate) fn binary_search_u32_low24_le(&self, base_off: usize, n: usize, target: u32) -> Result<(usize, u8), usize> {
        const ELEM: usize = 4;
        self.check_table_range(base_off, n, ELEM);
        let (mut lo, mut hi) = (0usize, n);
        while lo < hi {
            let lo_byte = base_off + lo * ELEM;
            let last_byte = base_off + hi * ELEM - 1;
            if (lo_byte >> BLOCK_SHIFT) == (last_byte >> BLOCK_SHIFT) {
                let block_idx = (lo_byte as u64) >> BLOCK_SHIFT;
                let start_in_blk = lo_byte & (BLOCK_SIZE - 1);
                let end_in_blk = (last_byte & (BLOCK_SIZE - 1)) + 1;
                return self
                    .with_block(block_idx, |blk| {
                        if end_in_blk > blk.len() {
                            return Err(BlockError::Io);
                        }
                        let chunks = blk[start_in_blk..end_in_blk].as_chunks::<4>().0;
                        let r = chunks.binary_search_by_key(&target, |&c| u32::from_le_bytes([c[0], c[1], c[2], 0]));
                        Ok(match r {
                            Ok(i) => Ok((lo + i, chunks[i][3])),
                            Err(i) => Err(lo + i),
                        })
                    })
                    .and_then(|r| r)
                    .unwrap_or_else(|_| panic!("{IO_PANIC_MSG}"));
            }
            let mid = lo + (hi - lo) / 2;
            let packed = self.read_u32_le(base_off + mid * ELEM);
            let key = packed & 0x00FF_FFFF;
            match key.cmp(&target) {
                Ordering::Less => lo = mid + 1,
                Ordering::Greater => hi = mid,
                Ordering::Equal => return Ok((mid, (packed >> 24) as u8)),
            }
        }
        Err(lo)
    }

    /// Binary search over `n` sorted little-endian `u64` values at `base_off`.
    pub(crate) fn binary_search_u64_le(&self, base_off: usize, n: usize, target: u64) -> Result<usize, usize> {
        const ELEM: usize = 8;
        self.check_table_range(base_off, n, ELEM);
        let (mut lo, mut hi) = (0usize, n);
        while lo < hi {
            let lo_byte = base_off + lo * ELEM;
            let last_byte = base_off + hi * ELEM - 1;
            if (lo_byte >> BLOCK_SHIFT) == (last_byte >> BLOCK_SHIFT) {
                let block_idx = (lo_byte as u64) >> BLOCK_SHIFT;
                let start_in_blk = lo_byte & (BLOCK_SIZE - 1);
                let end_in_blk = (last_byte & (BLOCK_SIZE - 1)) + 1;
                return self
                    .with_block(block_idx, |blk| {
                        if end_in_blk > blk.len() {
                            return Err(BlockError::Io);
                        }
                        let chunks = blk[start_in_blk..end_in_blk].as_chunks::<8>().0;
                        let r = chunks.binary_search_by_key(&target, |&c| u64::from_le_bytes(c));
                        Ok(match r {
                            Ok(i) => Ok(lo + i),
                            Err(i) => Err(lo + i),
                        })
                    })
                    .and_then(|r| r)
                    .unwrap_or_else(|_| panic!("{IO_PANIC_MSG}"));
            }
            let mid = lo + (hi - lo) / 2;
            match self.read_u64_le(base_off + mid * ELEM).cmp(&target) {
                Ordering::Less => lo = mid + 1,
                Ordering::Greater => hi = mid,
                Ordering::Equal => return Ok(mid),
            }
        }
        Err(lo)
    }

    /// Streams `0..self.len` directly from the underlying file using positioned reads into a
    /// heap-allocated 64 KiB buffer, computing SHA-256 without touching `BlockCache`.
    pub(crate) fn stream_sha256_hex(&self) -> Result<String, BlockError> {
        let mut hasher = crate::eval::Sha256::new();
        if let Src::Map(m) = &self.src {
            hasher.update(m);
            return Ok(hasher.finish_hex());
        }
        let mut buf = vec![0u8; 65_536];
        let mut off = 0usize;
        while off < self.len {
            let take = (self.len - off).min(buf.len());
            self.try_read_direct_exact_at(off, &mut buf[..take])?;
            hasher.update(&buf[..take]);
            off += take;
        }
        Ok(hasher.finish_hex())
    }
}

/// Copies of whole 4 KiB blocks kept by one scan or one job (PERKEY-LOOKUP-1 §1.2), so a scan that reads many small values from a few
/// blocks asks the shared cache once per block instead of once per value. Filled only through `try_read_exact_at` (a copy-out; no block
/// borrowed outside this module, `with_block` stays private), any block in any slot (a handful of slots, searched in turn: a few sequential
/// runs read side by side never evict each other), the slot filled longest ago replaced first, dropped with its owner: the bytes are the
/// cache's bytes, so a read here returns exactly what `BlockFile::read_exact_at` returns, and fails closed the same way.
pub(crate) struct LocalBlocks {
    /// (file id, block index) of each slot; `u64::MAX` file id: empty.
    tags: Vec<(u64, u64)>,
    data: Vec<u8>,
    /// The slot the next miss fills.
    next: usize,
    /// The slot of the last hit or fill, tried first.
    last: usize,
}

impl LocalBlocks {
    /// `slots` blocks of 4 KiB each, allocated together on the first fill.
    pub(crate) fn new(slots: usize) -> LocalBlocks {
        assert!(slots > 0);
        LocalBlocks { tags: vec![(u64::MAX, 0); slots], data: Vec::new(), next: 0, last: 0 }
    }

    /// `BlockFile::read_exact_at` through the copies: same bounds, same panic.
    pub(crate) fn read_exact_at(&mut self, f: &BlockFile, off: usize, dst: &mut [u8]) {
        let end = off.checked_add(dst.len()).unwrap_or_else(|| panic!("{IO_PANIC_MSG}"));
        if end > f.len {
            panic!("{IO_PANIC_MSG}");
        }
        // Speed first: the mapping is already the whole file; a local copy of a block would only add a copy.
        if let Some(m) = f.mapped_slice() {
            dst.copy_from_slice(&m[off..end]);
            return;
        }
        let mut pos = off;
        let mut written = 0usize;
        while written < dst.len() {
            let blk = (pos >> BLOCK_SHIFT) as u64;
            let in_blk = pos & (BLOCK_SIZE - 1);
            let take = (BLOCK_SIZE - in_blk).min(dst.len() - written);
            let s = self.slot(f, blk);
            dst[written..written + take].copy_from_slice(&self.data[s * BLOCK_SIZE + in_blk..s * BLOCK_SIZE + in_blk + take]);
            pos += take;
            written += take;
        }
    }

    #[inline]
    pub(crate) fn read_array<const N: usize>(&mut self, f: &BlockFile, off: usize) -> [u8; N] {
        let mut b = [0u8; N];
        self.read_exact_at(f, off, &mut b);
        b
    }

    #[inline]
    pub(crate) fn read_u32_le(&mut self, f: &BlockFile, off: usize) -> u32 {
        u32::from_le_bytes(self.read_array::<4>(f, off))
    }

    /// The slot holding block `blk` of `f`, filled from the shared cache on a miss (one cache lookup).
    #[inline]
    fn slot(&mut self, f: &BlockFile, blk: u64) -> usize {
        let tag = (f.file_id, blk);
        if self.tags[self.last] == tag {
            return self.last;
        }
        if let Some(s) = self.tags.iter().position(|&t| t == tag) {
            self.last = s;
            return s;
        }
        let n = self.tags.len();
        if self.data.is_empty() {
            self.data = vec![0u8; n * BLOCK_SIZE];
        }
        let s = self.next;
        self.next = (s + 1) % n;
        self.tags[s] = (u64::MAX, 0);
        let block_off = blk as usize * BLOCK_SIZE;
        let valid = (f.len - block_off).min(BLOCK_SIZE);
        if f.try_read_exact_at(block_off, &mut self.data[s * BLOCK_SIZE..s * BLOCK_SIZE + valid]).is_err() {
            panic!("{IO_PANIC_MSG}");
        }
        self.tags[s] = tag;
        self.last = s;
        s
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashSet;
    use std::io::Write;
    use std::path::PathBuf;

    fn temp_dir(tag: &str) -> PathBuf {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos());
        let dir = std::env::temp_dir().join(format!("shanjie-bc-{tag}-{}-{nanos}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn open_block_file(path: &std::path::Path) -> BlockFile {
        let (f, len) = crate::mmap::open_regular_file(path, None).unwrap();
        BlockFile::from_open_file(Arc::new(f), len)
    }

    /// PERKEY-LOOKUP-1 §3.1: reads through `LocalBlocks` are the cache's reads, byte for byte, across blocks and the tail, with as few slots
    /// as one (every fill evicts) and more slots than blocks, two files side by side in one set of copies; out of bounds panics like the cache.
    #[test]
    fn local_blocks_read_what_the_cache_reads() {
        let dir = temp_dir("local");
        let len = BLOCK_SIZE * 3 + 137;
        let (pa, pb) = (dir.join("a.bin"), dir.join("b.bin"));
        let payload = |salt: usize| -> Vec<u8> { (0..len).map(|i| ((i.wrapping_mul(131 + salt)) ^ (i >> 5) ^ 0x5A) as u8).collect() };
        std::fs::write(&pa, payload(0)).unwrap();
        std::fs::write(&pb, payload(7)).unwrap();
        let (fa, fb) = (open_block_file(&pa), open_block_file(&pb));
        let mut x: u64 = 0x9E37_79B9_7F4A_7C15;
        for slots in [1usize, 2, 3, 16] {
            let mut lb = LocalBlocks::new(slots);
            for k in 0..4000 {
                x = x.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
                let f = if k % 3 == 0 { &fb } else { &fa };
                let n = ((x >> 33) as usize) % (2 * BLOCK_SIZE + 20);
                let off = ((x >> 11) as usize) % (len - n + 1);
                let (mut want, mut got) = (vec![0u8; n], vec![0u8; n]);
                f.read_exact_at(off, &mut want);
                lb.read_exact_at(f, off, &mut got);
                assert_eq!(got, want, "slots {slots} off {off} len {n}");
            }
            assert_eq!(lb.read_u32_le(&fa, len - 4), u32::from_le_bytes(payload(0)[len - 4..].try_into().unwrap()));
            assert_eq!(lb.read_array::<5>(&fb, BLOCK_SIZE - 2), <[u8; 5]>::try_from(&payload(7)[BLOCK_SIZE - 2..BLOCK_SIZE + 3]).unwrap());
            for (off, n) in [(len - 3, 4usize), (len, 1), (usize::MAX - 1, 4)] {
                let r = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                    let mut lb = LocalBlocks::new(slots);
                    let mut d = vec![0u8; n];
                    lb.read_exact_at(&fa, off, &mut d);
                }));
                assert!(r.is_err(), "out of bounds read off {off} len {n} must panic");
            }
        }
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn cross_block_tail_overflow_and_empty_reads() {
        let dir = temp_dir("bounds");
        let path = dir.join("payload.bin");
        // 3 full blocks + 137-byte tail.
        let len = BLOCK_SIZE * 3 + 137;
        let payload: Vec<u8> = (0..len).map(|i| ((i.wrapping_mul(131)) ^ (i >> 5) ^ 0x5A) as u8).collect();
        std::fs::write(&path, &payload).unwrap();
        let bf = open_block_file(&path);
        assert_eq!(bf.len(), len);

        // Straddling 4096 boundary.
        let mut buf = [0u8; 16];
        bf.try_read_exact_at(BLOCK_SIZE - 8, &mut buf).unwrap();
        assert_eq!(&buf, &payload[BLOCK_SIZE - 8..BLOCK_SIZE + 8]);

        // Multi-block span covering blocks 0..3 into tail (4046..12338 <= 12425).
        let mut span = vec![0u8; BLOCK_SIZE * 2 + 100];
        bf.try_read_exact_at(BLOCK_SIZE - 50, &mut span).unwrap();
        assert_eq!(&span, &payload[BLOCK_SIZE - 50..BLOCK_SIZE - 50 + span.len()]);

        // Tail block exact end.
        let mut tail = vec![0u8; 137];
        bf.try_read_exact_at(BLOCK_SIZE * 3, &mut tail).unwrap();
        assert_eq!(&tail, &payload[BLOCK_SIZE * 3..]);

        // Empty reads: allowed at off <= len, rejected at off > len.
        assert_eq!(bf.try_read_exact_at(0, &mut []), Ok(()));
        assert_eq!(bf.try_read_exact_at(len, &mut []), Ok(()));
        assert_eq!(bf.try_read_exact_at(len + 1, &mut []), Err(BlockError::Io));
        assert_eq!(bf.try_read_exact_at(usize::MAX, &mut []), Err(BlockError::Io));

        // Overflow & OOB rejection.
        let mut one = [0u8; 1];
        assert_eq!(bf.try_read_exact_at(len, &mut one), Err(BlockError::Io));
        assert_eq!(bf.try_read_exact_at(usize::MAX, &mut one), Err(BlockError::Io));
        let mut two = [0u8; 2];
        assert_eq!(bf.try_read_exact_at(len - 1, &mut two), Err(BlockError::Io));

        // Primitive readers across boundary.
        for off in [BLOCK_SIZE - 1, BLOCK_SIZE - 2, BLOCK_SIZE - 3, BLOCK_SIZE - 4, BLOCK_SIZE - 7] {
            assert_eq!(bf.read_u8(off), payload[off]);
            assert_eq!(bf.read_u16_le(off), u16::from_le_bytes(payload[off..off + 2].try_into().unwrap()));
            assert_eq!(
                bf.read_u24_le(off),
                u32::from_le_bytes([payload[off], payload[off + 1], payload[off + 2], 0])
            );
            assert_eq!(bf.read_u32_le(off), u32::from_le_bytes(payload[off..off + 4].try_into().unwrap()));
            assert_eq!(bf.read_u64_le(off), u64::from_le_bytes(payload[off..off + 8].try_into().unwrap()));
        }

        // cmp_bytes_at across boundary.
        assert_eq!(bf.cmp_bytes_at(BLOCK_SIZE - 10, 20, &payload[BLOCK_SIZE - 10..BLOCK_SIZE + 10]), Ordering::Equal);
        let mut alt = payload[BLOCK_SIZE - 10..BLOCK_SIZE + 10].to_vec();
        alt[15] = alt[15].wrapping_add(1);
        assert_eq!(bf.cmp_bytes_at(BLOCK_SIZE - 10, 20, &alt), payload[BLOCK_SIZE + 5].cmp(&alt[15]));

        // read_chunk sequential copy-out parity.
        let mut collected = Vec::new();
        let mut off = 0usize;
        let mut chunk = [0u8; 1024];
        while off < bf.len() {
            let n = bf.read_chunk(off, &mut chunk);
            assert!(n > 0);
            collected.extend_from_slice(&chunk[..n]);
            off += n;
        }
        assert_eq!(collected, payload);

        drop(bf);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn eintr_short_read_and_invalid_return_loop() {
        let src: Vec<u8> = (0..100u8).collect();
        let mut out = vec![0u8; 100];
        let mut step = 0usize;
        // Simulates EINTR interspersed with 7-byte short reads.
        read_exact_loop(10, &mut out, |buf, off| {
            step += 1;
            if step % 3 == 1 {
                return Err(std::io::Error::new(std::io::ErrorKind::Interrupted, "eintr"));
            }
            let pos = (off - 10) as usize;
            let n = 7.min(buf.len());
            buf[..n].copy_from_slice(&src[pos..pos + n]);
            Ok(n)
        })
        .unwrap();
        assert_eq!(out, src);

        // Unexpected EOF (n == 0) before completion fails closed.
        let mut out2 = [0u8; 16];
        let mut first = true;
        let res = read_exact_loop(0, &mut out2, |buf, _| {
            if first {
                first = false;
                buf[..4].copy_from_slice(&[1, 2, 3, 4]);
                Ok(4)
            } else {
                Ok(0)
            }
        });
        assert_eq!(res, Err(BlockError::Io));

        // Bogus kernel return n > remaining fails closed.
        let mut out3 = [0u8; 8];
        let res = read_exact_loop(0, &mut out3, |buf, _| Ok(buf.len() + 1));
        assert_eq!(res, Err(BlockError::Io));

        // Non-Interrupted I/O error fails closed.
        let res = read_exact_loop(0, &mut out3, |_, _| Err(std::io::Error::new(std::io::ErrorKind::Other, "boom")));
        assert_eq!(res, Err(BlockError::Io));
    }

    #[test]
    fn binary_search_u24_u32_u64_straddling_4096_boundaries() {
        let dir = temp_dir("bsearch");

        // u24: choose base_off so element `hi - 1` straddles 4095..4097 and interior elements straddle too.
        for base_off in [4090usize, 4091, 4092, 4093, 4094, 4095, 0] {
            for n in [0usize, 1, 2, 3, 4, 17, 1500] {
                let mut data = vec![0xCCu8; base_off];
                let vals: Vec<u32> = (0..n).map(|i| (i as u32) * 3 + 10).collect();
                for &v in &vals {
                    data.extend_from_slice(&v.to_le_bytes()[..3]);
                }
                data.extend_from_slice(&[0xDD; 17]);
                let p = dir.join(format!("u24_{base_off}_{n}.bin"));
                std::fs::write(&p, &data).unwrap();
                let bf = open_block_file(&p);
                for (i, &v) in vals.iter().enumerate() {
                    assert_eq!(bf.binary_search_u24_le(base_off, n, v), Ok(i));
                    assert_eq!(bf.binary_search_u24_le(base_off, n, v - 1), Err(i));
                    assert_eq!(bf.binary_search_u24_le(base_off, n, v + 1), Err(i + 1));
                }
                assert_eq!(bf.binary_search_u24_le(base_off, n, 0), Err(0));
                assert_eq!(bf.binary_search_u24_le(base_off, n, 0x00FF_FFFF), Err(n));
            }
        }

        // u32: unaligned base_off so elements (including last element hi - 1) straddle 4095..4098.
        for base_off in [4089usize, 4093, 4094, 4095, 0] {
            for n in [0usize, 1, 2, 3, 1050] {
                let mut data = vec![0xAAu8; base_off];
                let vals: Vec<u32> = (0..n).map(|i| (i as u32) * 5 + 100).collect();
                for &v in &vals {
                    data.extend_from_slice(&v.to_le_bytes());
                }
                data.extend_from_slice(&[0xBB; 11]);
                let p = dir.join(format!("u32_{base_off}_{n}.bin"));
                std::fs::write(&p, &data).unwrap();
                let bf = open_block_file(&p);
                for (i, &v) in vals.iter().enumerate() {
                    assert_eq!(bf.binary_search_u32_le(base_off, n, v), Ok(i));
                    assert_eq!(bf.binary_search_u32_le(base_off, n, v - 1), Err(i));
                    assert_eq!(bf.binary_search_u32_le(base_off, n, v + 1), Err(i + 1));
                }
                assert_eq!(bf.binary_search_u32_le(base_off, n, 0), Err(0));
            }
        }

        // u64: unaligned base_off so elements (including hi - 1) straddle 4095..4102.
        for base_off in [4085usize, 4089, 4093, 4095, 0] {
            for n in [0usize, 1, 2, 3, 600] {
                let mut data = vec![0x55u8; base_off];
                let vals: Vec<u64> = (0..n).map(|i| (i as u64) * 7 + (1u64 << 40)).collect();
                for &v in &vals {
                    data.extend_from_slice(&v.to_le_bytes());
                }
                data.extend_from_slice(&[0x66; 9]);
                let p = dir.join(format!("u64_{base_off}_{n}.bin"));
                std::fs::write(&p, &data).unwrap();
                let bf = open_block_file(&p);
                for (i, &v) in vals.iter().enumerate() {
                    assert_eq!(bf.binary_search_u64_le(base_off, n, v), Ok(i));
                    assert_eq!(bf.binary_search_u64_le(base_off, n, v - 1), Err(i));
                    assert_eq!(bf.binary_search_u64_le(base_off, n, v + 1), Err(i + 1));
                }
                assert_eq!(bf.binary_search_u64_le(base_off, n, 0), Err(0));
            }
        }

        // u32_low24: aligned and unaligned (% 4 == 0, 1, 2, 3) base_off straddling 4096-byte boundaries.
        for base_off in [4088usize, 4089, 4090, 4091, 4092, 4093, 4094, 4095, 0, 1, 2, 3] {
            for n in [0usize, 1, 2, 3, 17, 1050] {
                let mut data = vec![0x99u8; base_off];
                let pairs: Vec<(u32, u8)> = (0..n)
                    .map(|i| {
                        let key = (i as u32) * 5 + 10;
                        let hi = ((i * 37 + 1) % 255 + 1) as u8; // 1..=255 including 255
                        (key, hi)
                    })
                    .collect();
                for &(k, hi) in &pairs {
                    let packed = k | ((hi as u32) << 24);
                    data.extend_from_slice(&packed.to_le_bytes());
                }
                data.extend_from_slice(&[0x77; 13]);
                let p = dir.join(format!("u32_low24_{base_off}_{n}.bin"));
                std::fs::write(&p, &data).unwrap();
                let bf = open_block_file(&p);
                for (i, &(k, hi)) in pairs.iter().enumerate() {
                    assert_eq!(bf.binary_search_u32_low24_le(base_off, n, k), Ok((i, hi)));
                    assert_eq!(bf.binary_search_u32_low24_le(base_off, n, k - 1), Err(i));
                    assert_eq!(bf.binary_search_u32_low24_le(base_off, n, k + 1), Err(i + 1));
                }
                assert_eq!(bf.binary_search_u32_low24_le(base_off, n, 0), Err(0));
                assert_eq!(bf.binary_search_u32_low24_le(base_off, n, 0x00FF_FFFF), Err(n));
                assert_eq!(bf.binary_search_u32_low24_le(base_off, n, 0x0100_0000), Err(n));
            }
        }

        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn inflated_len_unexpected_eof_fails_closed_without_publishing_block() {
        let dir = temp_dir("inflated");
        let path = dir.join("short.bin");
        let actual_len = BLOCK_SIZE + 123;
        std::fs::write(&path, vec![0x42u8; actual_len]).unwrap();
        let (f, _) = crate::mmap::open_regular_file(&path, None).unwrap();
        // Deliberately inflate length by 4096 bytes to force unexpected EOF on block 1 and block 2.
        let bf = BlockFile::from_open_file(Arc::new(f), actual_len + BLOCK_SIZE);

        // Block 0 is completely present on disk -> succeeds.
        assert_eq!(bf.read_u8(0), 0x42);

        // Block 1 expects 4096 bytes (since inflated len > 8192), but disk only has 123 bytes -> Err(BlockError::Io).
        let mut buf = [0x99u8; 16];
        assert_eq!(bf.try_read_exact_at(BLOCK_SIZE, &mut buf), Err(BlockError::Io));
        assert_eq!(buf, [0x99u8; 16], "failed read must not modify caller buffer");

        // Block 1 must NOT have been published into the cache (repeating must still fail closed).
        let key = (bf.file_id, 1u64);
        let h = hash_key(key.0, key.1);
        {
            let g = lock_shard(&global_cache().shards[shard_of(h)].0);
            assert!(g.ht_find(key, h).is_none(), "failed block must never be published into cache");
        }
        assert_eq!(bf.try_read_exact_at(BLOCK_SIZE, &mut buf), Err(BlockError::Io));

        // Block 2 is entirely past actual EOF -> Err(BlockError::Io), also unpublished.
        assert_eq!(bf.try_read_exact_at(BLOCK_SIZE * 2, &mut buf), Err(BlockError::Io));
        let key2 = (bf.file_id, 2u64);
        let h2 = hash_key(key2.0, key2.1);
        {
            let g = lock_shard(&global_cache().shards[shard_of(h2)].0);
            assert!(g.ht_find(key2, h2).is_none(), "past-EOF block must never be published into cache");
        }

        // stream_sha256_hex also fails closed on inflated length.
        assert_eq!(bf.stream_sha256_hex(), Err(BlockError::Io));

        drop(bf);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn unix_external_truncation_fails_closed_with_static_pathless_panic() {
        let dir = temp_dir("trunc");
        let path = dir.join("secret_model_name_xyz.bin");
        std::fs::write(&path, vec![0x7Au8; BLOCK_SIZE * 2]).unwrap();
        let bf = open_block_file(&path);
        assert_eq!(bf.read_u8(0), 0x7A);

        // Truncate the underlying file externally, then drop cache to force reload.
        std::fs::OpenOptions::new().write(true).open(&path).unwrap().set_len(0).unwrap();
        purge_all();

        let mut buf = [0u8; 4];
        assert_eq!(bf.try_read_exact_at(0, &mut buf), Err(BlockError::Io));

        let panic_res = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| bf.read_u32_le(0)));
        let err = panic_res.expect_err("truncated BlockFile primitive read must panic fail-closed");
        let msg = err
            .downcast_ref::<&str>()
            .copied()
            .or_else(|| err.downcast_ref::<String>().map(|s| s.as_str()))
            .unwrap_or("");
        assert_eq!(msg, IO_PANIC_MSG);
        assert!(!msg.contains("secret_model_name_xyz"));

        std::fs::remove_dir_all(dir).unwrap();
    }

    #[cfg(windows)]
    #[test]
    fn windows_file_share_read_rejects_concurrent_write_open() {
        let dir = temp_dir("winshare");
        let path = dir.join("readonly.bin");
        std::fs::write(&path, vec![0x33u8; BLOCK_SIZE]).unwrap();
        let bf = open_block_file(&path);
        assert_eq!(bf.read_u8(0), 0x33);

        // With FILE_SHARE_READ only, opening for writing must be rejected by the OS.
        let write_open = std::fs::OpenOptions::new().write(true).open(&path);
        assert!(write_open.is_err(), "FILE_SHARE_READ must reject concurrent write-open");

        drop(bf);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn unix_same_inode_anti_toctou_after_unlink_and_replace() {
        let dir = temp_dir("toctou");
        let path = dir.join("asset.bin");
        let orig = vec![0x11u8; BLOCK_SIZE * 2];
        let replaced = vec![0xEEu8; BLOCK_SIZE * 2];
        std::fs::write(&path, &orig).unwrap();

        let bf = open_block_file(&path);
        assert_eq!(bf.read_u8(0), 0x11);

        // Unlink and recreate the path with completely different content.
        std::fs::remove_file(&path).unwrap();
        std::fs::write(&path, &replaced).unwrap();
        purge_all();

        let mut got = vec![0u8; orig.len()];
        bf.read_exact_at(0, &mut got);
        assert_eq!(got, orig, "BlockFile must keep reading the original inode after unlink/replace");

        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn concurrent_stress_with_purge_all() {
        let dir = temp_dir("stress");
        let mut files = Vec::new();
        let mut payloads = Vec::new();
        for fidx in 0..4usize {
            let path = dir.join(format!("f{fidx}.bin"));
            let data: Vec<u8> = (0..(BLOCK_SIZE * 32 + 19))
                .map(|i| ((i.wrapping_mul(31 + fidx * 17)) ^ (fidx * 97) ^ (i >> 4)) as u8)
                .collect();
            std::fs::write(&path, &data).unwrap();
            files.push(open_block_file(&path));
            payloads.push(Arc::new(data));
        }

        let handles: Vec<_> = (0..8usize)
            .map(|tid| {
                let fs = files.clone();
                let ps = payloads.clone();
                std::thread::spawn(move || {
                    for iter in 0..200usize {
                        if tid == 0 && iter % 25 == 0 {
                            purge_all();
                        }
                        let fi = (tid + iter) % fs.len();
                        let off = ((iter * 1009 + tid * 313) % (ps[fi].len() - 32)) as usize;
                        let mut got = [0u8; 32];
                        fs[fi].read_exact_at(off, &mut got);
                        assert_eq!(&got[..], &ps[fi][off..off + 32]);
                    }
                })
            })
            .collect();
        for h in handles {
            h.join().unwrap();
        }

        drop(files);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn shard_poison_recovery_clears_poison_and_restores_hits() {
        // Run in an isolated single-threaded child so concurrent tests cannot clear the poison or
        // purge the cache between our poison injection and assertion.
        if std::env::var_os("SHANJIE_BC_POISON_CHILD").is_none() {
            let exe = std::env::current_exe().expect("current_exe");
            let out = std::process::Command::new(exe)
                .args([
                    "--exact",
                    "block_cache::tests::shard_poison_recovery_clears_poison_and_restores_hits",
                    "--test-threads=1",
                    "--nocapture",
                ])
                .env("SHANJIE_BC_POISON_CHILD", "1")
                .output()
                .expect("spawn isolated poison child");
            assert!(
                out.status.success(),
                "isolated poison recovery child failed:\nstdout:\n{}\nstderr:\n{}",
                String::from_utf8_lossy(&out.stdout),
                String::from_utf8_lossy(&out.stderr),
            );
            return;
        }

        let dir = temp_dir("poison");
        let path = dir.join("p.bin");
        let payload: Vec<u8> = (0..BLOCK_SIZE * 4).map(|i| (i & 0xFF) as u8).collect();
        std::fs::write(&path, &payload).unwrap();
        let bf = open_block_file(&path);

        let target_shard = shard_of(hash_key(bf.file_id, 0));
        let shard_mutex = &global_cache().shards[target_shard].0;

        // Deterministically poison this exact shard once.
        let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            let _g = lock_shard(shard_mutex);
            panic!("synthetic shard poison");
        }));
        assert!(shard_mutex.is_poisoned(), "shard mutex should be poisoned before recovery");

        // First read after poison recovers, clears the shard, clears poison, and caches block 0.
        assert_eq!(bf.read_u8(0), payload[0]);
        assert!(!shard_mutex.is_poisoned(), "lock_shard must call clear_poison() to prevent permanent shard-wipe DoS");

        // Second read of block 0 must hit the cache (hits delta >= 1).
        let (hits_before, _) = stats();
        assert_eq!(bf.read_u8(123), payload[123]);
        let (hits_after, _) = stats();
        assert!(
            hits_after > hits_before,
            "second read after poison recovery must record a cache hit (before={hits_before}, after={hits_after})"
        );

        drop(bf);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn single_shard_eviction_stress_knuth_r_integrity() {
        let mut shard = Shard::new();
        let file_id = 999_999u64;
        // Find > 10 * SLOTS_PER_SHARD distinct block_idxs that map to shard 0.
        let count = SLOTS_PER_SHARD * 12;
        let mut blk_ids = Vec::with_capacity(count);
        let mut cand = 0u64;
        while blk_ids.len() < count {
            if shard_of(hash_key(file_id, cand)) == 0 {
                blk_ids.push(cand);
            }
            cand += 1;
        }

        let mut buf = [0u8; BLOCK_SIZE];
        for (step, &bidx) in blk_ids.iter().enumerate() {
            let tag = (bidx & 0xFF) as u8;
            buf.fill(tag);
            buf[0..8].copy_from_slice(&bidx.to_le_bytes());
            let key = (file_id, bidx);
            let h = hash_key(key.0, key.1);
            let slot = shard.insert_or_evict(key, h, &buf, BLOCK_SIZE as u16).expect("insert_or_evict slot");
            assert_eq!(shard.ht_find(key, h), Some(slot));

            // Periodically verify full hash-table and slot invariants:
            // 0 duplicate keys, every occupied slot reachable via ht_find, exact byte accuracy.
            if step % 19 == 0 || step + 1 == count {
                let used = shard.used as usize;
                assert!(used <= SLOTS_PER_SHARD);
                let mut seen_keys = HashSet::with_capacity(used);
                let mut ht_count = 0usize;
                for &entry in &shard.ht {
                    if entry != EMPTY {
                        ht_count += 1;
                        assert!((entry as usize) < used);
                    }
                }
                assert_eq!(ht_count, used, "ht occupied count must equal used slot count");
                let slab = shard.data.as_deref().unwrap();
                for s in 0..used {
                    let k = shard.keys[s];
                    assert!(seen_keys.insert(k), "duplicate key {:?} in shard slots", k);
                    assert_eq!(shard.ht_find(k, hash_key(k.0, k.1)), Some(s), "slot {s} unreachable after Knuth R deletion");
                    let off = s * BLOCK_SIZE;
                    assert_eq!(&slab[off..off + 8], &k.1.to_le_bytes(), "corrupted slab bytes in slot {s}");
                }
            }
        }
        assert_eq!(shard.used as usize, SLOTS_PER_SHARD);
    }

    #[test]
    fn streaming_sha256_parity_and_zero_cache_pollution() {
        let dir = temp_dir("sha256");
        // Test exact 64K multiple, partial tail, and multi-MiB.
        for &(tag, len) in &[
            ("exact64k", 65_536usize),
            ("partial_tail", 65_536 * 2 + 1234),
            ("multi_mib", (2 << 20) + 777),
        ] {
            let path = dir.join(format!("{tag}.bin"));
            let data: Vec<u8> = (0..len).map(|i| ((i.wrapping_mul(173)) ^ (i >> 8) ^ 0x3C) as u8).collect();
            let want = crate::eval::sha256_hex(&data);
            std::fs::write(&path, &data).unwrap();
            let bf = open_block_file(&path);

            // Also verify eval::Sha256 directly with odd chunk sizes.
            let mut s = crate::eval::Sha256::new();
            for chunk in data.chunks(37) {
                s.update(chunk);
            }
            assert_eq!(s.finish_hex(), want, "eval::Sha256 chunked parity failed for {tag}");

            // Verify stream_sha256_hex parity and zero BlockCache pollution (this file_id must not appear in any shard).
            let got = bf.stream_sha256_hex().unwrap();
            assert_eq!(got, want, "BlockFile::stream_sha256_hex parity failed for {tag}");
            if let Some(cache) = CACHE.get() {
                for shard in &cache.shards {
                    let g = lock_shard(&shard.0);
                    for s in 0..g.used as usize {
                        assert_ne!(g.keys[s].0, bf.file_id, "stream_sha256_hex must not populate BlockCache");
                    }
                }
            }
        }
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn cache_hard_cap_holds_above_32mib_scan() {
        // Run in an isolated single-threaded child so concurrent `concurrent_stress_with_purge_all`
        // cannot purge the global cache between the 33 MiB scan and `resident_bytes()`.
        if std::env::var_os("SHANJIE_BC_HARDCAP_CHILD").is_none() {
            let exe = std::env::current_exe().expect("current_exe");
            let out = std::process::Command::new(exe)
                .args([
                    "--exact",
                    "block_cache::tests::cache_hard_cap_holds_above_32mib_scan",
                    "--test-threads=1",
                    "--nocapture",
                ])
                .env("SHANJIE_BC_HARDCAP_CHILD", "1")
                .output()
                .expect("spawn isolated hardcap child");
            assert!(
                out.status.success(),
                "isolated hardcap child failed:\nstdout:\n{}\nstderr:\n{}",
                String::from_utf8_lossy(&out.stdout),
                String::from_utf8_lossy(&out.stderr),
            );
            return;
        }

        let dir = temp_dir("hardcap");
        let path = dir.join("big33m.bin");
        let total = 33usize << 20; // 33 MiB > 32 MiB
        {
            let mut f = File::create(&path).unwrap();
            let chunk: Vec<u8> = (0..(1 << 20)).map(|i| ((i * 53) ^ (i >> 6)) as u8).collect();
            for _ in 0..33 {
                f.write_all(&chunk).unwrap();
            }
            f.flush().unwrap();
        }
        let bf = open_block_file(&path);
        let mut off = 0usize;
        while off < total {
            let _ = bf.read_u8(off);
            off += BLOCK_SIZE;
        }
        let res = resident_bytes();
        let cap = cap_bytes();
        assert!(res > 0 && res <= cap, "resident_bytes ({res}) must be within cap_bytes ({cap})");
        #[cfg(not(target_os = "ios"))]
        assert_eq!(cap, 8 << 20);
        #[cfg(target_os = "ios")]
        assert_eq!(cap, 4 << 20);

        drop(bf);
        std::fs::remove_dir_all(dir).unwrap();
    }
}
