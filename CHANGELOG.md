# Changelog

User-visible changes, newest release first.

## [Unreleased]

## 0.3.1

- Allow an open, fenced Store to release existing recovery epoch pins without
  allowing new pins or historical reads.
- Expand corruption and recovery tests for Store codecs, journal tail
  truncation, and index publication; release temporary parent paths when
  creating nested index directories under `-gc none`.

## 0.3.0

- **CI:** `make restart-check` verifies committed KV recovery and WAL undo of an uncommitted page across real process kills and reopens.
- **Recovery and audit:** Pin historical Store epochs across vacuum, freeze WAL and journal images with CRC32C, and opt into exact transaction WAL-target page bitmaps.
- **CI:** Shared workflows v1.0.12 gate Linux V line coverage per source file while retaining restart verification.

## 0.2.3

- **POSIX durability:** allow `.fsync_full` through symlinked data directories while still rejecting symlinks at the final component of storage file and lock paths.
- **POSIX file I/O:** reject symlinks at the final component of storage file and lock opens, and exclusively create files and replacement temporaries without changing normal reopen or crash recovery.
- **Tooling:** adopt the 96-rule `vlint` 0.5.4 `gc-none-v053` template, pin DRIFT 0.19.0, and update the shared CI and release workflows to v1.0.11.

- **DRIFT:** Bind strict read-only journal admission and non-mutation to DRIFT.

- **`storage.journal`:** add `open_file_readonly` for strict, non-mutating inspection of existing journal files.
- **`storage.journal`:** add opt-in `open_file_exclusive` sidecar locking across compaction, harden read-only open to validate and detach from the file, and exclusively create compaction temp files without following symlinks.

- **Tooling (`vlint.toml`):** enable `vlint 0.3.6` rules `mem-spawn-stack-addr-leak = "error"` (`vlang/v#35004`) and `mem-uninit-voidptr-hazard = "warn"` (76/76 rules).

## 0.2.2
- **`storage.pages`:** expose read-only `Pager.write_epoch()` (strictly monotonic epoch saturating to `0` on exhaustion, bumped on every page write, allocation, free, fault configuration change, close, or destroy), `Pager.has_active_fault()`, `Pager.is_file_backed()`, and `Pager.is_page_present_on_disk(id)` (probing real backing disk state on file-backed pagers to distinguish missing crash slots from live external pages).
- **`storage.index`:** amortize `RangeCursor.next()` metadata verification from `O(H)` leftmost-spine walks per row to `O(1)` by binding the cursor to `(verified_pager_epoch, spine_certified, meta/alt/leaf/frame alloc_gen, certified BTreeMeta)` and reusing a single scratch page buffer, while immediately re-verifying metadata, leftmost spine, and per-page `alloc_gen` on any in-process `Pager` mutation, fault, close, or page reallocation (never certifying across consumed faults or incomplete spine reads). Also harden `BPlusTree` metadata validation, reclamation, and cursor advancement: scrub torn `.none_checksum` meta slots before rolling back newly allocated pages (fencing if scrubbing fails) and scrub genuinely crash-dead unallocated slots during `open_bplus_tree` only after fault-free double confirmation (preventing dead-slot resurrection while keeping read-only scans working after `.buffered_write` crashes), retain `alloc_gen`-bound allocations on failed rollback/post-commit frees and snapshot a resumable `alloc_gen`-bound `destroy_plan` covering every owned subtree, fenced, and metadata page in `destroy_pages()` (checking pager readiness and initial meta ownership first), validate `meta_id`/`alt_meta_id` ownership and persisted tree generation on live mutation handles (preventing two-handle lost updates), reject non-meta primary pages and unallocated/non-meta/foreign alt pages regardless of LSN while recovering noncontiguous alt slots under both `.none_checksum` and `.crc32c`, reject valid-spine equal-generation meta slot conflicts without breaking torn mirror fallback, fail closed on externally published file-backed generations outside the local pager bitmap in `open_bplus_tree()`, `range()`, and `next()`, and make `RangeCursor.advance_to_next_leaf` atomic with decoded child-count, duplicate-leaf, and cross-leaf key-order checks.
- Update DRIFT CLI version pin (`tools/drift/cli-version`) to `0.16.2` and enable all 74 `vlint` `0.3.5` rules (`build-prod-lto-perf`, `mem-unsafe-mut-alias-hazard`) in `vlint.toml`.

