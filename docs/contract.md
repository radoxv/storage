# Behaviour Contracts and DRIFT Assurance — `radoxv/storage`

DRIFT schema `0.3` is the sole authoritative source for approved behavioural
contracts (pins in `tools/drift/cli-version` and `tools/drift/revision`).
`README.md` and `docs/modules/*.md` explain the API; they never override
approved contracts. `.drift/config.toml` and all 6 contracts are owner-approved
and verified via `make drift-gate`.

## Contract Plan (6 Modules / 64 Cases)

All 6 contracts use the typed `storage-api@1` profile
(`.drift/profiles/storage-api@1.toml`), where:
- Every case has explicit `when.*` inputs and its exact scenario and slot
  mapping documented in the registry below (DRIFT 0.3 canonical TOML forbids
  inline `#` comments: `DR-E004`);
- `then.error_code` records the stable local decimal error code as text (`""`
  on success) and `then.category` records the canonical `base.errors.Code` name
  — never fragile diagnostic prose;
- All DRIFT tests under `tools/drift/tests/` use qualified imports
  (`import storage`, `import storage.journal`, `import storage.pages`,
  `import storage.wal`, `import storage.index`, `import storage.mvcc`).

| Contract file | Module | Code binding | Cases |
|---|---|---|---:|
| `.drift/contracts/storage-core.toml` | `storage` | `*.v` | 10 |
| `.drift/contracts/storage-journal.toml` | `storage.journal` | `journal/*.v` | 10 |
| `.drift/contracts/storage-pages.toml` | `storage.pages` | `pages/*.v` | 11 |
| `.drift/contracts/storage-wal.toml` | `storage.wal` | `wal/*.v` | 10 |
| `.drift/contracts/storage-index.toml` | `storage.index` | `index/*.v` | 13 |
| `.drift/contracts/storage-mvcc.toml` | `storage.mvcc` | `mvcc/*.v` | 10 |

## Case Scenario & Slot Mapping Registry (64 Cases)

### `storage-pages`

