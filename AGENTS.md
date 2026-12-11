# AGENTS.md — radoxv/storage

Explicit-lifetime V 0.5.3 storage engine library (pin: `tools/v-commit`).
Support default GC and `-gc none`. `storage.v` is the root module; `journal`,
`pages`, `wal`, `index`, and `mvcc` are submodules.

## Read only what the change needs

1. Start with `README.md`, the target module, and its nearby tests. When DRIFT
   is active, query `drift recall query` to locate the relevant seam. Do not
   bulk-read `docs/` or all contracts.
2. Public API → `docs/api-design.md` and `docs/modules/<module>.md`.
3. Manual memory (`-gc none`), concurrency, or durability → `docs/ownership-lifetime.md`.
4. Covered behaviour → only the affected `.drift/contracts/storage-<module>.toml`
   (`storage-core.toml` for root) and `docs/contract.md`.
5. V compiler or `vlib` bugs → follow the [upstream V guide](https://github.com/radoxv/.github/blob/main/docs/upstream-v.md).

## Hard invariants

- Keep imports acyclic: `radoxv/base`, `radoxv/memory`, `radoxv/kernels`
  (confined strictly to Layer-0 `storage.pages`), `radoxv/collections`,
  `radoxv/codec`, and `radoxv/tasks` are the **only** external runtime
  dependencies; `flow`, `query`, `check`, `bench`, `wire`, `security`,
  `syncdata`, `search`, `state`, `ai`, and `drift_v` are forbidden in
  production. Always use qualified imports (`storage.pages`, `storage.wal`,
  etc.). Run `make check-imports`.
- Fail closed on `.unset` policies, zero values, out-of-bounds inputs, corrupt
  checksums, torn mid-log records, double frees, WAL ordering violations, unsafe
  checkpoints, invalid manifest references, stale/cross-store snapshots, and
  write conflicts; never partially mutate observable state on rejection.
- Keep durability claims honest: `append`/`write` never imply `fsync`, and OS
  `fsync`/`FlushFileBuffers` boundaries never promise immunity against lying
  storage controller caches.
- Keep unsafe code and OS FFI confined, and document lifetimes. Under `-gc none`,
  make `close()`/`destroy()` strictly idempotent on all owning types, release
  caught `IError` with `errors.destroy_error(err)`, isolate narrow-scalar Result
  unwraps from functions owning stack structs, and avoid fixed-size array fields
  in generic structs. Set `V_C_ERROR_BUG_REPORT_DISABLED=1` for V checks.
- Never weaken checks or oracles. Preserve negative, corruption, torn-write,
  crash-replay, and failing-seed tests; report missing or blocked evidence.
  Never fabricate observations, edit trust roots/workflows without explicit
  owner approval, or run `drift approve` on the owner's behalf.
- Update `CHANGELOG.md` under `## [Unreleased]` or use the `skip-changelog`
  label. On green code PRs, consider a
  [Countergreen](https://github.com/rad-ox/countergreen) test-adequacy review
  before merge and an [Assertide](https://github.com/rad-ox/assertide)
  evidence-bound check on completion/release handoffs.

## Verify

- Targeted: `make check-imports`, `make check-docs`, `make ext-probe`,
  `make fmt`, `make vet`, `make test`, `make lsan`, `make tsan`, `make lint`.
- Full: `make check` runs all checks plus `drift-check`, `drift-gate`, and
  `bridge-provenance`. Report exactly what passed, failed, or was not run.