## 0.2.1
- **`storage.pages`:** clone and free `Pager.file_path` under `-gc none` (eliminating a use-after-free in `inspect_file_mapped`), validate interior NUL bytes on Windows `open_file`, use overflow-safe `u64` slot arithmetic in `open_memory_from_bytes`, zero torn tail pages on `Pager.free_page` under `zero_on_free: true` so freed torn slots do not resurrect on reopen, and check `alloc_gen` on `BufferPool.unpin` under `.write_through` so stale handles fail closed instead of overwriting reallocated pages.
- **`storage.journal`:** anchor `Journal.compact_before` header `next_seq` to the effective retained base sequence so repeated compaction with a lower `seq_floor` never corrupts or regresses sequence numbers on reopen, reject embedded snapshots ahead of `last_seq` (including after tail truncation) and terminal `seq == max_u64` events during recovery, enforce `max_total_bytes <= max_int` and `next_seq` overflow guards consistently across write/reopen paths, and validate interior NUL bytes on Windows `open_file`.
- **`storage.wal`:** clone and free `Wal.file_path` under `-gc none` (eliminating a use-after-free in `checkpoint`), block `checkpoint` from truncating unrecovered `.aborted` physical undo chains (`undo_next_lsn > 0`) or regressing `checkpoint_lsn` while preserving physical undo on `abort_all_active()`, add `Wal.clear_aborted_undo()` for logical redo-only WAL consumers (`storage.Store`, including legacy on-disk abort records), fence POSIX post-rename failures (both parent-dir fsync and reopen), fail closed on missing `prev_lsn` records in `recover` undo chains, enforce `max_wal_bytes <= max_int`, preflight `CommitGroup.flush` LSN and byte-budget overflow, reject forged `WLHD`/`SWAL` headers (`checkpoint_lsn >= next_lsn`, LSN overflow, and 2PL active page lock conflicts), and validate interior NUL bytes on Windows `open_file`.
- **`storage.index`:** enforce `BPlusTree` max height (`<= 64`) on both root split and reopen, validate full reachable graphs and leaf page kinds atomically in `O(N)` inside `destroy_pages` before freeing any page (reclaiming both generations when destroying a fenced tree), mirror committed `BTreeMeta` to both meta slots after reclaiming superseded pages (fencing and returning error if mirroring fails), detect both implicit pager sync failure and late valid torn writes on `write_meta_page` and persistently fence the `BPlusTree` handle without rolling back published pages, guard `BPlusTree` generation / `Manifest` version / `LsmTree` sequence and `table_id` overflow (before auto-flush), enforce strict `SMNF`/`LSST` flag, zero-CRC (`.none_checksum`), positive ID/entry/sequence, and monotonic `next_table_id` invariants, and reject internal page cycles with zero-allocation stack tracking on `get()`.
- **`storage`:** destroy `StoreState.mtx` before freeing in `release_store_state`, release the MVCC active transaction pin immediately when `Transaction.commit` fails in `prepare_commit`, preflight WAL byte ceilings and required 3-LSN headroom before appending in `commit()`, fence instead of destroying the new `BPlusTree` when `write_superblock_page` publishes validly before an implicit sync or late torn-write error, always run `wal.checkpoint` after durable superblock switch even if old-tree reclaim errors while propagating WAL fencing, guard `sb_generation` overflow, and reject recovery with `err_corrupt` when `wal.checkpoint_lsn > superblock.checkpoint_lsn`, when replayed/checkpointed entries exceed configured key/value bounds, or when a `.none_checksum` superblock carries a non-zero CRC.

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