- **`crc32c-golden-vector-and-bitflip-detected`:** compute `pages.crc32c(when.text_arg)` (`int_output = 3808858755`, exact `0xe3069283`), write checksummed `when.int_input`-byte page 1, export raw bytes, flip 1 payload bit, reopen via `open_memory_from_bytes`, and `read_page(1)` -> fails `40205` (`.corrupt`).
- **`page-id-mismatch-swap-detected`:** write valid pages 1 and 2 (`when.int_input` bytes), swap raw frames in exported image (`int_output = 2` swapped pages), reopen, and `read_page(1)` -> fails `40205` (`.corrupt`).
- **`pager-torn-write-and-max-page-size`:** open `when.int_input = 65536` max-size pager, write distinct payload on page 1, inject `torn_write` (`torn_bytes = when.int_arg = 48`) on overwrite with distinct bytes -> write fails `int_output = 40209`, `read_page(1)` fails `40205` (`.corrupt`), and full 65536-byte write after `clear_fault()` round-trips (`bool_output = true`).
- **`pager-wal-order-violation-rejected`:** write `when.text_arg` (`"orig_v1"`) at `lsn = 1` (`int_output = 1`), then `write_page_checked` at `lsn = when.int_input (10)` with `durable_wal_lsn = when.int_limit (5)` -> fails `40213` (`.conflict`) atomically leaving `text_output = "orig_v1"` at `lsn = 1`.
- **`pager-unset-policy-and-bad-size-rejected`:** `PagerConfig` with `.unset` durability fails `40201` (`bool_output = true`) and non-power-of-two `page_size = when.int_input (1000)` fails `40201` (`.invalid_input`).
- **`pager-zero-value-rejected`:** zero-value `Pager{}.allocate_page(.data_page)` fails `40202` (`.invalid_input`).
- **`free-page-map-no-double-alloc-and-exhaustion`:** `FreePageMap(max_pages = when.int_limit = 3)` allocates `[1, 2, 3]` (`items`), 4th fails `40206` (`.limit_exceeded`, `int_secondary = 3` allocated); release `when.int_arg = 2`, next `allocate()` returns `int_output = 2`.
- **`free-page-map-double-free-rejected`:** `FreePageMap(when.int_limit = 4)` allocates 1, releases 1, releases 1 again -> fails `40210` (`.conflict`) preserving `int_output = 0` allocated and `int_secondary = 4` free.
- **`buffer-pool-pin-prevents-clock-eviction-and-stale-handle`:** `BufferPool(cap = when.int_limit = 2)` pins page 1 (kept pinned) and page 2 (unpinned via `FrameHandle`); pinning page 3 evicts page 2 (`int_output = 1` eviction, `int_secondary = 2` resident, `bool_output = is_resident(1) == true`, `bool_secondary = is_resident(2) == false`), and reusing evicted page 2's stale `FrameHandle` fails `40208` (`.invalid_input`).
- **`buffer-pool-all-pinned-and-write-through-wal-checked`:** `BufferPool(cap = when.int_limit = 2, .write_through)` pins pages 1 (`when.text_arg = "pinned_p1"`) and 2 (both pinned); pinning page 3 fails `40207` (`.unavailable`) leaving `int_output = 2` pinned and page 1 payload intact (`text_output = "pinned_p1"`); dirty `.write_through` `unpin` with `new_lsn > durable_wal_lsn` fails `40213` (`bool_output = true`).
- **`buffer-pool-clock-pro-pin-wal-and-unset-policy`:** `BufferPoolConfig` with `replacement: .unset` fails `int_output = 40201`; `BufferPool(cap = when.int_limit = 2, .write_through, .clock_pro)` rejects pinning page 3 while all frames are pinned (`40207`, `.unavailable`, preserving `text_output = "cp_p1"`), rejects dirty `.write_through` unpin above `durable_wal_lsn` (`int_secondary = 40213`), evicts an unpinned frame while keeping the remaining pinned frame resident (`bool_output = true`), and achieves strictly higher hit count than Clock on a cyclic scan trace at equal memory (`bool_secondary = true`).

### `storage-journal`

- **`journal-append-monotonic-seq-and-read`:** append `when.samples = ["ev1", "ev2", "ev3"]` under `.buffered_write` -> `bool_output = meta.synced == false`, `sync()` sets `int_secondary = synced_seq == 3`, `int_output = last_seq == 3`, `bool_secondary = true`, and `read_seq` round-trips `items = ["ev1", "ev2", "ev3"]`.
- **`journal-unset-policy-rejected`:** `JournalConfig` with `.unset` recovery fails `40101` (`.invalid_input`).
- **`journal-zero-value-rejected`:** zero-value `Journal{}.append` fails `40102` (`.invalid_input`).
- **`journal-max-bytes-limit-atomic`:** `max_total_bytes = when.int_limit = 128` fits `JRHD` (40B) + 2 framed 4-byte records (`40 + 2*40 = 120B`); 3rd append fails `40104` (`.limit_exceeded`) atomically leaving `int_output = 2` and intact `items = ["aaaa", "bbbb"]`.
- **`journal-torn-tail-strict-fail`:** append 2 records + injected torn tail (`when.int_arg = 12` bytes); reopen under `.strict_fail` fails `40106` (`.corrupt`).
- **`journal-torn-tail-truncate-recovers-prefix`:** append 2 records + injected torn tail (`when.int_arg = 12` bytes); reopen under `.truncate_corrupt_tail` recovers `int_output = valid_records (2)`, `int_secondary = last_seq (2)`, `bool_output = had_corrupt_tail (true)`, and exact `items = ["ev1", "ev2"]`.
- **`journal-mid-log-and-interior-len-corruption-fails`:** corrupt record 1 payload AND separately corrupt record 1 `payload_len` past EOF (`bool_output = true` both fail); reopen under `.truncate_corrupt_tail` STILL fails `40106` (`.corrupt`).
- **`journal-replay-cursor-stops-on-corrupt-record`:** corrupt record 2 on backing bytes; `ReplayCursor.next(&ctx, mut j)` yields record 1 (`int_output = 1`, `text_output = "ev1"`), then fails `40106` (`.corrupt`) instead of returning `false`.
- **`journal-snapshot-encode-tamper-and-misalign`:** persist snapshot `when.text_arg = "snap-state-v3"` at `int_output = 3`, verify via `latest_snapshot()` (`text_output = "snap-state-v3"`), verify misaligned snapshot fails `int_secondary = 40111`, encode snapshot to bytes, flip 1 byte, and `decode_snapshot` fails `40106` (`.corrupt`).
- **`journal-compact-reopen-preserves-snapshot-suffix-and-next-seq`:** `compact_before(3)` without snapshot fails `int_output = 40111`; persist snapshot `when.text_arg = "snap2"` at seq 2, append `ev3, ev4`, call `compact_before(when.int_arg = 3)`, reopen from exported bytes, verify `latest_snapshot()` returns `text_output = "snap2"`, append `ev5` (gets `int_secondary = seq 5`, never resetting to 1), and replay yields `items = ["ev3", "ev4", "ev5"]`.

