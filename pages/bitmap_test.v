module pages

import base.errors

fn test_bitmap_diff_partition_and_ascending_output() ! {
	mut before := new_page_bitmap(129)!
	mut after := new_page_bitmap(129)!
	defer {
		before.destroy()
		after.destroy()
	}
	for raw in 1 .. 130 {
		id := new_page_id(u64(raw))!
		if raw % 2 == 0 {
			before.set(id)!
		}
		if raw % 3 != 0 {
			after.set(id)!
			if raw % 5 == 0 {
				after.mark_dirty(id)!
			}
		}
	}
	mut diff := diff_page_bitmaps(&before, &after)!
	defer {
		diff.destroy()
		diff.destroy()
	}
	mut expected_allocated := 0
	mut expected_dirtied := 0
	mut expected_freed := 0
	for raw in 1 .. 130 {
		id := new_page_id(u64(raw))!
		was := raw % 2 == 0
		now := raw % 3 != 0
		wrote := raw % 5 == 0
		assert diff.allocated.is_set(id) == (!was && now)
		assert diff.dirtied.is_set(id) == (was && now && wrote)
		assert diff.freed.is_set(id) == (was && !now)
		expected_allocated += if !was && now { 1 } else { 0 }
		expected_dirtied += if was && now && wrote { 1 } else { 0 }
		expected_freed += if was && !now { 1 } else { 0 }
	}
	assert diff.allocated.bit_count() == expected_allocated
	assert diff.dirtied.bit_count() == expected_dirtied
	assert diff.freed.bit_count() == expected_freed
	mut ordered := []u32{len: expected_allocated + 1, init: 999}
	defer {
		unsafe { ordered.free() }
	}
	assert diff.allocated.touched_page_ids_into(mut ordered)! == expected_allocated
	assert ordered[expected_allocated] == 999
	mut expected_id := u32(1)
	for idx in 0 .. expected_allocated {
		for expected_id % 2 == 0 || expected_id % 3 == 0 {
			expected_id++
		}
		assert ordered[idx] == expected_id
		expected_id++
	}

	mut short := []u32{len: 1, init: 999}
	defer {
		unsafe { short.free() }
	}
	diff.allocated.touched_page_ids_into(mut short) or {
		assert errors.code_of(err) == err_buffer_too_small
		errors.destroy_error(err)
		assert short[0] == 999
		return
	}
	assert false
}

fn test_bitmap_diff_rejects_mismatched_bounds_and_does_not_infer_writes() ! {
	mut before := new_page_bitmap(65)!
	mut after := new_page_bitmap(65)!
	mut wrong := new_page_bitmap(64)!
	defer {
		before.destroy()
		after.destroy()
		wrong.destroy()
	}
	id := new_page_id(65)!
	before.set(id)!
	after.set(id)!
	mut diff := diff_page_bitmaps(&before, &after)!
	defer { diff.destroy() }
	assert diff.allocated.bit_count() + diff.dirtied.bit_count() + diff.freed.bit_count() == 0
	if mut bad := diff_page_bitmaps(&before, &wrong) {
		bad.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
}
