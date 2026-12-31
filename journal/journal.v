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
import sync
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
pub const err_read_only = 40113
pub const err_conflict = 40114

struct JournalIdCounter {
mut:
	mtx             sync.Mutex
	next            u64 = 1
	next_inspection u64 = 1
}

const journal_id_counter = JournalIdCounter{}

fn mix_journal_id_u64(x u64) u64 {
	mut z := x
	z = (z ^ (z >> 30)) * u64(0xbf58476d1ce4e5b9)
	z = (z ^ (z >> 27)) * u64(0x94d049bb133111eb)
	return z ^ (z >> 31)
}

fn next_journal_id() u64 {
	mut c := unsafe { &JournalIdCounter(&journal_id_counter) }
	c.mtx.lock()
	seq := c.next
	c.next++
	c.mtx.unlock()
	entropy := os_entropy_u64()
	mut id := mix_journal_id_u64(entropy ^ (seq * u64(0x9e3779b97f4a7c15)))
	if id == 0 {
		id = mix_journal_id_u64(seq | (u64(1) << 63))
		if id == 0 {
			id = seq
		}
	}
	return id
}

fn journal_codec_limits(max_frame u64) codec.Limits {
	lim := if max_frame < 64 { u64(64) } else { max_frame }
	return codec.Limits{
		max_frame_bytes:   lim
		max_nesting_depth: 4
		max_elements:      64
		max_string_bytes:  lim
	}
}

fn write_u32_le_at(mut buf []u8, off int, v u32) {
	buf[off] = u8(v & u32(0xff))
	buf[off + 1] = u8((v >> 8) & u32(0xff))
	buf[off + 2] = u8((v >> 16) & u32(0xff))
	buf[off + 3] = u8((v >> 24) & u32(0xff))
}

fn read_u32_le_at(buf []u8, off int) u32 {
	return u32(buf[off]) | (u32(buf[off + 1]) << 8) | (u32(buf[off + 2]) << 16) | (u32(buf[off + 3]) << 24)
}

fn clone_bytes(src []u8) []u8 {
	if src.len == 0 {
		return []u8{}
	}
	mut out := []u8{len: src.len, cap: src.len}
	for i in 0 .. src.len {
		out[i] = src[i]
	}
	return out
}

fn check_ctx_valid(ctx &bctx.Context) ! {
	if !ctx.is_initialized() {
		return errors.new_literal(err_invalid_context, .invalid_input, 'uninitialized context')
	}
	ctx.check() or {
		code := errors.code_of(err)
		errors.destroy_error(err)
		if code == bctx.err_canceled {
			return errors.new_literal(err_canceled, .canceled, 'journal operation canceled')
		}
		if code == bctx.err_deadline_exceeded {
			return errors.new_literal(err_deadline_exceeded, .timeout, 'journal operation deadline exceeded')
		}
		return errors.new_literal(err_invalid_context, .invalid_input, 'invalid context')
	}
}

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
		|| c.max_record_bytes > u64(max_int) - overhead || c.max_total_bytes > u64(max_int) {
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
	has_crc     bool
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

struct RawJsnpHeader {
	magic_ok    bool
	version     u16
	flags       u8
	reserved    u8
	journal_id  u64
	at_seq      u64
	payload_len u32
	header_crc  u32
}

// Isolated narrow-scalar Result unwraps per mem-narrow-result-leak.
fn parse_jsnp_header_raw(raw []u8) !RawJsnpHeader {
	mut r := codec.new_reader(raw, .little, journal_codec_limits(u64(raw.len))) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt_record, .corrupt, 'invalid snapshot frame')
	}
	m0 := r.read_u8()!
	m1 := r.read_u8()!
	m2 := r.read_u8()!
	m3 := r.read_u8()!
	ver := r.read_u16_le()!
	flags := r.read_u8()!
	res := r.read_u8()!
	jid := r.read_u64_le()!
	at_seq := r.read_u64_le()!
	plen := r.read_u32_le()!
	hcrc := r.read_u32_le()!
	return RawJsnpHeader{
		magic_ok:    m0 == snapshot_magic[0] && m1 == snapshot_magic[1]
			&& m2 == snapshot_magic[2] && m3 == snapshot_magic[3]
		version:     ver
		flags:       flags
		reserved:    res
		journal_id:  jid
		at_seq:      at_seq
		payload_len: plen
		header_crc:  hcrc
	}
}

fn encode_jsnp_frame(mut dst []u8, jid u64, at_seq u64, payload []u8, has_crc bool) !u32 {
	total := record_overhead_bytes + payload.len
	if dst.len < total {
		return errors.new_literal(err_buffer_too_small, .invalid_input, 'destination buffer too small for snapshot')
	}
	mut w := codec.new_writer_into(mut dst, .little, journal_codec_limits(u64(total)))!
	w.write_u8(snapshot_magic[0])!
	w.write_u8(snapshot_magic[1])!
	w.write_u8(snapshot_magic[2])!
	w.write_u8(snapshot_magic[3])!
	w.write_u16_le(journal_format_version)!
	w.write_u8(if has_crc { u8(1) } else { u8(0) })!
	w.write_u8(u8(0))!
	w.write_u64_le(jid)!
	w.write_u64_le(at_seq)!
	w.write_u32_le(u32(payload.len))!
	w.write_u32_le(u32(0))!
	if has_crc {
		hcrc := pages.crc32c(dst[0..28])
		write_u32_le_at(mut dst, 28, hcrc)
	}
	for i in 0 .. payload.len {
		dst[record_header_bytes + i] = payload[i]
	}
	mut pcrc := u32(0)
	if has_crc {
		pcrc = pages.crc32c(dst[0..record_header_bytes + payload.len])
	}
	write_u32_le_at(mut dst, record_header_bytes + payload.len, pcrc)
	return pcrc
}

fn encode_jsnp_frame_discard_crc(mut dst []u8, jid u64, at_seq u64, payload []u8, has_crc bool) ! {
	_ = encode_jsnp_frame(mut dst, jid, at_seq, payload, has_crc)!
}

// encode_into serializes s into caller-provided dst in canonical JSNP format.
pub fn (s &Snapshot) encode_into(mut dst []u8) !int {
	if !s.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'snapshot uninitialized')
	}
	total := record_overhead_bytes + s.payload.len
	if dst.len < total {
		return errors.new_literal(err_buffer_too_small, .invalid_input, 'destination buffer too small for snapshot')
	}
	_ = encode_jsnp_frame(mut dst, s.jid, s.seq_val, s.payload, s.has_crc)!
	return total
}

// decode_snapshot validates and decodes a canonical JSNP snapshot from raw bytes.
pub fn decode_snapshot(raw []u8, checksum codec.ChecksumPolicy) !Snapshot {
	if checksum == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'checksum policy must not be unset')
	}
	if raw.len < record_overhead_bytes {
		return errors.new_literal(err_corrupt_record, .corrupt, 'truncated snapshot frame')
	}
	hdr := parse_jsnp_header_raw(raw) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt_record, .corrupt, 'corrupt snapshot header')
	}
	if !hdr.magic_ok || hdr.version != journal_format_version || hdr.reserved != 0 {
		return errors.new_literal(err_corrupt_record, .corrupt, 'invalid snapshot magic, version, or reserved byte')
	}
	if (hdr.flags & ~u8(1)) != 0 {
		return errors.new_literal(err_corrupt_record, .corrupt, 'invalid snapshot flags')
	}
	has_crc := (hdr.flags & u8(1)) != 0
	if has_crc != (checksum == .crc32c) {
		return errors.new_literal(err_corrupt_record, .corrupt, 'snapshot checksum policy mismatch')
	}
	if hdr.journal_id == 0 {
		return errors.new_literal(err_corrupt_record, .corrupt, 'snapshot journal_id must be non-zero')
	}
	if !has_crc && hdr.header_crc != 0 {
		return errors.new_literal(err_corrupt_record, .corrupt, 'unexpected non-zero snapshot header crc')
	}
	if has_crc && pages.crc32c(raw[0..28]) != hdr.header_crc {
		return errors.new_literal(err_corrupt_record, .corrupt, 'snapshot header crc mismatch')
	}
	expected_total := u64(record_overhead_bytes) + u64(hdr.payload_len)
	if u64(raw.len) != expected_total {
		return errors.new_literal(err_corrupt_record, .corrupt, 'snapshot frame length mismatch')
	}
	trailer_off := record_header_bytes + int(hdr.payload_len)
	pcrc := read_u32_le_at(raw, trailer_off)
	if !has_crc && pcrc != 0 {
		return errors.new_literal(err_corrupt_record, .corrupt, 'unexpected non-zero snapshot payload crc')
	}
	if has_crc && pages.crc32c(raw[0..trailer_off]) != pcrc {
		return errors.new_literal(err_corrupt_record, .corrupt, 'snapshot payload crc mismatch')
	}
	payload := clone_bytes(raw[record_header_bytes..trailer_off])
	return Snapshot{
		jid:         hdr.journal_id
		seq_val:     hdr.at_seq
		off_val:     0
		crc_val:     pcrc
		has_crc:     has_crc
		payload:     payload
		initialized: true
	}
}

