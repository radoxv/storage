// Module wal implements the V6 storage.log surface (named wal to avoid shadowing vlib/log):
// transactional Write-Ahead Logging with 72-byte header-CRC32C SWAL framing (u32 image lengths
// supporting full 65536-byte pages), WAL-before-page enforcement, strict 2PL page ownership
// for sound ARIES repeat-history redo + CLR undo, safe active-tx/dirty-page checkpointing,
// and WAL-bound thread-safe CommitGroup.
// Layer 1: depends on storage.pages only internally.
module wal

import base.context as bctx
import base.errors
import codec
import memory
import os
import storage.pages
import sync
import sync.stdatomic

// Binary framing constants for WLHD file header and SWAL records.
pub const wal_file_header_magic = [u8(`W`), `L`, `H`, `D`]!
pub const wal_magic = [u8(`S`), `W`, `A`, `L`]!
pub const wal_format_version = u16(1)
pub const wal_file_header_bytes = 36
pub const wal_header_bytes = 72
pub const wal_trailer_bytes = 4
pub const wal_overhead_bytes = 76

// Local stable error codes for module storage.wal (40300..40399).
pub const err_invalid_config = 40301
pub const err_uninitialized = 40302
pub const err_closed = 40303
pub const err_corrupt_record = 40304
pub const err_limit_exceeded = 40305
pub const err_checkpoint_unsafe = 40306
pub const err_wal_order_violation = 40307
pub const err_io_failed = 40308
pub const err_invalid_tx = 40309
pub const err_canceled = 40310
pub const err_deadline_exceeded = 40311
pub const err_buffer_too_small = 40312
pub const err_page_locked = 40313
pub const err_invalid_context = 40314

// Lsn is a monotonically increasing Log Sequence Number (0 = invalid/none).
pub struct Lsn {
	val u64
}

// new_lsn constructs a validated positive Lsn.
pub fn new_lsn(val u64) !Lsn {
	if val == 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'lsn must be >= 1')
	}
	return Lsn{
		val: val
	}
}

// raw returns the underlying numeric LSN (0 if invalid).
pub fn (l Lsn) raw() u64 {
	return l.val
}

// is_valid reports whether l is a positive LSN.
pub fn (l Lsn) is_valid() bool {
	return l.val > 0
}

// WalRecordKind classifies framed transactional WAL records.
pub enum WalRecordKind {
	unset
	tx_begin
	page_write
	tx_commit
	tx_abort
	clr
	checkpoint_begin
	checkpoint_end
}

// WalRecoveryPolicy selects handling of torn trailing WAL frames at EOF.
// Mid-log corruption ALWAYS fails closed. Zero value .unset fails closed.
pub enum WalRecoveryPolicy {
	unset
	strict_fail
	truncate_corrupt_tail
}

// WalConfig configures durability, checksum, recovery policy, and byte ceilings.
// Note: max_record_bytes caps (before_image.len + after_image.len) per WAL record;
// max_wal_bytes caps total WAL bytes including the 36-byte WLHD header and record framing.
pub struct WalConfig {
pub:
	durability       pages.DurabilityMode
	checksum         codec.ChecksumPolicy
	recovery         WalRecoveryPolicy
	max_record_bytes u64
	max_wal_bytes    u64
}

// validate verifies that all WalConfig policies and bounds are explicitly set.
pub fn (c WalConfig) validate() ! {
	if c.durability == .unset || c.checksum == .unset || c.recovery == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'wal policies must not be unset')
	}
	overhead := u64(wal_file_header_bytes + wal_overhead_bytes)
	if c.max_record_bytes == 0 || c.max_wal_bytes == 0
		|| c.max_record_bytes > u64(max_int) - overhead || c.max_wal_bytes > u64(max_int) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid wal byte limits')
	}
	min_wal := memory.checked_add_u64(c.max_record_bytes, overhead) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'wal record size overflow')
	}
	if c.max_wal_bytes < min_wal {
		return errors.new_literal(err_invalid_config, .invalid_input, 'max_wal_bytes smaller than header plus single record')
	}
}

// PageWriteDesc describes a physical whole-page modification recorded in SWAL.
// Explicitly distinguishes an empty allocated page (before_existed == true, before_image.len == 0)
// from a newly allocated page (before_existed == false).
pub struct PageWriteDesc {
pub:
	page_id        pages.PageId
	page_kind      pages.PageKind
	before_existed bool
	before_image   []u8
	after_image    []u8
}

// CheckpointRecord summarizes a completed safe checkpoint operation.
pub struct CheckpointRecord {
pub:
	checkpoint_lsn Lsn
	next_lsn       Lsn
	truncated_recs u64
	remaining_recs u64
}

// RecoveryStats summarizes one idempotent ARIES-style repeat-history redo and CLR undo pass.
pub struct RecoveryStats {
pub:
	records_scanned      u64
	committed_txs        u64
	aborted_txs          u64
	redo_applied         u64
	redo_skipped_idemp   u64
	undo_applied         u64
	clrs_written         u64
	truncated_tail_bytes u64
	had_corrupt_tail     bool
}

// CommittedWriteFn visits committed page_write records in ascending LSN order.
pub type CommittedWriteFn = fn (lsn u64, tx_id u64, page_id pages.PageId, after_image []u8, user_data voidptr) !

enum WalTxStatus {
	active
	committed
	aborted
}

struct WalTxState {
mut:
	tx_id         u64
	status        WalTxStatus
	first_lsn     u64
	last_lsn      u64
	undo_next_lsn u64
	abort_lsn     u64
}

struct WalMemRecord {
	lsn            u64
	offset         u64
	total_len      u32
	kind           WalRecordKind
	tx_id          u64
	prev_lsn       u64
	undo_next_lsn  u64
	page_id        pages.PageId
	page_kind      pages.PageKind
	before_existed bool
	before_len     u32
	after_len      u32
}

struct RawWlhdHeader {
	magic_ok       bool
	version        u16
	flags          u8
	reserved       u8
	wal_id         u64
	checkpoint_lsn u64
	next_lsn       u64
	header_crc32c  u32
}

struct RawSwalHeader {
	magic_ok       bool
	version        u16
	kind           u8
	flags          u8
	wal_id         u64
	lsn            u64
	tx_id          u64
	prev_lsn       u64
	undo_next_lsn  u64
	page_id        u64
	page_kind      u8
	before_existed u8
	reserved       u16
	before_len     u32
	after_len      u32
	header_crc32c  u32
}

struct GlobalWalCounters {
mut:
	wal_id        u64 = 1
	instance_id   u64 = 1
	group_id      u64 = 1
	inspection_id u64 = 1
}

const wal_counters = GlobalWalCounters{}

fn next_wal_id() !u64 {
	$if !windows {
		if rnd := os_random_u64_nix() {
			return rnd
		}
	}
	ptr := unsafe { &u64(&wal_counters.wal_id) }
	mut seq := u64(0)
	for {
		cur := stdatomic.load_u64(ptr)
		if stdatomic.compare_and_swap_u64(ptr, cur, cur + 1) {
			seq = cur
			break
		}
	}
	mut z := seq ^ (u64(os.getpid()) << 32) ^ u64(C.time(unsafe { nil }))
	z = (z ^ (z >> 30)) * u64(0xbf58476d1ce4e5b9)
	z = (z ^ (z >> 27)) * u64(0x94d049bb133111eb)
	z = z ^ (z >> 31)
	if z == 0 {
		z = seq
	}
	if z == 0 {
		return errors.new_literal(err_io_failed, .unavailable, 'wal_id generation failed')
	}
	return z
}

fn next_instance_id() u64 {
	ptr := unsafe { &u64(&wal_counters.instance_id) }
	for {
		cur := stdatomic.load_u64(ptr)
		if stdatomic.compare_and_swap_u64(ptr, cur, cur + 1) {
			return cur
		}
	}
	return 0
}

fn next_group_id() !u64 {
	ptr := unsafe { &u64(&wal_counters.group_id) }
	for {
		cur := stdatomic.load_u64(ptr)
		if stdatomic.compare_and_swap_u64(ptr, cur, cur + 1) {
			return cur
		}
	}
	return errors.new_literal(err_io_failed, .unavailable, 'group_id generation failed')
}

fn wal_codec_limits(frame_bytes u64) codec.Limits {
	lim := if frame_bytes < 64 { u64(64) } else { frame_bytes }
	elems := if lim > u64(max_int) { max_int } else { int(lim) }
	return codec.Limits{
		max_frame_bytes:   lim
		max_nesting_depth: 1
		max_elements:      elems
		max_string_bytes:  lim
	}
}

fn check_ctx(ctx &bctx.Context) ! {
	if unsafe { ctx == nil } || !ctx.is_initialized() {
		return errors.new_literal(err_invalid_context, .invalid_input, 'invalid context')
	}
	ctx.check() or {
		c := errors.code_of(err)
		cat := errors.category_of(err)
		errors.destroy_error(err)
		if c == bctx.err_canceled || cat == .canceled {
			return errors.new_literal(err_canceled, .canceled, 'operation canceled')
		}
		if c == bctx.err_deadline_exceeded || cat == .timeout {
			return errors.new_literal(err_deadline_exceeded, .timeout, 'operation deadline exceeded')
		}
		return errors.new_literal(err_invalid_context, .invalid_input, 'invalid context')
	}
}

fn byte_to_wal_record_kind(v u8) !WalRecordKind {
	return match v {
		1 { WalRecordKind.tx_begin }
		2 { WalRecordKind.page_write }
		3 { WalRecordKind.tx_commit }
		4 { WalRecordKind.tx_abort }
		5 { WalRecordKind.clr }
		6 { WalRecordKind.checkpoint_begin }
		7 { WalRecordKind.checkpoint_end }
		else { errors.new_literal(err_corrupt_record, .corrupt, 'invalid wal record kind') }
	}
}

fn byte_to_page_kind(v u8) !pages.PageKind {
	return match v {
		1 { pages.PageKind.free_page }
		2 { pages.PageKind.data_page }
		3 { pages.PageKind.index_leaf }
		4 { pages.PageKind.index_internal }
		5 { pages.PageKind.meta_page }
		6 { pages.PageKind.overflow_page }
		else { errors.new_literal(err_corrupt_record, .corrupt, 'invalid page kind in wal record') }
	}
}

