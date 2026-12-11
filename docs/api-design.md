# API Design Guidelines — `radoxv/storage`

Concise design rules and review checklist for public APIs in `radoxv/storage`,
aligned with **V Design Standard 0.2**. Approved behavioural guarantees live in
`.drift/contracts/storage-*.toml`; this document governs naming, error
contracts, policies, and evolution.

## 1. Core Principles

1. **Native first.** Prefer V's native `[]u8`, `string`, `?T`, `!T`, `IError`,
   and ecosystem primitives (`base.errors`, `base.context`, `base.resources`,
   `base.clock`, `codec.ChecksumPolicy`, `codec.Writer`/`Reader`,
   `kernels.bits`/`bytes` confined to `storage.pages`, `memory`,
   `memory.mapped`, `collections.bitset`, `collections.hash`,
   `collections.tree`, `tasks.byteio`) over parallel abstractions.
2. **Concrete types before interfaces.** Prefer concrete types and zero-boxing
   function-pointer/struct handles (`tasks.byteio.WriterRef`,
   `base.context.MonotonicClockRef`) over boxed interfaces that leak under
   `-gc none`.
3. **Mechanism over policy.** Never embed hidden defaults. Callers must
   explicitly choose `DurabilityMode`, `codec.ChecksumPolicy`, `RecoveryMode` /
   `WalRecoveryPolicy`, `DirtyFlushPolicy`, `IsolationLevel`, `ConflictPolicy`,
   `TxAccess`, `BoundMode`, page sizes, capacity/byte ceilings, and compaction
   budgets. Zero values and `.unset` enums fail closed.
4. **One wrapper per signature — explicit fallible cursors.** Never invent
   `!?T`. Fallible lookups return `!LookupResult` / `!MvccReadResult` (owned
   struct with `found bool`, `value []u8`, and `destroy()`). Fallible cursors
   (`storage.Cursor`, `journal.ReplayCursor`, `index.RangeCursor`) return
   `!(Entry, bool)` where `false` means **normal end of data** and errors
   (`err_corrupt*`, `err_io_failed`, `err_canceled`, `err_closed`) are never
   masqueraded as end of data.
5. **Honest durability semantics.** `append` and `write` transfer bytes to the
   configured tier only; `sync` / `flush_to` / `commit` declare the exact
   durability boundary (`DurabilityMode`) and never claim guarantees beyond OS
   barriers (`fsync` / `fdatasync` / `FlushFileBuffers`).
6. **Error atomicity.** A failing mutating call leaves observable state
   unchanged — including disk-full rejections, oversized writes, WAL-order
   violations, unsafe checkpoints, invalid manifest publishes, MVCC write
   conflicts, and invalid savepoint rollbacks. When an OS write fails midway
   (e.g., injected torn write during power loss), recovery rules define the
   exact surviving prefix.
7. **Minimal acyclic dependencies.** Depend solely on `radoxv/base`,
   `radoxv/memory`, `radoxv/kernels` (confined to `storage.pages`),
   `radoxv/collections`, `radoxv/codec`, `radoxv/tasks`, and audited V 0.5.3
   `vlib`, verified by `python3 tools/check_imports.py`.

## 2. Public Naming Dictionary

Use English identifiers: `snake_case` for functions/fields and `PascalCase` for
types. Avoid vague suffixes (`Manager`, `Helper`, `Service`, `Base`, `Impl`).