fn clone_snapshot(s &Snapshot) Snapshot {
	if !s.initialized {
		return Snapshot{}
	}
	return Snapshot{
		jid:         s.jid
		seq_val:     s.seq_val
		off_val:     s.off_val
		crc_val:     s.crc_val
		has_crc:     s.has_crc
		payload:     clone_bytes(s.payload)
		initialized: true
	}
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
	journal_id  u64
	generation  u64
	pos         u64
	initialized bool
}

// next reads and verifies the next record from j, returning (Record{}, false) only at clean EOF.
// Propagates corruption, I/O, compaction-generation invalidation, and context cancellation explicitly.
pub fn (mut c ReplayCursor) next(ctx &bctx.Context, mut j Journal) !(Record, bool) {
	if !c.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'replay cursor uninitialized')
	}
	check_ctx_valid(ctx)!
	j.check_ready()!
	if c.journal_id != j.jid || c.generation != j.generation {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'replay cursor invalidated by compaction or journal mismatch')
	}
	if c.pos == j.report.valid_bytes {
		return Record{}, false
	}
	if c.pos > j.report.valid_bytes {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'replay cursor past end of journal')
	}
	rec := j.read_at(c.pos)!
	c.pos += u64(record_overhead_bytes) + u64(rec.payload.len)
	return rec, true
}

// destroy releases cursor resources idempotently under -gc none.
pub fn (mut c ReplayCursor) destroy() {
	c.initialized = false
	c.pos = 0
	c.generation = 0
	c.journal_id = 0
}

struct RawJrhdHeader {
	magic_ok     bool
	version      u16
	flags        u8
	reserved     u8
	journal_id   u64
	next_seq     u64
	snapshot_seq u64
	snapshot_len u32
	header_crc   u32
}

// Isolated narrow-scalar Result unwraps per mem-narrow-result-leak.
fn parse_jrhd_header_raw(raw []u8) !RawJrhdHeader {
	mut r := codec.new_reader(raw, .little, journal_codec_limits(u64(journal_file_header_bytes))) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt_record, .corrupt, 'invalid journal header')
	}
	m0 := r.read_u8()!
	m1 := r.read_u8()!
	m2 := r.read_u8()!
	m3 := r.read_u8()!
	ver := r.read_u16_le()!
	flags := r.read_u8()!
	res := r.read_u8()!
	jid := r.read_u64_le()!
	nseq := r.read_u64_le()!
	sseq := r.read_u64_le()!
	slen := r.read_u32_le()!
	hcrc := r.read_u32_le()!
	return RawJrhdHeader{
		magic_ok:     m0 == journal_header_magic[0] && m1 == journal_header_magic[1]
			&& m2 == journal_header_magic[2] && m3 == journal_header_magic[3]
		version:      ver
		flags:        flags
		reserved:     res
		journal_id:   jid
		next_seq:     nseq
		snapshot_seq: sseq
		snapshot_len: slen
		header_crc:   hcrc
	}
}

fn encode_jrhd_header(mut dst []u8, jid u64, next_seq u64, snapshot_seq u64, snapshot_len u32, has_crc bool) ! {
	if dst.len < journal_file_header_bytes {
		return errors.new_literal(err_buffer_too_small, .invalid_input, 'buffer too small for JRHD')
	}
	mut w := codec.new_writer_into(mut dst, .little, journal_codec_limits(u64(journal_file_header_bytes)))!
	w.write_u8(journal_header_magic[0])!
	w.write_u8(journal_header_magic[1])!
	w.write_u8(journal_header_magic[2])!
	w.write_u8(journal_header_magic[3])!
	w.write_u16_le(journal_format_version)!
	w.write_u8(if has_crc { u8(1) } else { u8(0) })!
	w.write_u8(u8(0))!
	w.write_u64_le(jid)!
	w.write_u64_le(next_seq)!
	w.write_u64_le(snapshot_seq)!
	w.write_u32_le(snapshot_len)!
	w.write_u32_le(u32(0))!
	if has_crc {
		crc := pages.crc32c(dst[0..36])
		write_u32_le_at(mut dst, 36, crc)
	}
}

struct RawJrnlHeader {
	magic_ok    bool
	version     u16
	kind        u8
	flags       u8
	seq         u64
	prev_offset u64
	payload_len u32
	header_crc  u32
}

// Isolated narrow-scalar Result unwraps per mem-narrow-result-leak.
fn parse_jrnl_header_raw(raw []u8) !RawJrnlHeader {
	mut r := codec.new_reader(raw, .little, journal_codec_limits(u64(record_header_bytes))) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt_record, .corrupt, 'invalid record header')
	}
	m0 := r.read_u8()!
	m1 := r.read_u8()!
	m2 := r.read_u8()!
	m3 := r.read_u8()!
	ver := r.read_u16_le()!
	kind := r.read_u8()!
	flags := r.read_u8()!
	seq := r.read_u64_le()!
	poff := r.read_u64_le()!
	plen := r.read_u32_le()!
	hcrc := r.read_u32_le()!
	return RawJrnlHeader{
		magic_ok:    m0 == journal_magic[0] && m1 == journal_magic[1]
			&& m2 == journal_magic[2] && m3 == journal_magic[3]
		version:     ver
		kind:        kind
		flags:       flags
		seq:         seq
		prev_offset: poff
		payload_len: plen
		header_crc:  hcrc
	}
}

fn byte_to_record_kind(v u8) !RecordKind {
	return match v {
		1 { RecordKind.event }
		2 { RecordKind.snapshot_marker }
		else { errors.new_literal(err_corrupt_record, .corrupt, 'invalid record kind') }
	}
}

fn encode_jrnl_frame(mut dst []u8, kind RecordKind, seq u64, prev_offset u64, payload []u8, has_crc bool) !u32 {
	total := record_overhead_bytes + payload.len
	if dst.len < total {
		return errors.new_literal(err_buffer_too_small, .invalid_input, 'buffer too small for JRNL frame')
	}
	mut w := codec.new_writer_into(mut dst, .little, journal_codec_limits(u64(total)))!
	w.write_u8(journal_magic[0])!
	w.write_u8(journal_magic[1])!
	w.write_u8(journal_magic[2])!
	w.write_u8(journal_magic[3])!
	w.write_u16_le(journal_format_version)!
	w.write_u8(u8(kind))!
	w.write_u8(if has_crc { u8(1) } else { u8(0) })!
	w.write_u64_le(seq)!
	w.write_u64_le(prev_offset)!
	w.write_u32_le(u32(payload.len))!
	w.write_u32_le(u32(0))!
	if has_crc {
		hcrc := pages.crc32c(dst[0..28])
		write_u32_le_at(mut dst, 28, hcrc)
	}
	for i in 0 .. payload.len {
		dst[record_header_bytes + i] = payload[i]
	}
	mut pcrc := u32(0)
	if has_crc {
		pcrc = pages.crc32c(dst[0..record_header_bytes + payload.len])
	}
	write_u32_le_at(mut dst, record_header_bytes + payload.len, pcrc)
	return pcrc
}