// Isolated narrow-scalar Result unwraps (no stack resource defers) per mem-narrow-result-leak.
fn parse_wlhd_raw(buf []u8) !RawWlhdHeader {
	mut r := codec.new_reader(buf, .little, wal_codec_limits(u64(wal_file_header_bytes))) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt_record, .corrupt, 'invalid wlhd reader')
	}
	m0 := r.read_u8()!
	m1 := r.read_u8()!
	m2 := r.read_u8()!
	m3 := r.read_u8()!
	ver := r.read_u16_le()!
	flags := r.read_u8()!
	reserved := r.read_u8()!
	wal_id := r.read_u64_le()!
	ckpt_lsn := r.read_u64_le()!
	next_lsn := r.read_u64_le()!
	hdr_crc := r.read_u32_le()!
	return RawWlhdHeader{
		magic_ok:       m0 == wal_file_header_magic[0] && m1 == wal_file_header_magic[1]
			&& m2 == wal_file_header_magic[2] && m3 == wal_file_header_magic[3]
		version:        ver
		flags:          flags
		reserved:       reserved
		wal_id:         wal_id
		checkpoint_lsn: ckpt_lsn
		next_lsn:       next_lsn
		header_crc32c:  hdr_crc
	}
}

fn parse_swal_header_raw(buf []u8) !RawSwalHeader {
	mut r := codec.new_reader(buf, .little, wal_codec_limits(u64(wal_header_bytes))) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt_record, .corrupt, 'invalid swal reader')
	}
	m0 := r.read_u8()!
	m1 := r.read_u8()!
	m2 := r.read_u8()!
	m3 := r.read_u8()!
	ver := r.read_u16_le()!
	kind := r.read_u8()!
	flags := r.read_u8()!
	wal_id := r.read_u64_le()!
	lsn := r.read_u64_le()!
	tx_id := r.read_u64_le()!
	prev_lsn := r.read_u64_le()!
	undo_next_lsn := r.read_u64_le()!
	page_id := r.read_u64_le()!
	page_kind := r.read_u8()!
	before_existed := r.read_u8()!
	reserved := r.read_u16_le()!
	before_len := r.read_u32_le()!
	after_len := r.read_u32_le()!
	hdr_crc := r.read_u32_le()!
	return RawSwalHeader{
		magic_ok:       m0 == wal_magic[0] && m1 == wal_magic[1] && m2 == wal_magic[2]
			&& m3 == wal_magic[3]
		version:        ver
		kind:           kind
		flags:          flags
		wal_id:         wal_id
		lsn:            lsn
		tx_id:          tx_id
		prev_lsn:       prev_lsn
		undo_next_lsn:  undo_next_lsn
		page_id:        page_id
		page_kind:      page_kind
		before_existed: before_existed
		reserved:       reserved
		before_len:     before_len
		after_len:      after_len
		header_crc32c:  hdr_crc
	}
}

fn encode_wlhd(mut dst []u8, wid u64, checkpoint_lsn u64, next_lsn u64, checksum_policy codec.ChecksumPolicy) ! {
	if dst.len < wal_file_header_bytes {
		return errors.new_literal(err_buffer_too_small, .invalid_input, 'wlhd buffer too small')
	}
	has_crc := checksum_policy == .crc32c
	mut w := codec.new_writer_into(mut dst[0..wal_file_header_bytes], .little, wal_codec_limits(u64(wal_file_header_bytes)))!
	w.write_u8(wal_file_header_magic[0])!
	w.write_u8(wal_file_header_magic[1])!
	w.write_u8(wal_file_header_magic[2])!
	w.write_u8(wal_file_header_magic[3])!
	w.write_u16_le(wal_format_version)!
	w.write_u8(if has_crc { u8(1) } else { u8(0) })!
	w.write_u8(u8(0))!
	w.write_u64_le(wid)!
	w.write_u64_le(checkpoint_lsn)!
	w.write_u64_le(next_lsn)!
	crc := if has_crc { pages.crc32c(dst[0..32]) } else { u32(0) }
	w.write_u32_le(crc)!
}

fn decode_and_verify_wlhd(buf []u8, expected_wal_id u64, checksum_policy codec.ChecksumPolicy) !RawWlhdHeader {
	if buf.len < wal_file_header_bytes {
		return errors.new_literal(err_corrupt_record, .corrupt, 'truncated wlhd header')
	}
	hdr := parse_wlhd_raw(buf[0..wal_file_header_bytes]) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt_record, .corrupt, 'corrupt wlhd header')
	}
	if !hdr.magic_ok || hdr.version != wal_format_version || hdr.reserved != 0 {
		return errors.new_literal(err_corrupt_record, .corrupt, 'invalid wlhd magic or version')
	}
	if (hdr.flags & ~u8(1)) != 0 {
		return errors.new_literal(err_corrupt_record, .corrupt, 'invalid wlhd flags')
	}
	has_crc := (hdr.flags & u8(1)) != 0
	if has_crc != (checksum_policy == .crc32c) {
		return errors.new_literal(err_corrupt_record, .corrupt, 'wlhd checksum policy mismatch')
	}
	if !has_crc && hdr.header_crc32c != 0 {
		return errors.new_literal(err_corrupt_record, .corrupt, 'unexpected non-zero wlhd crc')
	}
	if has_crc && pages.crc32c(buf[0..32]) != hdr.header_crc32c {
		return errors.new_literal(err_corrupt_record, .corrupt, 'wlhd header crc32c mismatch')
	}
	if hdr.wal_id == 0 || (expected_wal_id != 0 && hdr.wal_id != expected_wal_id) {
		return errors.new_literal(err_corrupt_record, .corrupt, 'wal_id mismatch in wlhd')
	}
	if hdr.next_lsn == 0 || hdr.checkpoint_lsn >= hdr.next_lsn {
		return errors.new_literal(err_corrupt_record, .corrupt, 'invalid wlhd next_lsn or checkpoint_lsn')
	}
	return hdr
}

fn encode_swal_frame(mut frame []u8, wid u64, lsn u64, kind WalRecordKind, tx_id u64, prev_lsn u64, undo_next_lsn u64, page_id u64, page_kind u8, before_existed bool, before_img []u8, after_img []u8, checksum_policy codec.ChecksumPolicy) ! {
	total := wal_header_bytes + before_img.len + after_img.len + wal_trailer_bytes
	if frame.len != total {
		return errors.new_literal(err_buffer_too_small, .invalid_input, 'swal frame buffer size mismatch')
	}
	has_crc := checksum_policy == .crc32c
	mut w := codec.new_writer_into(mut frame[0..wal_header_bytes], .little, wal_codec_limits(u64(wal_header_bytes)))!
	w.write_u8(wal_magic[0])!
	w.write_u8(wal_magic[1])!
	w.write_u8(wal_magic[2])!
	w.write_u8(wal_magic[3])!
	w.write_u16_le(wal_format_version)!
	w.write_u8(u8(kind))!
	w.write_u8(if has_crc { u8(1) } else { u8(0) })!
	w.write_u64_le(wid)!
	w.write_u64_le(lsn)!
	w.write_u64_le(tx_id)!
	w.write_u64_le(prev_lsn)!
	w.write_u64_le(undo_next_lsn)!
	w.write_u64_le(page_id)!
	w.write_u8(page_kind)!
	w.write_u8(if before_existed { u8(1) } else { u8(0) })!
	w.write_u16_le(u16(0))!
	w.write_u32_le(u32(before_img.len))!
	w.write_u32_le(u32(after_img.len))!
	hdr_crc := if has_crc { pages.crc32c(frame[0..68]) } else { u32(0) }
	w.write_u32_le(hdr_crc)!
	mut pos := wal_header_bytes
	for i in 0 .. before_img.len {
		frame[pos + i] = before_img[i]
	}
	pos += before_img.len
	for i in 0 .. after_img.len {
		frame[pos + i] = after_img[i]
	}
	pos += after_img.len
	pay_crc := if has_crc { pages.crc32c(frame[0..pos]) } else { u32(0) }
	frame[pos] = u8(pay_crc & u32(0xff))
	frame[pos + 1] = u8((pay_crc >> 8) & u32(0xff))
	frame[pos + 2] = u8((pay_crc >> 16) & u32(0xff))
	frame[pos + 3] = u8((pay_crc >> 24) & u32(0xff))
}

fn read_u32_le_at(buf []u8, off int) u32 {
	return u32(buf[off]) | (u32(buf[off + 1]) << 8) | (u32(buf[off + 2]) << 16) | (u32(buf[off + 3]) << 24)
}

// Wal is a single-owner Write-Ahead Log; call close() / destroy() idempotently under -gc none.
pub struct Wal {
mut:
	wid                      u64
	inst_id                  u64
	cfg                      WalConfig
	is_mem                   bool
	mem_buf                  []u8
	file_path                string
	file_len                 u64
	fd                       i32     = -1
	win_handle               voidptr = unsafe { nil }
	checkpoint_lsn_val       u64
	last_lsn_val             u64
	next_lsn_val             u64
	durable_lsn_val          u64
	inspection_floor         u64
	inspection_id            u64
	records                  []WalMemRecord
	txs                      map[u64]WalTxState
	page_locks               map[u64]u64
	had_corrupt_tail_val     bool
	truncated_tail_bytes_val u64
	has_fault                bool
	fault                    pages.FaultSpec
	reads                    u64
	writes                   u64
	syncs                    u64
	fenced                   bool
	closed                   bool
	initialized              bool
}

fn (w &Wal) check_ready() ! {
	if !w.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'wal uninitialized')
	}
	if w.closed {
		return errors.new_literal(err_closed, .closed, 'wal is closed')
	}
}

fn (mut w Wal) ensure_mem_extent(needed_bytes u64) ! {
	if needed_bytes <= u64(w.mem_buf.len) {
		return
	}
	if needed_bytes > u64(max_int) {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'wal memory extent overflow')
	}
	new_len := int(needed_bytes)
	mut new_cap := if w.mem_buf.cap == 0 { 256 } else { w.mem_buf.cap }
	for new_cap < new_len {
		if new_cap > max_int / 2 {
			new_cap = new_len
			break
		}
		new_cap *= 2
	}
	mut next_buf := []u8{len: new_len, cap: new_cap}
	for i in 0 .. w.mem_buf.len {
		next_buf[i] = w.mem_buf[i]
	}
	if w.mem_buf.cap > 0 {
		unsafe { w.mem_buf.free() }
	}
	w.mem_buf = next_buf
}

fn (mut w Wal) append_mem_record(rec WalMemRecord) ! {
	if w.records.len < w.records.cap {
		w.records << rec
		return
	}
	new_cap := if w.records.cap == 0 { 16 } else { w.records.cap * 2 }
	mut next_recs := []WalMemRecord{len: w.records.len + 1, cap: new_cap}
	for i in 0 .. w.records.len {
		next_recs[i] = w.records[i]
	}
	next_recs[w.records.len] = rec
	if w.records.cap > 0 {
		unsafe { w.records.free() }
	}
	w.records = next_recs
}

