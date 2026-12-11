# Security Policy

## Supported Versions

| Version | Supported |
| --- | --- |
| `0.1.x` | Yes |

## Reporting a Vulnerability

Do not disclose vulnerabilities in public issues, discussions, or pull requests.
Use one of these private channels:

1. [GitHub Private Vulnerability Reporting](https://github.com/radoxv/storage/security/advisories/new).
2. Email `rad-ox@users.noreply.github.com` with `[SECURITY] storage` in the subject.

Include the affected version, OS and architecture, V version (`v version`),
a minimal reproduction, and the impact and conditions needed to trigger it.
Sanitize storage files, WAL dumps, and logs before sharing.

## Security Model and Verification

- **Minimal acyclic dependencies.** All 6 modules depend exclusively on
  `radoxv/base`, `radoxv/memory`, `radoxv/kernels` (confined to `storage.pages`),
  `radoxv/collections`, `radoxv/codec`, `radoxv/tasks`, pinned V 0.5.3 `vlib`,
  and platform OS file/sync ABIs, enforced by `python3 tools/check_imports.py`.
- **Fail-closed defaults and policy separation.** Zero values (`Struct{}`,
  `.unset`), invalid page sizes, corrupt CRC32C checksums, swapped page IDs,
  torn mid-log records, WAL ordering violations, unsafe checkpoints, invalid
  manifest references, stale/cross-store snapshots, and write conflicts fail
  closed rather than falling back to hidden defaults.
- **Integrity vs cryptographic authentication.** Castagnoli CRC32C detects
  accidental bit flips, torn writes, and storage corruption; it is **not** a
  cryptographic MAC and does not defend against an active attacker who can
  modify storage files and recompute checksums.
- **Manual-memory and concurrency safety.** `make lsan` compiles and runs every
  module test suite and example under `-gc none` with ASan, LSan, and UBSan
  (`0` leaks), `make tsan` checks concurrent MVCC, WAL group-commit, and Store
  suites under GCC ThreadSanitizer (`0` data races), and `vlint` enforces the
  schema v2 policy in [`vlint.toml`](../vlint.toml).
- **Offline verification.** The Makefile exports
  `V_C_ERROR_BUG_REPORT_DISABLED=1` so V compiler checks do not send compile
  snippets externally. `make bridge-provenance` checks the vendored MIT DRIFT V
  bridge against `tools/drift/bridges/drift_v/PROVENANCE.sha256`.

See the [release checklist](../docs/release.md) and
[governance guide](../docs/governance.md) for repository controls.
