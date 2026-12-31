# Module `storage.mvcc` (`mvcc/`)

- **Import:** `import storage.mvcc`
- **V6 Atlas Surface:** `storage.mvcc` (P2)
- **DAG Layer:** Layer 2 (zero internal `storage.*` imports)
- **External Runtime Imports:** `base.errors`, `base.context`, `base.resources`, `memory`, `collections`, `collections.hash`, `sync`, `sync.stdatomic`
- **DRIFT Contract:** [`.drift/contracts/storage-mvcc.toml`](../../.drift/contracts/storage-mvcc.toml)

## 1. Responsibilities

1. **Transactional Visibility (`Version`, `Snapshot`, `VersionChain`):**
   strictly separates monotonic per-store transactional commit timestamps
   (`u64`) from wall clocks or vector clocks. `Version.visible_at(snap)` holds
   iff `state == .committed && 0 < create_ts <= snap.read_ts`.
2. **Distinct `.read_committed` vs `.snapshot_isolation` & Two-Phase FCW:**
   - `.snapshot_isolation` reads at its fixed `read_ts` pin and checks
     First-Committer-Wins conflicts against `read_ts` across all written keys
     (including newly inserted keys and tombstones).
   - `.read_committed` reads the latest committed version at statement time
     (after read-your-own-writes), while keeping an immutable conflict baseline
     per written key so concurrent writes never silently overwrite each other.
   - `prepare_commit` -> `publish_prepared` / `abort_prepared` enables exact
     two-phase WAL-before-MVCC publication with zero WAL writes on conflict.
3. **Ref-Counted `MvccTx` Destroy-Unpin & Exact 3-Position `Vacuum`:**
   - `MvccTx` and `PreparedCommit` retain a ref-counted handle to `MvccState`
     so `destroy()` unconditionally releases pins and active-tx slots even
     without explicit `rollback()` or after `MvccStore.close()`.
   - `oldest_active_pin() ?u64` distinguishes `none` (0 pins) from `some(0)`
     (pin on empty store, saturating cleanly with zero `u64` underflow).
   - `vacuum(requested_horizon)` retains the newest version visible at every
     active pin `p` and keeps tombstones needed for active writers' conflict
     checks, preserving exact visibility before, at, and after deletion.
4. **Ordered Range Scans & Crash Seeding:** `scan_at`, `tx_scan`, and
   `restore_committed` support bounded ascending enumeration and recovery
   rehydration for `storage.Store`.

### Historical epoch index

`pin_recovery_epoch(ts)` registers a retained timestamp and indexes that epoch
once per distinct timestamp. `get_at_epoch(key, ts)` uses the existing key hash
index and direct slot lookup when pinned; otherwise it binary-searches the
version chain. Results own their bytes. Vacuum preserves the anchor and all
versions and tombstones from the oldest recovery pin onward. A restore that
would rewrite a pinned epoch is rejected. `unpin_recovery_epoch(pin)` must
release each registration exactly once.

## 2. Error Codes (`40500..40599`)

| Constant | Code | `base.errors.Code` | Condition |
|---|---:|---|---|
| `err_invalid_config` | `40501` | `.invalid_input` | `.unset` conflict/isolation/bound policy, zero limits |
| `err_uninitialized` | `40502` | `.invalid_input` | Operation on zero-value struct |
| `err_closed` | `40503` | `.closed` | Operation on closed `MvccStore` |
| `err_write_conflict` | `40504` | `.conflict` | First-Committer-Wins write-write conflict on prepare/commit |
| `err_tx_not_active` | `40505` | `.conflict` | Operation on finalized, prepared, or cross-store `MvccTx`/`PreparedCommit` |
| `err_invalid_snapshot` | `40506` | `.invalid_input` | Zero-value, closed, or cross-store `Snapshot` |
| `err_limit_exceeded` | `40507` | `.limit_exceeded` | `max_keys`, `max_versions_per_key`, `max_active_snapshots`, `max_active_txs`, or `max_rows` exceeded |
| `err_invalid_key` | `40508` | `.invalid_input` | Empty key |
| `err_overflow` | `40509` | `.invalid_input` | Timestamp/ID wraparound ceiling reached |
| `err_invalid_horizon` | `40510` | `.invalid_input` | `vacuum` horizon `== 0` or `> current_ts` |

## 3. Public API Surface

