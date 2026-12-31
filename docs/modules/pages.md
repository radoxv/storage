# Module `storage.pages` (`pages/`)

- **Import:** `import storage.pages`
- **V6 Atlas Surface:** `storage.pages` (P2)
- **DAG Layer:** Layer 0 (zero internal `storage.*` imports; sole `storage` module importing `kernels.{bits,bytes}`)
- **External Runtime Imports:** `base.errors`, `base.resources`, `codec`, `kernels.bits`, `kernels.bytes`, `memory`, `memory.mapped`, `collections.bitset`, `collections.hash`, `os`, `sync`, `sync.stdatomic`
- **DRIFT Contract:** [`.drift/contracts/storage-pages.toml`](../../.drift/contracts/storage-pages.toml)

## 1. Responsibilities

1. **Canonical Integrity & Durability Primitives:** hardware-accelerated
   RFC 3720 Castagnoli `crc32c` / `crc32c_init` / `crc32c_update` /
   `crc32c_finalize` (delegated to `kernels.bits` with verified scalar fallback),
   `equal_bytes` (delegated to `kernels.bytes`), explicit `DurabilityMode`
   (with `durability_rank`), `codec.ChecksumPolicy` reuse, `codec.Writer`/
   `Reader` binary framing, portable OS file sync barriers, and deterministic
   `FaultSpec` injection (`FaultKind`, `FaultLifetime`).
2. **Checksummed Fixed-Size Pages:** `PageId`, `PageKind`, `PageHeader`,
   `Page`, and `Pager` (file-backed and memory-backed) with 32-byte `STPG`
   header verification, page-ID swap detection, `ensure_allocated` for WAL redo
   recovery, WAL-before-page `write_page_checked`, and scoped
   `inspect_file_mapped` (`memory.mapped.Mapping` unmapped before return).
3. **Free-Page Bitmap:** `FreePageMap` backed by `collections.bitset.BitSet`,
   guaranteeing zero double allocation and fail-closed `err_double_free`.
4. **Pinned Clock / CLOCK-Pro Buffer Pool:** `BufferPool` with generational
   `FrameHandle` pin tokens, selectable `ReplacementPolicy` (`.clock` default
   or opt-in `.clock_pro` scan-resistant replacement with preallocated ghost
   history), pin-protected eviction skipping all pinned frames, WAL-checked
   dirty eviction and `.write_through` dirty unpinning, and `pager_id` binding.

## 2. On-Disk Page Binary Format (`STPG`, 32-Byte Header, Little-Endian)

| Offset | Size | Field | Invariant |
|---|---|---|---|
| `0` | 4 | `magic` | `'STPG'` (`[0x53, 0x54, 0x50, 0x47]`) |
| `4` | 2 | `format_version` | `u16(1)` |
| `6` | 1 | `kind` | `PageKind` (`1..6`; `.unset` rejected) |
| `7` | 1 | `flags` | bit `0` = `has_crc32c` (must match `PagerConfig.checksum`, never inferred from `checksum != 0`); bits `1..7` must be `0` |
| `8` | 8 | `page_id` | `u64`, 1-based; must match slot `PageId` on read |
| `16` | 8 | `page_lsn` | `u64`, WAL LSN of last page modification |
| `24` | 4 | `payload_len` | `u32 <= page_size - 32` |
| `28` | 4 | `checksum` | CRC32C over bytes `[0..28)` + `[32..page_size)` (`0` when `.none_checksum`; `0x00000000` is a valid CRC when `has_crc == true`) |
| `32` | `page_size - 32` | `payload` | Page payload bytes (zero-padded to `page_size`) |

Allowed `page_size`: power of two in `[512, 65536]`.

## 3. Error Codes (`40200..40299`)