### `storage-wal`

- **`wal-lsn-monotonic-and-durable-watermark`:** append `tx_begin`, `page_write`, `tx_commit` under `.buffered_write` -> `int_output = last_lsn (3)`, `int_secondary = pre_flush_durable_lsn (0)`, `flush_to(3)` advances `int_tertiary = durable_lsn (3)`.
- **`wal-before-page-flush-and-page-lock-enforced`:** active tx2 trying `append_page_write` on page locked by active tx1 fails `int_output = 40313` (`err_page_locked`); `verify_page_flush_allowed(lsn=3)` when `durable_lsn == 1` fails `40307` (`.conflict`); after `flush_to(3)` succeeds (`bool_output = true`).
- **`wal-recovery-aries-redo-committed-undo-loser-with-clr`:** tx1 writes `when.text_arg = "after1"` on page 1 and commits (`int_output = 1` committed); tx2 writes `"loser2"` over `when.text_extra = "before2"` on page 2 without commit (`int_secondary = 1` aborted with CLR); `recover(&ctx, mut w, mut pg)` restores `items = ["after1", "before2"]` (`bool_output`, `bool_secondary` verify LSN & CLR written).
- **`wal-recovery-idempotent-on-repeat`:** run `recover` twice consecutively -> second pass has `int_output = redo_applied (0)` and `int_secondary = undo_applied (0)`, `bool_output = true`, and pages remain `items = ["after1", "before2"]`.
- **`wal-recovery-torn-tail-truncate-and-mid-corrupt-fail`:** torn WAL tail under `.truncate_corrupt_tail` recovers valid prefix (`bool_output = true`), while mid-WAL header/payload corruption fails `40304` (`.corrupt`).
- **`wal-checkpoint-unsafe-active-tx-and-dirty-page-rejected`:** active uncommitted tx starting at LSN 2 rejects `checkpoint(..., target=3, min_dirty=0)` with `40306`; committed tx with dirty page `min_dirty_page_lsn = 2` rejects `checkpoint(..., target=3, min_dirty=2)` with `int_output = 40306` leaving `int_secondary = checkpoint_lsn (0)` and WAL records intact.
- **`wal-checkpoint-safe-preserves-next-lsn-and-recovery`:** committed tx1 applied & synced to pager; `checkpoint(&ctx, mut pg, durable_lsn, 0)` succeeds (`bool_output = true`), next append receives strictly greater LSN (`bool_secondary = true`), and reopen recovers `text_output = "after1"`.
- **`wal-commit-group-batch-durable-and-tier-mismatch`:** creating `.fsync_data` `CommitGroup` on `.buffered_write` WAL fails `int_secondary = 40301`; valid `CommitGroup` enqueues `when.int_limit = 3` active txs and `flush` marks all `int_output = 3` tickets `.durable` (`bool_output = true`).
- **`wal-commit-group-sync-fault-marks-uncertain-not-durable`:** inject `io_sync_error` on WAL; `CommitGroup.flush` fails `40308` (`.unavailable`), `int_output = 0` tickets durable, and all 3 tickets report `TicketStatus.uncertain` (`bool_output = true`).
- **`wal-zero-value-and-unset-policy-rejected`:** zero-value `Wal{}.append_begin(1)` fails `40302` (`.invalid_input`) and `WalConfig` with `.unset` recovery fails `int_output = 40301`.