```v
pub enum IsolationLevel { unset, read_committed, snapshot_isolation }
pub enum ConflictPolicy { unset, first_committer_wins }
pub enum VersionState { unset, uncommitted, committed, aborted }
pub enum ScanBoundMode { unset, unbounded, inclusive, exclusive }

pub struct Snapshot { ... }
pub fn (s Snapshot) read_ts() u64
pub fn (s Snapshot) store_id() u64
pub fn (s Snapshot) is_valid() bool

pub struct VersionMeta { ... }
pub struct Version { ... }
pub fn new_version(tx_id u64, create_ts u64, deleted bool, state VersionState, value []u8) !Version
pub fn (v &Version) meta() VersionMeta
pub fn (v &Version) value_view() []u8
pub fn (v &Version) visible_at(snap Snapshot) bool
pub fn (mut v Version) destroy()

pub struct VersionChain { ... }
pub fn new_version_chain(max_versions int) !VersionChain
pub fn (mut c VersionChain) prepend_committed(tx_id u64, commit_ts u64, deleted bool, value []u8) !
pub fn (c &VersionChain) read(ts u64) ?[]u8
pub fn (c &VersionChain) read_version(ts u64) ?VersionMeta
pub fn (c &VersionChain) latest_commit_ts() u64
pub fn (c &VersionChain) len() int
pub fn (mut c VersionChain) destroy()

pub struct MvccConfig { ... }
pub fn (c MvccConfig) validate() !
pub struct MvccReadResult { ... }
pub fn (r &MvccReadResult) is_found() bool
pub fn (r &MvccReadResult) commit_ts() u64
pub fn (r &MvccReadResult) value_view() []u8
pub fn (mut r MvccReadResult) destroy()

pub struct MvccEntry { ... }
pub fn (e &MvccEntry) key_view() []u8
pub fn (e &MvccEntry) value_view() []u8
pub fn (e &MvccEntry) commit_ts() u64
pub fn (mut e MvccEntry) destroy()

pub struct ScanResult { ... }
pub fn (r &ScanResult) len() int
pub fn (r &ScanResult) at(i int) !&MvccEntry
pub fn (mut r ScanResult) destroy()

pub struct VacuumReport { ... }
pub struct PreparedCommit { ... }
pub fn (p &PreparedCommit) commit_ts() u64
pub fn (p &PreparedCommit) is_active() bool
pub fn (mut p PreparedCommit) destroy()

pub struct MvccTx { ... }
pub fn (tx &MvccTx) tx_id() u64
pub fn (tx &MvccTx) read_ts() u64
pub fn (tx &MvccTx) isolation() IsolationLevel
pub fn (tx &MvccTx) is_active() bool
pub fn (mut tx MvccTx) destroy()

pub struct MvccStore { ... }
pub fn new_mvcc_store(cfg MvccConfig) !MvccStore
pub fn (mut s MvccStore) clone_handle() !MvccStore
pub fn (s &MvccStore) store_id() u64
pub fn (s &MvccStore) current_ts() u64
pub fn (s &MvccStore) active_pin_count() int
pub fn (s &MvccStore) oldest_active_pin() ?u64
pub fn (mut s MvccStore) advance_ts(min_ts u64) !
pub fn (mut s MvccStore) restore_committed(key []u8, value []u8, commit_ts u64, deleted bool) !
pub fn (mut s MvccStore) snapshot() !Snapshot
pub fn (mut s MvccStore) close_snapshot(mut snap Snapshot) !
pub fn (mut s MvccStore) get_at(snap Snapshot, key []u8) !MvccReadResult
pub fn (mut s MvccStore) scan_at(snap Snapshot, start_mode ScanBoundMode, start_key []u8, end_mode ScanBoundMode, end_key []u8, max_rows int) !ScanResult
pub fn (mut s MvccStore) begin(isolation IsolationLevel) !MvccTx
pub fn (mut s MvccStore) tx_get(mut tx MvccTx, key []u8) !MvccReadResult
pub fn (mut s MvccStore) tx_scan(mut tx MvccTx, start_mode ScanBoundMode, start_key []u8, end_mode ScanBoundMode, end_key []u8, max_rows int) !ScanResult
pub fn (mut s MvccStore) tx_put(mut tx MvccTx, key []u8, value []u8) !
pub fn (mut s MvccStore) tx_delete(mut tx MvccTx, key []u8) !
pub fn (mut s MvccStore) tx_write_baseline(tx &MvccTx, key []u8) ?u64
pub fn (mut s MvccStore) tx_restore_staged(mut tx MvccTx, key []u8, value []u8, deleted bool, baseline_ts u64) !
pub fn (mut s MvccStore) tx_clear_staged(mut tx MvccTx) !
pub fn (mut s MvccStore) prepare_commit(mut tx MvccTx) !PreparedCommit
pub fn (mut s MvccStore) publish_prepared(mut prep PreparedCommit) !u64
pub fn (mut s MvccStore) abort_prepared(mut prep PreparedCommit) !
pub fn (mut s MvccStore) commit(mut tx MvccTx) !u64
pub fn (mut s MvccStore) rollback(mut tx MvccTx) !
pub fn (mut s MvccStore) vacuum(requested_horizon u64) !VacuumReport
pub fn (mut s MvccStore) close() !
pub fn (mut s MvccStore) destroy()
```

## 4. Ownership, Concurrency & Anomaly Boundaries

- `MvccStore` uses ref-counted mutex-guarded internal state (`clone_handle()`
  supported; target `make tsan` / `make lsan` suites in Phase 4).
- **Honest isolation note:** `.snapshot_isolation` prevents dirty reads,
  non-repeatable reads, phantom reads on snapshot scans, and lost updates
  (First-Committer-Wins write-write conflicts including inserts and deletes).
  It does **not** claim Serializable Snapshot Isolation (SSI) write-skew
  detection across disjoint read/write key sets.
