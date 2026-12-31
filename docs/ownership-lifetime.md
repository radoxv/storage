# Ownership, Lifetime (`-gc none`), Concurrency, and Durability — `radoxv/storage`

This document specifies memory ownership, descriptor lifetimes, snapshot
pinning, thread safety, error atomicity, fencing, and honest OS durability
boundaries for `radoxv/storage` under both **V default GC** and **`-gc none`**
(0 leaks and 0 ASan/UBSan findings verified locally via `make lsan`, plus 0
data races verified locally via `make tsan`).

V does not provide static affine/move-only borrow checking or automatic RAII
destructors. `radoxv/storage` enforces deterministic lifecycle through explicit
single-owner contracts, ref-counted shared handles where concurrent handles
outlive one another (`Store`/`Transaction`/`Cursor`, `MvccStore`/`MvccTx`/
`PreparedCommit`, `CommitGroup`), idempotent `close()`/`destroy()`, opaque
ID/generation tokens (`PageId`, `FrameHandle`, `Lsn`, `CommitTicket`,
`Savepoint`, `Snapshot`, `LsmSnapshot`, `pager_id`), static-literal
`StructuredError` returns, and sanitizer-verified tests.

---

## 1. Dual-Mode Ownership Matrix (GC Default & `-gc none`)

| Category | Public types | Cleanup under `-gc none` | Copy rule |
|---|---|---|---|
| **Value (0 heap)** | `PageId`, `PageHeader`, `FrameHandle`, `Lsn`, `CommitTicket`, `TicketOutcome`, `FaultSpec`, `DurabilityMode`, `codec.ChecksumPolicy`, `PageKind`, `DirtyFlushPolicy`, `FaultKind`, `FaultLifetime`, `RecoveryMode`, `WalRecoveryPolicy`, `IsolationLevel`, `ConflictPolicy`, `ScanBoundMode`, `TxAccess`, `BoundMode`, `RangeBound`, `RemoveResult`, `Savepoint`, `Snapshot`, `LsmSnapshot`, `RecordMeta`, `CheckpointRecord`, `RecoveryReport`, `RecoveryStats`, `GroupCommitReport`, `CompactionReport`, `VacuumReport`, `VersionMeta`, `PageWriteDesc`, `TableRef`, all `*Config` / `*Options` / `*Stats` structs | None | Freely copyable (note: `Snapshot` and `LsmSnapshot` are opaque store-pinned tokens — close each token once via `close_snapshot` / `release_snapshot`; `FrameHandle` is a pinned frame token — unpin once via `unpin`) |
| **Non-owning view (0 heap, borrowed)** | `Page.payload_view()`, `Row.key_view()`, `Row.value_view()`, `Record.payload_view()`, `journal.Snapshot.payload_view()`, `LookupResult.value_view()`, `IndexEntry.key_view()`/`value_view()`, `MvccReadResult.value_view()`, `MvccEntry.key_view()`/`value_view()`, `GetResult.value_view()`, `BufferPool.frame_payload_view()`, `VersionChain.read(ts)`, `memory.View[u8]` inside `inspect_file_mapped` | **Never free/destroy** | Valid only while owning container/result is alive and unmutated (for `BufferPool`, while pinned; for `inspect_file_mapped`, strictly inside callback) |
| **Single-owner heap value / cursor / resource** | `Page`, `Pager`, `FreePageMap`, `BufferPool`, `Journal`, `Record`, `journal.Snapshot`, `ReplayCursor`, `Wal`, `BPlusTree`, `RangeCursor`, `LookupResult`, `IndexEntry`, `Manifest`, `ManifestVersion` (when returned by `Manifest.current()`), `LsmTree`, `Version`, `VersionChain`, `MvccReadResult`, `MvccEntry`, `ScanResult`, `Row`, `GetResult` | Call `destroy()` (and `close()` first if you need to observe I/O flush errors) idempotently under `-gc none` | **Single owner only:** do not destroy shallow struct copies; `ManifestVersion` passed into `publish()` is borrowed input (deep-copied by `publish`) |
| **Ref-counted shared-state handle** | `storage.Store`, `storage.Transaction`, `storage.Cursor`, `storage.mvcc.MvccStore`, `storage.mvcc.MvccTx`, `storage.mvcc.PreparedCommit`, `storage.wal.CommitGroup` | Call `destroy()` on every owned handle. `Transaction.destroy()` / `MvccTx.destroy()` / `PreparedCommit.destroy()` automatically roll back/unpin/abort any active state and release their ref idempotently even if the parent store was closed first | **Single owner per handle:** use `clone_handle()` before cross-thread handoff while source handle is live; never destroy shallow struct copies |

