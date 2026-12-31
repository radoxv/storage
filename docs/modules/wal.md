# Module `storage.wal` (`wal/`)

- **Import:** `import storage.wal`
- **V6 Atlas Surface:** `storage.log` (P2 — named `wal/` to avoid shadowing `vlib/log` per `build-submodule-vlib-conflict`)
- **DAG Layer:** Layer 1 (imports `storage.pages` only internally)
- **External Runtime Imports:** `base.errors`, `base.context`, `base.resources`, `codec`, `memory`, `tasks.byteio`, `os`, `sync`, `sync.stdatomic`
- **DRIFT Contract:** [`.drift/contracts/storage-wal.toml`](../../.drift/contracts/storage-wal.toml)

## 1. Responsibilities

1. **Header-Protected Transactional WAL (`Wal`):** begins with a 36-byte `WLHD`
   file header (`wal_id`, `checkpoint_lsn`, `next_lsn`, `header_crc32c`)
   followed by 72-byte-header `SWAL` records with **`u32` `before_len`/`after_len`**
   (supporting full 65,536-byte pages), explicit `page_kind` and
   `before_existed` flags, `undo_next_lsn`, independent `header_crc32c` +
   `payload_crc32c`, strict 2PL page locking across uncommitted transactions
   (`err_page_locked`), and WAL-before-page enforcement
   (`verify_page_flush_allowed`).