| Constant | Code | `base.errors.Code` | Condition |
|---|---:|---|---|
| `err_invalid_config` | `40201` | `.invalid_input` | `.unset` policy/fault, invalid `page_size`, zero limits, empty path, cross-pager mismatch |
| `err_uninitialized` | `40202` | `.invalid_input` | Operation on zero-value struct |
| `err_closed` | `40203` | `.closed` | Operation on closed `Pager` |
| `err_invalid_page_id` | `40204` | `.invalid_input` | `PageId{0}`, out-of-range `page_id`, or unallocated page access |
| `err_corrupt_page` | `40205` | `.corrupt` | Bad magic/version/flags, checksum-mode mismatch, `page_id` header mismatch, truncated frame, or CRC32C mismatch |
| `err_disk_full` | `40206` | `.limit_exceeded` | `max_pages` exhausted or `disk_full` fault triggered |
| `err_pool_pinned` | `40207` | `.unavailable` | All frames in `BufferPool` have `pin_count > 0` during eviction |
| `err_not_pinned` | `40208` | `.invalid_input` | Stale/evicted/cross-pool `FrameHandle`, or access on unpinned frame |
| `err_io_failed` | `40209` | `.unavailable` | OS I/O error or injected read/write/sync/torn-write fault |
| `err_double_free` | `40210` | `.conflict` | Releasing an already-free page or double-marking allocated |
| `err_buffer_too_small` | `40211` | `.invalid_input` | Caller destination slice smaller than page/payload/raw size |
| `err_overflow` | `40212` | `.invalid_input` | Byte offset or allocation arithmetic overflow |
| `err_wal_order_violation` | `40213` | `.conflict` | Dirty page `page_lsn > durable_wal_lsn` on checked write/eviction/flush |

## 4. Public API Surface

```v
pub const page_magic = [u8(`S`), `T`, `P`, `G`]!
pub const page_format_version = u16(1)
pub const page_header_bytes = 32
pub const min_page_size = 512
pub const max_page_size = 65536

pub enum DurabilityMode { unset, memory_only, buffered_write, fsync_data, fsync_full }
pub fn durability_rank(m DurabilityMode) int
pub enum PageKind { unset, free_page, data_page, index_leaf, index_internal, meta_page, overflow_page }
pub enum DirtyFlushPolicy { unset, write_back, write_through }
pub enum ReplacementPolicy { unset, clock, clock_pro }
pub enum FaultKind { unset, disk_full, io_read_error, io_write_error, io_sync_error, torn_write, corrupt_byte }
pub enum FaultLifetime { unset, one_shot, sticky }

pub struct FaultSpec {
pub:
	kind           FaultKind
	lifetime       FaultLifetime
	after_ops      u64
	torn_bytes     int
	corrupt_offset int
	corrupt_mask   u8
}
pub fn (s FaultSpec) validate() !

pub fn crc32c_init() u32
pub fn crc32c_update(state u32, data []u8) u32
pub fn crc32c_finalize(state u32) u32
pub fn crc32c(data []u8) u32
pub fn equal_bytes(a []u8, b []u8) bool

pub struct PageId { id u64 }
pub fn new_page_id(id u64) !PageId
pub fn (p PageId) raw() u64
pub fn (p PageId) is_valid() bool

pub struct PageHeader { ... }
pub struct Page { ... }
pub fn new_page(id PageId, kind PageKind, page_size int) !Page
pub fn (p &Page) page_id() PageId
pub fn (p &Page) kind() PageKind
pub fn (p &Page) lsn() u64
pub fn (p &Page) page_size() int
pub fn (p &Page) payload_cap() int
pub fn (p &Page) payload_len() int
pub fn (p &Page) payload_view() []u8
pub fn (mut p Page) set_payload(data []u8, lsn u64) !
pub fn (mut p Page) set_kind(k PageKind) !
pub fn (mut p Page) destroy()

pub struct PagerConfig { ... }
pub fn (c PagerConfig) validate() !
pub struct PagerStats { ... }

pub struct FreePageMap { ... }
pub fn new_free_page_map(max_pages int) !FreePageMap
pub fn (mut m FreePageMap) allocate() !PageId
pub fn (mut m FreePageMap) release(id PageId) !
pub fn (mut m FreePageMap) mark_allocated(id PageId) !
pub fn (m &FreePageMap) is_allocated(id PageId) bool
pub fn (m &FreePageMap) allocated_count() int
pub fn (m &FreePageMap) free_count() int
pub fn (m &FreePageMap) max_pages() int
pub fn (mut m FreePageMap) destroy()

pub type MappedInspectFn = fn (memory.View[u8], voidptr) !

pub struct Pager { ... }
pub fn open_file(path string, cfg PagerConfig) !Pager
pub fn open_memory(cfg PagerConfig) !Pager
pub fn open_memory_from_bytes(raw []u8, cfg PagerConfig) !Pager
pub fn (p &Pager) id() u64
pub fn (p &Pager) page_size() int
pub fn (p &Pager) durability() DurabilityMode
pub fn (p &Pager) page_count() u64
pub fn (p &Pager) alloc_gen(id PageId) u64
pub fn (p &Pager) write_epoch() u64
pub fn (p &Pager) has_active_fault() bool
pub fn (p &Pager) is_file_backed() bool
pub fn (mut p Pager) is_page_present_on_disk(id PageId) bool
pub fn (p &Pager) raw_size_bytes() u64
pub fn (p &Pager) stats() PagerStats
pub fn (p &Pager) copy_raw_bytes_into(mut dst []u8) !int
pub fn (mut p Pager) set_fault(spec FaultSpec) !
pub fn (mut p Pager) clear_fault()
pub fn (mut p Pager) allocate_page(kind PageKind) !PageId
pub fn (mut p Pager) ensure_allocated(id PageId, kind PageKind) !
pub fn (mut p Pager) free_page(id PageId) !
pub fn (p &Pager) is_page_allocated(id PageId) bool
pub fn (mut p Pager) read_page(id PageId) !Page
pub fn (mut p Pager) read_page_into(id PageId, mut dst []u8) !PageHeader
pub fn (mut p Pager) write_page(page &Page) !
pub fn (mut p Pager) write_page_checked(page &Page, durable_wal_lsn u64) !
pub fn (mut p Pager) sync() !
pub fn (p &Pager) inspect_file_mapped(fallback mapped.FallbackMode, cb MappedInspectFn, user_data voidptr) !
pub fn (mut p Pager) close() !
pub fn (mut p Pager) destroy()

pub struct FrameHandle { ... }
pub fn (h FrameHandle) page_id() PageId
pub fn (h FrameHandle) is_valid() bool

pub struct BufferPoolConfig { ... }
pub fn (c BufferPoolConfig) validate() !
pub struct BufferPoolStats { ... }

pub struct BufferPool { ... }
pub fn new_buffer_pool(pager &Pager, cfg BufferPoolConfig) !BufferPool
pub fn (mut bp BufferPool) pin(mut pager Pager, id PageId, durable_wal_lsn u64) !FrameHandle
pub fn (mut bp BufferPool) unpin(mut pager Pager, handle FrameHandle, dirty bool, new_lsn u64, durable_wal_lsn u64) !
pub fn (bp &BufferPool) frame_payload_view(handle FrameHandle) ![]u8
pub fn (mut bp BufferPool) write_frame_payload(handle FrameHandle, data []u8, lsn u64) !
pub fn (mut bp BufferPool) flush_page(mut pager Pager, id PageId, durable_wal_lsn u64) !
pub fn (mut bp BufferPool) flush_all(mut pager Pager, durable_wal_lsn u64) !
pub fn (mut bp BufferPool) invalidate(id PageId) !
pub fn (bp &BufferPool) min_dirty_lsn() u64
pub fn (bp &BufferPool) is_resident(id PageId) bool
pub fn (bp &BufferPool) replacement_policy() ReplacementPolicy
pub fn (bp &BufferPool) stats() BufferPoolStats
pub fn (mut bp BufferPool) destroy()
```

