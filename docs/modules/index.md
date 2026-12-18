# Module `storage.index` (`index/`)

- **Import:** `import storage.index`
- **V6 Atlas Surface:** `storage.index` (P2)
- **DAG Layer:** Layer 1 (imports `storage.pages` only internally)
- **External Runtime Imports:** `base.errors`, `base.resources`, `codec`, `memory`, `collections`, `collections.bitset`, `collections.tree`, `os`
- **DRIFT Contract:** [`.drift/contracts/storage-index.toml`](../../.drift/contracts/storage-index.toml)

## 1. Responsibilities

1. **Copy-on-Write Page-Backed `BPlusTree`:** persistent ordered byte-key index
   rooted at an explicit `meta_page_id` (supporting multiple trees on one
   `Pager`). Supports both plain v1 (`BTLF`, `LeafEncoding.plain_v1`) and
   opt-in prefix front-coded v2 (`BTL2`, `LeafEncoding.prefix_v2` with explicit
   `leaf_restart_interval` and `O(log R)` restart-point binary search on `get`),
   with transparent backward-compatible v1/v2 reopening. Every
   `insert`/`put`/`remove` writes newly allocated CoW path pages FIRST and then
   atomically switches the single `meta_page` root pointer and monotonic
   `generation` (freeing superseded pages only after meta-page commit).
   Interrupted splits/merges leave the old root 100% intact. Range scans use a
   **lazy** `RangeCursor.next(mut pager)` that detects any in-process `Pager`
   write, allocation, free, fault, or close immediately on the next step via
   `Pager.write_epoch()` and per-page `alloc_gen` checks, and verifies page
   headers (and CRC32C checksums when `.crc32c` is configured, plus both on-disk
   metadata slots on file-backed pagers) on every leaf page read; already-decoded
   entries in the current leaf are served from memory.
2. **Atomic Versioned `SMNF` `Manifest`:** CRC32C-verified manifest enforcing
   strict `ver.version == cur_version + 1`, unique `table_id < next_table_id`,
   `min_key <= max_key`, and every `table_id` present in `valid_table_ids`.
   Exposes `current() !ManifestVersion` (owned copy with `destroy()`) and
   `set_fault` for crash-before-rename testing.
3. **Budgeted `LsmTree` (Memory & Directory/Manifest-Backed):** write-optimized
   LSM index supporting both `open_lsm_memory(cfg)` and `open_lsm_dir(dir_path,
   cfg)` (persisting CRC32C-verified `LSST` v1 or Bloom-enabled v2 sorted run
   files coordinated via an atomic `SMNF` `Manifest` — forcing run durability
   BEFORE manifest switch), opt-in 64-byte cache-line blocked Bloom filters
   (`BloomPolicy.blocked_64b`), tombstones, pinned point-in-time `LsmSnapshot`
   handles, and both full-merge (`CompactionPolicy.full_merge`) and
   overlap-aware leveled (`CompactionPolicy.leveled`) compaction within
   explicit `budget` limits.

## 2. On-Disk Binary Formats (Little-Endian)

### `SMNF` Manifest Format (32-Byte Header + Table Entries + 4-Byte Trailer)
| Offset | Size | Field | Invariant |
|---|---|---|---|
| `0` | 4 | `magic` | `'SMNF'` |
| `4` | 2 | `version` | `u16(1)` |
| `6` | 1 | `flags` | bit `0` = `has_crc32c` |
| `7` | 1 | `reserved` | `0` |
| `8` | 8 | `manifest_version` | strictly `cur_version + 1` |
| `16` | 8 | `next_table_id` | strictly greater than all `table_id`s |
| `24` | 4 | `table_count` | `<= max_tables_per_version` |
| `28` | 4 | `header_crc32c` | CRC32C over `[0..28)` |
| `32` | variable | `entries` | `table_count` records: `(table_id u64, level u8, min_len u32, max_len u32, entry_count u64, byte_size u64, checksum u32, min_key, max_key)` |
| end - 4 | 4 | `payload_crc32c` | CRC32C over `[0 .. end - 4)`; exact EOF required |

### `BTL2` Prefix Front-Coded Leaf Page Format
- 12-byte header (`'BTL2'`, `count u16`, `restart_interval u16`, `num_restarts u16`, `reserved u16 = 0`) + varint-framed entries `(shared_len, unshared_len, val_len, delta_key, val)` + trailer `restart_offsets [num_restarts]u32` (little-endian). Full backward-compatible decoding of v1 `'BTLF'` leaves is preserved.

