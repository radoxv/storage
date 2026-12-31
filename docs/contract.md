# Behaviour Contracts and DRIFT Assurance — `radoxv/storage`

DRIFT schema `0.3` is the sole authoritative source for approved behavioural
contracts (pins in `tools/drift/cli-version` and `tools/drift/revision`).
`README.md` and `docs/modules/*.md` explain the API; they never override
approved contracts. Approval status is recorded in each contract; verify the
current contract set and proof via `make drift-gate`.

## Contract Plan (7 Contracts / 72 Cases)

All contracts use the typed `storage-api@1` profile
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
| `.drift/contracts/storage-journal.toml` | `storage.journal` | `journal/*.v` | 14 |
| `.drift/contracts/storage-pages.toml` | `storage.pages` | `pages/*.v` | 11 |
| `.drift/contracts/storage-wal.toml` | `storage.wal` | `wal/*.v` | 10 |
| `.drift/contracts/storage-index.toml` | `storage.index` | `index/*.v` | 13 |
| `.drift/contracts/storage-mvcc.toml` | `storage.mvcc` | `mvcc/*.v` | 10 |
| `.drift/contracts/storage-recovery-audit.toml` | Recovery and audit across `storage`, `storage.mvcc`, `storage.pages`, `storage.wal`, and `storage.journal` | Feature files and scoped symbols | 4 |

## Case Definitions

Individual case scenarios, inputs, and expected observations live exclusively in
`.drift/contracts/*.toml` and are verified via `make drift-check` and
`make drift-gate`. They are intentionally not duplicated in Markdown to avoid drift.
