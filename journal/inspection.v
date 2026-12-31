module journal

import base.errors
import storage.pages

pub const err_invalid_inspection_pin = 40115
pub const err_inspection_pinned = 40116

// InspectionPin prevents compaction on one open journal until released.
pub struct InspectionPin {
	id u64
}

// FrozenJournalSnapshot describes the copied prefix of the caller's buffer.
pub struct FrozenJournalSnapshot {
pub:
	byte_len int
	last_seq u64
	crc32c   u32
}

// pin_inspection retains existing raw records and snapshot frames on this handle.
// Only one inspection may be pinned on an open journal at a time.
pub fn (mut j Journal) pin_inspection() !InspectionPin {
	j.check_inspection_ready()!
	if j.inspection_id != 0 {
		return errors.new_literal(err_inspection_pinned, .conflict, 'journal inspection is already pinned')
	}
	mut counters := unsafe { &JournalIdCounter(&journal_id_counter) }
	counters.mtx.lock()
	id := counters.next_inspection
	if id != max_u64 {
		counters.next_inspection++
	}
	counters.mtx.unlock()
	if id == max_u64 {
		return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'journal inspection identity exhausted')
	}
	j.inspection_id = id
	return InspectionPin{
		id: id
	}
}

// unpin_inspection rejects stale, zero, and cross-instance tokens.
pub fn (mut j Journal) unpin_inspection(pin InspectionPin) ! {
	j.check_ready()!
	if pin.id == 0 || pin.id != j.inspection_id {
		return errors.new_literal(err_invalid_inspection_pin, .invalid_input, 'invalid journal inspection pin')
	}
	j.inspection_id = 0
}

fn (j &Journal) check_inspection_ready() ! {
	j.check_ready()!
	if j.fenced {
		return errors.new_literal(err_io_failed, .unavailable, 'journal is fenced')
	}
}

// freeze_snapshot_into copies a self-contained raw journal image without syncing it.
// The journal is single-owner; callers must serialize this with all mutations.
pub fn (j &Journal) freeze_snapshot_into(mut dst []u8) !FrozenJournalSnapshot {
	j.check_inspection_ready()!
	size := j.size_bytes()
	if size > u64(dst.len) {
		return errors.new_literal(err_buffer_too_small, .invalid_input, 'destination buffer too small for journal image')
	}
	mut image := unsafe { dst[..int(size)] }
	if j.is_mem {
		j.copy_raw_bytes_into(mut image)!
	} else {
		j.copy_frozen_file_image(mut image)!
	}

	return FrozenJournalSnapshot{
		byte_len: image.len
		last_seq: j.last_seq()
		crc32c:   pages.crc32c(image)
	}
}

fn (j &Journal) copy_frozen_file_image(mut dst []u8) ! {
	// A partial file read must not publish incomplete bytes to the caller.
	mut staging := []u8{len: dst.len}
	defer {
		unsafe { staging.free() }
	}
	j.copy_raw_bytes_into(mut staging)!
	copy(mut dst, staging)
}
