module wal

import base.errors
import storage.pages
import sync.stdatomic

pub const err_inspection_pinned = 40315
pub const err_invalid_inspection_pin = 40316

// InspectionPin protects the WAL suffix starting at its first live record.
// It belongs to one open instance and must be released exactly once.
pub struct InspectionPin {
	id    u64
	floor u64
}

// retain_from_lsn is the first LSN protected by the pin.
pub fn (pin InspectionPin) retain_from_lsn() Lsn {
	return Lsn{
		val: pin.floor
	}
}

// FrozenWalSnapshot describes the copied prefix of the caller's buffer.
pub struct FrozenWalSnapshot {
pub:
	byte_len int
	last_lsn Lsn
	crc32c   u32
}

// pin_inspection_lsn holds the current retained floor until unpin or close.
// Only one inspection may be pinned on an open WAL at a time.
pub fn (mut w Wal) pin_inspection_lsn() !InspectionPin {
	w.check_inspection_ready()!
	if w.inspection_id != 0 {
		return errors.new_literal(err_inspection_pinned, .conflict, 'wal inspection is already pinned')
	}
	id := next_inspection_id()!
	w.inspection_id = id
	w.inspection_floor = if w.records.len == 0 { w.next_lsn_val } else { w.records[0].lsn }
	return InspectionPin{
		id:    id
		floor: w.inspection_floor
	}
}

fn next_inspection_id() !u64 {
	next := unsafe { &u64(&wal_counters.inspection_id) }
	for {
		id := stdatomic.load_u64(next)
		if id == max_u64 {
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'wal inspection identity exhausted')
		}
		if stdatomic.compare_and_swap_u64(next, id, id + 1) {
			return id
		}
	}
	return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'wal inspection identity exhausted')
}

// unpin_inspection rejects stale, zero, and cross-instance tokens.
pub fn (mut w Wal) unpin_inspection(pin InspectionPin) ! {
	w.check_ready()!
	if pin.id == 0 || pin.id != w.inspection_id {
		return errors.new_literal(err_invalid_inspection_pin, .invalid_input, 'invalid wal inspection pin')
	}
	w.inspection_id = 0
	w.inspection_floor = 0
}

fn (w &Wal) check_inspection_ready() ! {
	w.check_ready()!
	if w.fenced {
		return errors.new_literal(err_io_failed, .unavailable, 'wal is fenced')
	}
}

// freeze_snapshot_into copies a self-contained raw WAL image without syncing it.
// The WAL is single-owner; callers must serialize this with all mutations.
pub fn (w &Wal) freeze_snapshot_into(mut dst []u8) !FrozenWalSnapshot {
	w.check_inspection_ready()!
	size := w.size_bytes()
	if size > u64(dst.len) {
		return errors.new_literal(err_buffer_too_small, .invalid_input, 'destination buffer too small for wal image')
	}
	mut image := unsafe { dst[..int(size)] }
	if w.is_mem {
		w.copy_raw_bytes_into(mut image)!
	} else {
		// A partial file read must not publish incomplete bytes to the caller.
		staging := w.read_raw_slice(0, int(size))!
		defer {
			unsafe { staging.free() }
		}
		copy(mut image, staging)
	}
	return FrozenWalSnapshot{
		byte_len: image.len
		last_lsn: w.last_lsn()
		crc32c:   pages.crc32c(image)
	}
}