fn (mut w Wal) write_raw_at(offset u64, src []u8) ! {
	end_off := offset + u64(src.len)
	if w.is_mem {
		w.ensure_mem_extent(end_off)!
		for i in 0 .. src.len {
			w.mem_buf[int(offset) + i] = src[i]
		}
		return
	}
	$if !windows {
		file_pwrite_exact_nix(w.fd, src, offset)!
	} $else {
		file_pwrite_exact_win(w.win_handle, src, offset)!
	}
	if end_off > w.file_len {
		w.file_len = end_off
	}
}

fn (w &Wal) read_raw_slice(offset u64, len int) ![]u8 {
	if len == 0 {
		return []u8{}
	}
	if w.is_mem {
		end_off := offset + u64(len)
		if end_off > u64(w.mem_buf.len) {
			return errors.new_literal(err_corrupt_record, .corrupt, 'unexpected EOF reading memory wal')
		}
		mut out := []u8{len: len, cap: len}
		for i in 0 .. len {
			out[i] = w.mem_buf[int(offset) + i]
		}
		return out
	}
	mut out := []u8{len: len, cap: len}
	mut ok := false
	defer {
		if !ok && out.cap > 0 {
			unsafe { out.free() }
		}
	}
	$if !windows {
		file_pread_exact_nix(w.fd, mut out, offset)!
	} $else {
		file_pread_exact_win(w.win_handle, mut out, offset)!
	}
	ok = true
	return out
}

fn (mut w Wal) sync_backing() ! {
	if w.is_mem {
		return
	}
	$if !windows {
		file_sync_nix(w.fd, w.cfg.durability)!
	} $else {
		file_sync_win(w.win_handle)!
	}
}

fn (mut w Wal) release_tx_locks(tx_id u64) {
	if w.page_locks.len == 0 {
		return
	}
	mut to_del := []u64{cap: w.page_locks.len}
	defer {
		if to_del.cap > 0 {
			unsafe { to_del.free() }
		}
	}
	for pid, owner in w.page_locks {
		if owner == tx_id {
			to_del << pid
		}
	}
	for pid in to_del {
		w.page_locks.delete(pid)
	}
}

fn (mut w Wal) scan_and_populate(raw []u8, expected_wal_id u64) ! {
	hdr := decode_and_verify_wlhd(raw, expected_wal_id, w.cfg.checksum)!
	w.wid = hdr.wal_id
	w.checkpoint_lsn_val = hdr.checkpoint_lsn
	w.next_lsn_val = hdr.next_lsn

	mut off := wal_file_header_bytes
	mut prev_global_lsn := u64(0)
	has_crc := w.cfg.checksum == .crc32c

	for off < raw.len {
		rem := raw.len - off
		if rem < wal_header_bytes {
			if w.cfg.recovery == .truncate_corrupt_tail {
				w.had_corrupt_tail_val = true
				w.truncated_tail_bytes_val = u64(rem)
				break
			}
			return errors.new_literal(err_corrupt_record, .corrupt, 'truncated wal record header at EOF')
		}
		rh := parse_swal_header_raw(raw[off..off + wal_header_bytes]) or {
			errors.destroy_error(err)
			return errors.new_literal(err_corrupt_record, .corrupt, 'corrupt swal header')
		}
		if !rh.magic_ok || rh.version != wal_format_version || rh.reserved != 0 {
			return errors.new_literal(err_corrupt_record, .corrupt, 'invalid swal magic or version')
		}
		if (rh.flags & ~u8(1)) != 0 {
			return errors.new_literal(err_corrupt_record, .corrupt, 'invalid swal flags')
		}
		rec_has_crc := (rh.flags & u8(1)) != 0
		if rec_has_crc != has_crc {
			return errors.new_literal(err_corrupt_record, .corrupt, 'swal checksum policy mismatch')
		}
		if !rec_has_crc && rh.header_crc32c != 0 {
			return errors.new_literal(err_corrupt_record, .corrupt, 'unexpected non-zero swal header crc')
		}
		if rec_has_crc && pages.crc32c(raw[off..off + 68]) != rh.header_crc32c {
			return errors.new_literal(err_corrupt_record, .corrupt, 'swal header crc32c mismatch')
		}
		if rh.wal_id != hdr.wal_id {
			return errors.new_literal(err_corrupt_record, .corrupt, 'swal wal_id mismatch')
		}
		if rh.lsn == 0 || rh.lsn == max_u64 || rh.lsn <= prev_global_lsn {
			return errors.new_literal(err_corrupt_record, .corrupt, 'non-monotonic or overflowed wal lsn')
		}
		kind := byte_to_wal_record_kind(rh.kind)!
		img_bytes := u64(rh.before_len) + u64(rh.after_len)
		if img_bytes > w.cfg.max_record_bytes {
			return errors.new_literal(err_corrupt_record, .corrupt, 'wal record exceeds max_record_bytes')
		}
		total_u64 := u64(wal_overhead_bytes) + img_bytes
		if total_u64 > u64(max_int) {
			return errors.new_literal(err_corrupt_record, .corrupt, 'wal record frame overflow')
		}
		total_len := int(total_u64)
		if off + total_len > raw.len {
			if w.cfg.recovery == .truncate_corrupt_tail {
				w.had_corrupt_tail_val = true
				w.truncated_tail_bytes_val = u64(rem)
				break
			}
			return errors.new_literal(err_corrupt_record, .corrupt, 'truncated wal record payload at EOF')
		}
		pay_end := off + wal_header_bytes + int(img_bytes)
		pay_crc := read_u32_le_at(raw, pay_end)
		if !rec_has_crc && pay_crc != 0 {
			return errors.new_literal(err_corrupt_record, .corrupt, 'unexpected non-zero swal payload crc')
		}
		if rec_has_crc && pages.crc32c(raw[off..pay_end]) != pay_crc {
			return errors.new_literal(err_corrupt_record, .corrupt, 'swal payload crc32c mismatch')
		}

		// Validate tx lifecycle & page metadata.
		mut pid := pages.PageId{}
		mut pkind := pages.PageKind.unset
		mut before_existed := false
		if kind == .page_write || kind == .clr {
			pid = pages.new_page_id(rh.page_id) or {
				errors.destroy_error(err)
				return errors.new_literal(err_corrupt_record, .corrupt, 'invalid page_id in wal record')
			}
			pkind = byte_to_page_kind(rh.page_kind)!
			if rh.before_existed > 1 {
				return errors.new_literal(err_corrupt_record, .corrupt, 'invalid before_existed flag')
			}
			before_existed = rh.before_existed == 1
		} else {
			if rh.page_id != 0 || rh.page_kind != 0 || rh.before_existed != 0 {
				return errors.new_literal(err_corrupt_record, .corrupt, 'unexpected page fields in non-page wal record')
			}
		}

		if kind == .checkpoint_begin || kind == .checkpoint_end {
			if rh.tx_id != 0 || rh.prev_lsn != 0 {
				return errors.new_literal(err_corrupt_record, .corrupt, 'checkpoint record must have tx_id=0 and prev_lsn=0')
			}
		} else {
			if rh.tx_id == 0 {
				return errors.new_literal(err_corrupt_record, .corrupt, 'tx record must have tx_id > 0')
			}
			if kind == .tx_begin {
				if rh.prev_lsn != 0 {
					return errors.new_literal(err_corrupt_record, .corrupt, 'tx_begin must have prev_lsn=0')
				}
				if rh.tx_id in w.txs {
					return errors.new_literal(err_corrupt_record, .corrupt, 'duplicate tx_begin in wal')
				}
				w.txs[rh.tx_id] = WalTxState{
					tx_id:         rh.tx_id
					status:        .active
					first_lsn:     rh.lsn
					last_lsn:      rh.lsn
					undo_next_lsn: 0
				}
			} else {
				if rh.tx_id !in w.txs {
					// If the tx started before the active checkpoint floor, initialize it cleanly.
					if hdr.checkpoint_lsn > 0 && rh.prev_lsn < hdr.checkpoint_lsn {
						w.txs[rh.tx_id] = WalTxState{
							tx_id:         rh.tx_id
							status:        .active
							first_lsn:     if rh.prev_lsn > 0 { rh.prev_lsn } else { rh.lsn }
							last_lsn:      rh.prev_lsn
							undo_next_lsn: 0
						}
					} else {
						return errors.new_literal(err_corrupt_record, .corrupt, 'wal record for unknown tx')
					}
				}
				mut tx := w.txs[rh.tx_id]
				if tx.status == .committed {
					return errors.new_literal(err_corrupt_record, .corrupt, 'wal record after tx committed')
				}
				if tx.status == .aborted && kind != .clr {
					return errors.new_literal(err_corrupt_record, .corrupt, 'non-clr wal record after tx aborted')
				}
				if rh.prev_lsn != tx.last_lsn {
					return errors.new_literal(err_corrupt_record, .corrupt, 'broken prev_lsn chain in wal')
				}
				tx.last_lsn = rh.lsn
				match kind {
					.page_write {
						if owner := w.page_locks[pid.raw()] {
							if owner != rh.tx_id {
								return errors.new_literal(err_corrupt_record, .corrupt, 'strict 2pl page lock conflict in wal')
							}
						}
						tx.undo_next_lsn = rh.lsn
						w.page_locks[pid.raw()] = rh.tx_id
					}
					.clr {
						tx.undo_next_lsn = rh.undo_next_lsn
					}
					.tx_commit {
						tx.status = .committed
						tx.undo_next_lsn = 0
						w.release_tx_locks(rh.tx_id)
					}
					.tx_abort {
						tx.status = .aborted
						tx.abort_lsn = rh.lsn
						w.release_tx_locks(rh.tx_id)
					}
					else {}
				}
				w.txs[rh.tx_id] = tx
			}
		}

		w.append_mem_record(WalMemRecord{
			lsn:            rh.lsn
			offset:         u64(off)
			total_len:      u32(total_len)
			kind:           kind
			tx_id:          rh.tx_id
			prev_lsn:       rh.prev_lsn
			undo_next_lsn:  rh.undo_next_lsn
			page_id:        pid
			page_kind:      pkind
			before_existed: before_existed
			before_len:     rh.before_len
			after_len:      rh.after_len
		})!

		prev_global_lsn = rh.lsn
		w.last_lsn_val = rh.lsn
		if rh.lsn + 1 > w.next_lsn_val {
			w.next_lsn_val = rh.lsn + 1
		}
		off += total_len
	}

	if w.is_mem {
		w.ensure_mem_extent(u64(off))!
		// Copy valid prefix into exact mem_buf.
		mut trimmed := []u8{len: off, cap: off}
		for i in 0 .. off {
			trimmed[i] = raw[i]
		}
		if w.mem_buf.cap > 0 {
			unsafe { w.mem_buf.free() }
		}
		w.mem_buf = trimmed
	} else {
		if u64(off) < w.file_len {
			$if !windows {
				file_truncate_nix(w.fd, u64(off))!
			} $else {
				file_truncate_win(w.win_handle, u64(off))!
			}
			w.file_len = u64(off)
		}
	}
	w.durable_lsn_val = w.last_lsn_val
}

