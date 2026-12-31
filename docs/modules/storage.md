# Module `storage` (Root `storage.v`)

- **Import:** `import storage`
- **V6 Atlas Surface:** `storage` (P1)
- **DAG Layer:** Layer 3 (composes `storage.pages`, `storage.wal`, `storage.index`, `storage.mvcc`)
- **External Runtime Imports:** `base.errors`, `base.context`, `base.resources`, `codec`, `memory`, `os`, `sync`, `sync.stdatomic`
- **DRIFT Contract:** [`.drift/contracts/storage-core.toml`](../../.drift/contracts/storage-core.toml)

## 1. Responsibilities

1. **Unified Embedded Transactional KV Engine (`Store`, `Transaction`):**
   pure-V transactional key-value engine keeping the active key set bounded in
   memory (`max_keys`) inside `storage.mvcc.MvccStore`, persisting durable
   commits via `storage.wal.Wal`, and checkpointing committed KV state into a
   CoW `storage.index.BPlusTree` on `storage.pages.Pager`.
2. **On-Disk Persistence Layout & Restart Identity (`STSB` Superblock):**
   - Directory layout under `open_file(dir_path, cfg)`:
     - `<dir>/store.lock`: persistent exclusive kernel writer lock
       (`flock(LOCK_EX|LOCK_NB)` on POSIX, exclusive `CreateFileW` on Windows)
       preventing concurrent dual-open (`err_conflict`) while releasing
       automatically on process crash.
     - `<dir>/data.pages`: `Pager` file whose **Page 1 (slot A)** and
       **Page 2 (slot B)** store double-slot `STSB` superblocks (`magic 'STSB'`,
       `version u16(1)`, `store_id u64`, `page_size u32`, `checksum_mode u8`,
       `btree_meta_page_id u64`, `checkpoint_lsn u64`, `last_commit_ts u64`,
       `sb_generation u64`, `crc32c u32` over preceding 52 bytes). Checkpoints
       write and sync the inactive slot before freeing superseded `BPlusTree`
       pages.
     - `<dir>/store.wal`: `Wal` file bound to `wal_id == superblock.store_id`
       (pairing mismatched files or missing/0-byte WAL alongside `data.pages`
       fails closed with `err_corrupt`).
   - **KV WAL payload encoding:** each committed transaction writes a single
     `page_write` batch payload (`magic 'KVTX'`, `commit_ts u64`, `op_count u32`,
     followed by `(op u8 [1=put, 2=delete], key_len u32, val_len u32, key, val)`)
     wrapped in `tx_begin` + `tx_commit`.
   - **Crash recovery (`open_file` / `open_memory_from_images`):** validates
     both `STSB` superblock slots (tolerating one corrupt slot if the other is
     valid, selecting the higher `sb_generation`) and `wal_id`, coalesces
     checkpointed `BPlusTree` entries and committed WAL batches with
     `lsn > superblock.checkpoint_lsn` before seeding live keys into `MvccStore`,
     advances `current_ts` via `advance_ts`, and aborts any uncommitted WAL
     loser transactions via `abort_all_active`.
3. **Two-Phase WAL-Before-MVCC Commit & Fencing:**
   - Under one commit lock: `mvcc.prepare_commit` validates conflicts & quotas
     (0 WAL writes on conflict) -> WAL preflight & append (`disk_full` aborts
     `prep` cleanly leaving store unchanged) -> WAL force (`flush_to` at
     `TxOptions.durability`; sync fault AFTER `tx_commit` write **fences** the
     store with `err_fenced` pending recovery) -> non-failing
     `mvcc.publish_prepared` returns `commit_ts u64`.
4. **Store-Scoped Nested Savepoints (`Savepoint`):** `savepoint`,
   `rollback_to`, `release_savepoint` carry `(store_id, tx_id, sp_id, depth)`.
   Rolling back to an outer savepoint discards later writes and invalidates
   inner savepoints (`err_invalid_savepoint`).
