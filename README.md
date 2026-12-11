# storage

[![CI](https://github.com/radoxv/storage/actions/workflows/ci.yml/badge.svg)](https://github.com/radoxv/storage/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
![V 0.5.3](https://img.shields.io/badge/V-0.5.3-5d87bf.svg)
[![GitHub Sponsors](https://img.shields.io/badge/Sponsor-rad--ox-ea4aaa?logo=githubsponsors)](https://github.com/sponsors/rad-ox)

Explicit-lifetime, crash-testable storage engine primitives for **V**: a
transactional KV store with nested savepoints and fallible cursors, a CRC32C
append-only journal with snapshots and prefix recovery, a checksummed
fixed-size pager with Clock buffer pool and free-page bitmap, a write-ahead log
with idempotent redo/undo recovery and group commit, page-backed B+tree,
atomic manifest, and budgeted LSM indexes, and Snapshot Isolation MVCC with
horizon-safe vacuum.

- **Explicit lifecycle:** owning types (`Store`, `Transaction`, `Cursor`,
  `Journal`, `Pager`, `BufferPool`, `Wal`, `BPlusTree`, `Manifest`, `LsmTree`,
  `MvccStore`, owned `Page`/`Record`/`Row`/`LookupResult`) release heap and OS
  descriptors idempotently via `close()` / `destroy()`.
- **Mechanism separated from policy:** durability mode (`DurabilityMode`),
  checksum policy (`codec.ChecksumPolicy`), recovery mode (`RecoveryMode` /
  `WalRecoveryPolicy`), isolation level (`IsolationLevel`), conflict policy
  (`ConflictPolicy`), page sizes, quotas, and compaction budgets are always
  supplied explicitly. Zero values and `.unset` enums fail closed.
- **Honest durability:** `append` and `write` never silently imply `fsync`.
  Durability tiers (`.memory_only`, `.buffered_write`, `.fsync_data`,
  `.fsync_full`) declare the exact OS barrier invoked; volatile disk/controller
  write-back caches outside kernel control are documented explicitly.
- **Minimal acyclic DAG & ecosystem harmony:** supports default GC and
  `-gc none`. Reuses the published upstream V6 stack —
  [`radoxv/base`](https://github.com/radoxv/base),
  [`radoxv/memory`](https://github.com/radoxv/memory),
  [`radoxv/kernels`](https://github.com/radoxv/kernels) (confined strictly to
  `storage.pages` for hardware SSE4.2 + scalar-fallback `bits.crc32c*` and
  `bytes.equal_bytes`),
  [`radoxv/collections`](https://github.com/radoxv/collections),
  [`radoxv/codec`](https://github.com/radoxv/codec) (`codec.ChecksumPolicy`,
  `codec.Writer`, `codec.Reader`), and
  [`radoxv/tasks`](https://github.com/radoxv/tasks) (`tasks.byteio`) — with
  exact pinned tags in [`.github/workflows/ci.yml`](.github/workflows/ci.yml).

## Installation

Add `storage` and its runtime dependencies to your `v.mod`:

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

## Quick Start

Open a transactional in-memory KV store with CRC32C verification, stage writes
with a savepoint, roll back the savepoint, commit, and scan with a fallible
cursor under `-gc none`.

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

	key_a := [u8(`a`), `l`, `p`, `h`, `a`]
	defer {
		unsafe { key_a.free() }
	}
	val_a := [u8(`1`)]
	defer {
		unsafe { val_a.free() }
	}
	key_b := [u8(`b`), `e`, `t`, `a`]
	defer {
		unsafe { key_b.free() }
	}
	val_b := [u8(`2`)]
	defer {
		unsafe { val_b.free() }
	}

	tx.put(key_a, val_a)!
	sp := tx.savepoint()!
	tx.put(key_b, val_b)!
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
	mut count := 0
	for {
		mut row, ok := cur.next()!
		if !ok {
			break
		}
		assert row.key_view().len == key_a.len && row.key_view()[0] == `a`
		row.destroy()
		count++
	}
	assert count == 1
}

fn main() {
	run() or {
		errors.destroy_error(err)
		eprintln('storage quick start failed')
		exit(1)
	}
}
```

See the [example entrypoint](examples/basic/main.v) covering all 6 storage
surfaces (`Store`, `Journal`, `Pager`, `Wal`, `BPlusTree`/`Manifest`/`LsmTree`,
and `MvccStore`).

## Modules

| Module | Import | V6 Surface | Use it for |
|---|---|---|---|
| [Storage](docs/modules/storage.md) | `import storage` | `storage` | Transactional KV `Store`, `Transaction`, nested `Savepoint`, fallible `Cursor`, WAL-backed commit/recovery |
| [Journal](docs/modules/journal.md) | `import storage.journal` | `journal` | Append-only CRC32C framed event `Journal`, aligned `Snapshot`, prefix `ReplayCursor`, retention compaction, `tasks.byteio` export |
| [Pages](docs/modules/pages.md) | `import storage.pages` | `storage.pages` | Checksummed fixed-size `Page`/`PageId`, `Pager` (file + memory + fault injection), Clock `BufferPool` (`pin`/`unpin`), `FreePageMap` bitmap, canonical `crc32c` |
| [WAL](docs/modules/wal.md) | `import storage.wal` | `storage.log` | Transactional `Wal` (`Lsn`, WAL-before-page enforcement), idempotent redo/undo `Recovery`, safe `Checkpoint`, `CommitGroup` group commit |
| [Index](docs/modules/index.md) | `import storage.index` | `storage.index` | Page-backed `BPlusTree` + fallible `RangeCursor`, atomic CRC32C `Manifest`, and tombstone/snapshot-preserving `LsmTree` with compaction budget |
| [MVCC](docs/modules/mvcc.md) | `import storage.mvcc` | `storage.mvcc` | `Version`, pinned `Snapshot`, `VersionChain`, thread-safe `MvccStore` (First-Committer-Wins Snapshot Isolation), and reader-safe `Vacuum` |

> **Why `storage.wal` instead of `storage.log`?** Naming the WAL submodule
> `wal/` avoids shadowing V's standard `vlib/log` module (enforced by
> `build-submodule-vlib-conflict` in [`vlint.toml`](vlint.toml)). See
> [docs/architecture.md](docs/architecture.md).

## Honest Durability & Crash Recovery

- **Write vs Sync:** `Journal.append`, `Pager.write_page`, and `Wal.append_*`
  perform explicit OS writes according to the caller-chosen `DurabilityMode`.
  Under `.buffered_write`, data sits in the OS page cache until `sync()` /
  `flush_to()` is invoked and is **not** power-loss durable.
- **OS & Hardware Limits:** `.fsync_data` issues `fdatasync`/`fsync` (POSIX) or
  `FlushFileBuffers` (Windows); `.fsync_full` additionally `fsync`s the parent
  directory on POSIX file creation and atomic manifest/compaction renames. OS
  calls cannot guarantee physical platter/NAND permanence if storage firmware
  ignores flush barriers or enables volatile write-back caches.
- **Torn Writes & Corruption:** Every page, journal record, WAL frame, and
  manifest version carries a Castagnoli CRC32C checksum (unless `.none_checksum`
  is explicitly configured) plus structural header/ID checks. Torn tail records
  at EOF are detected and either fail closed (`.strict_fail`) or truncate back
  to the last intact record boundary (`.truncate_corrupt_tail`); mid-file
  corruption **always** fails closed with a `.corrupt` error.

## Documentation

- [Architecture and import DAG](docs/architecture.md) · [API design](docs/api-design.md)
- [Ownership, lifetime, and durability](docs/ownership-lifetime.md) · [Mathematical laws](docs/laws.md)
- [DRIFT contracts](docs/contract.md) · [Testing](docs/testing.md) · [Governance](docs/governance.md) · [Evidence](docs/evidence.md)
- [Release checklist](docs/release.md)

## Verification & Development

Pinned toolchain baselines live in machine-readable files: compiler version in
[`.v-version`](.v-version) (`V 0.5.3`) and [`tools/v-commit`](tools/v-commit),
static policy schema in [`vlint.toml`](vlint.toml), and DRIFT CLI/source pins
in [`tools/drift/cli-version`](tools/drift/cli-version) and
[`tools/drift/revision`](tools/drift/revision) (6 contracts / 60 cases).

Install the pinned runtime dependencies declared in
[`.github/workflows/ci.yml`](.github/workflows/ci.yml) into `~/.vmodules/` or
check them out as sibling directories (`base`, `memory`, `kernels`,
`collections`, `codec`, `tasks`).

```sh
make check   # imports, docs and Quick Start, external probe, fmt, vet, tests,
             # ASan/LSan/UBSan, TSan, lint, DRIFT with mutants, bridge provenance
make package # reproducible source archive and SHA256SUMS in .build/dist
```

[Organization CI](https://github.com/radoxv/.github) runs documentation checks,
native Linux and Windows tests, and Linux sanitizer, TSan, external-probe, and
`vlint` checks. The local DRIFT gate is separate from ordinary CI; see
[docs/governance.md](docs/governance.md) and [docs/evidence.md](docs/evidence.md).

## Community & Support

- [Contributing](https://github.com/radoxv/.github/blob/main/CONTRIBUTING.md) · [Code of Conduct](https://github.com/radoxv/.github/blob/main/CODE_OF_CONDUCT.md)
- [Support](https://github.com/radoxv/.github/blob/main/SUPPORT.md) · [Security reporting](.github/SECURITY.md) · [Changelog](CHANGELOG.md)
- Sponsor development on GitHub Sponsors: [rad-ox](https://github.com/sponsors/rad-ox)

Released under the [MIT License](LICENSE).