fn has_subsequent_valid_jrnl_header(raw []u8, start int, end int, has_crc bool) bool {
	if end - start < record_header_bytes {
		return false
	}
	mut i := start
	for i + record_header_bytes <= end {
		if raw[i] == journal_magic[0] && raw[i + 1] == journal_magic[1]
			&& raw[i + 2] == journal_magic[2] && raw[i + 3] == journal_magic[3] {
			hdr := parse_jrnl_header_raw(raw[i..i + record_header_bytes]) or {
				errors.destroy_error(err)
				i++
				continue
			}
			if hdr.magic_ok && hdr.version == journal_format_version
				&& (hdr.kind == 1 || hdr.kind == 2) && (hdr.flags & ~u8(1)) == 0
				&& ((hdr.flags & u8(1)) != 0) == has_crc {
				if !has_crc && hdr.header_crc == 0 {
					return true
				}
				if has_crc && pages.crc32c(raw[i..i + 28]) == hdr.header_crc {
					return true
				}
			}
		}
		i++
	}
	return false
}

struct JournalEntry {
	offset      u64
	seq         u64
	kind        RecordKind
	total_bytes u32
}

// Journal is a single-owner append-only framed event log.
// Call close() / destroy() idempotently under -gc none.
pub struct Journal {
mut:
	jid             u64
	cfg             JournalConfig
	report          RecoveryReport
	is_mem          bool
	mem_buf         []u8
	file_path       string
	fd              i32     = -1
	win_handle      voidptr = unsafe { nil }
	lock_fd         i32     = -1
	lock_win_handle voidptr = unsafe { nil }
	read_only       bool
	entries         []JournalEntry
	last_rec_offset u64
	synced_seq_val  u64
	generation      u64
	inspection_id   u64
	latest_snap     Snapshot
	has_snapshot    bool
	has_fault       bool
	fault           pages.FaultSpec
	fault_write_ops u64
	fault_read_ops  u64
	fault_sync_ops  u64
	fenced          bool
	closed          bool
	initialized     bool
}

fn (j &Journal) check_ready() ! {
	if !j.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'journal uninitialized')
	}
	if j.closed {
		return errors.new_literal(err_closed, .closed, 'journal is closed')
	}
}

fn (j &Journal) check_writable() ! {
	j.check_ready()!
	if j.read_only {
		return errors.new_literal(err_read_only, .unsupported, 'journal is read-only')
	}
	if j.fenced {
		return errors.new_literal(err_io_failed, .unavailable, 'journal is fenced after I/O or sync failure')
	}
}

fn (mut j Journal) append_entry(e JournalEntry) {
	if j.entries.len < j.entries.cap {
		j.entries << e
		return
	}
	new_cap := if j.entries.cap == 0 { 16 } else { j.entries.cap * 2 }
	mut next := []JournalEntry{len: j.entries.len + 1, cap: new_cap}
	for i in 0 .. j.entries.len {
		next[i] = j.entries[i]
	}
	next[j.entries.len] = e
	if j.entries.cap > 0 {
		unsafe { j.entries.free() }
	}
	j.entries = next
}

fn (mut j Journal) ensure_mem_extent(needed_bytes u64) ! {
	if needed_bytes <= u64(j.mem_buf.len) {
		return
	}
	if needed_bytes > u64(max_int) {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'memory journal extent overflow')
	}
	need_len := int(needed_bytes)
	if need_len <= j.mem_buf.cap {
		old_len := j.mem_buf.len
		unsafe {
			j.mem_buf.len = need_len
		}
		for i in old_len .. need_len {
			j.mem_buf[i] = 0
		}
		return
	}
	mut new_cap := if j.mem_buf.cap == 0 { 256 } else { j.mem_buf.cap }
	for u64(new_cap) < needed_bytes {
		if new_cap > max_int / 2 {
			new_cap = need_len
			break
		}
		new_cap *= 2
	}
	mut next := []u8{len: need_len, cap: new_cap}
	for i in 0 .. j.mem_buf.len {
		next[i] = j.mem_buf[i]
	}
	if j.mem_buf.cap > 0 {
		unsafe { j.mem_buf.free() }
	}
	j.mem_buf = next
}

fn (mut j Journal) write_raw_bytes(offset u64, src []u8) ! {
	end_off := offset + u64(src.len)
	if j.is_mem {
		j.ensure_mem_extent(end_off)!
		for i in 0 .. src.len {
			j.mem_buf[int(offset) + i] = src[i]
		}
		return
	}
	$if !windows {
		file_pwrite_exact_nix(j.fd, src, offset)!
	} $else {
		file_pwrite_exact_win(j.win_handle, src, offset)!
	}
}

fn (mut j Journal) read_raw_bytes(offset u64, mut dst []u8) ! {
	if j.is_mem {
		end_off := offset + u64(dst.len)
		if end_off > u64(j.mem_buf.len) {
			return errors.new_literal(err_corrupt_record, .corrupt, 'unexpected EOF reading memory journal')
		}
		for i in 0 .. dst.len {
			dst[i] = j.mem_buf[int(offset) + i]
		}
		return
	}
	$if !windows {
		file_pread_exact_nix(j.fd, mut dst, offset)!
	} $else {
		file_pread_exact_win(j.win_handle, mut dst, offset)!
	}
}

fn (mut j Journal) sync_backing() ! {
	if j.is_mem {
		return
	}
	$if !windows {
		file_sync_nix(j.fd, j.cfg.durability)!
	} $else {
		file_sync_win(j.win_handle)!
	}
}

fn (mut j Journal) truncate_backing(size u64) ! {
	if j.is_mem {
		if int(size) <= j.mem_buf.cap {
			j.mem_buf = j.mem_buf[..int(size)]
		}
		return
	}
	$if !windows {
		file_truncate_nix(j.fd, size)!
	} $else {
		file_truncate_win(j.win_handle, size)!
	}
}

fn (mut j Journal) check_write_fault(frame []u8, offset u64) ! {
	j.fault_write_ops++
	if !j.has_fault {
		return
	}
	if j.fault.kind != .disk_full && j.fault.kind != .io_write_error
		&& j.fault.kind != .torn_write {
		return
	}
	if j.fault_write_ops < j.fault.after_ops {
		return
	}
	f := j.fault
	if f.lifetime == .one_shot {
		j.clear_fault()
	}
	match f.kind {
		.disk_full {
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'injected disk_full fault')
		}
		.io_write_error {
			return errors.new_literal(err_io_failed, .unavailable, 'injected io_write_error fault')
		}
		.torn_write {
			j.fenced = true
			mut tb := f.torn_bytes
			if tb > frame.len {
				tb = frame.len
			}
			if tb > 0 {
				j.write_raw_bytes(offset, frame[..tb])!
			}
			return errors.new_literal(err_io_failed, .unavailable, 'injected torn_write fault')
		}
		else {}
	}
}

fn (mut j Journal) check_compact_write_fault() ! {
	j.fault_write_ops++
	if !j.has_fault {
		return
	}
	if j.fault.kind != .disk_full && j.fault.kind != .io_write_error
		&& j.fault.kind != .torn_write {
		return
	}
	if j.fault_write_ops < j.fault.after_ops {
		return
	}
	f := j.fault
	if f.lifetime == .one_shot {
		j.clear_fault()
	}
	if f.kind == .disk_full {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'injected disk_full fault')
	}
	return errors.new_literal(err_io_failed, .unavailable, 'injected io_write_error fault')
}

fn (mut j Journal) check_sync_fault() ! {
	j.fault_sync_ops++
	if !j.has_fault || j.fault.kind != .io_sync_error || j.fault_sync_ops < j.fault.after_ops {
		return
	}
	if j.fault.lifetime == .one_shot {
		j.clear_fault()
	}
	return errors.new_literal(err_io_failed, .unavailable, 'injected io_sync_error fault')
}