5. **Bounded Fallible Cursor (`Cursor`):** `tx.scan(start, end)` caps rows at
   `StoreConfig.max_scan_rows` and retains a ref-counted `StoreState` handle so
   `Cursor.next() !(Row, bool)` detects store closure, fencing, or read faults
   even after yielding initial rows, returning `(Row{}, false)` strictly on
   clean end-of-range.

### Recovery epochs and transaction audit

`Store.pin_recovery_epoch(ts) !RecoveryPin` pins a retained commit epoch;
`Store.unpin_recovery_epoch(pin) !` releases that token once, even if the open
Store is fenced. Recovery pins are bounded independently by
`StoreConfig.max_active_snapshots`. Multiple
tokens for the same timestamp share one index. Vacuum preserves the visible
pre-image at the oldest pinned epoch and every version and tombstone at or
above it. Pins are scoped to one open instance and do not survive restart.

`Store.get_at(key, ts) !GetResult` reads the last committed version at or before
`ts`. A tombstone or a key not yet inserted returns not found. The returned
value is owned by the caller. A pinned epoch has no version-chain traversal
(expected O(1) lookup in version count, plus key hashing and value copying);
index construction walks the live record slots once and borrows retained
values. Unpinned epochs use a binary search of retained versions. Timestamps
below the compacted history floor, before the baseline established by reopen,
or ahead of the visible timestamp are errors.

`Transaction.commit_with_bitmap_diff() !(u64, pages.PageBitmapDiff)` uses
the same commit and durability path as `commit()`. The diff reports **WAL
target page IDs**, not physical pager I/O: a nonempty KV commit dirties the
existing KV batch target (page ID `1`); it allocates and frees no WAL targets.
Read-only and empty commits produce empty sets. Physical `data.pages` changes
are performed by `Store.checkpoint()` and are never attributed to a later
transaction. The caller destroys the returned diff.

## 2. Error Codes (`40000..40099`)

| Constant | Code | `base.errors.Code` | Condition |
|---|---:|---|---|
| `err_invalid_config` | `40001` | `.invalid_input` | `.unset` policies, invalid bounds/durability pairing, empty dir path |
| `err_uninitialized` | `40002` | `.invalid_input` | Operation on zero-value `Store`, `Transaction`, or `Cursor` |
| `err_closed` | `40003` | `.closed` | Operation on closed `Store` or cursor over closed store |
| `err_tx_not_active` | `40004` | `.conflict` | Operation on committed or rolled-back `Transaction` |
| `err_tx_read_only` | `40005` | `.invalid_input` | `put`/`delete`/`savepoint` on a `.read_only` transaction |
| `err_conflict` | `40006` | `.conflict` | Write-write conflict on commit or concurrent writer lock conflict |
| `err_invalid_savepoint` | `40007` | `.invalid_input` | Unknown, released, popped, cross-tx, or cross-store `Savepoint` |
| `err_disk_full` | `40008` | `.limit_exceeded` | Pager/WAL quota exceeded or injected `disk_full` fault |
| `err_corrupt` | `40009` | `.corrupt` | Corrupt superblock, mismatched `store_id`/`wal_id`, corrupt WAL/page |
| `err_io_failed` | `40010` | `.unavailable` | Underlying OS I/O or injected read/write/sync fault |
| `err_canceled` | `40011` | `.canceled` | `base.context.Context` canceled |
| `err_deadline_exceeded` | `40012` | `.timeout` | `base.context.Context` deadline exceeded |
| `err_invalid_context` | `40013` | `.invalid_input` | Uninitialized `base.context.Context` |
| `err_limit_exceeded` | `40014` | `.limit_exceeded` | Key/value/savepoint/scan/max-keys/max-txs limit exceeded |
| `err_invalid_key` | `40015` | `.invalid_input` | Empty key or invalid range bounds |
| `err_invalid_horizon` | `40016` | `.invalid_input` | Invalid `vacuum` horizon (`0` or `> current_ts`) or recovery timestamp outside retained history |
| `err_fenced` | `40017` | `.unavailable` | Store fenced after post-commit sync failure; reopen/recover required |
| `err_buffer_too_small` | `40018` | `.invalid_input` | `export_images_into` destination too small; neither buffer is modified |
| `err_invalid_recovery_pin` | `40019` | `.invalid_input` | Zero, released, or foreign recovery pin |