fn recovery_headroom_bytes(cfg WalConfig) u64 {
	min_hr := u64(65536)
	rec_sz := cfg.max_record_bytes + u64(wal_overhead_bytes)
	rec_hr := memory.checked_mul_u64(rec_sz, 16) or {
		errors.destroy_error(err)
		return min_hr
	}
	return if rec_hr > min_hr { rec_hr } else { min_hr }
}

fn max_open_wal_bytes(cfg WalConfig) u64 {
	hr := recovery_headroom_bytes(cfg)
	sum := memory.checked_add_u64(cfg.max_wal_bytes, hr) or {
		errors.destroy_error(err)
		return u64(max_int)
	}
	return if sum > u64(max_int) { u64(max_int) } else { sum }
}

// open_file opens or creates a file-backed Wal at path (wal_id == 0 assigns a fresh ID on create;
// non-zero expected_wal_id enforces stream-to-store identity binding on reopen).
pub fn open_file(path string, expected_wal_id u64, cfg WalConfig) !Wal {
	cfg.validate()!
	if path == '' || cfg.durability == .memory_only {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid file wal config')
	}
	mut fd := i32(-1)
	mut win_h := unsafe { nil }
	mut file_sz := u64(0)
	$if !windows {
		fd, file_sz = file_open_nix(path, cfg.durability == .fsync_full)!
	} $else {
		win_h, file_sz = file_open_win(path)!
	}
	mut ok := false
	defer {
		if !ok {
			$if !windows {
				file_close_nix(fd) or { errors.destroy_error(err) }
			} $else {
				file_close_win(win_h) or { errors.destroy_error(err) }
			}
		}
	}
	if file_sz > max_open_wal_bytes(cfg) || file_sz > u64(max_int) {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'existing wal file exceeds max_wal_bytes')
	}
	mut w := Wal{
		inst_id:      next_instance_id()
		cfg:          cfg
		is_mem:       false
		file_path:    path.clone()
		file_len:     file_sz
		fd:           fd
		win_handle:   win_h
		next_lsn_val: 1
		initialized:  true
	}
	// Disarm local descriptor cleanup now that Wal owns the descriptor.
	fd = -1
	win_h = unsafe { nil }
	defer {
		if !ok {
			w.destroy()
		}
	}
	if file_sz == 0 {
		wid := if expected_wal_id > 0 { expected_wal_id } else { next_wal_id()! }
		w.wid = wid
		mut hdr := []u8{len: wal_file_header_bytes, cap: wal_file_header_bytes}
		defer {
			unsafe { hdr.free() }
		}
		encode_wlhd(mut hdr, wid, 0, 1, cfg.checksum)!
		w.write_raw_at(0, hdr)!
		if cfg.durability == .fsync_data || cfg.durability == .fsync_full {
			w.sync_backing()!
		}
	} else {
		mut raw := []u8{len: int(file_sz), cap: int(file_sz)}
		defer {
			unsafe { raw.free() }
		}
		$if !windows {
			file_pread_exact_nix(w.fd, mut raw, 0)!
		} $else {
			file_pread_exact_win(w.win_handle, mut raw, 0)!
		}
		w.scan_and_populate(raw, expected_wal_id)!
	}
	ok = true
	return w
}

// open_memory creates an in-memory Wal supporting deterministic fault injection.
pub fn open_memory(cfg WalConfig) !Wal {
	cfg.validate()!
	wid := next_wal_id()!
	mut hdr := []u8{len: wal_file_header_bytes, cap: wal_file_header_bytes}
	mut ok := false
	defer {
		if !ok && hdr.cap > 0 {
			unsafe { hdr.free() }
		}
	}
	encode_wlhd(mut hdr, wid, 0, 1, cfg.checksum)!
	ok = true
	return Wal{
		wid:          wid
		inst_id:      next_instance_id()
		cfg:          cfg
		is_mem:       true
		mem_buf:      hdr
		next_lsn_val: 1
		initialized:  true
	}
}

// open_memory_from_bytes opens an in-memory Wal from raw bytes, validating/recovering per policy.
pub fn open_memory_from_bytes(raw []u8, expected_wal_id u64, cfg WalConfig) !Wal {
	cfg.validate()!
	if u64(raw.len) > max_open_wal_bytes(cfg) {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'raw wal exceeds max_wal_bytes')
	}
	mut w := Wal{
		inst_id:      next_instance_id()
		cfg:          cfg
		is_mem:       true
		next_lsn_val: 1
		initialized:  true
	}
	mut ok := false
	defer {
		if !ok {
			w.destroy()
		}
	}
	w.scan_and_populate(raw, expected_wal_id)!
	ok = true
	return w
}

// id returns the persistent wal_id stored in the WLHD header.
pub fn (w &Wal) id() u64 {
	return w.wid
}

// instance_id returns the process-unique open-handle instance identifier.
pub fn (w &Wal) instance_id() u64 {
	return w.inst_id
}

// is_fenced reports whether w has been fenced due to a torn write or sync failure.
pub fn (w &Wal) is_fenced() bool {
	if !w.initialized {
		return false
	}
	return w.fenced
}

// durability returns the WAL's configured DurabilityMode.
pub fn (w &Wal) durability() pages.DurabilityMode {
	return w.cfg.durability
}

// last_lsn returns the highest appended LSN (Lsn{0} when empty).
pub fn (w &Wal) last_lsn() Lsn {
	if !w.initialized {
		return Lsn{}
	}
	return Lsn{
		val: w.last_lsn_val
	}
}

// next_lsn returns the monotonic LSN that will be assigned to the next appended record.
pub fn (w &Wal) next_lsn() Lsn {
	if !w.initialized {
		return Lsn{}
	}
	return Lsn{
		val: w.next_lsn_val
	}
}

// durable_lsn returns the highest LSN flushed to the configured durability barrier.
pub fn (w &Wal) durable_lsn() Lsn {
	if !w.initialized {
		return Lsn{}
	}
	return Lsn{
		val: w.durable_lsn_val
	}
}

// checkpoint_lsn returns the latest durable checkpoint floor LSN.
pub fn (w &Wal) checkpoint_lsn() Lsn {
	if !w.initialized {
		return Lsn{}
	}
	return Lsn{
		val: w.checkpoint_lsn_val
	}
}

// active_tx_count returns the number of currently uncommitted transactions tracked in w.
pub fn (w &Wal) active_tx_count() int {
	if !w.initialized {
		return 0
	}
	mut cnt := 0
	for _, tx in w.txs {
		if tx.status == .active {
			cnt++
		}
	}
	return cnt
}

// min_active_lsn returns the earliest first_lsn among active uncommitted transactions (0 if none).
pub fn (w &Wal) min_active_lsn() u64 {
	if !w.initialized {
		return 0
	}
	mut min_lsn := u64(0)
	for _, tx in w.txs {
		if tx.status == .active && tx.first_lsn > 0 {
			if min_lsn == 0 || tx.first_lsn < min_lsn {
				min_lsn = tx.first_lsn
			}
		}
	}
	return min_lsn
}

// size_bytes returns the valid WAL size in bytes (including WLHD header).
pub fn (w &Wal) size_bytes() u64 {
	if !w.initialized {
		return 0
	}
	if w.is_mem {
		return u64(w.mem_buf.len)
	}
	return w.file_len
}

// copy_raw_bytes_into copies the raw WAL bytes into dst, failing atomically if dst is too small.
pub fn (w &Wal) copy_raw_bytes_into(mut dst []u8) !int {
	w.check_ready()!
	sz := w.size_bytes()
	if u64(dst.len) < sz {
		return errors.new_literal(err_buffer_too_small, .invalid_input, 'destination buffer too small')
	}
	if sz == 0 {
		return 0
	}
	if w.is_mem {
		for i in 0 .. int(sz) {
			dst[i] = w.mem_buf[i]
		}
		return int(sz)
	}
	mut sub := unsafe { dst[0..int(sz)] }
	$if !windows {
		file_pread_exact_nix(w.fd, mut sub, 0)!
	} $else {
		file_pread_exact_win(w.win_handle, mut sub, 0)!
	}
	return int(sz)
}

// set_fault installs a deterministic fault specification on w.
pub fn (mut w Wal) set_fault(spec pages.FaultSpec) ! {
	w.check_ready()!
	spec.validate()!
	w.fault = spec
	w.has_fault = true
	w.reads = 0
	w.writes = 0
	w.syncs = 0
}

// clear_fault clears any active fault specification on w.
pub fn (mut w Wal) clear_fault() {
	w.has_fault = false
	w.fault = pages.FaultSpec{}
	w.reads = 0
	w.writes = 0
	w.syncs = 0
}

fn (mut w Wal) append_frame_internal(kind WalRecordKind, tx_id u64, prev_lsn u64, undo_next_lsn u64, page_id pages.PageId, page_kind pages.PageKind, before_existed bool, before_img []u8, after_img []u8, enforce_cap bool, allow_auto_sync bool) !Lsn {
	if w.fenced {
		return errors.new_literal(err_io_failed, .unavailable, 'wal is fenced after write or sync failure')
	}
	img_bytes := u64(before_img.len) + u64(after_img.len)
	if enforce_cap && img_bytes > w.cfg.max_record_bytes {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'wal record exceeds max_record_bytes')
	}
	total_u64 := u64(wal_overhead_bytes) + img_bytes
	if total_u64 > u64(max_int) {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'wal frame size overflow')
	}
	if w.next_lsn_val == max_u64 {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'wal lsn overflow')
	}
	cur_sz := w.size_bytes()
	cap_limit := if enforce_cap { w.cfg.max_wal_bytes } else { max_open_wal_bytes(w.cfg) }
	next_sz := memory.checked_add_u64(cur_sz, total_u64) or {
		errors.destroy_error(err)
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'wal size overflow')
	}
	if next_sz > cap_limit {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'wal max_wal_bytes exceeded')
	}
	lsn := w.next_lsn_val
	total_len := int(total_u64)
	mut frame := []u8{len: total_len, cap: total_len}
	defer {
		unsafe { frame.free() }
	}
	encode_swal_frame(mut frame, w.wid, lsn, kind, tx_id, prev_lsn, undo_next_lsn, page_id.raw(),
		u8(page_kind), before_existed, before_img, after_img, w.cfg.checksum)!

	w.writes++
	if w.has_fault
		&& (w.fault.kind == .disk_full || w.fault.kind == .io_write_error || w.fault.kind == .torn_write)
		&& w.writes >= w.fault.after_ops {
		f := w.fault
		if f.lifetime == .one_shot {
			w.clear_fault()
		}
		match f.kind {
			.disk_full {
				return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'injected disk_full fault')
			}
			.io_write_error {
				return errors.new_literal(err_io_failed, .unavailable, 'injected io_write_error fault')
			}
			.torn_write {
				n := if f.torn_bytes < total_len { f.torn_bytes } else { total_len }
				if n > 0 {
					w.write_raw_at(cur_sz, frame[0..n])!
					w.fenced = true
				}
				return errors.new_literal(err_io_failed, .unavailable, 'injected torn_write fault')
			}
			else {}
		}
	}

	w.write_raw_at(cur_sz, frame)!
	w.append_mem_record(WalMemRecord{
		lsn:            lsn
		offset:         cur_sz
		total_len:      u32(total_len)
		kind:           kind
		tx_id:          tx_id
		prev_lsn:       prev_lsn
		undo_next_lsn:  undo_next_lsn
		page_id:        page_id
		page_kind:      page_kind
		before_existed: before_existed
		before_len:     u32(before_img.len)
		after_len:      u32(after_img.len)
	})!
	w.last_lsn_val = lsn
	w.next_lsn_val = lsn + 1

	if allow_auto_sync && (w.cfg.durability == .fsync_data || w.cfg.durability == .fsync_full) {
		w.flush_to(Lsn{ val: lsn }) or {
			w.fenced = true
			return err
		}
	}
	return Lsn{
		val: lsn
	}
}