---

## 2. Explicit Resource, Descriptor, and Snapshot Lifetimes

### A. OS File Descriptors, Exclusive Locks & Portable Sync Barriers
1. File-backed `Pager`, `Journal`, `Wal`, `Manifest`, `LsmTree`, and `Store`
   own their OS file descriptors/handles exclusively.
2. `Store.open_file(dir_path, cfg)` acquires an exclusive writer lock file
   (`<dir>/store.lock`) before creating or recovering files, rejecting a second
   concurrent writer open of the same directory with `err_conflict`, and
   releases the lock on `close()`/`destroy()`.
3. `close() !` flushes pending metadata where required, closes OS file
   descriptors/handles, and marks the object closed (subsequent operations fail
   closed with `err_closed`; repeated `close()` is a clean no-op).
4. `destroy()` closes any still-open OS descriptor, zeroes buffers where
   `zero_on_free` is set, frees all heap allocations, and resets internal state
   so repeated `destroy()` is strictly idempotent.
5. On POSIX, storage descriptor opens use `O_CLOEXEC` and `O_NOFOLLOW` for
   the final path component, and `O_CREAT | O_EXCL` for creation. Earlier
   path components still follow normal POSIX resolution. File I/O uses
   `pread`/`pwrite`, `fdatasync`/`fsync`, and `ftruncate`. On Windows, file I/O
   uses explicit Win32 handles with `ReadFile`/`WriteFile`, `FlushFileBuffers`,
   and `SetEndOfFile`, freeing any temporary wide-path allocations cleanly
   (`mem-to-wide-buf-leak`).
6. Atomic file replacement (`Manifest.publish`, `Journal.compact_before`,
   `Wal.checkpoint`) writes to a sibling temporary file, calls `fsync` on the
   temp fd, atomically replaces the target path, and under `.fsync_full` on
   POSIX additionally `fsync`s the parent directory. If rename succeeds but
   parent-directory `fsync` fails, the outcome is explicitly **indeterminate**
   pending restart, never misrepresented as "old version unchanged".
7. `Pager.inspect_file_mapped` opens a read-only `memory.mapped.Mapping`,
   invokes the caller callback with a scoped `memory.View[u8]`, and unmaps
   deterministically before returning — preventing POSIX `SIGBUS` truncation
   hazards and Windows delete-sharing lock conflicts.

### B. `BufferPool` Generational `FrameHandle` & WAL-Ordered Flushing
1. `BufferPool` records `pager_id` and `page_size` from `Pager` without
   storing `&Pager`. Every I/O method receives `mut pager pages.Pager` and
   verifies `pager.id() == pool.pager_id`, failing closed with
   `err_invalid_config` on mismatch.
2. `pin(mut pager, id, durable_wal_lsn)` returns an opaque generational
   `FrameHandle{ pool_id, frame_idx, page_id, generation }`. Any stale,
   already-unpinned, evicted, or cross-pool handle fails closed with
   `err_not_pinned`.
3. Any frame with `pin_count > 0` is **strictly immune to Clock eviction**.
   Dirty victims evicted during `pin` MUST satisfy `victim.lsn <= durable_wal_lsn`
   (failing closed with `err_wal_order_violation` otherwise).
4. Under `DirtyFlushPolicy.write_through`, dirty `unpin(mut pager, handle, true,
   new_lsn, durable_wal_lsn)` flushes the page immediately respecting
   `durable_wal_lsn`; if flush fails, the frame stays pinned and dirty intact.

### C. `MVCC` Ref-Counted Unpinning, Two-Phase Commit & Exact `Vacuum`
1. `MvccTx` and `PreparedCommit` retain a ref-counted handle to `MvccState` and
   a unique registration token. Calling `tx.destroy()` without prior `commit`/
   `rollback` unconditionally unpins the active pin and releases the tx slot
   under lock (even after `MvccStore.close()`).
