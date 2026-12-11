// Module journal provides an append-only CRC32C framed event log with header-protected
// framing, monotonic sequence numbers, honest append-vs-fsync durability, prefix crash
// recovery, persistent aligned snapshots, atomic retention compaction, and tasks.byteio export.
// Layer 1: depends on storage.pages only internally.
module journal

import base.context as bctx
import base.errors
import codec
import memory
import storage.pages
import tasks.byteio

// Binary framing constants for JRHD file header, JRNL records, and JSNP snapshots.
pub const journal_header_magic = [u8(`J`), `R`, `H`, `D`]!
pub const journal_magic = [u8(`J`), `R`, `N`, `L`]!
pub const snapshot_magic = [u8(`J`), `S`, `N`, `P`]!
pub const journal_format_version = u16(1)
pub const journal_file_header_bytes = 40
pub const record_header_bytes = 32
pub const record_trailer_bytes = 4
pub const record_overhead_bytes = 36

// Local stable error codes for module storage.journal (40100..40199).
pub const err_invalid_config = 40101
pub const err_uninitialized = 40102
pub const err_closed = 40103
pub const err_limit_exceeded = 40104
pub const err_out_of_bounds = 40105
pub const err_corrupt_record = 40106
pub const err_io_failed = 40107
pub const err_canceled = 40108
pub const err_deadline_exceeded = 40109
pub const err_invalid_context = 40110
pub const err_snapshot_misaligned = 40111
pub const err_buffer_too_small = 40112

// RecoveryMode selects how open handles an incomplete trailing record at EOF.
// Mid-log corruption ALWAYS fails closed under every mode. Zero value .unset fails closed.
pub enum RecoveryMode {
	unset
	strict_fail
	truncate_corrupt_tail
}

// RecordKind distinguishes user events from persisted snapshot records.
pub enum RecordKind {
	unset
	event
	snapshot_marker
}

// JournalConfig configures durability, checksum, recovery policy, and retention ceilings.
pub struct JournalConfig {
pub:
	durability       pages.DurabilityMode
	checksum         codec.ChecksumPolicy
	recovery         RecoveryMode
	max_record_bytes u64
	max_total_bytes  u64
}

// validate verifies that all JournalConfig policies and ceilings are explicitly set.
pub fn (c JournalConfig) validate() ! {
	if c.durability == .unset || c.checksum == .unset || c.recovery == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'journal policies must not be unset')
	}
	overhead := u64(journal_file_header_bytes + record_overhead_bytes)
	if c.max_record_bytes == 0 || c.max_total_bytes == 0
		|| c.max_record_bytes > u64(max_int) - overhead {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid journal byte limits')
	}
	min_total := memory.checked_add_u64(c.max_record_bytes, overhead) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'journal size overflow')
	}
	if c.max_total_bytes < min_total {
		return errors.new_literal(err_invalid_config, .invalid_input, 'max_total_bytes smaller than header plus single record')
	}
}

// RecordMeta describes an appended record's monotonic sequence, byte offset, and sync state.
pub struct RecordMeta {
pub:
	seq         u64
	offset      u64
	total_bytes u32
	synced      bool
}

// RecoveryReport summarizes the outcome of opening and scanning a Journal.
pub struct RecoveryReport {
pub:
	journal_id           u64
	valid_records        u64
	valid_bytes          u64
	first_seq            u64
	last_seq             u64
	next_seq             u64
	snapshot_seq         u64
	truncated_tail_bytes u64
	had_corrupt_tail     bool
}

// Record is a single-owner decoded journal record; call destroy() idempotently under -gc none.
pub struct Record {
mut:
	seq_val     u64
	off_val     u64
	kind_val    RecordKind
	crc_val     u32
	payload     []u8
	initialized bool
}

// seq returns the monotonic 1-based sequence number of r.
pub fn (r &Record) seq() u64 {
	return r.seq_val
}

