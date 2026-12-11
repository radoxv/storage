# Verification Strategy — `radoxv/storage`

Verification separates native tests, deterministic crash/corruption fault
injection, Linux `-gc none` ASan/LSan/UBSan checks, ThreadSanitizer concurrency
checks, static policy linting (`vlint`), documentation and import audits,
external consumer probes, Windows cross-check, and owner-controlled DRIFT gates.

## Verification Gates

| Command | Scope | Pass criterion |
|---|---|---|
| `make check-imports` (`python3 tools/check_imports.py`) | All production `.v` files across root, 5 submodules, and `examples/` | 0 import cycles, 0 bare submodule imports, 0 forbidden prefixes (`flow`, `query`, `check`, `bench`, `wire`, `security`, `syncdata`, `search`, `state`, `ai`, `drift_v`), `kernels.{bits,bytes}` confined strictly to `storage.pages`, strictly allow-listed `base`/`memory`/`collections`/`codec`/`tasks`/`vlib` |
| `make check-docs` | Version parity, Markdown links, DRIFT contract/case counts, module doc coverage, and README Quick Start | Documentation checks pass and Quick Start compiles with `-W -gc none -check` |
| `make ext-probe` | External `VMODULES` consumer importing `storage` and all 5 submodules | Compiles and **executes** cleanly under both default GC and `-gc none` + ASan/LSan/UBSan (`0` leaks) |
| `make fmt` | Root `*.v`, 5 submodules, `examples/` | 0 formatting diffs (`v fmt -verify`) |
| `make vet` | Per-file `v vet` across **all** `.v` files including `*_test.v` | 0 diagnostics (empty stdout/stderr) |
| `make test` (`python3 tools/test.py`) | Every `*_test.v` + `examples/**/main.v` (GC default) | All unit, negative, corruption, crash-replay, law, and example tests pass |
| `make lsan` | Every `*_test.v` and `examples/*/main.v` compiled under `-gc none` with GCC ASan/LSan/UBSan | **0 leaks** (`LSAN_OPTIONS=exitcode=23`), 0 ASan/UBSan/UAF/OOB findings |
| `make tsan` | `mvcc/{mvcc_test,mvcc_laws_test}.v`, `wal/{wal_test,wal_laws_test}.v`, `storage_test.v`, `storage_laws_test.v` under `-gc none` with GCC ThreadSanitizer and `setarch -R` | 0 data races reported |
| `make lint` | Complete schema v2 policy in `vlint.toml` (`version = 2`, `gc_none = true`, `v_version = "0.5.3"`) | 0 errors and **0 warnings** |
| `make drift-check` | `.drift/` config, profile, and 6 module contracts | `drift check .drift` passes with 0 findings |
| `make drift-gate` | Local development DRIFT gate (`bridge-provenance` + `tools/drift/tests/` + contract mutants) | All 6 contracts `verified` and mutants `killed` (owner approval required before green status) |
| `make bridge-provenance` | `tools/drift/bridges/drift_v/PROVENANCE.sha256` | All vendored bridge SHA-256 digests match |

## Test Categories Required per Module

Every module ships both focused unit/boundary/negative/fault tests
(`<module>_test.v`) and mathematical law / stateful model tests
(`<module>_laws_test.v`):

1. **Boundary & negative inputs:** zero values (`Struct{}`), `.unset` policy
   enums, invalid page sizes, `PageId{0}`, out-of-range offsets/LSNs, invalid
   savepoints, cross-store snapshots, canceled/expired contexts, and overflow.
2. **Corruption & torn-write fault injection:** single-bit flips in headers,
   IDs, payloads, and CRC32C trailers; swapped page frames; torn tail records
   at every framing boundary; mid-log corruption under both `.strict_fail` and
   `.truncate_corrupt_tail`; injected `disk_full` and `io_sync_error`.
3. **Crash-replay & idempotency:** close-and-reopen file persistence tests for
   `Pager`, `Journal`, `Wal`, `BPlusTree`, `Manifest`, `LsmTree`, and `Store`;
   repeated WAL recovery proving `recover(recover(S)) == recover(S)`.
4. **Independent oracles & state-aware model testing:** fixed-seed stateful
   sequences verified against plain independent reference models, printing the
   seed on failure.
5. **Concurrency (`make tsan`):** multi-threaded MVCC readers/writers/vacuum,
   concurrent `CommitGroup` group commits, and concurrent `Store` transactions.
6. **Memory & descriptor safety (`make lsan`):** 0 leaked heap bytes and clean
   OS fd/handle cleanup across both normal and error/fault paths under `-gc none`.

## Claim Boundaries

- Fixed-seed model tests and fault injection are fast falsification, not formal
  machine-checked proofs.
- File durability tests verify OS flush calls (`fsync`/`fdatasync`/
  `FlushFileBuffers`) and crash-prefix recovery; they cannot certify physical
  power-loss immunity against non-compliant storage hardware or volatile disk
  write-back caches.
- Ordinary CI is not the protected DRIFT release gate; see `docs/governance.md`
  and `docs/evidence.md`.