2. `MvccStore.prepare_commit(mut tx)` validates all First-Committer-Wins
   conflicts (including newly inserted keys and tombstones) and capacity quotas,
   reserves monotonic `commit_ts`, and locks written keys until
   `publish_prepared` (non-failing visibility publish) or `abort_prepared`.
3. `MvccStore.oldest_active_pin() ?u64` returns `none` when 0 pins are active
   and `some(0)` when a snapshot is pinned on an empty store (eliminating
   zero-sentinel ambiguity and `u64` underflow).
4. `MvccStore.vacuum(requested_horizon)` retains, for every active pin `p`
   (snapshots and active tx baselines), the newest version with
   `commit_ts <= p`, plus any tombstone still needed to detect conflicts with
   active writers — guaranteeing exact 3-position correctness (before, at, and
   after deletion).
5. Recovery pins additionally preserve all versions and tombstones from the
   oldest recovery epoch onward. The epoch index borrows immutable version
   bytes under the MVCC lock; it is dropped on the last unpin. Historical
   lookup results own their copies and are independent of later vacuum.
   Versions retained by a `RecoveryPin` count against `max_versions_per_key`, so size that limit for your longest audit pin.

WAL and journal inspection pins are value tokens, not locks: they prevent
record loss through the issuing handle. A frozen image is owned by the caller
and remains readable after unpin, appends, or close. A transaction bitmap diff
is also caller-owned and must be destroyed; it tracks WAL targets, not
physical checkpoint writes.

### D. `Store` Two-Phase WAL-Before-MVCC & Fencing Semantics
1. `Store`, `Transaction`, and `Cursor` share a ref-counted mutex-protected
   `StoreState`.
2. `Transaction.commit()` executes strictly in order under one commit
   serialization boundary:
   - Step 1: `mvcc.prepare_commit` (validates conflicts & quotas; **0 WAL bytes
     written on rejection**).
   - Step 2: WAL preflight (`max_wal_bytes`) + append (`tx_begin`, `page_write`,
     `tx_commit`). Failure BEFORE `tx_commit` write cleanly aborts `prep`
     (**definitely rejected**, store remains unfenced and unchanged).
   - Step 3: WAL force (`flush_to` at `TxOptions.durability`). If sync fails
     AFTER `tx_commit` was written to the OS buffer, the store transitions to
     **fenced (`fenced = true`)**, aborts the in-memory `prep` without exposing
     unverified visibility, and returns `err_io_failed` (subsequent operations
     fail closed with `err_fenced` until crash recovery reopen resolves the
     uncertain commit; an existing recovery pin can still be released).
   - Step 4: Non-failing `mvcc.publish_prepared` publishes visibility and
     returns `commit_ts`.

---

## 3. Thread Safety & Concurrency Matrix

| Type | Concurrency contract | Target TSan suite (Phase 4) |
|---|---|---|
| `storage.Store` (via `clone_handle()`) | Thread-safe (`&sync.Mutex` protecting MVCC, WAL, and page state); each `Transaction` and `Cursor` handle is single-threaded | `storage_test.v`, `storage_laws_test.v` |
| `storage.mvcc.MvccStore` (via `clone_handle()`) | Thread-safe (`&sync.Mutex` + atomic `store_id`); concurrent readers, writers, snapshots, and `vacuum()` linearize cleanly; each `MvccTx` is single-threaded | `mvcc/mvcc_test.v`, `mvcc/mvcc_laws_test.v` |
| `storage.wal.CommitGroup` (via `clone_handle()`) | Thread-safe (`&sync.Mutex` coordinating concurrent `enqueue` and `ticket_status`); only the single owner of the bound `Wal` invokes `flush(&ctx, mut wal)` | `wal/wal_test.v`, `wal/wal_laws_test.v` |
| `Pager`, `BufferPool`, `FreePageMap`, `Journal`, `Wal`, `BPlusTree`, `Manifest`, `LsmTree`, `VersionChain`, `Transaction`, `Cursor`, `ReplayCursor`, `RangeCursor` | Single-owner / externally synchronized | N/A (single-owner) |

---

## 4. Honest Durability Matrix