fn (w &Wal) is_tx_active(tx_id u64) bool {
	if !w.initialized || w.closed || tx_id == 0 {
		return false
	}
	if tx_id !in w.txs {
		return false
	}
	return w.txs[tx_id].status == .active
}

fn (mut w Wal) append_begin_with_sync(tx_id u64, allow_auto_sync bool) !Lsn {
	w.check_ready()!
	if tx_id == 0 {
		return errors.new_literal(err_invalid_tx, .invalid_input, 'tx_id must be > 0')
	}
	if tx_id in w.txs {
		return errors.new_literal(err_invalid_tx, .invalid_input, 'tx_id already exists in wal')
	}
	lsn := w.append_frame_internal(.tx_begin, tx_id, 0, 0, pages.PageId{}, .unset, false,
		[]u8{}, []u8{}, true, false)!
	w.txs[tx_id] = WalTxState{
		tx_id:         tx_id
		status:        .active
		first_lsn:     lsn.raw()
		last_lsn:      lsn.raw()
		undo_next_lsn: 0
	}
	if allow_auto_sync && (w.cfg.durability == .fsync_data || w.cfg.durability == .fsync_full) {
		w.flush_to(lsn) or {
			w.fenced = true
			return err
		}
	}
	return lsn
}

// append_begin appends a tx_begin record for tx_id and returns its assigned LSN.
pub fn (mut w Wal) append_begin(tx_id u64) !Lsn {
	return w.append_begin_with_sync(tx_id, true)
}

// append_begin_deferred appends a tx_begin record without issuing an implicit OS sync.
pub fn (mut w Wal) append_begin_deferred(tx_id u64) !Lsn {
	return w.append_begin_with_sync(tx_id, false)
}

fn (mut w Wal) append_page_write_with_sync(tx_id u64, desc PageWriteDesc, allow_auto_sync bool) !Lsn {
	w.check_ready()!
	if tx_id == 0 || tx_id !in w.txs {
		return errors.new_literal(err_invalid_tx, .invalid_input, 'unknown tx_id')
	}
	mut tx := w.txs[tx_id]
	if tx.status != .active {
		return errors.new_literal(err_invalid_tx, .invalid_input, 'tx is not active')
	}
	if !desc.page_id.is_valid() || desc.page_kind == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid page_id or page_kind')
	}
	pid_raw := desc.page_id.raw()
	if owner := w.page_locks[pid_raw] {
		if owner != tx_id {
			return errors.new_literal(err_page_locked, .conflict, 'page locked by another active transaction')
		}
	}
	lsn := w.append_frame_internal(.page_write, tx_id, tx.last_lsn, 0, desc.page_id,
		desc.page_kind, desc.before_existed, desc.before_image, desc.after_image, true,
		false)!
	w.page_locks[pid_raw] = tx_id
	tx.last_lsn = lsn.raw()
	tx.undo_next_lsn = lsn.raw()
	w.txs[tx_id] = tx
	if allow_auto_sync && (w.cfg.durability == .fsync_data || w.cfg.durability == .fsync_full) {
		w.flush_to(lsn) or {
			w.fenced = true
			return err
		}
	}
	return lsn
}

// append_page_write appends a page_write record carrying explicit page kind, existence flag,
// and u32-lengthed before/after images. Enforces strict 2PL page ownership across active txs
// (fails with err_page_locked if another active tx already holds page_id).
pub fn (mut w Wal) append_page_write(tx_id u64, desc PageWriteDesc) !Lsn {
	return w.append_page_write_with_sync(tx_id, desc, true)
}

// append_page_write_deferred appends a page_write record without issuing an implicit OS sync.
pub fn (mut w Wal) append_page_write_deferred(tx_id u64, desc PageWriteDesc) !Lsn {
	return w.append_page_write_with_sync(tx_id, desc, false)
}

fn (mut w Wal) append_commit_with_sync(tx_id u64, allow_auto_sync bool) !Lsn {
	w.check_ready()!
	if tx_id == 0 || tx_id !in w.txs {
		return errors.new_literal(err_invalid_tx, .invalid_input, 'unknown tx_id')
	}
	mut tx := w.txs[tx_id]
	if tx.status != .active {
		return errors.new_literal(err_invalid_tx, .invalid_input, 'tx is not active')
	}
	lsn := w.append_frame_internal(.tx_commit, tx_id, tx.last_lsn, 0, pages.PageId{},
		.unset, false, []u8{}, []u8{}, true, false)!
	tx.last_lsn = lsn.raw()
	tx.status = .committed
	tx.undo_next_lsn = 0
	w.txs[tx_id] = tx
	w.release_tx_locks(tx_id)
	if allow_auto_sync && (w.cfg.durability == .fsync_data || w.cfg.durability == .fsync_full) {
		w.flush_to(lsn) or {
			w.fenced = true
			return err
		}
	}
	return lsn
}

// append_commit appends a tx_commit record for tx_id and releases its WAL page locks.
pub fn (mut w Wal) append_commit(tx_id u64) !Lsn {
	return w.append_commit_with_sync(tx_id, true)
}

// append_commit_deferred appends a tx_commit record without issuing an implicit OS sync.
pub fn (mut w Wal) append_commit_deferred(tx_id u64) !Lsn {
	return w.append_commit_with_sync(tx_id, false)
}

// append_abort appends a tx_abort record for tx_id and releases its WAL page locks.
pub fn (mut w Wal) append_abort(tx_id u64) !Lsn {
	w.check_ready()!
	if tx_id == 0 || tx_id !in w.txs {
		return errors.new_literal(err_invalid_tx, .invalid_input, 'unknown tx_id')
	}
	mut tx := w.txs[tx_id]
	if tx.status != .active {
		return errors.new_literal(err_invalid_tx, .invalid_input, 'tx is not active')
	}
	lsn := w.append_frame_internal(.tx_abort, tx_id, tx.last_lsn, 0, pages.PageId{},
		.unset, false, []u8{}, []u8{}, false, false)!
	tx.last_lsn = lsn.raw()
	tx.status = .aborted
	tx.abort_lsn = lsn.raw()
	w.txs[tx_id] = tx
	w.release_tx_locks(tx_id)
	if w.cfg.durability == .fsync_data || w.cfg.durability == .fsync_full {
		w.flush_to(lsn) or {
			w.fenced = true
			return err
		}
	}
	return lsn
}

// abort_all_active appends and flushes tx_abort for every active uncommitted transaction
// in w and releases all of their 2PL page locks.
pub fn (mut w Wal) abort_all_active(ctx &bctx.Context) !u64 {
	check_ctx(ctx)!
	w.check_ready()!
	mut active_ids := []u64{cap: w.txs.len}
	defer {
		if active_ids.cap > 0 {
			unsafe { active_ids.free() }
		}
	}
	for tid, tx in w.txs {
		if tx.status == .active {
			active_ids << tid
		}
	}
	if active_ids.len == 0 {
		return 0
	}
	active_ids.sort()
	mut aborted := u64(0)
	mut last_abort_lsn := Lsn{}
	for tid in active_ids {
		check_ctx(ctx)!
		mut tx := w.txs[tid]
		lsn := w.append_frame_internal(.tx_abort, tid, tx.last_lsn, 0, pages.PageId{},
			.unset, false, []u8{}, []u8{}, false, false)!
		tx.last_lsn = lsn.raw()
		tx.status = .aborted
		tx.abort_lsn = lsn.raw()
		w.txs[tid] = tx
		w.release_tx_locks(tid)
		last_abort_lsn = lsn
		aborted++
	}
	if last_abort_lsn.is_valid() {
		w.flush_to(last_abort_lsn)!
	}
	return aborted
}

// clear_aborted_undo clears pending physical undo watermarks on already-aborted transactions.
// Intended strictly for logical redo-only WAL consumers (such as storage.Store) that never
// apply uncommitted writes to physical pages and do not invoke physical ARIES recover().
pub fn (mut w Wal) clear_aborted_undo() ! {
	w.check_ready()!
	for tid, tx in w.txs {
		if tx.status == .aborted && tx.undo_next_lsn > 0 {
			mut updated := tx
			updated.undo_next_lsn = 0
			w.txs[tid] = updated
		}
	}
}

// flush_to persists and syncs WAL records up to target according to WalConfig.durability.
pub fn (mut w Wal) flush_to(target Lsn) ! {
	w.check_ready()!
	if target.raw() > w.last_lsn_val {
		return errors.new_literal(err_invalid_config, .invalid_input, 'flush target exceeds last_lsn')
	}
	if target.raw() == 0 {
		return
	}
	w.syncs++
	if w.has_fault && w.fault.kind == .io_sync_error && w.syncs >= w.fault.after_ops {
		if w.fault.lifetime == .one_shot {
			w.clear_fault()
		}
		return errors.new_literal(err_io_failed, .unavailable, 'injected io_sync_error fault')
	}
	if !w.is_mem && w.cfg.durability != .memory_only {
		sync_mode := if w.cfg.durability == .fsync_full {
			pages.DurabilityMode.fsync_full
		} else {
			pages.DurabilityMode.fsync_data
		}
		$if !windows {
			file_sync_nix(w.fd, sync_mode)!
		} $else {
			file_sync_win(w.win_handle)!
		}
	}
	if target.raw() > w.durable_lsn_val {
		w.durable_lsn_val = target.raw()
	}
}

