# Changelog

All notable changes to `radoxv/storage` are documented in this file.

## [Unreleased]

- Establish repository structure, acyclic Phase-03 import DAG (`radoxv/base`,
  `radoxv/memory`, `radoxv/kernels` confined to `storage.pages`,
  `radoxv/collections`, `radoxv/codec`, `radoxv/tasks`), `vlint.toml` schema
  v2 policy, architecture/lifetime/law specifications, public V interfaces
  reusing `codec.ChecksumPolicy`, `codec.Writer`/`Reader`, and
  `kernels.bits.crc32c*`, and 6 draft DRIFT 0.3 behavioural contracts
  (60 cases) across `storage`, `storage.journal`, `storage.pages`,
  `storage.wal`, `storage.index`, and `storage.mvcc`.