| Verb / Name | Meaning in `radoxv/storage` | Avoid using for |
| --- | --- | --- |
| `open_file` / `open_memory` | Acquire a persistent file-backed or memory-backed storage resource | Pure in-memory value construction without I/O semantics |
| `new_*` | Construct an in-memory coordinator/structure (`new_free_page_map`, `new_buffer_pool`, `new_mvcc_store`, `new_commit_group`) | Opening OS file descriptors |
| `begin` | Start a `Transaction` / `MvccTx` with explicit options (`TxOptions` / `IsolationLevel`) | Implicit auto-commit writes |
| `commit` | Atomically confirm a transaction at its declared durability tier | Generic buffer flush |
| `rollback` / `rollback_to` | Discard uncommitted writes completely or back to a valid nested `Savepoint` | Undoing already-committed effects |
| `savepoint` / `release_savepoint` | Push / release a scoped nested savepoint inside an active transaction | Cross-transaction checkpoints |
| `append` | Append a framed record to `Journal` or `Wal` (never silently implies `fsync` under `.buffered_write`) | In-place overwrite |
| `write_page` / `write_page_checked` | Persist a checksummed page (`write_page_checked` enforces `page.lsn <= durable_wal_lsn`) | Unchecked raw file writes |
| `sync` / `flush_to` / `flush_all` | Execute the explicit durability/flush barrier up to the declared tier or LSN | Silent durability promises |
| `checkpoint` | Persist dirty state and safely advance recovery floor without truncating needed WAL records | Dropping uncheckpointed WAL data |
| `recover` / `replay_from` | Deterministically replay valid prefix and redo/undo transactions by LSN | Ignoring mid-file corruption |
| `snapshot` | Capture an immutable point-in-time checkpoint (`Journal.snapshot`, `LsmTree.snapshot`, `MvccStore.snapshot`) | Live mutable view |
| `vacuum` / `compact` / `compact_before` | Reclaim obsolete versions/segments strictly within active reader/snapshot horizons and explicit budgets | Dropping data still pinned by live readers |
| `pin` / `unpin` | Increment/decrement `BufferPool` frame pin count (pinned frames cannot be evicted) | Unbounded leaks without unpin |
| `insert` / `put` / `delete` / `remove` | `insert` rejects duplicate key; `put` upserts; `delete` writes tombstone/removes; `remove` deletes returning presence | Silent duplicate overwrite on `insert` |
| `get` / `get_at` / `read` / `read_at` | Point lookup or positioned read; I/O/corruption errors propagated explicitly | Hiding corruption as `none` |
| `scan` / `range` / `next` | Open fallible range cursor and advance via `row, ok := cur.next()!` | Materializing silently on error |
| `publish` | Atomically switch `Manifest` version after verifying monotonic version and valid table references | Partial in-place manifest edits |
| `close` / `destroy` | Monotonic idempotent teardown releasing OS descriptors and heap memory under `-gc none` | Implicitly committing open transactions |

## 3. Absence, Errors, and Codes

- Use `?T` ONLY for pure local non-fallible absence (`VersionChain.read(ts) ?[]u8`,
  `VersionChain.read_version(ts) ?VersionMeta`).
- Use `!T` with disjoint local codes (`40000..40599`) paired with canonical
  `base.errors.Code` categories via `errors.new_literal(...)` for every
  fallible I/O, policy, corruption, conflict, limit, or lifecycle operation.
- Control flow and tests must discriminate on `errors.code_of(err)` and
  `errors.category_of(err)`, never by parsing diagnostic strings.

## 4. API Review Checklist

- [ ] Native V/`vlib` and Phase-01/02/03 ecosystem primitives reused before adding new types.
- [ ] Every policy enum has `.unset` as zero value and fails closed; every config validates bounds before allocating.
- [ ] Fallible cursors use `!(Entry, bool)` and never conflate I/O or corruption errors with normal end-of-data.
- [ ] Durability semantics (`append != fsync`, OS flush barriers vs hardware cache) are documented honestly.
- [ ] Ownership, borrowing, snapshot pinning, concurrency, and idempotent `close()`/`destroy()` pass `make lsan` (0 leaks), `make tsan` (0 races), and `make lint` (0 diagnostics).
- [ ] Import DAG stays strictly acyclic (`make check-imports`) with `kernels.{bits,bytes}` confined to Layer-0 `storage.pages` and zero downstream/dev runtime imports.
- [ ] Unit, negative, corruption, torn-write, crash-replay, law/oracle tests, module docs, and DRIFT contracts agree.