### `LSST` Sorted Run Format (v1 & v2)
- **v1 (`u16(1)`):** 24-byte header (`'LSST'`, version `u16(1)`, `flags u8`, `level u8`, `table_id u64`, `entry_count u32`, `header_crc32c u32`) + sorted `(seq u64, deleted u8, key_len u32, val_len u32, key, val)` entries + 4-byte `payload_crc32c` trailer.
- **v2 (`u16(2)` with `lsm_flag_bloom = 0x02`):** identical header and sorted entries followed by a 64-byte cache-line blocked Bloom filter section (`k u8`, `reserved [3]u8`, `num_blocks u32`, `words [num_blocks * 8]u64`, `bloom_crc32c u32`) before the 4-byte `payload_crc32c` trailer. v1 runs reopen transparently under v2 configs (absent filter falls back to binary search).

## 3. Error Codes (`40400..40499`)

| Constant | Code | `base.errors.Code` | Condition |
|---|---:|---|---|
| `err_invalid_config` | `40401` | `.invalid_input` | `.unset` policy, zero/invalid limits, invalid `meta_page_id`, cross-pager mismatch |
| `err_uninitialized` | `40402` | `.invalid_input` | Operation on zero-value struct |
| `err_closed` | `40403` | `.closed` | Operation on closed `Manifest` or `LsmTree` |
| `err_invalid_key` | `40404` | `.invalid_input` | Empty key or key/value exceeding configured byte ceiling |
| `err_invalid_range` | `40405` | `.invalid_input` | `.unset` bound mode or `start > end` |
| `err_corrupt_index` | `40406` | `.corrupt` | Corrupt B+tree page, broken key order, corrupt `SMNF` or `LSST` checksum/EOF |
| `err_invalid_manifest_ref` | `40407` | `.conflict` | `version != cur_version + 1`, duplicate/out-of-range `table_id`, `min_key > max_key`, or unknown table reference |
| `err_budget_exceeded` | `40408` | `.limit_exceeded` | `max_entries`, `max_snapshots`, or compaction byte budget exceeded |
| `err_io_failed` | `40409` | `.unavailable` | Underlying OS/pager I/O failure or injected fault |
| `err_duplicate_key` | `40410` | `.conflict` | `BPlusTree.insert` on an already-existing key |
| `err_not_found` | `40411` | `.not_found` | Absent snapshot or missing run |
| `err_cursor_invalidated` | `40412` | `.conflict` | `BPlusTree` mutated (generation changed) while `RangeCursor` is active |

## 4. Public API Surface