// flush_to_tier persists and syncs WAL records up to target at the requested DurabilityMode tier.
pub fn (mut w Wal) flush_to_tier(target Lsn, tier pages.DurabilityMode) ! {
	w.check_ready()!
	if tier == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'durability tier must not be unset')
	}
	if target.raw() > w.last_lsn_val {
		return errors.new_literal(err_invalid_config, .invalid_input, 'flush target exceeds last_lsn')
	}
	if target.raw() == 0 {
		return
	}
	if tier == .memory_only {
		if target.raw() > w.durable_lsn_val {
			w.durable_lsn_val = target.raw()
		}
		return
	}
	w.syncs++
	if w.has_fault && w.fault.kind == .io_sync_error && w.syncs >= w.fault.after_ops {
		if w.fault.lifetime == .one_shot {
			w.clear_fault()
		}
		return errors.new_literal(err_io_failed, .unavailable, 'injected io_sync_error fault')
	}
	if !w.is_mem {
		sync_mode := if tier == .fsync_full {
			pages.DurabilityMode.fsync_full
		} else {
			pages.DurabilityMode.fsync_data
		}
		$if !windows {
			file_sync_nix(w.fd, sync_mode)!
		} $else {
			file_sync_win(w.win_handle)!
		}
	}
	if target.raw() > w.durable_lsn_val {
		w.durable_lsn_val = target.raw()
	}
}

// verify_page_flush_allowed enforces WAL-before-page ordering (page_lsn <= durable_lsn).
pub fn (w &Wal) verify_page_flush_allowed(page_lsn Lsn) ! {
	w.check_ready()!
	if page_lsn.raw() > w.durable_lsn_val {
		return errors.new_literal(err_wal_order_violation, .conflict, 'page lsn exceeds durable wal lsn')
	}
}

// checkpoint syncs pager and advances the WAL floor to retain_from_lsn (retaining all records
// with lsn >= retain_from_lsn and persisting next_lsn in WLHD so LSNs never regress).
// Fails closed with err_checkpoint_unsafe if retain_from_lsn > durable_lsn, exceeds any active
// tx's first_lsn, or exceeds min_dirty_page_lsn (when min_dirty_page_lsn > 0).
pub fn (mut w Wal) checkpoint(ctx &bctx.Context, mut pager pages.Pager, retain_from_lsn Lsn, min_dirty_page_lsn u64) !CheckpointRecord {
	check_ctx(ctx)!
	w.check_ready()!
	if !retain_from_lsn.is_valid() {
		return errors.new_literal(err_invalid_config, .invalid_input, 'retain_from_lsn must be >= 1')
	}
	if retain_from_lsn.raw() < w.checkpoint_lsn_val {
		return errors.new_literal(err_checkpoint_unsafe, .conflict, 'retain_from_lsn regresses below checkpoint_lsn')
	}
	if retain_from_lsn.raw() > w.durable_lsn_val {
		return errors.new_literal(err_checkpoint_unsafe, .conflict, 'retain_from_lsn exceeds durable_lsn')
	}
	if w.inspection_floor > 0 && retain_from_lsn.raw() > w.inspection_floor {
		return errors.new_literal(err_inspection_pinned, .conflict, 'checkpoint would drop pinned wal records')
	}
	min_act := w.min_active_lsn()
	if min_act > 0 && retain_from_lsn.raw() > min_act {
		return errors.new_literal(err_checkpoint_unsafe, .conflict, 'retain_from_lsn exceeds oldest active tx')
	}
	for _, tx in w.txs {
		if tx.status == .aborted && tx.undo_next_lsn > 0 && tx.first_lsn > 0
			&& retain_from_lsn.raw() > tx.first_lsn {
			return errors.new_literal(err_checkpoint_unsafe, .conflict, 'retain_from_lsn exceeds unrecovered aborted tx undo chain')
		}
	}
	if min_dirty_page_lsn > 0 && retain_from_lsn.raw() > min_dirty_page_lsn {
		return errors.new_literal(err_checkpoint_unsafe, .conflict, 'retain_from_lsn exceeds min_dirty_page_lsn')
	}
	pager.sync()!

	// Append checkpoint_end record.
	ckpt_lsn := w.append_frame_internal(.checkpoint_end, 0, 0, retain_from_lsn.raw(),
		pages.PageId{}, .unset, false, []u8{}, []u8{}, false, false)!
	w.flush_to(ckpt_lsn)!

	mut truncated_cnt := u64(0)
	mut remaining_cnt := u64(0)
	mut retained_bytes := u64(wal_file_header_bytes)
	for i in 0 .. w.records.len {
		if w.records[i].lsn < retain_from_lsn.raw() {
			truncated_cnt++
		} else {
			remaining_cnt++
			retained_bytes += u64(w.records[i].total_len)
		}
	}
	if retained_bytes > u64(max_int) {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'checkpointed wal size overflow')
	}
	mut new_buf := []u8{len: int(retained_bytes), cap: int(retained_bytes)}
	mut ok := false
	defer {
		if !ok && new_buf.cap > 0 {
			unsafe { new_buf.free() }
		}
	}
	encode_wlhd(mut new_buf[0..wal_file_header_bytes], w.wid, retain_from_lsn.raw(), w.next_lsn_val,
		w.cfg.checksum)!

	mut new_recs := []WalMemRecord{cap: int(remaining_cnt)}
	defer {
		if !ok && new_recs.cap > 0 {
			unsafe { new_recs.free() }
		}
	}
	mut write_pos := wal_file_header_bytes
	for i in 0 .. w.records.len {
		rec := w.records[i]
		if rec.lsn < retain_from_lsn.raw() {
			continue
		}
		raw_rec := w.read_raw_slice(rec.offset, int(rec.total_len))!
		for j in 0 .. raw_rec.len {
			new_buf[write_pos + j] = raw_rec[j]
		}
		if raw_rec.cap > 0 {
			unsafe { raw_rec.free() }
		}
		new_recs << WalMemRecord{
			lsn:            rec.lsn
			offset:         u64(write_pos)
			total_len:      rec.total_len
			kind:           rec.kind
			tx_id:          rec.tx_id
			prev_lsn:       rec.prev_lsn
			undo_next_lsn:  rec.undo_next_lsn
			page_id:        rec.page_id
			page_kind:      rec.page_kind
			before_existed: rec.before_existed
			before_len:     rec.before_len
			after_len:      rec.after_len
		}
		write_pos += int(rec.total_len)
	}

	if w.is_mem {
		if w.mem_buf.cap > 0 {
			unsafe { w.mem_buf.free() }
		}
		w.mem_buf = new_buf
	} else {
		$if !windows {
			mut rep_st := WalAtomicReplaceState{}
			file_atomic_replace_nix(w.file_path, new_buf, w.cfg.durability, mut rep_st) or {
				if rep_st.post_rename {
					file_close_nix(w.fd) or { errors.destroy_error(err) }
					w.fd = -1
					w.fenced = true
				}
				return err
			}
			new_fd, file_sz := file_open_nix(w.file_path, false) or {
				file_close_nix(w.fd) or { errors.destroy_error(err) }
				w.fd = -1
				w.fenced = true
				return err
			}
			old_fd := w.fd
			w.fd = new_fd
			w.file_len = file_sz
			file_close_nix(old_fd) or { errors.destroy_error(err) }
		} $else {
			file_write_temp_win(w.file_path, new_buf, w.cfg.durability)!
			file_close_win(w.win_handle)!
			w.win_handle = unsafe { nil }
			file_move_replace_win(w.file_path, w.cfg.durability) or {
				if orig_h, orig_sz := file_open_win(w.file_path) {
					w.win_handle = orig_h
					w.file_len = orig_sz
				} else {
					errors.destroy_error(err)
					w.fenced = true
				}
				return err
			}
			win_h, file_sz := file_open_win(w.file_path) or {
				w.fenced = true
				return err
			}
			w.win_handle = win_h
			w.file_len = file_sz
		}
		unsafe { new_buf.free() }
	}
	if w.records.cap > 0 {
		unsafe { w.records.free() }
	}
	w.records = new_recs
	w.checkpoint_lsn_val = retain_from_lsn.raw()
	// Keep in-memory tx table synchronized with truncated WAL records so reopen parity
	// holds and subsequent recover() never follows a truncated undo_next_lsn.
	mut drop_txs := []u64{cap: w.txs.len}
	defer {
		if drop_txs.cap > 0 {
			unsafe { drop_txs.free() }
		}
	}
	for tid, tx in w.txs {
		if tx.status != .active && tx.undo_next_lsn == 0 && tx.last_lsn < retain_from_lsn.raw() {
			drop_txs << tid
		}
	}
	for tid in drop_txs {
		w.txs.delete(tid)
	}
	ok = true
	return CheckpointRecord{
		checkpoint_lsn: retain_from_lsn
		next_lsn:       Lsn{
			val: w.next_lsn_val
		}
		truncated_recs: truncated_cnt
		remaining_recs: remaining_cnt
	}
}

// replay_committed visits every page_write record of committed transactions with lsn > after_lsn
// in ascending LSN order, returning the highest visited LSN (or after_lsn if none).
pub fn (w &Wal) replay_committed(after_lsn u64, cb CommittedWriteFn, user_data voidptr) !u64 {
	w.check_ready()!
	mut max_lsn := after_lsn
	for i in 0 .. w.records.len {
		rec := w.records[i]
		if rec.lsn <= after_lsn || rec.kind != .page_write {
			continue
		}
		if rec.tx_id !in w.txs || w.txs[rec.tx_id].status != .committed {
			continue
		}
		after_off := rec.offset + u64(wal_header_bytes) + u64(rec.before_len)
		after_img := w.read_raw_slice(after_off, int(rec.after_len))!
		cb(rec.lsn, rec.tx_id, rec.page_id, after_img, user_data) or {
			if after_img.cap > 0 {
				unsafe { after_img.free() }
			}
			return err
		}
		if after_img.cap > 0 {
			unsafe { after_img.free() }
		}
		if rec.lsn > max_lsn {
			max_lsn = rec.lsn
		}
	}
	return max_lsn
}

// close closes w and its underlying OS descriptor idempotently.
pub fn (mut w Wal) close() ! {
	if !w.initialized || w.closed {
		w.closed = true
		return
	}
	w.closed = true
	if !w.is_mem {
		$if !windows {
			if w.fd >= 0 {
				file_close_nix(w.fd)!
				w.fd = -1
			}
		} $else {
			if w.win_handle != unsafe { nil } {
				file_close_win(w.win_handle)!
				w.win_handle = unsafe { nil }
			}
		}
	}
}

// destroy closes w and frees all owned heap memory idempotently under -gc none.
pub fn (mut w Wal) destroy() {
	if !w.initialized {
		w.closed = true
		unsafe {
			w.txs.free()
			w.page_locks.free()
		}
		return
	}
	w.close() or { errors.destroy_error(err) }
	if w.mem_buf.cap > 0 {
		unsafe { w.mem_buf.free() }
	}
	w.mem_buf = []u8{}
	if w.records.cap > 0 {
		unsafe { w.records.free() }
	}
	w.records = []WalMemRecord{}
	unsafe {
		w.txs.free()
		w.page_locks.free()
	}
	if w.file_path.len > 0 {
		unsafe { w.file_path.free() }
		w.file_path = ''
	}
	w.initialized = false
}