### `storage-index`

- **`btree-insert-duplicate-rejected-atomically`:** `insert(when.text_arg="k1", when.text_extra="v1")`, duplicate `insert("k1", "v2")` fails `40410` (`.conflict`) atomically keeping `int_output = len (1)` and `text_output = "v1"`.
- **`btree-put-range-order-and-fresh-pager-reopen`:** insert `when.int_limit = 12` keys out of order across splits, export raw pager bytes into a **fresh `Pager`**, reopen `open_bplus_tree(mut fresh_pg, meta_id, cfg)`, and scan `['k02', 'k08')` via lazy `RangeCursor.next(mut fresh_pg)` -> `int_output = 6`, `items = ["k02=v02", ..., "k07=v07"]`.
- **`btree-corrupt-page-and-cow-split-interrupt-atomic`:** interrupt a CoW split via injected write fault -> reopening from pager yields 100% intact pre-split tree (`bool_output = true`); flipping 1 byte in a leaf page causes `get` to fail `40406` (`.corrupt`).
- **`btree-invalid-range-and-zero-value-rejected`:** `range(start > end)` fails `40405` (`.invalid_input`) and zero-value `BPlusTree{}.get` fails `int_output = 40402`.
- **`manifest-atomic-publish-strict-v-plus-one`:** publish v1 (`[1, 2]`), v2 (`[2, 3]`), then re-publishing v2 (or skipping to v4) fails `40407` (`.conflict`) preserving `int_output = 2` and `Manifest.current()` table IDs `items = [2, 3]`.
- **`manifest-invalid-table-reference-preserves-prior-tables`:** after v1 (`[1, 2]`), publishing v2 referencing `when.int_arg = 99` fails `40407` (`.conflict`) preserving `int_output = 1` and `Manifest.current()` table IDs `items = [1, 2]`.
- **`manifest-corrupt-checksum-rejected-on-reopen`:** flip 1 byte in serialized SMNF bytes -> `open_manifest_memory_from_bytes` fails `40406` (`.corrupt`).
- **`lsm-tombstone-hides-older-run-and-merges-runs`:** put `when.text_arg = "a" -> "1"`, flush run 1, delete `"a"`, flush run 2; live `get("a")` absent (`bool_output = false`); compact merges `int_output = runs_merged (2)` runs down to `int_secondary = run_count (1)` while preserving tombstone for an active older snapshot (`bool_secondary = true`).
- **`lsm-snapshot-preserved-across-overwrite-delete-and-compact`:** put `when.text_arg = "x" -> when.text_extra ("v1")`, pin `snap`, overwrite `"v2"`, delete `"x"`, flush and compact (`int_output = runs_merged >= 2`) -> `get_at(snap, "x")` returns `text_output = "v1"` while live `get("x")` is absent (`bool_output = false`).
- **`lsm-compaction-budget-exceeded-rejected-atomically`:** with 2 flushed runs, `compact(finite_limit(when.int_limit = 1))` fails `40408` (`.limit_exceeded`) atomically leaving `int_output = run_count (2)` and all keys readable (`bool_output = true`).
- **`lsm-blocked-bloom-v2-zero-fn-tombstone-and-unset-rejected`:** `LsmConfig` with `bloom_policy: .unset` fails `40401` (`.invalid_input`); with `BloomPolicy.blocked_64b` (`when.int_input = 10` bpk), tombstone for `when.text_arg ("alpha")` shadows older `"v1"` live (`bool_output = false`) while `get_at(snap)` reads `text_output = "v1"`, all 16 present keys suffer `int_output = 0` false negatives, and absent probes record `bloom_bytes > 0 && bloom_rejects > 0` (`bool_secondary = true`).
- **`btree-prefix-v2-restart-seek-compat-and-corrupt-rejected`:** `LeafEncoding.prefix_v2` with `leaf_restart_interval = 0` fails `int_output = 40401`; inserting `when.int_limit = 60` shared-prefix keys with `restart_interval = when.int_input (8)` allocates strictly fewer pages than v1 with exact lookup parity (`bool_output = true`), yields `int_secondary = 60` rows via `RangeCursor`, reopens v1 trees under v2 config (`bool_secondary = true`), and rejects a corrupted v2 leaf page with `40406` (`.corrupt`).
- **`lsm-leveled-compaction-tombstone-safety-and-budget-rejected`:** invalid `.leveled` config (`target_run_bytes: 0`) fails `int_output = 40401`; under `.leveled` compaction with runs in L2, deleting `when.text_arg ("k00")` in L0 rejects tiny finite budget `when.int_limit (1)` with `40408` (`.limit_exceeded`), and draining L0->L1 preserves the tombstone against uncompacted L2 (`bool_secondary = true`) so `"k00"` remains deleted (`bool_output = false`).