fn (mut j Journal) take_read_fault() ?pages.FaultSpec {
	j.fault_read_ops++
	if !j.has_fault {
		return none
	}
	if j.fault.kind != .io_read_error && j.fault.kind != .corrupt_byte {
		return none
	}
	if j.fault_read_ops < j.fault.after_ops {
		return none
	}
	f := j.fault
	if f.lifetime == .one_shot {
		j.clear_fault()
	}
	return f
}

fn push_journal_entry(mut arr []JournalEntry, e JournalEntry) {
	if arr.len < arr.cap {
		arr << e
		return
	}
	new_cap := if arr.cap == 0 { 16 } else { arr.cap * 2 }
	mut next := []JournalEntry{len: arr.len + 1, cap: new_cap}
	for i in 0 .. arr.len {
		next[i] = arr[i]
	}
	next[arr.len] = e
	if arr.cap > 0 {
		unsafe { arr.free() }
	}
	arr = unsafe { next }
}

fn scan_and_recover(raw []u8, cfg JournalConfig) !(u64, RecoveryReport, []JournalEntry, u64, Snapshot, bool) {
	if raw.len < journal_file_header_bytes {
		return errors.new_literal(err_corrupt_record, .corrupt, 'journal shorter than JRHD header')
	}
	has_crc := cfg.checksum == .crc32c
	jrhd := parse_jrhd_header_raw(raw[0..journal_file_header_bytes]) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt_record, .corrupt, 'corrupt JRHD header')
	}
	if !jrhd.magic_ok || jrhd.version != journal_format_version || jrhd.reserved != 0 {
		return errors.new_literal(err_corrupt_record, .corrupt, 'invalid JRHD magic, version, or reserved byte')
	}
	if (jrhd.flags & ~u8(1)) != 0 || ((jrhd.flags & u8(1)) != 0) != has_crc {
		return errors.new_literal(err_corrupt_record, .corrupt, 'JRHD flags or checksum policy mismatch')
	}
	if !has_crc && jrhd.header_crc != 0 {
		return errors.new_literal(err_corrupt_record, .corrupt, 'unexpected non-zero JRHD header crc')
	}
	if has_crc && pages.crc32c(raw[0..36]) != jrhd.header_crc {
		return errors.new_literal(err_corrupt_record, .corrupt, 'JRHD header crc mismatch')
	}
	if jrhd.journal_id == 0 || jrhd.next_seq == 0 {
		return errors.new_literal(err_corrupt_record, .corrupt, 'invalid JRHD journal_id or next_seq')
	}
	if jrhd.snapshot_len == 0 && jrhd.snapshot_seq != 0 {
		return errors.new_literal(err_corrupt_record, .corrupt, 'JRHD snapshot_seq non-zero with empty snapshot_len')
	}
	records_start := u64(journal_file_header_bytes) + u64(jrhd.snapshot_len)
	if records_start > u64(raw.len) || records_start > cfg.max_total_bytes {
		return errors.new_literal(err_corrupt_record, .corrupt, 'JRHD snapshot_len exceeds journal bounds')
	}

	mut snap := Snapshot{}
	mut has_snap := false
	if jrhd.snapshot_len > 0 {
		snap = decode_snapshot(raw[journal_file_header_bytes..int(records_start)], cfg.checksum) or {
			return err
		}
		if snap.jid != jrhd.journal_id || snap.seq_val != jrhd.snapshot_seq {
			snap.destroy()
			return errors.new_literal(err_corrupt_record, .corrupt, 'embedded JSNP metadata mismatch with JRHD')
		}
		snap.off_val = u64(journal_file_header_bytes)
		has_snap = true
	}

	mut entries := []JournalEntry{}
	mut ok := false
	defer {
		if !ok {
			if has_snap {
				snap.destroy()
			}
			if entries.cap > 0 {
				unsafe { entries.free() }
			}
		}
	}

	total_len := u64(raw.len)
	mut pos := records_start
	mut expected_prev_offset := u64(0)
	mut current_last_seq := if jrhd.next_seq > 1 { jrhd.next_seq - 1 } else { u64(0) }
	mut expected_next_event_seq := jrhd.next_seq
	mut first_event_seq := u64(0)
	mut valid_records := u64(0)
	mut last_rec_offset := u64(0)
	mut snapshot_seq := jrhd.snapshot_seq
	mut truncated_tail_bytes := u64(0)
	mut had_corrupt_tail := false

	for pos < total_len {
		rem := total_len - pos
		if rem < u64(record_header_bytes) {
			if cfg.recovery == .strict_fail {
				return errors.new_literal(err_corrupt_record, .corrupt, 'truncated record header at EOF')
			}
			truncated_tail_bytes = rem
			had_corrupt_tail = true
			break
		}

		rhdr := parse_jrnl_header_raw(raw[int(pos)..int(pos) + record_header_bytes]) or {
			errors.destroy_error(err)
			return errors.new_literal(err_corrupt_record, .corrupt, 'failed to parse JRNL header')
		}
		mut header_valid := rhdr.magic_ok && rhdr.version == journal_format_version
			&& (rhdr.kind == 1 || rhdr.kind == 2) && (rhdr.flags & ~u8(1)) == 0
			&& ((rhdr.flags & u8(1)) != 0) == has_crc && rhdr.prev_offset == expected_prev_offset

		if header_valid {
			if !has_crc && rhdr.header_crc != 0 {
				header_valid = false
			} else if has_crc && pages.crc32c(raw[int(pos)..int(pos) + 28]) != rhdr.header_crc {
				header_valid = false
			}
		}
		if header_valid {
			max_plen := if rhdr.kind == 2 {
				cfg.max_record_bytes + u64(record_overhead_bytes)
			} else {
				cfg.max_record_bytes
			}
			if u64(rhdr.payload_len) > max_plen {
				header_valid = false
			}
		}
		if header_valid {
			if rhdr.kind == 1 {
				if rhdr.seq == max_u64 || rhdr.seq != expected_next_event_seq {
					header_valid = false
				}
			} else {
				if rhdr.seq != current_last_seq {
					header_valid = false
				}
			}
		}

		if !header_valid {
			if cfg.recovery == .strict_fail {
				return errors.new_literal(err_corrupt_record, .corrupt, 'corrupt JRNL record header')
			}
			// Anti-interior-corruption check: if remaining bytes exceed one max record
			// or if a valid JRNL header appears later in the stream, this is mid-log corruption.
			max_single_rec := cfg.max_record_bytes + u64(record_overhead_bytes) * u64(2)
			if rem > max_single_rec
				|| has_subsequent_valid_jrnl_header(raw, int(pos) + 1, int(total_len), has_crc) {
				return errors.new_literal(err_corrupt_record, .corrupt, 'mid-log or interior corruption detected')
			}
			truncated_tail_bytes = rem
			had_corrupt_tail = true
			break
		}

		rec_total := u64(record_overhead_bytes) + u64(rhdr.payload_len)
		if rec_total > rem {
			if cfg.recovery == .strict_fail
				|| has_subsequent_valid_jrnl_header(raw, int(pos) + 1, int(total_len), has_crc) {
				return errors.new_literal(err_corrupt_record, .corrupt, 'truncated JRNL record payload or interior length corruption')
			}
			truncated_tail_bytes = rem
			had_corrupt_tail = true
			break
		}

		trailer_off := int(pos) + record_header_bytes + int(rhdr.payload_len)
		pcrc := read_u32_le_at(raw, trailer_off)
		mut payload_valid := true
		if !has_crc && pcrc != 0 {
			payload_valid = false
		} else if has_crc && pages.crc32c(raw[int(pos)..trailer_off]) != pcrc {
			payload_valid = false
		}

		if !payload_valid {
			if cfg.recovery == .strict_fail || pos + rec_total < total_len {
				return errors.new_literal(err_corrupt_record, .corrupt, 'corrupt JRNL payload checksum')
			}
			truncated_tail_bytes = rem
			had_corrupt_tail = true
			break
		}

		kind := byte_to_record_kind(rhdr.kind)!
		if kind == .snapshot_marker {
			mut decoded := decode_snapshot(raw[int(pos) + record_header_bytes..trailer_off],
				cfg.checksum) or {
				if cfg.recovery == .strict_fail || pos + rec_total < total_len {
					return err
				}
				errors.destroy_error(err)
				truncated_tail_bytes = rem
				had_corrupt_tail = true
				break
			}
			if decoded.jid != jrhd.journal_id || decoded.seq_val != rhdr.seq {
				decoded.destroy()
				if cfg.recovery == .strict_fail || pos + rec_total < total_len {
					return errors.new_literal(err_corrupt_record, .corrupt, 'snapshot marker metadata mismatch')
				}
				truncated_tail_bytes = rem
				had_corrupt_tail = true
				break
			}
			decoded.off_val = pos
			if has_snap {
				snap.destroy()
			}
			snap = decoded
			has_snap = true
			snapshot_seq = snap.seq_val
		} else {
			if first_event_seq == 0 {
				first_event_seq = rhdr.seq
			}
			current_last_seq = rhdr.seq
			expected_next_event_seq = rhdr.seq + 1
		}

		// Grow entries manually to avoid uncapped append leaks under -gc none.
		push_journal_entry(mut entries, JournalEntry{
			offset:      pos
			seq:         rhdr.seq
			kind:        kind
			total_bytes: u32(rec_total)
		})

		valid_records++
		last_rec_offset = pos
		expected_prev_offset = pos
		pos += rec_total
	}

	if has_snap && snap.seq_val > current_last_seq {
		return errors.new_literal(err_corrupt_record, .corrupt, 'embedded snapshot sequence exceeds journal last_seq')
	}

	report := RecoveryReport{
		journal_id:           jrhd.journal_id
		valid_records:        valid_records
		valid_bytes:          pos
		first_seq:            first_event_seq
		last_seq:             current_last_seq
		next_seq:             expected_next_event_seq
		snapshot_seq:         snapshot_seq
		truncated_tail_bytes: truncated_tail_bytes
		had_corrupt_tail:     had_corrupt_tail
	}
	ok = true
	return jrhd.journal_id, report, entries, last_rec_offset, snap, has_snap
}