```v
pub const manifest_magic = [u8(`S`), `M`, `N`, `F`]!
pub const manifest_format_version = u16(1)
pub const manifest_header_bytes = 32
pub const sstable_magic = [u8(`L`), `S`, `S`, `T`]!
pub const sstable_format_version = u16(1)
pub const sstable_format_version_v2 = u16(2)
pub const btree_leaf_v2_magic = [u8(`B`), `T`, `L`, `2`]!

pub enum BoundMode { unset, unbounded, inclusive, exclusive }
pub enum LeafEncoding { unset, plain_v1, prefix_v2 }
pub enum BloomPolicy { unset, disabled, blocked_64b }
pub enum CompactionPolicy { unset, full_merge, leveled }
pub struct RangeBound { pub: mode BoundMode, key []u8 }
pub fn unbounded_bound() RangeBound
pub fn inclusive_bound(key []u8) RangeBound
pub fn exclusive_bound(key []u8) RangeBound

pub struct LookupResult { ... }
pub fn (r &LookupResult) is_found() bool
pub fn (r &LookupResult) value_view() []u8
pub fn (mut r LookupResult) destroy()

pub struct RemoveResult { pub: removed bool }

pub struct IndexEntry { ... }
pub fn (e &IndexEntry) key_view() []u8
pub fn (e &IndexEntry) value_view() []u8
pub fn (mut e IndexEntry) destroy()

pub struct BPlusTreeConfig { ... }
pub fn (c BPlusTreeConfig) validate() !

pub struct RangeCursor { ... }
pub fn (mut c RangeCursor) next(mut pager pages.Pager) !(IndexEntry, bool)
pub fn (mut c RangeCursor) destroy()

pub struct BPlusTree { ... }
pub fn create_bplus_tree(mut pager pages.Pager, cfg BPlusTreeConfig) !BPlusTree
pub fn open_bplus_tree(mut pager pages.Pager, meta_page_id pages.PageId, cfg BPlusTreeConfig) !BPlusTree
pub fn (t &BPlusTree) meta_page_id() pages.PageId
pub fn (t &BPlusTree) len() u64
pub fn (t &BPlusTree) height() u32
pub fn (t &BPlusTree) generation() u64
pub fn (t &BPlusTree) root_page_id() pages.PageId
pub fn (mut t BPlusTree) insert(mut pager pages.Pager, key []u8, value []u8) !
pub fn (mut t BPlusTree) put(mut pager pages.Pager, key []u8, value []u8) !
pub fn (mut t BPlusTree) remove(mut pager pages.Pager, key []u8) !RemoveResult
pub fn (mut t BPlusTree) get(mut pager pages.Pager, key []u8) !LookupResult
pub fn (mut t BPlusTree) range(mut pager pages.Pager, start RangeBound, end RangeBound) !RangeCursor
pub fn (mut t BPlusTree) destroy_pages(mut pager pages.Pager) !
pub fn (mut t BPlusTree) destroy()

pub struct TableRef { ... }
pub struct ManifestVersion { ... }
pub fn (mut v ManifestVersion) destroy()
pub struct ManifestConfig { ... }
pub fn (c ManifestConfig) validate() !

pub struct Manifest { ... }
pub fn open_manifest_file(path string, cfg ManifestConfig) !Manifest
pub fn open_manifest_memory(cfg ManifestConfig) !Manifest
pub fn open_manifest_memory_from_bytes(raw []u8, cfg ManifestConfig) !Manifest
pub fn (m &Manifest) current_version() u64
pub fn (m &Manifest) table_count() int
pub fn (m &Manifest) current() !ManifestVersion
pub fn (m &Manifest) copy_raw_bytes_into(mut dst []u8) !int
pub fn (mut m Manifest) set_fault(spec pages.FaultSpec) !
pub fn (mut m Manifest) clear_fault()
pub fn (mut m Manifest) publish(ver &ManifestVersion, valid_table_ids []u64) !
pub fn (mut m Manifest) close() !
pub fn (mut m Manifest) destroy()

pub struct LsmConfig { ... }
pub fn (c LsmConfig) validate() !
pub struct LsmStats { ... }
pub struct LsmSnapshot { ... }
pub fn (s LsmSnapshot) seq() u64
pub fn (s LsmSnapshot) is_valid() bool
pub struct CompactionReport { ... }

pub struct LsmTree { ... }
pub fn open_lsm_dir(dir_path string, cfg LsmConfig) !LsmTree
pub fn open_lsm_memory(cfg LsmConfig) !LsmTree
pub fn (mut l LsmTree) set_fault(spec pages.FaultSpec) !
pub fn (mut l LsmTree) clear_fault()
pub fn (mut l LsmTree) put(key []u8, value []u8) !
pub fn (mut l LsmTree) delete(key []u8) !
pub fn (mut l LsmTree) get(key []u8) !LookupResult
pub fn (mut l LsmTree) flush_memtable() !u64
pub fn (mut l LsmTree) snapshot() !LsmSnapshot
pub fn (mut l LsmTree) release_snapshot(mut snap LsmSnapshot) !
pub fn (mut l LsmTree) get_at(snap LsmSnapshot, key []u8) !LookupResult
pub fn (mut l LsmTree) compact(budget resources.Limit) !CompactionReport
pub fn (mut l LsmTree) compact_all(budget resources.Limit) !CompactionReport
pub fn (l &LsmTree) run_count() int
pub fn (l &LsmTree) level_run_count(level int) int
pub fn (l &LsmTree) stats() LsmStats
pub fn (l &LsmTree) active_snapshots() int
pub fn (mut l LsmTree) close() !
pub fn (mut l LsmTree) destroy()
```

## 5. Ownership & Invariants

- `BPlusTree` is a standalone CoW page-backed index (not WAL-transactional on
  its own); `storage.Store` uses it for atomic CoW checkpoint persistence. On an
  indeterminate metadata or mirror write failure, the handle is fenced
  (`err_io_failed`) until reopened via `open_bplus_tree`. When crash recovery
  confirms (via two fault-free, stable-epoch reads) a genuinely missing
  crash-dead newer meta slot, `open_bplus_tree` scrubs that slot back to the
  surviving committed metadata on a writable `pager` before returning (failing
  closed if scrubbing cannot complete safely).
- `ManifestVersion` passed to `publish` is borrowed input (deep-copied);
  `ManifestVersion` returned by `current()` is caller-owned (`destroy()`).
- `LsmTree.compact` drops a tombstone ONLY at the bottommost level when no
  active `LsmSnapshot` pins a sequence `< tombstone.seq`.