// offset returns the starting byte offset of r in the current journal generation.
pub fn (r &Record) offset() u64 {
	return r.off_val
}

// kind returns the RecordKind of r.
pub fn (r &Record) kind() RecordKind {
	return r.kind_val
}

// checksum returns the payload CRC32C recorded for r.
pub fn (r &Record) checksum() u32 {
	return r.crc_val
}

// payload_view returns a non-owning view of r's payload bytes.
pub fn (r &Record) payload_view() []u8 {
	if !r.initialized {
		return []u8{}
	}
	return r.payload
}

// destroy releases r's owned payload buffer idempotently under -gc none.
pub fn (mut r Record) destroy() {
	if !r.initialized {
		return
	}
	r.initialized = false
	if r.payload.cap > 0 {
		unsafe { r.payload.free() }
	}
	r.payload = []u8{}
}

// Snapshot is an owned checksummed checkpoint bound to a journal_id and sequence number.
pub struct Snapshot {
mut:
	jid         u64
	seq_val     u64
	off_val     u64
	crc_val     u32
	payload     []u8
	initialized bool
}

// journal_id returns the originating journal identifier of s.
pub fn (s &Snapshot) journal_id() u64 {
	return s.jid
}

// at_seq returns the journal sequence number captured by s.
pub fn (s &Snapshot) at_seq() u64 {
	return s.seq_val
}

// at_offset returns the journal byte offset aligned with s.
pub fn (s &Snapshot) at_offset() u64 {
	return s.off_val
}

// checksum returns the CRC32C protecting s.
pub fn (s &Snapshot) checksum() u32 {
	return s.crc_val
}

// payload_view returns a non-owning view of s's checkpoint payload.
pub fn (s &Snapshot) payload_view() []u8 {
	if !s.initialized {
		return []u8{}
	}
	return s.payload
}

// encode_into serializes s into caller-provided dst in canonical JSNP format.
pub fn (s &Snapshot) encode_into(mut dst []u8) !int {
	_ = dst
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// decode_snapshot validates and decodes a canonical JSNP snapshot from raw bytes.
pub fn decode_snapshot(raw []u8, checksum codec.ChecksumPolicy) !Snapshot {
	_ = raw
	if checksum == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'checksum policy must not be unset')
	}
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// destroy releases s's owned payload buffer idempotently under -gc none.
pub fn (mut s Snapshot) destroy() {
	if !s.initialized {
		return
	}
	s.initialized = false
	if s.payload.cap > 0 {
		unsafe { s.payload.free() }
	}
	s.payload = []u8{}
}

// ReplayCursor is a fallible cursor over framed journal records.
// Single owner; call destroy() idempotently under -gc none.
pub struct ReplayCursor {
mut:
	initialized bool
}