fn open_file_internal(path string, cfg JournalConfig, exclusive bool) !Journal {
	cfg.validate()!
	if path == '' || cfg.durability == .memory_only {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid file journal config')
	}
	mut lock_fd := i32(-1)
	mut lock_win_h := unsafe { nil }
	mut fd := i32(-1)
	mut win_h := unsafe { nil }
	mut file_sz := u64(0)
	mut ok := false
	defer {
		if !ok {
			$if !windows {
				file_close_nix(fd) or { errors.destroy_error(err) }
				release_journal_lock_nix(lock_fd)
			} $else {
				file_close_win(win_h) or { errors.destroy_error(err) }
				release_journal_lock_win(lock_win_h)
			}
		}
	}
	if exclusive {
		$if !windows {
			jlock := acquire_journal_lock_nix(path)!
			lock_fd = jlock.fd
		} $else {
			jlock := acquire_journal_lock_win(path)!
			lock_win_h = jlock.win_handle
		}
	}
	$if !windows {
		fd, file_sz = file_open_nix(path, cfg.durability == .fsync_full)!
	} $else {
		win_h, file_sz = file_open_win(path)!
	}

	has_crc := cfg.checksum == .crc32c
	if file_sz == 0 {
		jid := next_journal_id()
		mut hdr := []u8{len: journal_file_header_bytes, cap: journal_file_header_bytes}
		defer {
			unsafe { hdr.free() }
		}
		encode_jrhd_header(mut hdr, jid, 1, 0, 0, has_crc)!
		$if !windows {
			file_pwrite_exact_nix(fd, hdr, 0)!
			if cfg.durability == .fsync_data || cfg.durability == .fsync_full {
				file_sync_nix(fd, cfg.durability)!
			}
		} $else {
			file_pwrite_exact_win(win_h, hdr, 0)!
			if cfg.durability == .fsync_data || cfg.durability == .fsync_full {
				file_sync_win(win_h)!
			}
		}
		ok = true
		return Journal{
			jid:             jid
			cfg:             cfg
			report:          RecoveryReport{
				journal_id:  jid
				valid_bytes: u64(journal_file_header_bytes)
				next_seq:    1
			}
			is_mem:          false
			file_path:       path.clone()
			fd:              fd
			win_handle:      win_h
			lock_fd:         lock_fd
			lock_win_handle: lock_win_h
			generation:      1
			initialized:     true
		}
	}

	if file_sz > cfg.max_total_bytes || file_sz > u64(max_int) {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'journal file exceeds max_total_bytes')
	}
	mut raw := []u8{len: int(file_sz), cap: int(file_sz)}
	defer {
		unsafe { raw.free() }
	}
	$if !windows {
		file_pread_exact_nix(fd, mut raw, 0)!
	} $else {
		file_pread_exact_win(win_h, mut raw, 0)!
	}
	jid, report, entries, last_off, snap, has_snap := scan_and_recover(raw, cfg)!
	if report.had_corrupt_tail {
		$if !windows {
			file_truncate_nix(fd, report.valid_bytes) or {
				mut s := snap
				s.destroy()
				if entries.cap > 0 {
					unsafe { entries.free() }
				}
				return err
			}
		} $else {
			file_truncate_win(win_h, report.valid_bytes) or {
				mut s := snap
				s.destroy()
				if entries.cap > 0 {
					unsafe { entries.free() }
				}
				return err
			}
		}
	}
	ok = true
	return Journal{
		jid:             jid
		cfg:             cfg
		report:          report
		is_mem:          false
		file_path:       path.clone()
		fd:              fd
		win_handle:      win_h
		lock_fd:         lock_fd
		lock_win_handle: lock_win_h
		entries:         entries
		last_rec_offset: last_off
		synced_seq_val:  if cfg.durability == .fsync_data || cfg.durability == .fsync_full {
			report.last_seq
		} else {
			u64(0)
		}
		generation:      1
		latest_snap:     snap
		has_snapshot:    has_snap
		initialized:     true
	}
}

// open_file opens or creates a file-backed Journal at path and runs configured recovery.
// It does not acquire a cross-process lock; use open_file_exclusive for opt-in single-writer locking.
pub fn open_file(path string, cfg JournalConfig) !Journal {
	return open_file_internal(path, cfg, false)
}

// open_file_exclusive opens or creates a file-backed Journal at path while holding an exclusive
// non-blocking lock on the sidecar `<path>.lock` (mode 0600, O_NOFOLLOW on POSIX; share=0 on
// Windows). The lock is never bound to the data inode (so compaction renames stay protected) and
// is never unlinked on close()/destroy(). Returns err_conflict (.conflict) if already locked.
pub fn open_file_exclusive(path string, cfg JournalConfig) !Journal {
	return open_file_internal(path, cfg, true)
}

// open_file_readonly reads an existing regular journal file at path into an immutable in-memory
// snapshot without writing headers, truncating, creating a lock sidecar, or holding the OS fd open.
// Requires .strict_fail and file-backed durability. Rejects symlinks, non-regular files, and
// corrupt or oversized images. Append, snapshot, compact_before, and sync return err_read_only.
// Do not modify the backing file while it is being read.
pub fn open_file_readonly(path string, cfg JournalConfig) !Journal {
	cfg.validate()!
	if path == '' || cfg.durability == .memory_only || cfg.recovery != .strict_fail {
		return errors.new_literal(err_invalid_config, .invalid_input, 'read-only file journal requires strict recovery')
	}
	mut raw := []u8{}
	$if !windows {
		raw = file_read_all_readonly_nix(path, cfg.max_total_bytes)!
	} $else {
		raw = file_read_all_readonly_win(path, cfg.max_total_bytes)!
	}
	mut ok := false
	defer {
		if !ok && raw.cap > 0 {
			unsafe { raw.free() }
		}
	}
	if raw.len < journal_file_header_bytes {
		return errors.new_literal(err_corrupt_record, .corrupt, 'journal header is missing or truncated')
	}
	jid, report, entries, last_off, snap, has_snap := scan_and_recover(raw, cfg)!
	ok = true
	return Journal{
		jid:             jid
		cfg:             cfg
		report:          report
		is_mem:          true
		mem_buf:         raw
		read_only:       true
		entries:         entries
		last_rec_offset: last_off
		generation:      1
		latest_snap:     snap
		has_snapshot:    has_snap
		initialized:     true
	}
}