fn find_record_by_lsn(w &Wal, target_lsn u64) ?WalMemRecord {
	for i in 0 .. w.records.len {
		if w.records[i].lsn == target_lsn {
			return w.records[i]
		}
	}
	return none
}

fn recover_redo_one(rec WalMemRecord, w &Wal, mut pager pages.Pager) !bool {
	if rec.kind == .clr && !rec.before_existed {
		if pager.is_page_allocated(rec.page_id) {
			mut need_free := false
			if mut cur := pager.read_page(rec.page_id) {
				need_free = cur.lsn() < rec.lsn
				cur.destroy()
			} else {
				if errors.code_of(err) != pages.err_corrupt_page {
					return err
				}
				errors.destroy_error(err)
				need_free = true
			}
			if need_free {
				pager.free_page(rec.page_id)!
				return true
			}
		}
		return false
	}
	if !pager.is_page_allocated(rec.page_id) {
		if tx := w.txs[rec.tx_id] {
			if tx.status == .aborted && tx.undo_next_lsn == 0 {
				return false
			}
		}
		pager.ensure_allocated(rec.page_id, rec.page_kind)!
	}
	mut need_redo := false
	if mut cur := pager.read_page(rec.page_id) {
		need_redo = cur.lsn() < rec.lsn
		cur.destroy()
	} else {
		if errors.code_of(err) != pages.err_corrupt_page {
			return err
		}
		errors.destroy_error(err)
		need_redo = true
	}
	if !need_redo {
		return false
	}
	after_off := rec.offset + u64(wal_header_bytes) + u64(rec.before_len)
	after_img := w.read_raw_slice(after_off, int(rec.after_len))!
	defer {
		if after_img.cap > 0 {
			unsafe { after_img.free() }
		}
	}
	mut np := pages.new_page(rec.page_id, rec.page_kind, pager.page_size())!
	defer {
		np.destroy()
	}
	np.set_payload(after_img, rec.lsn)!
	pager.write_page(&np)!
	return true
}

fn recover_undo_one(mut w Wal, mut pager pages.Pager, loser_tx_id u64, orig WalMemRecord) !bool {
	mut next_undo := u64(0)
	if orig.prev_lsn > 0 {
		prev_rec := find_record_by_lsn(&w, orig.prev_lsn) or {
			return errors.new_literal(err_corrupt_record, .corrupt, 'missing prev_lsn record in undo chain')
		}
		if prev_rec.kind != .tx_begin {
			next_undo = orig.prev_lsn
		}
	}
	mut tx := w.txs[loser_tx_id]
	if tx.status == .aborted && tx.abort_lsn > 0 && pager.is_page_allocated(orig.page_id) {
		mut already_superseded := false
		if mut cur := pager.read_page(orig.page_id) {
			already_superseded = cur.lsn() > tx.abort_lsn
			cur.destroy()
		} else {
			if errors.code_of(err) != pages.err_corrupt_page {
				return err
			}
			errors.destroy_error(err)
		}
		if already_superseded {
			tx.undo_next_lsn = next_undo
			w.txs[loser_tx_id] = tx
			return false
		}
	}

	orig_before := w.read_raw_slice(orig.offset + u64(wal_header_bytes), int(orig.before_len))!
	defer {
		if orig_before.cap > 0 {
			unsafe { orig_before.free() }
		}
	}
	clr_lsn := w.append_frame_internal(.clr, loser_tx_id, tx.last_lsn, next_undo, orig.page_id,
		orig.page_kind, orig.before_existed, []u8{}, orig_before, false, false)!
	w.flush_to(clr_lsn)!

	if orig.before_existed {
		if !pager.is_page_allocated(orig.page_id) {
			pager.ensure_allocated(orig.page_id, orig.page_kind)!
		}
		mut np := pages.new_page(orig.page_id, orig.page_kind, pager.page_size())!
		defer {
			np.destroy()
		}
		np.set_payload(orig_before, clr_lsn.raw())!
		pager.write_page(&np)!
	} else {
		if pager.is_page_allocated(orig.page_id) {
			pager.free_page(orig.page_id)!
		}
	}
	tx.last_lsn = clr_lsn.raw()
	tx.undo_next_lsn = next_undo
	w.txs[loser_tx_id] = tx
	return true
}

// recover runs idempotent 3-phase ARIES recovery (Analysis -> Repeat-History Redo of all
// page_write and CLR records -> Reverse-LSN Undo with forced CLRs before page restores).
// Honors ctx cancellation/deadlines between records.
pub fn recover(ctx &bctx.Context, mut w Wal, mut pager pages.Pager) !RecoveryStats {
	check_ctx(ctx)!
	w.check_ready()!
	if pager.page_size() <= 0 {
		return errors.new_literal(err_uninitialized, .invalid_input, 'pager uninitialized')
	}
	mut committed_txs := u64(0)
	mut aborted_txs := u64(0)
	mut redo_applied := u64(0)
	mut redo_skipped_idemp := u64(0)
	mut undo_applied := u64(0)
	mut clrs_written := u64(0)

	// Phase 1: Analysis.
	for _, tx in w.txs {
		if tx.status == .committed {
			committed_txs++
		}
	}

	// Phase 2: Repeat-History Redo.
	for i in 0 .. w.records.len {
		check_ctx(ctx)!
		rec := w.records[i]
		if rec.kind != .page_write && rec.kind != .clr {
			continue
		}
		applied := recover_redo_one(rec, &w, mut pager)!
		if applied {
			redo_applied++
		} else {
			redo_skipped_idemp++
		}
	}

	// Phase 3: Reverse-LSN Undo with forced CLRs (unwinds both active losers and explicit tx_abort without CLRs).
	for {
		check_ctx(ctx)!
		mut best_tx := u64(0)
		mut best_lsn := u64(0)
		for tid, tx in w.txs {
			if (tx.status == .active || tx.status == .aborted) && tx.undo_next_lsn > best_lsn {
				best_lsn = tx.undo_next_lsn
				best_tx = tid
			}
		}
		if best_tx == 0 || best_lsn == 0 {
			break
		}
		orig := find_record_by_lsn(&w, best_lsn) or {
			return errors.new_literal(err_corrupt_record, .corrupt, 'missing undo target record in wal')
		}
		if orig.kind != .page_write || orig.tx_id != best_tx {
			return errors.new_literal(err_corrupt_record, .corrupt, 'invalid undo target record in wal')
		}
		if recover_undo_one(mut w, mut pager, best_tx, orig)! {
			clrs_written++
			undo_applied++
		}
	}

	// Emit tx_abort for all remaining active loser txs.
	mut losers := []u64{cap: w.txs.len}
	defer {
		if losers.cap > 0 {
			unsafe { losers.free() }
		}
	}
	for tid, tx in w.txs {
		if tx.status == .active {
			losers << tid
		}
	}
	for tid in losers {
		check_ctx(ctx)!
		mut tx := w.txs[tid]
		abort_lsn := w.append_frame_internal(.tx_abort, tid, tx.last_lsn, 0, pages.PageId{},
			.unset, false, []u8{}, []u8{}, false, false)!
		w.flush_to(abort_lsn)!
		tx.last_lsn = abort_lsn.raw()
		tx.status = .aborted
		tx.undo_next_lsn = 0
		w.txs[tid] = tx
		w.release_tx_locks(tid)
		aborted_txs++
	}
	pager.sync()!
	return RecoveryStats{
		records_scanned:      u64(w.records.len)
		committed_txs:        committed_txs
		aborted_txs:          aborted_txs
		redo_applied:         redo_applied
		redo_skipped_idemp:   redo_skipped_idemp
		undo_applied:         undo_applied
		clrs_written:         clrs_written
		truncated_tail_bytes: w.truncated_tail_bytes_val
		had_corrupt_tail:     w.had_corrupt_tail_val
	}
}

// CommitGroupConfig configures a WAL-bound thread-safe group-commit coordinator.
pub struct CommitGroupConfig {
pub:
	max_batch_size      int
	required_durability pages.DurabilityMode
}

// validate verifies CommitGroupConfig batch size and explicit durability tier.
pub fn (c CommitGroupConfig) validate() ! {
	if c.max_batch_size <= 0 || c.required_durability == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid commit group config')
	}
}

// TicketStatus explicitly distinguishes pending, confirmed durable, definitely failed,
// and uncertain (written to OS buffer, sync failed pending recovery) commit outcomes.
pub enum TicketStatus {
	unset
	pending
	durable
	failed
	uncertain
}

// CommitTicket is an opaque group-bound identifier returned by CommitGroup.enqueue.
pub struct CommitTicket {
	group_id  u64
	ticket_id u64
	tx_id     u64
	valid     bool
}

// tx_id returns the transaction identifier carried by t.
pub fn (t CommitTicket) tx_id() u64 {
	return t.tx_id
}

// is_valid reports whether t is a non-zero ticket handle.
pub fn (t CommitTicket) is_valid() bool {
	return t.valid && t.group_id > 0 && t.ticket_id > 0 && t.tx_id > 0
}

// TicketOutcome reports the explicit status and assigned commit LSN (when durable) of a ticket.
pub struct TicketOutcome {
pub:
	status     TicketStatus
	commit_lsn Lsn
	error_code int
}

// GroupCommitReport summarizes one batched durable CommitGroup.flush execution.
pub struct GroupCommitReport {
pub:
	batch_size int
	max_lsn    Lsn
	durable    bool
}

struct TicketRecord {
mut:
	ticket_id  u64
	tx_id      u64
	status     TicketStatus
	commit_lsn u64
	error_code int
}

@[heap]
struct CommitGroupState {
mut:
	mtx             &sync.Mutex = unsafe { nil }
	ref_count       u64
	group_id        u64
	wal_id          u64
	wal_instance_id u64
	cfg             CommitGroupConfig
	next_ticket_id  u64
	pending         []u64
	tickets         map[u64]TicketRecord
	closed          bool
}

fn (mut st CommitGroupState) destroy_state() {
	if st.mtx != unsafe { nil } {
		st.mtx.destroy()
		unsafe { free(st.mtx) }
		st.mtx = unsafe { nil }
	}
	if st.pending.cap > 0 {
		unsafe { st.pending.free() }
	}
	st.pending = []u64{}
	unsafe { st.tickets.free() }
}

