# Module `storage.journal` (`journal/`)

- **Import:** `import storage.journal`
- **V6 Atlas Surface:** `journal` (P1)
- **DAG Layer:** Layer 1 (imports `storage.pages` only internally)
- **External Runtime Imports:** `base.errors`, `base.context`, `base.resources`, `base.clock`, `codec`, `memory`, `tasks.byteio`, `os`, `sync`
- **DRIFT Contract:** [`.drift/contracts/storage-journal.toml`](../../.drift/contracts/storage-journal.toml)

## 1. Responsibilities

1. **Header-Protected Append-Only Event Log:** starts with a 40-byte `JRHD`
   file header (binding `journal_id`, `base_seq`, `next_seq`, embedded
   `snapshot_seq`, `snapshot_len`, and `header_crc32c`), followed by optional
   embedded snapshot bytes and framed `JRNL` records with independent
   `header_crc32c` + `payload_crc32c`.
2. **Honest `append != fsync` Semantics:** `append(payload)` writes to the
   configured `DurabilityMode` and reports `RecordMeta.synced`; under
   `.buffered_write`, `synced == false` until `sync()!` completes.
3. **Crash Prefix Recovery:** explicit `RecoveryMode` (`.strict_fail` vs
   `.truncate_corrupt_tail`). Independent `header_crc32c` protects `payload_len`
   so corrupt interior lengths extending past EOF are detected and fail closed
   rather than silently deleting valid committed records. Clean EOF is strictly
   a validated record boundary; zero-filled sectors are not clean EOF.
4. **Persisted Aligned Snapshots & Atomic Compaction:** `snapshot(state)`
   persists an aligned checksummed checkpoint retrievable via `latest_snapshot()`
   even after `compact_before(seq_floor)` and reopen. Compaction rebases
   `prev_offset` and record CRCs atomically while preserving `journal_id`,
   `snapshot`, retained suffix `>= seq_floor`, and monotonic `next_seq`.
5. **Fallible Cancelable Replay & Export:** `ReplayCursor.next(&ctx, mut j)`
   stops immediately on corruption, compaction generation mismatch, or context
   cancellation; `export_to(&ctx, writer)` streams via `tasks.byteio.WriterRef`.

## 2. On-Disk Binary Formats (Little-Endian)

### `JRHD` Journal File Header (40 Bytes)
| Offset | Size | Field | Invariant |
|---|---|---|---|
| `0` | 4 | `magic` | `'JRHD'` |
| `4` | 2 | `version` | `u16(1)` |
| `6` | 1 | `flags` | bit `0` = `has_crc32c` (must match `JournalConfig.checksum`) |
| `7` | 1 | `reserved` | `0` |
| `8` | 8 | `journal_id` | non-zero persistent journal identity |
| `16` | 8 | `next_seq` | monotonic next sequence (`>= 1`; never resets after compaction) |
| `24` | 8 | `snapshot_seq` | latest persisted snapshot sequence (`0` if none) |
| `32` | 4 | `snapshot_len` | byte length of embedded `JSNP` snapshot immediately following header (`0` if none) |
| `36` | 4 | `header_crc32c` | CRC32C over `[0..36)` (`0` under `.none_checksum`) |

### `JRNL` Record Frame (32-Byte Header + Payload + 4-Byte Trailer)
| Offset | Size | Field | Invariant |
|---|---|---|---|
| `0` | 4 | `magic` | `'JRNL'` |
| `4` | 2 | `version` | `u16(1)` |
| `6` | 1 | `kind` | `RecordKind` (`1 = event`, `2 = snapshot_marker`) |
| `7` | 1 | `flags` | bit `0` = `has_crc32c` |
| `8` | 8 | `seq` | strictly contiguous monotonic (`prev_seq + 1` for events; `last_seq` for `snapshot_marker`) |
| `16` | 8 | `prev_offset` | exact starting offset of prior record (`0` for first record in generation) |
| `24` | 4 | `payload_len` | `u32 <= max_record_bytes` |
| `28` | 4 | `header_crc32c` | CRC32C over `[0..28)` protecting `payload_len` before jumping to payload |
| `32` | `payload_len` | `payload` | Opaque event or snapshot payload bytes |
| `32 + payload_len` | 4 | `payload_crc32c` | CRC32C over `[0 .. 32 + payload_len)` |