// open_memory creates an in-memory Journal supporting fault injection and prefix recovery.
pub fn open_memory(cfg JournalConfig) !Journal {
	cfg.validate()!
	jid := next_journal_id()
	has_crc := cfg.checksum == .crc32c
	mut buf := []u8{len: journal_file_header_bytes, cap: 256}
	mut ok := false
	defer {
		if !ok {
			unsafe { buf.free() }
		}
	}
	encode_jrhd_header(mut buf, jid, 1, 0, 0, has_crc)!
	ok = true
	return Journal{
		jid:         jid
		cfg:         cfg
		report:      RecoveryReport{
			journal_id:  jid
			valid_bytes: u64(journal_file_header_bytes)
			next_seq:    1
		}
		is_mem:      true
		mem_buf:     buf
		generation:  1
		initialized: true
	}
}

// open_memory_from_bytes opens an in-memory Journal from raw framed bytes, running recovery.
pub fn open_memory_from_bytes(raw []u8, cfg JournalConfig) !Journal {
	cfg.validate()!
	if u64(raw.len) > cfg.max_total_bytes {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'raw journal exceeds max_total_bytes')
	}
	jid, report, entries, last_off, snap, has_snap := scan_and_recover(raw, cfg)!
	valid_len := int(report.valid_bytes)
	cap_len := if valid_len < 256 { 256 } else { valid_len }
	mut buf := []u8{len: valid_len, cap: cap_len}
	for i in 0 .. valid_len {
		buf[i] = raw[i]
	}
	return Journal{
		jid:             jid
		cfg:             cfg
		report:          report
		is_mem:          true
		mem_buf:         buf
		entries:         entries
		last_rec_offset: last_off
		synced_seq_val:  if cfg.durability == .memory_only { report.last_seq } else { u64(0) }
		generation:      1
		latest_snap:     snap
		has_snapshot:    has_snap
		initialized:     true
	}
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
	return j.synced_seq_val
}

// size_bytes returns the current valid byte length of the journal (header + snapshot + records).
pub fn (j &Journal) size_bytes() u64 {
	return j.report.valid_bytes
}

// copy_raw_bytes_into copies the raw journal bytes into dst, failing atomically if dst is too small.
pub fn (j &Journal) copy_raw_bytes_into(mut dst []u8) !int {
	j.check_ready()!
	if j.report.valid_bytes > u64(max_int) || u64(dst.len) < j.report.valid_bytes {
		return errors.new_literal(err_buffer_too_small, .invalid_input, 'destination buffer too small for journal bytes')
	}
	total := int(j.report.valid_bytes)
	if j.is_mem {
		for i in 0 .. total {
			dst[i] = j.mem_buf[i]
		}
		return total
	}
	$if !windows {
		file_pread_exact_nix(j.fd, mut dst[..total], 0)!
	} $else {
		file_pread_exact_win(j.win_handle, mut dst[..total], 0)!
	}
	return total
}

// set_fault installs a deterministic fault specification on j.
pub fn (mut j Journal) set_fault(spec pages.FaultSpec) ! {
	j.check_ready()!
	spec.validate()!
	j.fault = spec
	j.has_fault = true
	j.fault_write_ops = 0
	j.fault_read_ops = 0
	j.fault_sync_ops = 0
}

// clear_fault clears any active fault specification on j.
pub fn (mut j Journal) clear_fault() {
	j.has_fault = false
	j.fault = pages.FaultSpec{}
	j.fault_write_ops = 0
	j.fault_read_ops = 0
	j.fault_sync_ops = 0
}

// append writes a framed event record with monotonic sequence number.
// Note: under .buffered_write, append does NOT imply fsync (RecordMeta.synced == false).
pub fn (mut j Journal) append(payload []u8) !RecordMeta {
	j.check_writable()!
	if j.report.next_seq == 0 || j.report.next_seq == max_u64 {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'journal sequence number overflow')
	}
	if u64(payload.len) > j.cfg.max_record_bytes {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'payload exceeds max_record_bytes')
	}
	rec_bytes := u64(record_overhead_bytes) + u64(payload.len)
	new_total := memory.checked_add_u64(j.report.valid_bytes, rec_bytes) or {
		errors.destroy_error(err)
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'journal size overflow')
	}
	if new_total > j.cfg.max_total_bytes {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'journal exceeds max_total_bytes')
	}

	seq := j.report.next_seq
	off := j.report.valid_bytes
	has_crc := j.cfg.checksum == .crc32c
	mut frame := []u8{len: int(rec_bytes), cap: int(rec_bytes)}
	defer {
		unsafe { frame.free() }
	}
	_ = encode_jrnl_frame(mut frame, .event, seq, j.last_rec_offset, payload, has_crc)!

	j.check_write_fault(frame, off)!
	j.write_raw_bytes(off, frame) or {
		j.fenced = true
		return err
	}

	mut is_synced := false
	if j.cfg.durability == .fsync_data || j.cfg.durability == .fsync_full {
		j.check_sync_fault() or {
			j.fenced = true
			return err
		}
		j.sync_backing() or {
			j.fenced = true
			return err
		}
		j.synced_seq_val = seq
		is_synced = true
	} else if j.cfg.durability == .memory_only {
		j.synced_seq_val = seq
		is_synced = true
	}

	j.append_entry(JournalEntry{
		offset:      off
		seq:         seq
		kind:        .event
		total_bytes: u32(rec_bytes)
	})
	j.last_rec_offset = off
	j.report = RecoveryReport{
		journal_id:           j.report.journal_id
		valid_records:        j.report.valid_records + 1
		valid_bytes:          new_total
		first_seq:            if j.report.first_seq == 0 { seq } else { j.report.first_seq }
		last_seq:             seq
		next_seq:             seq + 1
		snapshot_seq:         j.report.snapshot_seq
		truncated_tail_bytes: j.report.truncated_tail_bytes
		had_corrupt_tail:     j.report.had_corrupt_tail
	}

	return RecordMeta{
		seq:         seq
		offset:      off
		total_bytes: u32(rec_bytes)
		synced:      is_synced
	}
}

