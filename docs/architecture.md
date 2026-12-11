# Architecture and Acyclic Import DAG — `radoxv/storage`

`radoxv/storage` sits in **Phase 03 (Core / Infrastructure)** of the V6
industrial ecosystem DAG. It provides six composable, explicit-lifetime storage
surfaces built over the published upstream stack — `radoxv/base`,
`radoxv/memory`, `radoxv/kernels` (confined strictly to Layer-0 `storage.pages`),
`radoxv/collections`, `radoxv/codec`, and `radoxv/tasks` — plus pinned V 0.5.3
`vlib` and OS file/sync ABIs, with zero external C database libraries and a
strictly acyclic import DAG.

## 1. Repository Layout & Surface Mapping

Root-level V module layout (`v.mod` with `name: 'storage'` at repository root
alongside `storage.v` and five submodule directories) guarantees identical
import paths (`import storage`, `import storage.journal`,
`import storage.pages`, `import storage.wal`, `import storage.index`,
`import storage.mvcc`) inside the repository and from external `VMODULES`
consumers (verified by `make ext-probe`).

```text
storage.v                       # Layer 3: root module `storage` (Store, Transaction, Savepoint, Cursor, version)
journal/                        # Layer 1: `storage.journal` (Journal, Record, Snapshot, ReplayCursor, compaction)
pages/                          # Layer 0: `storage.pages` (PageId, Page, Pager, BufferPool, FreePageMap, crc32c, FaultSpec)
wal/                            # Layer 1: `storage.wal` (V6 `storage.log`: Wal, Lsn, Recovery, Checkpoint, CommitGroup)
index/                          # Layer 1: `storage.index` (BPlusTree, RangeCursor, Manifest, LsmTree)
mvcc/                           # Layer 2: `storage.mvcc` (Version, Snapshot, VersionChain, MvccStore, Vacuum)
docs/
  architecture.md               # This document
  api-design.md                 # Design Standard 0.2 rules and API review checklist
  ownership-lifetime.md         # GC default & -gc none ownership, FFI/fd lifetimes, concurrency, error atomicity
  laws.md                       # Mathematical laws and independent oracles per module
  contract.md                   # DRIFT 0.3 assurance boundary and 60-case scenario registry
  testing.md                    # Verification gates (unit, laws, crash/corruption, LSan, TSan, vlint, DRIFT)
  governance.md                 # Owner-controlled DRIFT governance activation
  evidence.md                   # Evidence capture and reproducibility
  release.md                    # Release and packaging checklist
  modules/                      # Per-module public API & invariant specs (6 files)
.drift/
  config.toml                   # Area configuration (owner approval required)
  profiles/storage-api@1.toml   # Typed domain profile
  contracts/storage-*.toml      # 6 behavioural contracts (10 cases each = 60 cases)
vlint.toml                      # Fail-closed schema v2 policy (gc_none = true, v_version = "0.5.3")
examples/basic/                 # Compilable runnable tour across all 6 surfaces
tools/                          # Dev-only scripts, tools/v-commit, and tools/drift/ (bridge, tests, runners)
```

## 2. Strictly Acyclic DAG (External & Internal)

Production runtime imports flow strictly downward and are audited by an
explicit per-module allow-list, bare-submodule rejection, and forbidden-prefix
list (`flow`, `query`, `check`, `bench`, `wire`, `security`, `syncdata`,
`search`, `state`, `ai`, `drift_v`, `cpu`, `data`, `geometry`) in
`python3 tools/check_imports.py` (`kernels.{bits,bytes}` is strictly confined
to Layer-0 `storage.pages` and forbidden in all other modules):

```text
radoxv/storage (Phase 03 — Core / Infra, Layer 3b):
  Layer 3:  storage          ──► storage.pages, storage.wal, storage.index, storage.mvcc,
                                 base.{errors,context,resources}, codec, memory, vlib:{os,sync,sync.stdatomic}
  Layer 2:  storage.mvcc     ──► base.{errors,context,resources}, memory, collections.{hash},
                                 vlib:{sync,sync.stdatomic}
  Layer 1:  storage.journal  ──► storage.pages, base.{errors,context,resources,clock}, codec, memory,
                                 tasks.byteio, vlib:{os,sync}
            storage.wal      ──► storage.pages, base.{errors,context,resources}, codec, memory,
                                 tasks.byteio, vlib:{os,sync,sync.stdatomic}
            storage.index    ──► storage.pages, base.{errors,context,resources}, codec, memory,
                                 collections.{bitset,tree}, vlib:{os}
  Layer 0:  storage.pages    ──► base.{errors,resources}, codec, kernels.{bits,bytes}, memory,
                                 memory.mapped, collections.{bitset,hash}, vlib:{os,sync,sync.stdatomic}

External runtime dependencies (zero cycles):
  radoxv/codec       (v0.1.1) ──► radoxv/kernels, radoxv/memory, radoxv/base
  radoxv/tasks       (v0.1.1) ──► radoxv/collections, radoxv/memory, radoxv/base
  radoxv/collections (v0.1.1) ──► radoxv/memory, radoxv/base
  radoxv/kernels     (v0.2.1) ──► radoxv/memory, radoxv/base
  radoxv/memory      (v0.1.0) ──► radoxv/base
  radoxv/base        (v0.2.2) ──► vlib only
```

### Runtime vs Dev Import Separation