## 3. Public API Surface

```v
pub const version = '0.3.0'
pub const store_superblock_magic = [u8(`S`), `T`, `S`, `B`]!
pub const store_format_version = u16(1)

pub enum TxAccess { unset, read_only, read_write }
pub struct TxOptions { pub: access TxAccess, isolation mvcc.IsolationLevel, durability pages.DurabilityMode }
pub fn (o TxOptions) validate() !

pub struct StoreConfig {
pub:
	page_size             int
	max_pages             u64
	max_wal_record_bytes  u64
	max_wal_bytes         u64
	max_keys              int
	max_versions_per_key  int
	max_active_snapshots  int
	max_active_txs        int
	max_savepoints_per_tx int
	max_key_bytes         int
	max_value_bytes       int
	max_scan_rows         int
	durability            pages.DurabilityMode
	checksum              codec.ChecksumPolicy
	recovery              wal.WalRecoveryPolicy
	conflict_policy       mvcc.ConflictPolicy
	zero_on_free          bool
}
pub fn (c StoreConfig) validate() !

pub struct StoreStats { ... }
pub struct Savepoint { ... }
pub fn (s Savepoint) is_valid() bool

pub struct Row { ... }
pub fn (r &Row) key_view() []u8
pub fn (r &Row) value_view() []u8
pub fn (mut r Row) destroy()

pub struct GetResult { ... }
pub fn (r &GetResult) is_found() bool
pub fn (r &GetResult) value_view() []u8
pub fn (mut r GetResult) destroy()

pub fn unbounded_bound() index.RangeBound
pub fn inclusive_bound(key []u8) index.RangeBound
pub fn exclusive_bound(key []u8) index.RangeBound

pub struct Cursor { ... }
pub fn (mut c Cursor) next() !(Row, bool)
pub fn (mut c Cursor) destroy()

pub struct Transaction { ... }
pub fn (tx &Transaction) id() u64
pub fn (tx &Transaction) is_active() bool
pub fn (mut tx Transaction) get(key []u8) !GetResult
pub fn (mut tx Transaction) put(key []u8, value []u8) !
pub fn (mut tx Transaction) delete(key []u8) !
pub fn (mut tx Transaction) savepoint() !Savepoint
pub fn (mut tx Transaction) rollback_to(sp Savepoint) !
pub fn (mut tx Transaction) release_savepoint(sp Savepoint) !
pub fn (mut tx Transaction) scan(start index.RangeBound, end index.RangeBound) !Cursor
pub fn (mut tx Transaction) commit() !u64
pub fn (mut tx Transaction) rollback() !
pub fn (mut tx Transaction) destroy()

pub struct Store { ... }
pub fn open_file(dir_path string, cfg StoreConfig) !Store
pub fn open_memory(cfg StoreConfig) !Store
pub fn open_memory_from_images(pages_raw []u8, wal_raw []u8, cfg StoreConfig) !Store
pub fn (mut s Store) clone_handle() !Store
pub fn (s &Store) export_images_into(mut pages_dst []u8, mut wal_dst []u8) !(int, int)
pub fn (s &Store) current_ts() u64
pub fn (mut s Store) set_pager_fault(spec pages.FaultSpec) !
pub fn (mut s Store) set_wal_fault(spec pages.FaultSpec) !
pub fn (mut s Store) clear_faults()
pub fn (mut s Store) begin(ctx &bctx.Context, opts TxOptions) !Transaction
pub fn (mut s Store) checkpoint(ctx &bctx.Context) !wal.CheckpointRecord
pub fn (mut s Store) vacuum(ctx &bctx.Context, horizon u64) !mvcc.VacuumReport
pub fn (s &Store) stats() StoreStats
pub fn (mut s Store) close() !
pub fn (mut s Store) destroy()
```