### `storage-mvcc`

- **`version-visibility-predicate-strict`:** check 4 cases (`int_output = 4`): uncommitted (`false`), aborted (`false`), committed `ts > read_ts` (`false`, `bool_secondary`), committed `0 < ts <= read_ts` (`true`, `bool_output`).
- **`mvcc-snapshot-isolation-vs-read-committed`:** commit `k = when.text_arg ("v1")`, open `si_tx (.snapshot_isolation)` and `rc_tx (.read_committed)`, commit `k = when.text_extra ("v2")` in tx3 -> `si_tx` reads `"v1"`, `rc_tx` reads `"v2"` (`text_output = "v1|v2"`, `bool_output = true`).
- **`mvcc-first-committer-wins-write-conflict-atomic`:** tx1 and tx2 both start at `read_ts = 1`; tx1 commits `k1=a, k2=b`; tx2 writes `k3=c, k1=x` and commits -> fails `40504` (`.conflict`) atomically keeping `k1 == "a"` (`text_output = "a"`), `k3` absent (`bool_output = false`), and insert/delete/reinsert conflict also caught (`bool_secondary = true`).
- **`mvcc-disjoint-concurrent-writes-both-commit-and-visible`:** tx1 writes `k1=v1`, tx2 writes `k2=v2` from same `read_ts` -> commit timestamps `int_output = 1`, `int_secondary = 2`, and fresh snapshot reads `items = ["v1", "v2"]`.
- **`mvcc-two-phase-prepare-abort-and-publish`:** `prepare_commit` + `abort_prepared` leaves key invisible (`bool_output = false`); second tx `prepare_commit` + `publish_prepared` makes `text_output = "published"` visible (`bool_secondary = true`).
- **`mvcc-destroy-only-tx-unpins-slot-and-horizon`:** with `max_active_txs = 1`, `begin` -> `tx.destroy()` without `rollback()` -> `active_pin_count == 0` (`int_output = 0`) and a new `begin` succeeds cleanly (`bool_output = true`).
- **`mvcc-vacuum-three-positions-around-delete`:** pin `snap_zero` at `ts = 0` (`int_output = oldest_active_pin = 0`, verifying no u64 underflow!), commit `k=v1` (ts=1), pin `snap_before` (ts=1), delete `k` (ts=2), pin `snap_at` (ts=2), commit unrelated `k2` (ts=3), pin `snap_after` (ts=3); call `vacuum(3)` -> `snap_before` still reads `text_output = "v1"`, `snap_at` reads absent (`bool_output = false`), `snap_after` reads absent (`bool_secondary = false`).
- **`mvcc-vacuum-reclaims-after-snapshot-close`:** write `k=v1, v2, v3` with `snap1` pinned at `ts=1`, close `snap1`, call `vacuum(3)` -> `int_output = reclaimed_versions (2)`, `int_secondary = remaining_versions (1)`, and `k` reads `text_output = "v3"`.
- **`mvcc-cross-store-and-closed-snapshot-rejected`:** cross-store snapshot fails `40506` (`.invalid_input`) and closed snapshot fails `40506` (`bool_output = true`).
- **`mvcc-zero-value-and-unset-policy-rejected`:** zero-value `MvccStore{}.snapshot()` fails `40502` (`.invalid_input`) and `MvccConfig` with `.unset` conflict policy fails `int_output = 40501`.

