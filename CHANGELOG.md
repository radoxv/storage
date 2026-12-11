# Changelog

All notable changes to `radoxv/storage` are documented in this file.

## [Unreleased]

- Establish repository structure, acyclic Phase-03 import DAG (`radoxv/base`,
  `radoxv/memory`, `radoxv/kernels` confined to `storage.pages`,
  `radoxv/collections`, `radoxv/codec`, `radoxv/tasks`), `vlint.toml` schema
  v2 policy (66 rules), architecture/lifetime/law specifications, and 6 draft
  DRIFT 0.3 behavioural contracts (60 cases) across `storage`,
  `storage.journal`, `storage.pages`, `storage.wal`, `storage.index`, and
  `storage.mvcc`.
- Implement all 6 storage modules with full unit, negative, boundary,
  corruption, torn-write, crash-replay, concurrency, and fixed-seed law suites
  plus DRIFT bridge harnesses and the end-to-end `examples/basic` tour:
  - `storage.pages`: `STPG` checksummed pages via `codec.Writer`/`Reader` and
    `kernels.bits.crc32c*`, `FreePageMap`, `Pager` (POSIX/Windows/memory +
    `FaultSpec` + `inspect_file_mapped`), Clock `BufferPool` with unique
    per-pin `FrameHandle` tokens and WAL-ordered eviction/write-through.
  - `storage.journal`: `JRHD`/`JRNL`/`JSNP` header-protected framing, honest
    append-vs-fsync durability, prefix crash recovery with interior-corruption
    checks, persistent aligned snapshots, atomic compaction, and `tasks.byteio`
    export.
  - `storage.wal`: `WLHD`/`SWAL` 72-byte `u32`-length framing, strict 2PL page
    locks, 3-phase ARIES repeat-history redo + forced-CLR undo (with torn-page
    repair and explicit-abort undo), safe active-tx/dirty-page checkpointing,
    and WAL-instance-bound thread-safe `CommitGroup`.
  - `storage.index`: CoW page-backed `BPlusTree` with dual-slot metadata and
    lazy generation-checked `RangeCursor`, atomic `SMNF` `Manifest`, and
    memory/directory-backed `LsmTree` (`LSST` runs, exclusive lock, budgeted
    snapshot/tombstone-preserving compaction).
  - `storage.mvcc`: `Version`, `VersionChain`, thread-safe `MvccStore` with
    distinct `.read_committed` vs `.snapshot_isolation`, two-phase
    `prepare_commit`/`publish_prepared`/`abort_prepared` with out-of-order
    visibility watermark, ref-counted `MvccTx.destroy()` unpinning, and exact
    3-position `vacuum`.
  - `storage`: embedded transactional KV `Store` with crash-safe kernel
    `store.lock`, dual-slot `STSB` superblock, single-sync two-phase
    WAL-before-MVCC `commit` with post-commit sync fencing, store-scoped nested
    `Savepoint`s preserving conflict baselines, bounded fallible `Cursor`, and
    coalesced crash recovery with `BPlusTree` checkpoint reclamation.