| Relation kind | Modules / artifacts | Enters runtime DAG? |
|---|---|---|
| `runtime_import` | Edges shown above (`storage.*`, `base.*`, `codec`, `kernels.{bits,bytes}` [pages-only], `memory*`, `collections*`, `tasks.byteio`, `os`, `sync`, `sync.stdatomic`) | Yes |
| `test_import` | `*_test.v` and `*_laws_test.v` files across root and all 5 submodules | No (test build only) |
| `tool` | `tools/*.py`, `vlint`, `drift`, `tools/drift/bridges/drift_v` | No |
| `concept` | Design-level links (`storage -> SQLite provider`, `syncdata -> storage`, `query -> storage`) | No |

## 3. Disjoint Local Error Code Ranges

To keep numeric error discrimination unambiguous across the V6 stack
(`base` `1000..8999`, `memory` `10000..10999`, `collections`/`kernels`
`20000..21199`, `codec`/`tasks` `30000..30999`), `radoxv/storage` allocates
`40000..40599` (100 codes per module), always paired with canonical
`base.errors.Code` categories via `errors.new_literal(...)`:

| Module | Range | Spec |
| --- | --- | --- |
| `storage` | `40000..40099` | [docs/modules/storage.md](modules/storage.md) |
| `storage.journal` | `40100..40199` | [docs/modules/journal.md](modules/journal.md) |
| `storage.pages` | `40200..40299` | [docs/modules/pages.md](modules/pages.md) |
| `storage.wal` | `40300..40399` | [docs/modules/wal.md](modules/wal.md) |
| `storage.index` | `40400..40499` | [docs/modules/index.md](modules/index.md) |
| `storage.mvcc` | `40500..40599` | [docs/modules/mvcc.md](modules/mvcc.md) |

## 4. Key Architectural Decisions

### A. Why `storage.wal` Instead of `storage.log` (Zero `vlib/log` Shadowing)
The V6 Atlas labels the transactional write-ahead log surface `storage.log`.
Placing a top-level `log/` directory in `radoxv/storage` collides with V's
standard `vlib/log` module and triggers `build-submodule-vlib-conflict` in
`vlint`. Naming the directory `wal/` (`import storage.wal`, `module wal`)
matches the exact domain concept (`Wal`, `Recovery`, `Checkpoint`,
`CommitGroup`) while keeping `import log` conflict-free for every library file
and downstream consumer (analogous to `tasks.byteio` avoiding `vlib/io`).

### B. Upstream/Downstream Ecosystem Harmony & Progressive Dogfooding (Option C)
To keep the industrial V6 ecosystem cohesive with zero duplicated concepts:
1. **Single authoritative `codec.ChecksumPolicy`:** `storage` does **not**
   define a parallel `ChecksumMode` enum; every storage config accepts
   `codec.ChecksumPolicy` (`.unset`, `.crc32c`, `.none_checksum`), and on-disk
   headers/frames (`STPG`, `JRHD`/`JRNL`/`JSNP`, `WLHD`/`SWAL`, `SMNF`/`LSST`,
   `STSB`, `KVTX`) reuse `codec.Writer` and `codec.Reader` directly.
2. **Layer-0 confined `kernels.{bits,bytes}`:** Because `radoxv/codec` (`v0.1.1`)
   already depends on Layer-2 `radoxv/kernels` (`v0.2.1`), `storage.pages`
   (Layer 0) delegates `crc32c` / `crc32c_init` / `crc32c_update` /
   `crc32c_finalize` directly to `kernels.bits` (hardware SSE4.2 with verified
   portable table fallback) and `equal_bytes` to `kernels.bytes`, while
   `tools/check_imports.py` forbids `kernels` imports in Layers 1–3 (`journal`,
   `wal`, `index`, `mvcc`, `storage`).
3. **Explicit manifest parity:** Both `v.mod` and `.github/workflows/ci.yml`
   (`v_deps`) declare all 6 upstream repositories explicitly with zero hidden
   transitive dependencies and zero cycles.

### C. Pure-V Embedded Transactional Engine (Zero External C Database Libraries)
`storage.Store` composes `storage.pages`, `storage.wal`, `storage.index`, and
`storage.mvcc` into a self-contained pure-V transactional KV engine with
deterministic fault injection (disk-full, torn writes, checksum flips, I/O
errors), crash recovery, Snapshot Isolation, nested savepoints, and fallible
cursors. It avoids linking external C database libraries such as `libsqlite3`
so builds stay portable across Linux and Windows and run cleanly under GCC
ASan/LSan/UBSan and ThreadSanitizer. Any future SQLite FFI adapter belongs in a
separate optional provider package per Design Standard 0.2 Section 08.

### D. Single-Owner `Pager` + Non-Aliasing `BufferPool` (`pager_id` Binding)
Under V 0.5.3 `-gc none`, capturing `&Pager` inside `BufferPool` risks
`memdup` heap promotion or dangling pointers when `Pager` lives on a caller's
stack. `BufferPool` instead records only the originating `Pager`'s process-unique
non-zero `pager_id` and `page_size` at construction and receives `mut pager`
explicitly on I/O methods (`pin`, `pin_checked`, `flush_page`, `flush_all`),
rejecting cross-pager mismatches fail-closed with `err_invalid_config`.

### E. Honest Durability & Fault-Injection Architecture
Both file-backed and memory-backed backends share the exact same binary framing,
CRC32C verification, and `FaultSpec` injection path (`disk_full`, `torn_write`,
`io_read_error`, `io_write_error`, `io_sync_error`, `corrupt_byte`). This lets
crash-recovery and corruption tests exercise identical byte-level failure
scenarios deterministically in memory and on real OS files.