| `DurabilityMode` | Write barrier | Sync barrier | Survives process crash? | Survives OS/power loss? |
|---|---|---|---|---|
| `.unset` | Rejected (`err_invalid_config`) | Rejected | N/A | N/A |
| `.memory_only` | In-memory byte buffer | No-op (records durable watermark for recovery simulation) | No | No |
| `.buffered_write` | OS `pwrite`/`write` (`WriteFile`) to page cache | No `fsync` on append/write; explicit `sync()` flushes OS buffer | Usually (if kernel survives) | **No** (unflushed page cache lost on power loss) |
| `.fsync_data` | OS write + `fdatasync`/`fsync` (`FlushFileBuffers`) | Flushes file data to storage device driver | Yes | **Honest hardware limit:** only if storage hardware/firmware honors OS flush barriers (volatile write-back caches are outside OS control) |
| `.fsync_full` | Same as `.fsync_data` + POSIX parent-directory `fsync` on file create / atomic rename | Flushes file data and directory entry metadata | Yes | Same honest hardware limit as `.fsync_data`, plus directory-entry durability on POSIX |

---

## 5. Error Atomicity Matrix

| Module | Operations | State guaranteed on error |
|---|---|---|
| `storage.pages` | `Pager.allocate_page`/`ensure_allocated`/`free_page`/`write_page_checked`, `FreePageMap.allocate`/`release`/`mark_allocated`, `BufferPool.pin`/`unpin`/`write_frame_payload` | Page bitmap, frame pins, dirty flags, LSNs, and prior page contents remain unchanged (injected `torn_write` intentionally writes a partial prefix to simulate power loss and returns `err_io_failed`, which reads detect as `err_corrupt_page`) |
| `storage.journal` | `Journal.append`, `Journal.snapshot`, `Journal.verify_snapshot`, `Journal.compact_before`, `Journal.read_at`/`read_seq` | Last valid sequence, next sequence, and prior records remain unchanged on policy/limit/misalignment errors; injected `torn_write` leaves a tail handled strictly by `RecoveryMode` |
| `storage.wal` | `Wal.append_*`, `Wal.verify_page_flush_allowed`, `Wal.checkpoint`, `CommitGroup.enqueue`/`flush` | Durable LSN, checkpoint floor, `next_lsn`, and WAL prefix remain unchanged on preflight/safety rejection; sync fault after commit write marks tickets `.uncertain` (`is_ticket_durable == false`) |
| `storage.index` | `BPlusTree.insert`/`put`/`remove` (CoW), `Manifest.publish`, `LsmTree.put`/`delete`/`flush_memtable`/`compact` | CoW `BPlusTree` meta page retains 100% intact old tree on interrupted split/merge; rejected `Manifest.publish` keeps prior version & table list intact; `LsmTree.compact` over budget leaves all runs intact |
| `storage.mvcc` | `MvccStore.prepare_commit`/`commit`/`rollback`/`vacuum`/`close_snapshot`/`get_at` | Failed `prepare_commit`/`commit` (including `err_write_conflict`) leaves **zero** partial keys visible; `vacuum` never drops versions needed by active pins |
| `storage` | `Store.begin`, `Transaction.put`/`delete`/`savepoint`/`rollback_to`/`commit`, `Store.checkpoint` | Conflict, disk-full preflight, read-only, invalid-savepoint, and canceled operations leave committed store state and prior valid savepoint stack untouched; post-commit sync fault fences the store pending recovery |

---

## 6. V 0.5.3 `-gc none` & `vlint` v2 Engineering Invariants

1. **No fixed-size array fields in generic structs with `mut` methods** (V 0.5.3 `memdup` hazard).
2. **Avoid scalar `!bool` returns on public APIs** (`FreePageMap.is_allocated` returns `bool`; `BPlusTree.remove` returns `!RemoveResult`) and isolate any internal narrow-scalar Result unwraps from functions owning stack structs (`mem-narrow-result-leak`).
3. **Never pass non-NUL-terminated views to C `&char` APIs** (`ffi-tos-c-call-hazard`).
4. **Always free caught `IError` values via `base.errors.destroy_error(err)`** under `-gc none` (`mem-or-err-leak`), and avoid `_ := fallible() or { ... }` discards (`mem-or-discard-codegen-bug`).
5. **Avoid `vlib` Windows `to_wide()` leaks** (`mem-to-wide-buf-leak`) and POSIX `C.stat` leaks (`mem-posix-stat-leak`).
6. **`vlint.toml` enforces the complete schema v2 rule set** (`gc_none = true`,
   `v_version = "0.5.3"`) with 0 errors and 0 warnings (`make lint`).