### `JSNP` Snapshot Frame (32-Byte Header + Payload + 4-Byte Trailer)
| Offset | Size | Field | Invariant |
|---|---|---|---|
| `0` | 4 | `magic` | `'JSNP'` |
| `4` | 2 | `version` | `u16(1)` |
| `6` | 1 | `flags` | bit `0` = `has_crc32c` |
| `7` | 1 | `reserved` | `0` |
| `8` | 8 | `journal_id` | originating journal identity |
| `16` | 8 | `at_seq` | aligned sequence number |
| `24` | 4 | `payload_len` | byte length |
| `28` | 4 | `header_crc32c` | CRC32C over `[0..28)` |
| `32` | `payload_len` | `payload` | checkpoint state bytes |
| `32 + payload_len` | 4 | `payload_crc32c` | CRC32C over `[0 .. 32 + payload_len)` |

### Inspection pins and raw images

`pin_inspection() !InspectionPin` protects records and snapshot frames on the
open journal. Compaction rewrites frame offsets and can remove old snapshot
frames, so `compact_before` rejects while pinned with `err_inspection_pinned`
(`40116`). Only one pin can be active; `unpin_inspection` rejects stale or
foreign pins with `err_invalid_inspection_pin` (`40115`).

`freeze_snapshot_into(mut dst) !FrozenJournalSnapshot` copies the valid raw
image without changing sync state. The result gives the byte length, last
sequence, and CRC32C over the copied prefix. A failed copy leaves the
destination unchanged. The source must be single-owner or externally
synchronized, including against other handles or processes; the token is
not a file lock.

## 3. Error Codes (`40100..40199`)

| Constant | Code | `base.errors.Code` | Condition |
|---|---:|---|---|
| `err_invalid_config` | `40101` | `.invalid_input` | `.unset` policy, zero/inconsistent byte limits, empty path |
| `err_uninitialized` | `40102` | `.invalid_input` | Operation on zero-value struct |
| `err_closed` | `40103` | `.closed` | Operation on closed `Journal` |
| `err_limit_exceeded` | `40104` | `.limit_exceeded` | Record exceeds `max_record_bytes` or log exceeds `max_total_bytes` |
| `err_out_of_bounds` | `40105` | `.invalid_input` | Offset/seq not present, no snapshot persisted, or stale cursor generation |
| `err_corrupt_record` | `40106` | `.corrupt` | Bad magic/version/flags, header or payload CRC mismatch, torn record, broken `prev_offset`/seq chain |
| `err_io_failed` | `40107` | `.unavailable`, `.not_found` | OS I/O error or injected fault; missing file on read-only open |
| `err_canceled` | `40108` | `.canceled` | `base.context.Context` canceled |
| `err_deadline_exceeded` | `40109` | `.timeout` | `base.context.Context` deadline exceeded |
| `err_invalid_context` | `40110` | `.invalid_input` | Uninitialized `base.context.Context` |
| `err_snapshot_misaligned` | `40111` | `.conflict` | Snapshot `journal_id` mismatch, `at_seq > last_seq`, or compaction past persisted snapshot |
| `err_buffer_too_small` | `40112` | `.invalid_input` | Caller destination buffer too small |
| `err_read_only` | `40113` | `.unsupported` | Mutation or `sync()` on a read-only journal |
| `err_conflict` | `40114` | `.conflict` | Another exclusive writer holds the sidecar lock |

## 4. Public API Surface

Use `open_file_readonly` to inspect an existing journal without write access.
It requires `.strict_fail` and a file-backed durability policy. It rejects
symlinks (Windows reparse points), non-regular files, oversized files, and
empty or corrupt images without changing the file. It closes the OS descriptor
or handle before returning an in-memory image and does not establish a sync
boundary (`synced_seq()` is zero). Do not modify the file while the image is
being read.