### Page bitmaps and diffs

`new_page_bitmap(max_pages)` creates a bounded bitset of 1-based `PageId`s.
`set(id)` marks presence and `mark_dirty(id)` records a write to a present page.
`bit_count()` counts present pages, `is_set(id)` tests membership, and
`touched_page_ids_into(mut dst)` writes ascending `u32` IDs or rejects a short
destination without modifying it.

`diff_page_bitmaps(&before, &after)` requires matching bounds. The allocated
and freed sets are presence differences; the dirtied set contains retained
pages explicitly marked dirty in `after`. Mere presence in both bitmaps does
not imply a write, and a newly allocated dirty page appears only in
`allocated`. Destroy each owning bitmap and diff once; repeated `destroy()`
on the same variable is safe.

## 5. Ownership, Concurrency & Durability

- `Page`, `Pager`, `FreePageMap`, and `BufferPool` are single-owner heap/OS
  resources with idempotent `close()`/`destroy()`.
- `Pager` and `BufferPool` should not be bypassed simultaneously by another
  mutator (such as `BPlusTree`) on the same `Pager` without flushing/clearing
  the pool first; `BufferPool` does not claim coherent aliasing across
  bypassing direct `Pager.write_page` callers.
- `Pager.inspect_file_mapped` unmaps the `memory.mapped.Mapping` before
  returning, preventing lingering mappings across mutations or Windows closes.
