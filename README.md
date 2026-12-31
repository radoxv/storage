# storage

[![CI](https://img.shields.io/github/actions/workflow/status/radoxv/storage/ci.yml?branch=main&label=CI&style=flat-square)](https://github.com/radoxv/storage/actions/workflows/ci.yml)
![V 0.5.3](https://img.shields.io/badge/V-0.5.3-5D87BF?style=flat-square)
[![License: MIT](https://img.shields.io/badge/license-MIT-455A64?style=flat-square)](LICENSE)
[![Sponsor](https://img.shields.io/badge/sponsor-rad--ox-EA4AAA?style=flat-square&logo=githubsponsors)](https://github.com/sponsors/rad-ox)

Storage engine building blocks for V: a transactional KV store with savepoints
and cursors, a CRC32C append-only journal, a checksummed pager with Clock
buffer pool, a redo/undo WAL, B+tree and LSM indexes, and Snapshot Isolation MVCC.

- **Explicit cleanup:** `close()` and `destroy()` release heap buffers and OS file descriptors idempotently in both default GC and `-gc none`.
- **Configurable barriers:** durability tiers, checksums, recovery modes, conflict policies, and compaction budgets are chosen by the caller; `.unset` values return errors.
- **Crash-testable:** includes fault-injectable pagers and CRC32C checks across pages, journals, WAL frames, and manifests.

## Installation

Add `storage` and its direct dependencies to your `v.mod` (exact tested refs live in [`.github/workflows/ci.yml`](.github/workflows/ci.yml)):

```v
Module {
	name: 'my_app'
	version: '0.1.0'
	dependencies: [
		'https://github.com/radoxv/storage',
		'https://github.com/radoxv/base',
		'https://github.com/radoxv/memory',
		'https://github.com/radoxv/kernels',
		'https://github.com/radoxv/collections',
		'https://github.com/radoxv/codec',
		'https://github.com/radoxv/tasks',
	]
}
```

For verified multi-module installation from pinned release tarballs, see the
[organization distribution guide](https://github.com/radoxv/.github/blob/main/README.md#ecosystem-bill-of-materials-bom-and-clean-room-smoke-test)
([`ecosystem/versions.json`](https://github.com/radoxv/.github/blob/main/ecosystem/versions.json)
and [`tools/bootstrap_vmodules.py`](https://github.com/radoxv/.github/blob/main/tools/bootstrap_vmodules.py)).

## Quick Start

Open an in-memory KV store, roll back a savepoint, commit, and scan the
committed key with a fallible cursor:

```v
module main

import base.context as bctx
import base.errors
import storage

fn run() ! {
	mut st := storage.open_memory(storage.StoreConfig{
		page_size:             512
		max_pages:             32
		max_wal_record_bytes:  2048
		max_wal_bytes:         65536
		max_keys:              64
		max_versions_per_key:  8
		max_active_snapshots:  8
		max_active_txs:        8
		max_savepoints_per_tx: 4
		max_key_bytes:         64
		max_value_bytes:       128
		max_scan_rows:         64
		durability:            .memory_only
		checksum:              .crc32c
		recovery:              .strict_fail
		conflict_policy:       .first_committer_wins
		zero_on_free:          true
	})!
	defer {
		st.destroy()
	}

	ctx := bctx.background()
	mut tx := st.begin(&ctx, storage.TxOptions{
		access:     .read_write
		isolation:  .snapshot_isolation
		durability: .memory_only
	})!
	defer {
		tx.destroy()
	}

	tx.put('alpha'.bytes(), '1'.bytes())!
	sp := tx.savepoint()!
	tx.put('beta'.bytes(), '2'.bytes())!
	tx.rollback_to(sp)!
	tx.commit()!

	mut rtx := st.begin(&ctx, storage.TxOptions{
		access:     .read_only
		isolation:  .snapshot_isolation
		durability: .memory_only
	})!
	defer {
		rtx.destroy()
	}
	mut cur := rtx.scan(storage.unbounded_bound(), storage.unbounded_bound())!
	defer {
		cur.destroy()
	}
	mut row, ok := cur.next()!
	assert ok && row.key_view().len == 5 && row.key_view()[0] == `a`
	row.destroy()
}

fn main() {
	run() or {
		errors.destroy_error(err)
		eprintln('storage quick start failed')
		exit(1)
	}
}
```

See [`examples/basic/main.v`](examples/basic/main.v) for all 6 modules
(journal, pager, WAL, B+tree/LSM, and MVCC, verified leak-free under `-gc none`
with `make lsan`).

## Modules

`storage.wal` avoids colliding with `vlib/log`.

| Module | Import | Summary |
| :--- | :--- | :--- |
| [Storage](docs/modules/storage.md) | `import storage` | Transactional KV `Store`, `Transaction`, nested `Savepoint`, fallible `Cursor`, WAL-backed commit |
| [Journal](docs/modules/journal.md) | `import storage.journal` | Append-only CRC32C `Journal`, `Snapshot`, `ReplayCursor`, retention compaction, `tasks.byteio` export |
| [Pages](docs/modules/pages.md) | `import storage.pages` | Checksummed `Page`/`PageId`, `Pager` (file, memory, fault injection), Clock / CLOCK-Pro `BufferPool`, `FreePageMap`, `crc32c` |
| [WAL](docs/modules/wal.md) | `import storage.wal` | `Wal`, `Lsn`, WAL-before-page enforcement, redo/undo `RecoveryStats`, `CheckpointRecord`, `CommitGroup` |
| [Index](docs/modules/index.md) | `import storage.index` | Page-backed `BPlusTree` (plain v1 / prefix-coded v2) + `RangeCursor`, CRC32C `Manifest`, and `LsmTree` (blocked Bloom v2, full & leveled compaction) |
| [MVCC](docs/modules/mvcc.md) | `import storage.mvcc` | `Version`, `Snapshot`, `VersionChain`, thread-safe `MvccStore`, and reader-safe `VacuumReport` |

## Scope & Limits

- **Writes are not fsync:** under `.buffered_write`, writes remain in the OS page cache until `sync()` or `flush_to()` runs and are not power-loss durable.
- **Hardware caches:** `.fsync_data` issues `fdatasync`/`fsync` (POSIX) or `FlushFileBuffers` (Windows), and `.fsync_full` also syncs the parent directory on POSIX creates/renames; neither can override storage firmware that ignores flush barriers.
- **Torn tails vs mid-file corruption:** torn records at EOF either fail (`.strict_fail`) or truncate to the last intact boundary (`.truncate_corrupt_tail`); mid-file corruption always returns `.corrupt`.

## Documentation

- [Architecture & Import DAG](docs/architecture.md) · [API Design](docs/api-design.md)
- [Ownership, Lifetime & Durability](docs/ownership-lifetime.md) · [Mathematical Laws](docs/laws.md)
- [Behaviour Contracts (DRIFT)](docs/contract.md) · [Testing](docs/testing.md) · [Governance](docs/governance.md) · [Evidence](docs/evidence.md) · [Release Checklist](docs/release.md)

## Verification & Development

Pins live in [`.v-version`](.v-version), [`tools/v-commit`](tools/v-commit),
[`vlint.toml`](vlint.toml), [`tools/drift/cli-version`](tools/drift/cli-version),
and [`.github/workflows/ci.yml`](.github/workflows/ci.yml) (7 contracts / 72
cases). Install dependencies in `~/.vmodules` or as sibling
checkouts.

```sh
V_C_ERROR_BUG_REPORT_DISABLED=1 make check   # full local verification gate (includes lsan + tsan)
make package                                  # reproducible source archive and SHA256SUMS in .build/dist
```

<details>
<summary>Individual verification targets</summary>

`make check-imports`, `make check-docs`, `make ext-probe`, `make fmt`, `make vet`, `make test`, `make coverage`, `make restart-check`, `make lsan`, `make tsan`, `make lint`, `make drift-check`, `make drift-gate`, and `make bridge-provenance`.

</details>

Shared CI in [`radoxv/.github`](https://github.com/radoxv/.github) runs docs
checks, native Linux/Windows tests, Linux ASan/LSan/UBSan and TSan checks,
restart checks, fail-closed per-file V line coverage, `vlint`, and DRIFT schema
validation. The mutation-backed DRIFT gate runs
locally and on protected releases.

## Community & Support

- [Contributing](https://github.com/radoxv/.github/blob/main/CONTRIBUTING.md) · [Code of Conduct](https://github.com/radoxv/.github/blob/main/CODE_OF_CONDUCT.md)
- [Support](https://github.com/radoxv/.github/blob/main/SUPPORT.md) · [Security reporting](.github/SECURITY.md) · [Changelog](CHANGELOG.md)
- Sponsor development on GitHub Sponsors: [rad-ox](https://github.com/sponsors/rad-ox)

## License

MIT — see [`LICENSE`](LICENSE).