fn (mut j Journal) read_record_at_offset(offset u64, expected_prev u64, check_prev bool) !Record {
	if offset < u64(journal_file_header_bytes)
		|| j.report.valid_bytes < u64(record_overhead_bytes)
		|| offset > j.report.valid_bytes - u64(record_overhead_bytes) {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'record offset out of bounds')
	}
	mut hdr_buf := []u8{len: record_header_bytes, cap: record_header_bytes}
	defer {
		unsafe { hdr_buf.free() }
	}
	f_opt := j.take_read_fault()
	if f := f_opt {
		if f.kind == .io_read_error {
			return errors.new_literal(err_io_failed, .unavailable, 'injected io_read_error fault')
		}
	}
	j.read_raw_bytes(offset, mut hdr_buf)!
	if f := f_opt {
		if f.kind == .corrupt_byte && f.corrupt_offset < record_header_bytes {
			hdr_buf[f.corrupt_offset] ^= f.corrupt_mask
		}
	}

	rhdr := parse_jrnl_header_raw(hdr_buf) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt_record, .corrupt, 'corrupt record header')
	}
	has_crc := j.cfg.checksum == .crc32c
	if !rhdr.magic_ok || rhdr.version != journal_format_version || (rhdr.flags & ~u8(1)) != 0
		|| ((rhdr.flags & u8(1)) != 0) != has_crc {
		return errors.new_literal(err_corrupt_record, .corrupt, 'invalid record header fields')
	}
	if !has_crc && rhdr.header_crc != 0 {
		return errors.new_literal(err_corrupt_record, .corrupt, 'unexpected non-zero header crc')
	}
	if has_crc && pages.crc32c(hdr_buf[0..28]) != rhdr.header_crc {
		return errors.new_literal(err_corrupt_record, .corrupt, 'record header crc mismatch')
	}
	kind := byte_to_record_kind(rhdr.kind)!
	if check_prev && rhdr.prev_offset != expected_prev {
		return errors.new_literal(err_corrupt_record, .corrupt, 'record prev_offset mismatch')
	}
	max_plen := if kind == .snapshot_marker {
		j.cfg.max_record_bytes + u64(record_overhead_bytes)
	} else {
		j.cfg.max_record_bytes
	}
	if u64(rhdr.payload_len) > max_plen {
		return errors.new_literal(err_corrupt_record, .corrupt, 'record payload_len exceeds limit')
	}
	rec_total := u64(record_overhead_bytes) + u64(rhdr.payload_len)
	if rec_total > j.report.valid_bytes - offset {
		return errors.new_literal(err_corrupt_record, .corrupt, 'record extends past valid journal end')
	}

	mut full := []u8{len: int(rec_total), cap: int(rec_total)}
	defer {
		unsafe { full.free() }
	}
	j.read_raw_bytes(offset, mut full)!
	if f := f_opt {
		if f.kind == .corrupt_byte && f.corrupt_offset < full.len {
			full[f.corrupt_offset] ^= f.corrupt_mask
		}
	}
	trailer_off := record_header_bytes + int(rhdr.payload_len)
	pcrc := read_u32_le_at(full, trailer_off)
	if !has_crc && pcrc != 0 {
		return errors.new_literal(err_corrupt_record, .corrupt, 'unexpected non-zero payload crc')
	}
	if has_crc && pages.crc32c(full[0..trailer_off]) != pcrc {
		return errors.new_literal(err_corrupt_record, .corrupt, 'record payload crc mismatch')
	}

	payload := clone_bytes(full[record_header_bytes..trailer_off])
	return Record{
		seq_val:     rhdr.seq
		off_val:     offset
		kind_val:    kind
		crc_val:     pcrc
		payload:     payload
		initialized: true
	}
}

// read_at reads and verifies the framed record starting at byte offset in the current generation.
pub fn (mut j Journal) read_at(offset u64) !Record {
	j.check_ready()!
	return j.read_record_at_offset(offset, 0, false)
}

// read_seq reads and verifies the framed event record with sequence number seq.
pub fn (mut j Journal) read_seq(seq u64) !Record {
	j.check_ready()!
	if seq == 0 {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'sequence number must be >= 1')
	}
	for i in 0 .. j.entries.len {
		e := j.entries[i]
		if e.kind == .event && e.seq == seq {
			expected_prev := if i == 0 { u64(0) } else { j.entries[i - 1].offset }
			return j.read_record_at_offset(e.offset, expected_prev, true)
		}
	}
	return errors.new_literal(err_out_of_bounds, .invalid_input, 'sequence number not found in journal')
}

// sync executes the explicit OS persistence barrier and updates synced_seq().
pub fn (mut j Journal) sync() ! {
	j.check_writable()!
	j.check_sync_fault() or {
		j.fenced = true
		return err
	}
	j.sync_backing() or {
		j.fenced = true
		return err
	}
	j.synced_seq_val = j.report.last_seq
}

// snapshot persists a checksummed checkpoint aligned to j's current last_seq() and returns it.
pub fn (mut j Journal) snapshot(state []u8) !Snapshot {
	j.check_writable()!
	if u64(state.len) > j.cfg.max_record_bytes {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'snapshot state exceeds max_record_bytes')
	}
	jsnp_len := record_overhead_bytes + state.len
	rec_bytes := u64(record_overhead_bytes) + u64(jsnp_len)
	new_total := memory.checked_add_u64(j.report.valid_bytes, rec_bytes) or {
		errors.destroy_error(err)
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'journal size overflow')
	}
	if new_total > j.cfg.max_total_bytes {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'journal exceeds max_total_bytes')
	}

	has_crc := j.cfg.checksum == .crc32c
	at_seq := j.report.last_seq
	mut jsnp_buf := []u8{len: jsnp_len, cap: jsnp_len}
	defer {
		unsafe { jsnp_buf.free() }
	}
	jsnp_crc := encode_jsnp_frame(mut jsnp_buf, j.jid, at_seq, state, has_crc)!

	off := j.report.valid_bytes
	mut frame := []u8{len: int(rec_bytes), cap: int(rec_bytes)}
	defer {
		unsafe { frame.free() }
	}
	_ = encode_jrnl_frame(mut frame, .snapshot_marker, at_seq, j.last_rec_offset, jsnp_buf,
		has_crc)!

	j.check_write_fault(frame, off)!
	j.write_raw_bytes(off, frame) or {
		j.fenced = true
		return err
	}

	if j.cfg.durability == .fsync_data || j.cfg.durability == .fsync_full {
		j.check_sync_fault() or {
			j.fenced = true
			return err
		}
		j.sync_backing() or {
			j.fenced = true
			return err
		}
	}

	j.append_entry(JournalEntry{
		offset:      off
		seq:         at_seq
		kind:        .snapshot_marker
		total_bytes: u32(rec_bytes)
	})
	j.last_rec_offset = off
	j.report = RecoveryReport{
		journal_id:           j.report.journal_id
		valid_records:        j.report.valid_records + 1
		valid_bytes:          new_total
		first_seq:            j.report.first_seq
		last_seq:             j.report.last_seq
		next_seq:             j.report.next_seq
		snapshot_seq:         at_seq
		truncated_tail_bytes: j.report.truncated_tail_bytes
		had_corrupt_tail:     j.report.had_corrupt_tail
	}

	if j.has_snapshot {
		j.latest_snap.destroy()
	}
	j.latest_snap = Snapshot{
		jid:         j.jid
		seq_val:     at_seq
		off_val:     off
		crc_val:     jsnp_crc
		has_crc:     has_crc
		payload:     clone_bytes(state)
		initialized: true
	}
	j.has_snapshot = true
	return clone_snapshot(&j.latest_snap)
}

// latest_snapshot loads and verifies the latest persisted snapshot from j (fails err_out_of_bounds if none).
pub fn (j &Journal) latest_snapshot() !Snapshot {
	j.check_ready()!
	if !j.has_snapshot || !j.latest_snap.initialized {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'no snapshot persisted in journal')
	}
	return clone_snapshot(&j.latest_snap)
}

// verify_snapshot checks snap's CRC32C, journal_id binding, and sequence alignment against j.
pub fn (j &Journal) verify_snapshot(snap &Snapshot) ! {
	j.check_ready()!
	if !snap.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'snapshot uninitialized')
	}
	if snap.jid != j.jid {
		return errors.new_literal(err_snapshot_misaligned, .conflict, 'snapshot journal_id mismatch')
	}
	if snap.seq_val > j.report.last_seq {
		return errors.new_literal(err_snapshot_misaligned, .conflict, 'snapshot at_seq exceeds journal last_seq')
	}
	has_crc := j.cfg.checksum == .crc32c
	if snap.has_crc != has_crc {
		return errors.new_literal(err_corrupt_record, .corrupt, 'snapshot checksum policy mismatch')
	}
	total := record_overhead_bytes + snap.payload.len
	mut tmp := []u8{len: total, cap: total}
	defer {
		unsafe { tmp.free() }
	}
	computed_crc := encode_jsnp_frame(mut tmp, snap.jid, snap.seq_val, snap.payload, has_crc)!
	if computed_crc != snap.crc_val {
		return errors.new_literal(err_corrupt_record, .corrupt, 'snapshot checksum mismatch')
	}
}