2. **Sound ARIES 3-Phase Recovery (`recover`):**
   - **Analysis:** validates `wal_id`, global strictly increasing `lsn`, exact
     same-tx `prev_lsn` chain, and legal tx lifecycle; tracks active losers'
     `undo_next_lsn`.
   - **Repeat-History Redo:** replays ALL `page_write` and `clr` records in
     ascending LSN order, calling `pager.ensure_allocated(page_id, page_kind)`
     where needed and skipping idempotently whenever `page.lsn >= rec.lsn`
     (never trusting a torn `STPG` page's LSN).
   - **Reverse-LSN Undo with Forced CLRs:** unwinds losers in descending
     `undo_next_lsn` order, writing and **forcing** a redo-only `clr` carrying
     `(compensated_lsn, undo_next_lsn = orig.prev_lsn, restored_image)` BEFORE
     restoring the page at `lsn = clr_lsn` (or freeing the page if
     `!orig.before_existed`), and emitting `tx_abort` when `undo_next_lsn == 0`.
     Restarting recovery after a crash at ANY step is strictly idempotent.
3. **Active-Tx & Dirty-Page Safe Checkpointing (`checkpoint`):** refuses to
   advance `retain_from_lsn` past `durable_lsn`, past `min_active_lsn`, or past
   `min_dirty_page_lsn` (`err_checkpoint_unsafe`), retains every record with
   `lsn >= retain_from_lsn`, and persists `next_lsn` in `WLHD` so LSNs never
   regress even when the suffix is empty.
4. **WAL-Bound Group Commit (`CommitGroup`):** bound to `w.id()`, rejects
   weaker WAL durability tiers (`err_invalid_config`), preflights batches
   atomically (`.failed` with 0 WAL writes on preflight error), and distinguishes
   `.durable` from `.uncertain` (sync fault after commit write).

## 2. On-Disk Binary Formats (Little-Endian)

### `WLHD` WAL File Header (36 Bytes)
| Offset | Size | Field | Invariant |
|---|---|---|---|
| `0` | 4 | `magic` | `'WLHD'` |
| `4` | 2 | `version` | `u16(1)` |
| `6` | 1 | `flags` | bit `0` = `has_crc32c` |
| `7` | 1 | `reserved` | `0` |
| `8` | 8 | `wal_id` | non-zero persistent stream/store identity |
| `16` | 8 | `checkpoint_lsn` | latest safe checkpoint floor (`0` initially) |
| `24` | 8 | `next_lsn` | next monotonic LSN (`>= 1`; never regresses on empty suffix) |
| `32` | 4 | `header_crc32c` | CRC32C over `[0..32)` |

### `SWAL` WAL Record Frame (72-Byte Header + Images + 4-Byte Trailer)
| Offset | Size | Field | Invariant |
|---|---|---|---|
| `0` | 4 | `magic` | `'SWAL'` |
| `4` | 2 | `version` | `u16(1)` |
| `6` | 1 | `kind` | `WalRecordKind` (`1..7`) |
| `7` | 1 | `flags` | bit `0` = `has_crc32c`; bits `1..7` must be `0` |
| `8` | 8 | `wal_id` | must match `WLHD.wal_id` |
| `16` | 8 | `lsn` | strictly globally increasing (`> prev_record.lsn`) |
| `24` | 8 | `tx_id` | `> 0` for tx records; `0` for checkpoint records |
| `32` | 8 | `prev_lsn` | exact previous LSN of same `tx_id` (`0` for `tx_begin`) |
| `40` | 8 | `undo_next_lsn` | for `clr`: next earlier LSN to undo (`0` when done); for `checkpoint_end`: `retain_from_lsn` |
| `48` | 8 | `page_id` | target `PageId` (`0` for non-page records) |
| `56` | 1 | `page_kind` | `pages.PageKind` for `page_write`/`clr` |
| `57` | 1 | `before_existed` | `0` = page did not exist before write; `1` = existed |
| `58` | 2 | `reserved` | `0` |
| `60` | 4 | `before_len` | `u32` byte length of `before_image` (supports full 65,536-byte pages) |
| `64` | 4 | `after_len` | `u32` byte length of `after_image` (supports full 65,536-byte pages) |
| `68` | 4 | `header_crc32c` | CRC32C over `[0..68)` protecting lengths before payload jump |
| `72` | `before_len + after_len` | `images` | `before_image` followed by `after_image` |
| `72 + before_len + after_len` | 4 | `payload_crc32c` | CRC32C over `[0 .. 72 + before_len + after_len)` |

### Inspection pins and raw images

`pin_inspection_lsn() !InspectionPin` registers the first retained LSN (or the
next LSN on an empty WAL). `checkpoint` fails before syncing the pager or
appending a checkpoint record if the requested floor would drop a pinned
record (`err_inspection_pinned`, `40315`). A checkpoint that retains all
pinned LSNs is allowed. Only one pin is active per open WAL; stale and foreign
tokens fail with `err_invalid_inspection_pin` (`40316`).

`freeze_snapshot_into(mut dst) !FrozenWalSnapshot` copies the valid raw image
into the caller's buffer and reports byte length, last LSN, and CRC32C over
that prefix. It neither syncs nor performs recovery; the digest verifies the
copy, not the authenticity of the source. It leaves the buffer unchanged on
error. Serialize inspection with mutations as for all other `Wal` operations.

## 3. Error Codes (`40300..40399`)

| Constant | Code | `base.errors.Code` | Condition |
|---|---:|---|---|
| `err_invalid_config` | `40301` | `.invalid_input` | `.unset` policy, invalid limits, durability tier mismatch, cross-WAL mismatch |
| `err_uninitialized` | `40302` | `.invalid_input` | Operation on zero-value struct |
| `err_closed` | `40303` | `.closed` | Operation on closed `Wal` or `CommitGroup` |
| `err_corrupt_record` | `40304` | `.corrupt` | Bad magic/version/flags, `wal_id` mismatch, header/payload CRC mismatch, non-monotonic LSN, broken `prev_lsn` chain |
| `err_limit_exceeded` | `40305` | `.limit_exceeded` | Record size, `max_wal_bytes`, or `max_batch_size` exceeded |
| `err_checkpoint_unsafe` | `40306` | `.conflict` | `retain_from_lsn` exceeds `durable_lsn`, `min_active_lsn`, or `min_dirty_page_lsn` |
| `err_wal_order_violation` | `40307` | `.conflict` | Page flush attempted with `page_lsn > wal.durable_lsn()` |
| `err_io_failed` | `40308` | `.unavailable` | OS I/O error or injected read/write/sync/torn-write fault |
| `err_invalid_tx` | `40309` | `.invalid_input` | Zero `tx_id`, duplicate begin, or operation on unknown/finalized tx |
| `err_canceled` | `40310` | `.canceled` | `base.context.Context` canceled during `recover`/`checkpoint`/`flush` |
| `err_deadline_exceeded` | `40311` | `.timeout` | `base.context.Context` deadline exceeded |
| `err_buffer_too_small` | `40312` | `.invalid_input` | Caller destination buffer too small |
| `err_page_locked` | `40313` | `.conflict` | Another uncommitted tx holds the 2PL write lock on `page_id` |
| `err_invalid_context` | `40314` | `.invalid_input` | Uninitialized `base.context.Context` |

## 4. Public API Surface

```v
pub const wal_file_header_magic = [u8(`W`), `L`, `H`, `D`]!
pub const wal_magic = [u8(`S`), `W`, `A`, `L`]!
pub const wal_format_version = u16(1)
pub const wal_file_header_bytes = 36
pub const wal_header_bytes = 72
pub const wal_trailer_bytes = 4
pub const wal_overhead_bytes = 76

pub struct Lsn { val u64 }
pub fn new_lsn(val u64) !Lsn
pub fn (l Lsn) raw() u64
pub fn (l Lsn) is_valid() bool

pub enum WalRecordKind { unset, tx_begin, page_write, tx_commit, tx_abort, clr, checkpoint_begin, checkpoint_end }
pub enum WalRecoveryPolicy { unset, strict_fail, truncate_corrupt_tail }
pub enum TicketStatus { unset, pending, durable, failed, uncertain }

pub struct WalConfig { ... }
pub fn (c WalConfig) validate() !
pub struct PageWriteDesc { ... }
pub struct CheckpointRecord { ... }
pub struct RecoveryStats { ... }

pub struct Wal { ... }
pub fn open_file(path string, expected_wal_id u64, cfg WalConfig) !Wal
pub fn open_memory(cfg WalConfig) !Wal
pub fn open_memory_from_bytes(raw []u8, expected_wal_id u64, cfg WalConfig) !Wal
pub fn (w &Wal) id() u64
pub fn (w &Wal) instance_id() u64
pub fn (w &Wal) is_fenced() bool
pub fn (w &Wal) durability() pages.DurabilityMode
pub fn (w &Wal) last_lsn() Lsn
pub fn (w &Wal) next_lsn() Lsn
pub fn (w &Wal) durable_lsn() Lsn
pub fn (w &Wal) checkpoint_lsn() Lsn
pub fn (w &Wal) active_tx_count() int
pub fn (w &Wal) min_active_lsn() u64
pub fn (w &Wal) size_bytes() u64
pub fn (w &Wal) copy_raw_bytes_into(mut dst []u8) !int
pub fn (mut w Wal) set_fault(spec pages.FaultSpec) !
pub fn (mut w Wal) clear_fault()
pub fn (mut w Wal) append_begin(tx_id u64) !Lsn
pub fn (mut w Wal) append_begin_deferred(tx_id u64) !Lsn
pub fn (mut w Wal) append_page_write(tx_id u64, desc PageWriteDesc) !Lsn
pub fn (mut w Wal) append_page_write_deferred(tx_id u64, desc PageWriteDesc) !Lsn
pub fn (mut w Wal) append_commit(tx_id u64) !Lsn
pub fn (mut w Wal) append_commit_deferred(tx_id u64) !Lsn
pub fn (mut w Wal) append_abort(tx_id u64) !Lsn
pub fn (mut w Wal) abort_all_active(ctx &bctx.Context) !u64
// Strictly for logical redo-only WAL consumers (e.g. storage.Store); never call on a physical ARIES WAL.
pub fn (mut w Wal) clear_aborted_undo() !
pub fn (mut w Wal) flush_to(target Lsn) !
pub fn (mut w Wal) flush_to_tier(target Lsn, tier pages.DurabilityMode) !
pub fn (w &Wal) verify_page_flush_allowed(page_lsn Lsn) !
pub type CommittedWriteFn = fn (u64, u64, pages.PageId, []u8, voidptr) !

pub fn (w &Wal) replay_committed(after_lsn u64, cb CommittedWriteFn, user_data voidptr) !u64
pub fn (mut w Wal) checkpoint(ctx &bctx.Context, mut pager pages.Pager, retain_from_lsn Lsn, min_dirty_page_lsn u64) !CheckpointRecord
pub fn (mut w Wal) close() !
pub fn (mut w Wal) destroy()

pub fn recover(ctx &bctx.Context, mut w Wal, mut pager pages.Pager) !RecoveryStats

pub struct CommitGroupConfig { ... }
pub fn (c CommitGroupConfig) validate() !
pub struct CommitTicket { ... }
pub fn (t CommitTicket) tx_id() u64
pub fn (t CommitTicket) is_valid() bool
pub struct TicketOutcome { ... }
pub struct GroupCommitReport { ... }

pub struct CommitGroup { ... }
pub fn new_commit_group(w &Wal, cfg CommitGroupConfig) !CommitGroup
pub fn (mut g CommitGroup) clone_handle() !CommitGroup
pub fn (mut g CommitGroup) enqueue(tx_id u64) !CommitTicket
pub fn (mut g CommitGroup) flush(ctx &bctx.Context, mut w Wal) !GroupCommitReport
pub fn (g &CommitGroup) ticket_status(ticket CommitTicket) !TicketOutcome
pub fn (g &CommitGroup) is_ticket_durable(ticket CommitTicket) bool
pub fn (g &CommitGroup) pending_count() int
pub fn (mut g CommitGroup) close() !
pub fn (mut g CommitGroup) destroy()
```

## 5. Ownership, Concurrency & Durability

- `Wal` is single-owner with idempotent `close()`/`destroy()`.
- `CommitGroup` uses ref-counted mutex-protected state (`clone_handle()`) for
  concurrent `enqueue` / `ticket_status` (target `make tsan` suite in Phase 4);
  only the single owner of the bound `Wal` invokes `flush(&ctx, mut w)`.
- On `CommitGroup.flush`, preflight failure marks pending tickets `.failed`
  with 0 WAL writes; sync failure after commit write marks tickets `.uncertain`
  and never acknowledges them as `.durable`.