### `storage-core`

- **`store-tx-commit-and-rollback-atomic`:** tx1 commits `k1=v1` (`int_output = commit_ts (1)`); tx2 puts `k2=v2` and rolls back -> `k1` reads `text_output = "v1"`, `k2` absent (`bool_output = false`).
- **`store-nested-savepoint-rollback-and-scope`:** tx puts `a=1`, pushes `sp1`, puts `b=2`, pushes `sp2`, puts `c=3`, `rollback_to(sp1)` -> `a == "1"` (`text_output = "1"`), `b`/`c` absent (`bool_output = false`), cross-store savepoint rejected (`bool_secondary = true`), and popped `rollback_to(sp2)` fails `40007` (`.invalid_input`).
- **`store-read-only-tx-rejects-write-atomically`:** `.read_only` tx calling `put("k", "v")` fails `40005` (`.invalid_input`) and subsequent `get("k")` confirms key was NOT staged (`bool_output = false`).
- **`store-write-conflict-atomic-zero-wal-commit`:** two concurrent `.snapshot_isolation` transactions update `k`; tx1 commits `w1`, tx2 stages `k2=ghost, k=w2` and commits -> fails `40006` (`.conflict`) with `k == "w1"` (`text_output = "w1"`) and `k2` absent even after reopen (`bool_output = false`, proving 0 WAL commit leaked!).
- **`store-disk-full-commit-atomic`:** seed `k0="seed"`, inject `disk_full` on WAL before tx2 commit (`k1="nope"`) -> commit fails `40008` (`.limit_exceeded`), `k0` remains `text_output = "seed"`, and `k1` absent (`bool_output = false`).
- **`store-fallible-cursor-clean-eof-and-mid-scan-error`:** first scan of `a=1, b=2, c=3` yields `items = ["a=1", "b=2", "c=3"]` and clean EOF `(Row{}, false)` (`bool_output = true`); second scan yields row 1, then `store.close()` runs -> next `cur.next()` fails `40003` (`.closed`) rather than returning `false`.
- **`store-checkpoint-crash-reopen-and-monotonic-ts`:** commit `k1="committed_val"`, run `checkpoint(&ctx)`, stage uncommitted tx2 + torn WAL tail, export images without graceful close, reopen via `open_memory_from_images` under `.truncate_corrupt_tail` -> `k1 == "committed_val"` (`text_output`), uncommitted `k2` absent (`bool_output = false`), post-reopen commit `k3="post_reopen"` receives strictly higher timestamp (`bool_secondary = true`), and scan returns `items = ["k1=committed_val", "k3=post_reopen"]`.
- **`store-canceled-context-rejected`:** `store.begin(&canceled_ctx, opts)` fails `40011` (`.canceled`).
- **`store-closed-store-rejects-tx-safely`:** closing `Store` while `Transaction` is open causes `tx.commit()` to fail `40003` (`.closed`) with clean `tx.destroy()`.
- **`store-zero-value-and-unset-policy-rejected`:** zero-value `Store{}.begin(...)` fails `40002` (`.invalid_input`) and `StoreConfig` with `.unset` durability fails `int_output = 40001`.