Use `open_file_exclusive` to opt in to non-blocking, cooperative writer locking.
It acquires `<path>.lock` before opening the data file and holds it across
compaction. `close()` and `destroy()` release the lock after closing the data
file and leave the sidecar in place. All writers must use the same path and
opt in; `open_file` does not participate. Do not remove the sidecar while a
writer may hold it.

File compaction exclusively creates `<path>.tmp` without following a symlink.
If the name already exists, it removes that entry without following it and
retries creation once before continuing with atomic replacement.

```v
pub const journal_header_magic = [u8(`J`), `R`, `H`, `D`]!
pub const journal_magic = [u8(`J`), `R`, `N`, `L`]!
pub const snapshot_magic = [u8(`J`), `S`, `N`, `P`]!
pub const journal_format_version = u16(1)
pub const journal_file_header_bytes = 40
pub const record_header_bytes = 32
pub const record_trailer_bytes = 4
pub const record_overhead_bytes = 36

pub enum RecoveryMode { unset, strict_fail, truncate_corrupt_tail }
pub enum RecordKind { unset, event, snapshot_marker }

pub struct JournalConfig { ... }
pub fn (c JournalConfig) validate() !
pub struct RecordMeta { ... }
pub struct RecoveryReport { ... }

pub struct Record { ... }
pub fn (r &Record) seq() u64
pub fn (r &Record) offset() u64
pub fn (r &Record) kind() RecordKind
pub fn (r &Record) checksum() u32
pub fn (r &Record) payload_view() []u8
pub fn (mut r Record) destroy()

pub struct Snapshot { ... }
pub fn (s &Snapshot) journal_id() u64
pub fn (s &Snapshot) at_seq() u64
pub fn (s &Snapshot) at_offset() u64
pub fn (s &Snapshot) checksum() u32
pub fn (s &Snapshot) payload_view() []u8
pub fn (s &Snapshot) encode_into(mut dst []u8) !int
pub fn decode_snapshot(raw []u8, checksum codec.ChecksumPolicy) !Snapshot
pub fn (mut s Snapshot) destroy()

pub struct ReplayCursor { ... }
pub fn (mut c ReplayCursor) next(ctx &bctx.Context, mut j Journal) !(Record, bool)
pub fn (mut c ReplayCursor) destroy()

pub struct Journal { ... }
pub fn open_file(path string, cfg JournalConfig) !Journal
pub fn open_file_readonly(path string, cfg JournalConfig) !Journal
pub fn open_file_exclusive(path string, cfg JournalConfig) !Journal
pub fn open_memory(cfg JournalConfig) !Journal
pub fn open_memory_from_bytes(raw []u8, cfg JournalConfig) !Journal
pub fn (j &Journal) id() u64
pub fn (j &Journal) recovery_report() RecoveryReport
pub fn (j &Journal) first_seq() u64
pub fn (j &Journal) last_seq() u64
pub fn (j &Journal) next_seq() u64
pub fn (j &Journal) synced_seq() u64
pub fn (j &Journal) size_bytes() u64
pub fn (j &Journal) copy_raw_bytes_into(mut dst []u8) !int
pub fn (mut j Journal) set_fault(spec pages.FaultSpec) !
pub fn (mut j Journal) clear_fault()
pub fn (mut j Journal) append(payload []u8) !RecordMeta
pub fn (mut j Journal) read_at(offset u64) !Record
pub fn (mut j Journal) read_seq(seq u64) !Record
pub fn (mut j Journal) sync() !
pub fn (mut j Journal) snapshot(state []u8) !Snapshot
pub fn (j &Journal) latest_snapshot() !Snapshot
pub fn (j &Journal) verify_snapshot(snap &Snapshot) !
pub fn (mut j Journal) compact_before(seq_floor u64) !u64
pub fn (mut j Journal) replay_from(from_seq u64) !ReplayCursor
pub fn (mut j Journal) export_to(ctx &bctx.Context, writer byteio.WriterRef) !u64
pub fn (mut j Journal) close() !
pub fn (mut j Journal) destroy()
```
