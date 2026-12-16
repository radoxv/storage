# Changelog

User-visible changes, newest release first.

## [Unreleased]

## 0.2.0

- **`storage.index`:** add opt-in 64-byte cache-line blocked Bloom filters (`BloomPolicy.blocked_64b`, `bloom_bits_per_key`) persisted in `LSST` v2 runs with dedicated CRC32C protection and full `LSST` v1 backward-compatible reopening, accelerating negative point lookups with zero false negatives across live keys, tombstones, and pinned snapshots.
- **`storage.index`:** add opt-in prefix front-coded B+tree leaves (`LeafEncoding.prefix_v2`, `leaf_restart_interval`) in `BTL2` format with `O(log R)` restart-point binary search on `get()`, full v1 leaf backward-compatible reading, restart-shift-safe `remove()`, and fail-closed structural validation.
- **`storage.index`:** add opt-in overlap-aware leveled compaction (`CompactionPolicy.leveled`, `l0_compaction_trigger`, `level_base_bytes`, `level_size_multiplier`, `target_run_bytes`), verified-disjoint per-level binary search in lookups, `compact_all()`, `stats()`, and `level_run_count()`, preserving tombstones against uncompacted older runs and enforcing multi-file crash-safe atomic Manifest switching.
- **`storage.pages`:** add opt-in CLOCK-Pro page replacement (`ReplacementPolicy.clock_pro`, `BufferPool.replacement_policy()`) with preallocated ghost history while preserving pin protection (`err_pool_pinned`), `dirty_flush_policy`, strict WAL LSN ordering (`err_wal_order_violation`), atomic failed-miss rollback, and idempotent teardown.

## 0.1.5

- **`storage.index`:** replace full-clone sort during `LsmTree.compact` with a streaming O(log K) k-way loser-tree merge over sorted run cursors, eliminating duplicate entry cloning while preserving version precedence, tombstones, snapshot visibility, and error atomicity.
- **`storage.index`:** replace linear per-version snapshot-pin scanning during `LsmTree.compact` with one-time pin sorting/deduplication and overflow-free binary search (`lower_bound`).
- Update CI dependency pins (`base` v0.2.4, `kernels` v0.3.0, `collections` v0.2.0, `codec` v0.2.0, `tasks` v0.2.0; `memory` remains v0.2.0) and enable DRIFT evidence attachment in the release workflow.

## 0.1.4

- Avoid a potential memory leak in `Journal.compact_before` under V 0.5.3 with `-gc none`.
- Enable all 72 vlint 0.3.4 rules and fail linting on warnings or stale suppressions.

## 0.1.3

- `Store.export_images_into` now returns `err_buffer_too_small` without modifying either output buffer if either destination is too small.

## 0.1.2

- Include `<bcrypt.h>` in `storage.journal` so Windows MinGW GCC can compile calls to `BCryptGenRandom`.
- Pin shared CI and release workflows to `v1.0.1` and the CI dependency `radoxv/kernels` to `v0.2.1`.

## 0.1.1 — 2026-12-11

- **`storage.pages`:** instantiate `collections.hash.HashMap[u64, int]` in package `init()` so downstream consumers importing only `storage.journal` compile cleanly under V 0.5.3 `-skip-unused`.
- **`storage.journal`:** fence the journal (`j.fenced = true`) when explicit `sync()` fails on I/O or fault injection (matching `append()` and `snapshot()`), and reuse spare `mem_buf` capacity in `ensure_mem_extent()` instead of reallocating on every in-memory append.
- Align CI and documentation dependency pins (`radoxv/base` v0.2.2, `radoxv/codec` v0.1.1, `radoxv/tasks` v0.1.1) and enable `vlint` 0.3.2 checks for Windows FFI and `vlib/log` leaks.

## 0.1.0 — 2026-12-11

Initial open-source release under the MIT License.

- `storage`: embedded transactional KV `Store`, `Transaction`, store-scoped
  nested `Savepoint`s (preserving `.read_committed` conflict baselines),
  bounded fallible `Cursor`, crash-safe kernel `store.lock`, dual-slot `STSB`
  superblock with CoW `BPlusTree` checkpoint reclamation, single-sync
  two-phase WAL-before-MVCC `commit` with post-commit sync fencing, and
  coalesced crash recovery.
- `storage.journal`: `JRHD`/`JRNL`/`JSNP` header-protected append-only event
  log (`codec.Writer`/`Reader`, `codec.ChecksumPolicy`), honest
  append-vs-fsync durability, prefix crash recovery (`.strict_fail` /
  `.truncate_corrupt_tail` with anti-interior-corruption scanning), persistent
  aligned snapshots, atomic compaction anchoring `next_seq` to `seq_floor`,
  and cancelable `tasks.byteio` export.
- `storage.pages`: `STPG` checksummed fixed-size pages (`512..65536` bytes),
  hardware-accelerated RFC 3720 CRC32C (`kernels.bits.crc32c*`) and SIMD byte
  equality (`kernels.bytes.equal_bytes`) confined strictly to Layer 0,
  `FreePageMap` (`collections.bitset`), `Pager` (POSIX/Windows/memory +
  `FaultSpec` + scoped `inspect_file_mapped`), and Clock `BufferPool` with
  unique per-pin `FrameHandle` tokens and WAL-ordered eviction/write-through.
- `storage.wal`: V6 `storage.log` surface named `wal` to avoid `vlib/log`
  shadowing; `WLHD`/`SWAL` 72-byte `u32`-length framing, strict 2PL page
  locks, 3-phase ARIES repeat-history redo + forced-CLR undo (with torn-page
  repair and explicit-abort undo), active-tx/dirty-page safe checkpointing,
  and WAL-instance-bound thread-safe `CommitGroup`.
- `storage.index`: CoW page-backed `BPlusTree` with dual-slot metadata,
  lazy generation-checked `RangeCursor`, and `destroy_pages`; atomic `SMNF`
  `Manifest`; and memory/directory-backed `LsmTree` (`LSST` runs, exclusive
  writer lock, budgeted snapshot/tombstone-preserving compaction).
- `storage.mvcc`: `Version`, `VersionChain`, thread-safe `MvccStore` with
  distinct `.read_committed` vs `.snapshot_isolation`, two-phase
  `prepare_commit`/`publish_prepared`/`abort_prepared` with out-of-order
  visibility watermark, `advance_ts`, ref-counted `MvccTx.destroy()` unpinning,
  and exact 3-position `vacuum`.
- Strictly acyclic Phase-03 runtime dependency DAG over `radoxv/base`,
  `radoxv/memory`, `radoxv/kernels` (Layer-0 `storage.pages` only),
  `radoxv/collections`, `radoxv/codec`, and `radoxv/tasks`. Verified on V 0.5.3
  (default GC and `-gc none`: 0 leaks under ASan/LSan/UBSan, 0 races under
  TSan, `vlint` schema v2 policy checks, and 6 owner-approved DRIFT behaviour
  contracts / 60 verified cases with mutants).