// CommitGroup batches concurrent commit requests for one bound Wal so acknowledgment occurs
// strictly after the required durability barrier succeeds.
// Thread-safe via ref-counted internal state; only the single owner of Wal invokes flush().
pub struct CommitGroup {
mut:
	st          &CommitGroupState = unsafe { nil }
	initialized bool
}

// new_commit_group constructs a CommitGroup bound to w.id(), failing closed if w's durability
// tier is weaker than cfg.required_durability.
pub fn new_commit_group(w &Wal, cfg CommitGroupConfig) !CommitGroup {
	w.check_ready()!
	cfg.validate()!
	if pages.durability_rank(w.durability()) < pages.durability_rank(cfg.required_durability) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'wal durability tier weaker than CommitGroup requirement')
	}
	gid := next_group_id()!
	mut st := &CommitGroupState{
		mtx:             sync.new_mutex()
		ref_count:       1
		group_id:        gid
		wal_id:          w.id()
		wal_instance_id: w.instance_id()
		cfg:             cfg
		next_ticket_id:  1
		pending:         []u64{cap: cfg.max_batch_size}
	}
	return CommitGroup{
		st:          st
		initialized: true
	}
}

// clone_handle acquires a thread-safe ref-counted handle to the same CommitGroup.
pub fn (mut g CommitGroup) clone_handle() !CommitGroup {
	if !g.initialized || g.st == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'commit group uninitialized')
	}
	ptr := unsafe { &g.st.ref_count }
	for {
		cur := stdatomic.load_u64(ptr)
		if cur == 0 {
			return errors.new_literal(err_closed, .closed, 'commit group destroyed')
		}
		if stdatomic.compare_and_swap_u64(ptr, cur, cur + 1) {
			break
		}
	}
	return CommitGroup{
		st:          g.st
		initialized: true
	}
}

// enqueue registers commit-ready tx_id for the next batched durable flush.
pub fn (mut g CommitGroup) enqueue(tx_id u64) !CommitTicket {
	if !g.initialized || g.st == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'commit group uninitialized')
	}
	if tx_id == 0 {
		return errors.new_literal(err_invalid_tx, .invalid_input, 'tx_id must be > 0')
	}
	g.st.mtx.lock()
	defer {
		g.st.mtx.unlock()
	}
	if g.st.closed {
		return errors.new_literal(err_closed, .closed, 'commit group is closed')
	}
	if g.st.pending.len >= g.st.cfg.max_batch_size {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'commit group batch full')
	}
	tid := g.st.next_ticket_id
	g.st.next_ticket_id++
	g.st.tickets[tid] = TicketRecord{
		ticket_id: tid
		tx_id:     tx_id
		status:    .pending
	}
	g.st.pending << tid
	return CommitTicket{
		group_id:  g.st.group_id
		ticket_id: tid
		tx_id:     tx_id
		valid:     true
	}
}

// flush validates all pending tickets against w (bound wal_id, active tx state, capacity),
// appends commit records, and executes the durability barrier. Preflight failure marks all
// tickets .failed atomically with 0 WAL writes; sync failure marks tickets .uncertain (never durable).
pub fn (mut g CommitGroup) flush(ctx &bctx.Context, mut w Wal) !GroupCommitReport {
	check_ctx(ctx)!
	w.check_ready()!
	if !g.initialized || g.st == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'commit group uninitialized')
	}

	mut batch_tids := []u64{}
	mut batch_txs := []u64{}
	defer {
		if batch_tids.cap > 0 {
			unsafe { batch_tids.free() }
		}
		if batch_txs.cap > 0 {
			unsafe { batch_txs.free() }
		}
	}

	g.st.mtx.lock()
	if g.st.closed {
		g.st.mtx.unlock()
		return errors.new_literal(err_closed, .closed, 'commit group is closed')
	}
	if w.id() != g.st.wal_id || w.instance_id() != g.st.wal_instance_id
		|| pages.durability_rank(w.durability()) < pages.durability_rank(g.st.cfg.required_durability) {
		g.st.mtx.unlock()
		return errors.new_literal(err_invalid_config, .invalid_input, 'wal instance or durability does not match commit group')
	}
	n := g.st.pending.len
	if n > 0 {
		batch_tids = []u64{len: n, cap: n}
		batch_txs = []u64{len: n, cap: n}
		for i in 0 .. n {
			tid := g.st.pending[i]
			batch_tids[i] = tid
			batch_txs[i] = g.st.tickets[tid].tx_id
		}
		g.st.pending.clear()
	}
	g.st.mtx.unlock()

	if n == 0 {
		return GroupCommitReport{
			batch_size: 0
			max_lsn:    w.last_lsn()
			durable:    true
		}
	}

	// Atomic preflight: check all tx_ids active, no duplicates in batch, and capacity fits.
	mut preflight_err_code := 0
	for i in 0 .. n {
		tx_id := batch_txs[i]
		if !w.is_tx_active(tx_id) {
			preflight_err_code = err_invalid_tx
			break
		}
		for j in 0 .. i {
			if batch_txs[j] == tx_id {
				preflight_err_code = err_invalid_tx
				break
			}
		}
		if preflight_err_code != 0 {
			break
		}
	}
	if preflight_err_code == 0 {
		if u64(n) > max_u64 - w.next_lsn_val {
			preflight_err_code = err_limit_exceeded
		} else {
			needed_u64 := u64(n) * u64(wal_overhead_bytes)
			next_sz := memory.checked_add_u64(w.size_bytes(), needed_u64) or {
				errors.destroy_error(err)
				u64(max_u64)
			}
			if next_sz > w.cfg.max_wal_bytes {
				preflight_err_code = err_limit_exceeded
			}
		}
	}
	if preflight_err_code != 0 {
		g.st.mtx.lock()
		for tid in batch_tids {
			if tid in g.st.tickets {
				mut rec := g.st.tickets[tid]
				rec.status = .failed
				rec.error_code = preflight_err_code
				g.st.tickets[tid] = rec
			}
		}
		g.st.mtx.unlock()
		if preflight_err_code == err_limit_exceeded {
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'wal max_wal_bytes exceeded during group commit preflight')
		}
		return errors.new_literal(err_invalid_tx, .invalid_input, 'invalid or inactive tx in commit group batch')
	}

	mut assigned_lsns := []u64{len: n, cap: n}
	defer {
		if assigned_lsns.cap > 0 {
			unsafe { assigned_lsns.free() }
		}
	}
	mut max_lsn := u64(0)
	for i in 0 .. n {
		lsn := w.append_commit_with_sync(batch_txs[i], false) or {
			ec := errors.code_of(err)
			g.st.mtx.lock()
			for j in 0 .. n {
				tid := batch_tids[j]
				if tid in g.st.tickets {
					mut rec := g.st.tickets[tid]
					if j < i {
						rec.status = .uncertain
						rec.commit_lsn = assigned_lsns[j]
					} else {
						rec.status = .failed
					}
					rec.error_code = ec
					g.st.tickets[tid] = rec
				}
			}
			g.st.mtx.unlock()
			return err
		}
		assigned_lsns[i] = lsn.raw()
		if lsn.raw() > max_lsn {
			max_lsn = lsn.raw()
		}
	}

	w.flush_to(Lsn{ val: max_lsn }) or {
		ec := errors.code_of(err)
		g.st.mtx.lock()
		for i in 0 .. n {
			tid := batch_tids[i]
			if tid in g.st.tickets {
				mut rec := g.st.tickets[tid]
				rec.status = .uncertain
				rec.commit_lsn = assigned_lsns[i]
				rec.error_code = ec
				g.st.tickets[tid] = rec
			}
		}
		g.st.mtx.unlock()
		return err
	}

	g.st.mtx.lock()
	for i in 0 .. n {
		tid := batch_tids[i]
		if tid in g.st.tickets {
			mut rec := g.st.tickets[tid]
			rec.status = .durable
			rec.commit_lsn = assigned_lsns[i]
			rec.error_code = 0
			g.st.tickets[tid] = rec
		}
	}
	g.st.mtx.unlock()

	return GroupCommitReport{
		batch_size: n
		max_lsn:    Lsn{
			val: max_lsn
		}
		durable:    true
	}
}

// ticket_status returns the explicit TicketOutcome for ticket, rejecting cross-group tickets.
pub fn (g &CommitGroup) ticket_status(ticket CommitTicket) !TicketOutcome {
	if !g.initialized || g.st == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'commit group uninitialized')
	}
	if !ticket.is_valid() || ticket.group_id != g.st.group_id {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid or cross-group commit ticket')
	}
	g.st.mtx.lock()
	defer {
		g.st.mtx.unlock()
	}
	if ticket.ticket_id !in g.st.tickets {
		return errors.new_literal(err_invalid_config, .invalid_input, 'unknown commit ticket')
	}
	rec := g.st.tickets[ticket.ticket_id]
	return TicketOutcome{
		status:     rec.status
		commit_lsn: Lsn{
			val: rec.commit_lsn
		}
		error_code: rec.error_code
	}
}

// is_ticket_durable reports whether ticket reached TicketStatus.durable.
pub fn (g &CommitGroup) is_ticket_durable(ticket CommitTicket) bool {
	if !g.initialized || g.st == unsafe { nil } {
		return false
	}
	out := g.ticket_status(ticket) or {
		errors.destroy_error(err)
		return false
	}
	return out.status == .durable
}

// pending_count returns the number of queued tickets awaiting flush.
pub fn (g &CommitGroup) pending_count() int {
	if !g.initialized || g.st == unsafe { nil } {
		return 0
	}
	g.st.mtx.lock()
	defer {
		g.st.mtx.unlock()
	}
	return g.st.pending.len
}

// close marks the CommitGroup closed idempotently (pending un-flushed tickets transition to .failed).
pub fn (mut g CommitGroup) close() ! {
	if !g.initialized || g.st == unsafe { nil } {
		return
	}
	g.st.mtx.lock()
	defer {
		g.st.mtx.unlock()
	}
	if g.st.closed {
		return
	}
	g.st.closed = true
	for tid in g.st.pending {
		if tid in g.st.tickets {
			mut rec := g.st.tickets[tid]
			rec.status = .failed
			rec.error_code = err_closed
			g.st.tickets[tid] = rec
		}
	}
	g.st.pending.clear()
}

// destroy releases this handle's reference idempotently under -gc none.
pub fn (mut g CommitGroup) destroy() {
	if !g.initialized || g.st == unsafe { nil } {
		g.initialized = false
		return
	}
	mut st := g.st
	g.st = unsafe { nil }
	g.initialized = false
	ptr := unsafe { &st.ref_count }
	for {
		cur := stdatomic.load_u64(ptr)
		if cur == 0 {
			return
		}
		nxt := cur - 1
		if stdatomic.compare_and_swap_u64(ptr, cur, nxt) {
			if nxt == 0 {
				st.destroy_state()
				unsafe { free(voidptr(st)) }
			}
			return
		}
	}
}