// compact_before atomically rewrites j embedding the latest verified snapshot and retaining
// records with seq >= seq_floor (rebasing prev_offset/CRCs while preserving seq and next_seq).
pub fn (mut j Journal) compact_before(seq_floor u64) !u64 {
	j.check_writable()!
	if seq_floor == 0 || seq_floor > j.report.next_seq {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'seq_floor out of bounds')
	}
	if j.inspection_id != 0 {
		return errors.new_literal(err_inspection_pinned, .conflict, 'compaction would rewrite pinned journal frames')
	}
	if !j.has_snapshot || !j.latest_snap.initialized || j.latest_snap.seq_val < seq_floor - 1 {
		return errors.new_literal(err_snapshot_misaligned, .conflict, 'cannot compact past latest persisted snapshot')
	}
	j.verify_snapshot(&j.latest_snap)!

	has_crc := j.cfg.checksum == .crc32c
	jsnp_len := record_overhead_bytes + j.latest_snap.payload.len

	mut new_size := u64(journal_file_header_bytes) + u64(jsnp_len)
	mut retained_count := 0
	mut first_retained_preview := u64(0)
	for i in 0 .. j.entries.len {
		e := j.entries[i]
		if e.kind == .event && e.seq >= seq_floor {
			if first_retained_preview == 0 {
				first_retained_preview = e.seq
			}
			new_size += u64(e.total_bytes)
			retained_count++
		}
	}
	if new_size > j.cfg.max_total_bytes || new_size > u64(max_int) {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'compacted journal exceeds max_total_bytes')
	}

	cap_len := if int(new_size) < 256 && j.is_mem { 256 } else { int(new_size) }
	mut new_buf := []u8{len: int(new_size), cap: cap_len}
	mut ok := false
	defer {
		if !ok && new_buf.cap > 0 {
			unsafe { new_buf.free() }
		}
	}

	effective_base := if first_retained_preview > 0 {
		first_retained_preview
	} else {
		j.report.next_seq
	}
	encode_jrhd_header(mut new_buf[0..journal_file_header_bytes], j.jid, effective_base,
		j.latest_snap.seq_val, u32(jsnp_len), has_crc)!
	encode_jsnp_frame_discard_crc(mut new_buf[journal_file_header_bytes..journal_file_header_bytes + jsnp_len],
		j.jid, j.latest_snap.seq_val, j.latest_snap.payload, has_crc)!

	mut new_entries := []JournalEntry{len: retained_count, cap: retained_count}
	defer {
		if !ok && new_entries.cap > 0 {
			unsafe { new_entries.free() }
		}
	}

	mut write_pos := u64(journal_file_header_bytes) + u64(jsnp_len)
	mut prev_off := u64(0)
	mut first_retained_seq := u64(0)
	mut last_retained_off := u64(0)
	mut entry_idx := 0

	for i in 0 .. j.entries.len {
		e := j.entries[i]
		if e.kind != .event || e.seq < seq_floor {
			continue
		}
		mut rec := j.read_record_at_offset(e.offset, 0, false)!
		rec_len := u64(record_overhead_bytes) + u64(rec.payload.len)
		_ = encode_jrnl_frame(mut new_buf[int(write_pos)..int(write_pos + rec_len)], .event,
			rec.seq_val, prev_off, rec.payload, has_crc) or {
			rec.destroy()
			return err
		}
		rec.destroy()
		new_entries[entry_idx] = JournalEntry{
			offset:      write_pos
			seq:         e.seq
			kind:        .event
			total_bytes: u32(rec_len)
		}
		entry_idx++
		if first_retained_seq == 0 {
			first_retained_seq = e.seq
		}
		last_retained_off = write_pos
		prev_off = write_pos
		write_pos += rec_len
	}

	if j.is_mem {
		j.check_compact_write_fault()!
		if j.mem_buf.cap > 0 {
			unsafe { j.mem_buf.free() }
		}
		j.mem_buf = new_buf
	} else {
		$if !windows {
			compact_replace_file_nix(mut j, new_buf)!
		} $else {
			compact_replace_file_win(mut j, new_buf)!
		}
		unsafe { new_buf.free() }
	}

	if j.entries.cap > 0 {
		unsafe { j.entries.free() }
	}
	j.entries = new_entries
	ok = true

	old_valid := j.report.valid_bytes
	j.last_rec_offset = last_retained_off
	j.latest_snap.off_val = u64(journal_file_header_bytes)
	j.generation++
	j.report = RecoveryReport{
		journal_id:    j.jid
		valid_records: u64(retained_count)
		valid_bytes:   new_size
		first_seq:     first_retained_seq
		last_seq:      if j.report.next_seq > 1 { j.report.next_seq - 1 } else { u64(0) }
		next_seq:      j.report.next_seq
		snapshot_seq:  j.latest_snap.seq_val
	}
	if old_valid > new_size {
		return old_valid - new_size
	}
	return 0
}

// replay_from opens a fallible ReplayCursor starting at from_seq (1-based).
pub fn (mut j Journal) replay_from(from_seq u64) !ReplayCursor {
	j.check_ready()!
	if from_seq == 0 {
		return errors.new_literal(err_out_of_bounds, .invalid_input, 'replay_from seq must be >= 1')
	}
	mut start_pos := j.report.valid_bytes
	for i in 0 .. j.entries.len {
		e := j.entries[i]
		if e.seq >= from_seq {
			start_pos = e.offset
			break
		}
	}
	return ReplayCursor{
		journal_id:  j.jid
		generation:  j.generation
		pos:         start_pos
		initialized: true
	}
}

// export_to streams valid journal bytes to writer while honoring context cancellation.
pub fn (mut j Journal) export_to(ctx &bctx.Context, writer byteio.WriterRef) !u64 {
	j.check_ready()!
	check_ctx_valid(ctx)!
	total := j.report.valid_bytes
	chunk_cap := 4096
	mut chunk := []u8{len: chunk_cap, cap: chunk_cap}
	defer {
		unsafe { chunk.free() }
	}
	mut pos := u64(0)
	for pos < total {
		check_ctx_valid(ctx)!
		rem := total - pos
		n := if rem < u64(chunk_cap) { int(rem) } else { chunk_cap }
		j.read_raw_bytes(pos, mut chunk[..n])!
		mut off := 0
		for off < n {
			check_ctx_valid(ctx)!
			wrote := writer.write(chunk[off..n])!
			if wrote <= 0 {
				return errors.new_literal(err_io_failed, .unavailable, 'export writer made zero progress')
			}
			off += wrote
		}
		pos += u64(n)
	}
	return total
}

// close closes the journal and releases its OS descriptor(s) idempotently.
// When opened with open_file_exclusive, the sidecar lock descriptor is released
// after the data descriptor without unlinking the .lock file.
pub fn (mut j Journal) close() ! {
	if !j.initialized || j.closed {
		return
	}
	j.closed = true
	defer {
		$if !windows {
			release_journal_lock_nix(j.lock_fd)
			j.lock_fd = -1
		} $else {
			release_journal_lock_win(j.lock_win_handle)
			j.lock_win_handle = unsafe { nil }
		}
	}
	if !j.is_mem {
		$if !windows {
			fd := j.fd
			j.fd = -1
			file_close_nix(fd)!
		} $else {
			h := j.win_handle
			j.win_handle = unsafe { nil }
			file_close_win(h)!
		}
	}
}

// destroy closes the journal and frees all owned heap memory idempotently under -gc none.
pub fn (mut j Journal) destroy() {
	if !j.initialized {
		return
	}
	j.close() or { errors.destroy_error(err) }
	j.initialized = false
	if j.mem_buf.cap > 0 {
		unsafe { j.mem_buf.free() }
	}
	j.mem_buf = []u8{}
	if j.entries.cap > 0 {
		unsafe { j.entries.free() }
	}
	j.entries = []JournalEntry{}
	if j.has_snapshot {
		j.latest_snap.destroy()
		j.has_snapshot = false
	}
	if j.file_path.len > 0 {
		unsafe { j.file_path.free() }
		j.file_path = ''
	}
}