// next reads and verifies the next record from j, returning (Record{}, false) only at clean EOF.
// Propagates corruption, I/O, compaction-generation invalidation, and context cancellation explicitly.
pub fn (mut c ReplayCursor) next(ctx &bctx.Context, mut j Journal) !(Record, bool) {
	_ = ctx
	_ = j
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// destroy releases cursor resources idempotently under -gc none.
pub fn (mut c ReplayCursor) destroy() {
	c.initialized = false
}

// Journal is a single-owner append-only framed event log.
// Call close() / destroy() idempotently under -gc none.
pub struct Journal {
mut:
	jid         u64
	cfg         JournalConfig
	report      RecoveryReport
	closed      bool
	initialized bool
}

// open_file opens or creates a file-backed Journal at path and runs configured recovery.
pub fn open_file(path string, cfg JournalConfig) !Journal {
	cfg.validate()!
	if path == '' || cfg.durability == .memory_only {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid file journal config')
	}
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// open_memory creates an in-memory Journal supporting fault injection and prefix recovery.
pub fn open_memory(cfg JournalConfig) !Journal {
	cfg.validate()!
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// open_memory_from_bytes opens an in-memory Journal from raw framed bytes, running recovery.
pub fn open_memory_from_bytes(raw []u8, cfg JournalConfig) !Journal {
	_ = raw
	cfg.validate()!
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// id returns the persistent journal identifier stored in the JRHD header.
pub fn (j &Journal) id() u64 {
	return j.jid
}

// recovery_report returns the RecoveryReport produced when j was opened.
pub fn (j &Journal) recovery_report() RecoveryReport {
	return j.report
}

// first_seq returns the earliest retained event sequence number (0 when no events retained).
pub fn (j &Journal) first_seq() u64 {
	return j.report.first_seq
}

// last_seq returns the latest appended event sequence number (0 when empty).
pub fn (j &Journal) last_seq() u64 {
	return j.report.last_seq
}

// next_seq returns the sequence number that will be assigned to the next appended event.
pub fn (j &Journal) next_seq() u64 {
	return j.report.next_seq
}

// synced_seq returns the highest sequence number confirmed synced to the configured barrier.
pub fn (j &Journal) synced_seq() u64 {
	return 0
}

// size_bytes returns the current valid byte length of the journal (header + snapshot + records).
pub fn (j &Journal) size_bytes() u64 {
	return j.report.valid_bytes
}

// copy_raw_bytes_into copies the raw journal bytes into dst, failing atomically if dst is too small.
pub fn (j &Journal) copy_raw_bytes_into(mut dst []u8) !int {
	_ = dst
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// set_fault installs a deterministic fault specification on j.
pub fn (mut j Journal) set_fault(spec pages.FaultSpec) ! {
	spec.validate()!
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// clear_fault clears any active fault specification on j.
pub fn (mut j Journal) clear_fault() {}

// append writes a framed event record with monotonic sequence number.
// Note: under .buffered_write, append does NOT imply fsync (RecordMeta.synced == false).
pub fn (mut j Journal) append(payload []u8) !RecordMeta {
	_ = payload
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// read_at reads and verifies the framed record starting at byte offset in the current generation.
pub fn (mut j Journal) read_at(offset u64) !Record {
	_ = offset
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// read_seq reads and verifies the framed event record with sequence number seq.
pub fn (mut j Journal) read_seq(seq u64) !Record {
	_ = seq
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// sync executes the explicit OS persistence barrier and updates synced_seq().
pub fn (mut j Journal) sync() ! {
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// snapshot persists a checksummed checkpoint aligned to j's current last_seq() and returns it.
pub fn (mut j Journal) snapshot(state []u8) !Snapshot {
	_ = state
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// latest_snapshot loads and verifies the latest persisted snapshot from j (fails err_out_of_bounds if none).
pub fn (j &Journal) latest_snapshot() !Snapshot {
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// verify_snapshot checks snap's CRC32C, journal_id binding, and sequence alignment against j.
pub fn (j &Journal) verify_snapshot(snap &Snapshot) ! {
	_ = snap
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// compact_before atomically rewrites j embedding the latest verified snapshot and retaining
// records with seq >= seq_floor (rebasing prev_offset/CRCs while preserving seq and next_seq).
pub fn (mut j Journal) compact_before(seq_floor u64) !u64 {
	_ = seq_floor
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// replay_from opens a fallible ReplayCursor starting at from_seq (1-based).
pub fn (mut j Journal) replay_from(from_seq u64) !ReplayCursor {
	_ = from_seq
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// export_to streams valid journal bytes to writer while honoring context cancellation.
pub fn (mut j Journal) export_to(ctx &bctx.Context, writer byteio.WriterRef) !u64 {
	_ = ctx
	_ = writer
	return errors.new_literal(0, .unsupported, 'interface draft: not implemented')
}

// close closes the journal and releases its OS descriptor idempotently.
pub fn (mut j Journal) close() ! {
	j.closed = true
}

// destroy closes the journal and frees all owned heap memory idempotently under -gc none.
pub fn (mut j Journal) destroy() {
	j.closed = true
	j.initialized = false
}
