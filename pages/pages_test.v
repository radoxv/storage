module pages

import base.errors
import codec
import collections.hash
import memory
import os

fn mem_cfg(page_size int, max_pages u64, cs codec.ChecksumPolicy, zero_on_free bool) PagerConfig {
	return PagerConfig{
		page_size:    page_size
		max_pages:    max_pages
		durability:   .memory_only
		checksum:     cs
		zero_on_free: zero_on_free
	}
}

fn assert_err_code(err IError, expected_code int, expected_cat errors.Code) {
	assert errors.code_of(err) == expected_code
	assert errors.category_of(err) == expected_cat
	errors.destroy_error(err)
}

fn test_crc32c_and_equal_bytes() {
	vec := [u8(`1`), `2`, `3`, `4`, `5`, `6`, `7`, `8`, `9`]
	defer {
		unsafe { vec.free() }
	}
	assert crc32c(vec) == u32(0xe3069283)

	mut st := crc32c_init()
	st = crc32c_update(st, vec[0..4])
	st = crc32c_update(st, vec[4..9])
	assert crc32c_finalize(st) == u32(0xe3069283)

	vec2 := [u8(`1`), `2`, `3`, `4`, `5`, `6`, `7`, `8`, `9`]
	defer {
		unsafe { vec2.free() }
	}
	assert equal_bytes(vec, vec2)
	vec3 := [u8(`1`), `2`, `3`, `4`, `5`, `6`, `7`, `8`, `0`]
	defer {
		unsafe { vec3.free() }
	}
	assert !equal_bytes(vec, vec3)
}

fn test_policies_zero_values_and_ids() {
	assert durability_rank(.unset) == 0
	assert durability_rank(.memory_only) == 1
	assert durability_rank(.buffered_write) == 2
	assert durability_rank(.fsync_data) == 3
	assert durability_rank(.fsync_full) == 4

	if _ := new_page_id(0) {
		assert false
	} else {
		assert_err_code(err, err_invalid_page_id, .invalid_input)
	}
	p1 := new_page_id(1) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert p1.is_valid()
	assert p1.raw() == 1
	assert !(PageId{}).is_valid()

	// Unset policies fail closed.
	bad_cfg := PagerConfig{
		page_size:  512
		max_pages:  4
		durability: .unset
		checksum:   .crc32c
	}
	if _ := open_memory(bad_cfg) {
		assert false
	} else {
		assert_err_code(err, err_invalid_config, .invalid_input)
	}
	bad_size := PagerConfig{
		page_size:  1000
		max_pages:  4
		durability: .memory_only
		checksum:   .crc32c
	}
	if _ := open_memory(bad_size) {
		assert false
	} else {
		assert_err_code(err, err_invalid_config, .invalid_input)
	}

	// Zero-value structs fail closed with err_uninitialized.
	mut zp := Pager{}
	if _ := zp.allocate_page(.data_page) {
		assert false
	} else {
		assert_err_code(err, err_uninitialized, .invalid_input)
	}
	zp.destroy()

	mut zpage := Page{}
	if _ := zpage.set_kind(.data_page) {
		assert false
	} else {
		assert_err_code(err, err_uninitialized, .invalid_input)
	}
	zpage.destroy()

	mut zfm := FreePageMap{}
	if _ := zfm.allocate() {
		assert false
	} else {
		assert_err_code(err, err_uninitialized, .invalid_input)
	}
	assert !zfm.is_allocated(p1)
	zfm.destroy()

	mut zbp := BufferPool{}
	if _ := zbp.pin(mut zp, p1, 0) {
		assert false
	} else {
		assert_err_code(err, err_uninitialized, .invalid_input)
	}
	zbp.destroy()
}

fn test_page_and_max_page_size_roundtrip() ! {
	mut pg := open_memory(mem_cfg(max_page_size, 4, .crc32c, true))!
	defer {
		pg.destroy()
	}
	id := pg.allocate_page(.data_page)!
	mut p := new_page(id, .data_page, max_page_size)!
	defer {
		p.destroy()
	}
	cap := p.payload_cap()
	assert cap == max_page_size - page_header_bytes
	mut big := []u8{len: cap, cap: cap}
	defer {
		unsafe { big.free() }
	}
	for i in 0 .. cap {
		big[i] = u8((i * 13 + 7) & 0xff)
	}
	p.set_payload(big, 42)!
	pg.write_page(&p)!

	mut got := pg.read_page(id)!
	defer {
		got.destroy()
	}
	assert got.lsn() == 42
	assert got.kind() == .data_page
	assert got.payload_len() == cap
	assert equal_bytes(got.payload_view(), big)

	// read_page_into with exact buffer and too-small buffer.
	mut small := []u8{len: 16, cap: 16}
	defer {
		unsafe { small.free() }
	}
	if _ := pg.read_page_into(id, mut small) {
		assert false
	} else {
		assert_err_code(err, err_buffer_too_small, .invalid_input)
	}
	mut dst := []u8{len: cap, cap: cap}
	defer {
		unsafe { dst.free() }
	}
	hdr := pg.read_page_into(id, mut dst)!
	assert hdr.page_lsn == 42
	assert equal_bytes(dst, big)
}

fn test_corruption_swap_torn_write_and_faults() ! {
	mut pg := open_memory(mem_cfg(512, 8, .crc32c, true))!
	defer {
		pg.destroy()
	}
	id1 := pg.allocate_page(.data_page)!
	id2 := pg.allocate_page(.index_leaf)!
	mut p1 := new_page(id1, .data_page, 512)!
	defer {
		p1.destroy()
	}
	mut p2 := new_page(id2, .index_leaf, 512)!
	defer {
		p2.destroy()
	}
	mut d1 := []u8{len: 64, cap: 64}
	defer {
		unsafe { d1.free() }
	}
	mut d2 := []u8{len: 64, cap: 64}
	defer {
		unsafe { d2.free() }
	}
	for i in 0 .. 64 {
		d1[i] = u8(0x11 + i)
		d2[i] = u8(0x55 + i)
	}
	p1.set_payload(d1, 1)!
	p2.set_payload(d2, 2)!
	pg.write_page(&p1)!
	pg.write_page(&p2)!

	// Export raw bytes and test bitflip + page-ID swap.
	raw_len := int(pg.raw_size_bytes())
	mut raw := []u8{len: raw_len, cap: raw_len}
	defer {
		unsafe { raw.free() }
	}
	_ = pg.copy_raw_bytes_into(mut raw)!

	mut flipped := raw.clone()
	defer {
		unsafe { flipped.free() }
	}
	flipped[page_header_bytes + 1] ^= 0x01
	mut pg_flip := open_memory_from_bytes(flipped, mem_cfg(512, 8, .crc32c, true))!
	defer {
		pg_flip.destroy()
	}
	if mut bad := pg_flip.read_page(id1) {
		bad.destroy()
		assert false
	} else {
		assert_err_code(err, err_corrupt_page, .corrupt)
	}

	mut swapped := raw.clone()
	defer {
		unsafe { swapped.free() }
	}
	for i in 0 .. 512 {
		tmp := swapped[i]
		swapped[i] = swapped[512 + i]
		swapped[512 + i] = tmp
	}
	mut pg_swap := open_memory_from_bytes(swapped, mem_cfg(512, 8, .crc32c, true))!
	defer {
		pg_swap.destroy()
	}
	if mut bad := pg_swap.read_page(id1) {
		bad.destroy()
		assert false
	} else {
		assert_err_code(err, err_corrupt_page, .corrupt)
	}

	// Torn write fault leaves partial frame -> read_page fails with err_corrupt_page.
	pg.set_fault(FaultSpec{
		kind:       .torn_write
		lifetime:   .one_shot
		after_ops:  1
		torn_bytes: 48
	})!
	p1.set_payload(d2, 3)!
	if _ := pg.write_page(&p1) {
		assert false
	} else {
		assert_err_code(err, err_io_failed, .unavailable)
	}
	if mut bad := pg.read_page(id1) {
		bad.destroy()
		assert false
	} else {
		assert_err_code(err, err_corrupt_page, .corrupt)
	}

	// corrupt_byte fault on read triggers err_corrupt_page.
	pg.set_fault(FaultSpec{
		kind:           .corrupt_byte
		lifetime:       .one_shot
		after_ops:      1
		corrupt_offset: 33
		corrupt_mask:   0x80
	})!
	if mut bad := pg.read_page(id2) {
		bad.destroy()
		assert false
	} else {
		assert_err_code(err, err_corrupt_page, .corrupt)
	}
	// Subsequent read after one-shot fault clears succeeds.
	mut ok2 := pg.read_page(id2)!
	defer {
		ok2.destroy()
	}
	assert equal_bytes(ok2.payload_view(), d2)

	// disk_full fault is atomic before write.
	pg.set_fault(FaultSpec{
		kind:      .disk_full
		lifetime:  .one_shot
		after_ops: 1
	})!
	if _ := pg.write_page(&p2) {
		assert false
	} else {
		assert_err_code(err, err_disk_full, .limit_exceeded)
	}
}

fn test_wal_order_and_free_page_map() ! {
	mut pg := open_memory(mem_cfg(512, 4, .crc32c, true))!
	defer {
		pg.destroy()
	}
	id := pg.allocate_page(.data_page)!
	mut p := new_page(id, .data_page, 512)!
	defer {
		p.destroy()
	}
	v1 := [u8(`v`), `1`]
	defer {
		unsafe { v1.free() }
	}
	v2 := [u8(`v`), `2`]
	defer {
		unsafe { v2.free() }
	}
	p.set_payload(v1, 5)!
	pg.write_page_checked(&p, 5)!
	p.set_payload(v2, 10)!
	if _ := pg.write_page_checked(&p, 5) {
		assert false
	} else {
		assert_err_code(err, err_wal_order_violation, .conflict)
	}
	mut got := pg.read_page(id)!
	defer {
		got.destroy()
	}
	assert got.lsn() == 5
	assert equal_bytes(got.payload_view(), v1)

	// ensure_allocated idempotency and bounds.
	id3 := new_page_id(3)!
	pg.ensure_allocated(id3, .meta_page)!
	pg.ensure_allocated(id3, .meta_page)!
	assert pg.is_page_allocated(id3)
	pg.free_page(id3)!
	assert !pg.is_page_allocated(id3)
	if _ := pg.free_page(id3) {
		assert false
	} else {
		assert_err_code(err, err_double_free, .conflict)
	}
}

fn mapped_cb_verify(v memory.View[u8], user_data voidptr) ! {
	mut out_len := unsafe { &u64(user_data) }
	unsafe {
		*out_len = v.len()
	}
	if v.len() < 4 {
		return errors.new_literal(err_corrupt_page, .corrupt, 'too short')
	}
	assert v.at(0)! == `S`
	assert v.at(1)! == `T`
	assert v.at(2)! == `P`
	assert v.at(3)! == `G`
}

fn test_file_backed_pager_and_inspect_mapped() ! {
	if !os.exists('.build') {
		os.mkdir('.build') or { errors.destroy_error(err) }
	}
	path := '.build/test_pager.db'
	if os.exists(path) {
		os.rm(path) or { errors.destroy_error(err) }
	}
	defer {
		if os.exists(path) {
			os.rm(path) or { errors.destroy_error(err) }
		}
	}
	cfg := PagerConfig{
		page_size:    512
		max_pages:    8
		durability:   .fsync_full
		checksum:     .crc32c
		zero_on_free: true
	}
	mut pg := open_file(path, cfg)!
	id := pg.allocate_page(.data_page)!
	mut p := new_page(id, .data_page, 512)!
	defer {
		p.destroy()
	}
	msg := [u8(`h`), `e`, `l`, `l`, `o`]
	defer {
		unsafe { msg.free() }
	}
	p.set_payload(msg, 7)!
	pg.write_page(&p)!
	pg.sync()!

	mut mapped_len := u64(0)
	pg.inspect_file_mapped(.portable_copy, mapped_cb_verify, voidptr(&mapped_len))!
	assert mapped_len == 512

	pg.close()!
	// Repeated close is idempotent.
	pg.close()!
	pg.destroy()

	// Reopen and verify persistence.
	mut pg2 := open_file(path, cfg)!
	defer {
		pg2.destroy()
	}
	assert pg2.is_page_allocated(id)
	mut got := pg2.read_page(id)!
	defer {
		got.destroy()
	}
	assert got.lsn() == 7
	assert equal_bytes(got.payload_view(), msg)
}

fn test_buffer_pool_clock_pin_and_write_through() ! {
	mut pg := open_memory(mem_cfg(512, 8, .crc32c, true))!
	defer {
		pg.destroy()
	}
	p1_id := pg.allocate_page(.data_page)!
	p2_id := pg.allocate_page(.data_page)!
	p3_id := pg.allocate_page(.data_page)!

	mut bp := new_buffer_pool(&pg, BufferPoolConfig{
		pool_capacity:      2
		dirty_flush_policy: .write_back
		hash_seed:          hash.HashSeed{
			k0: 11
			k1: 22
		}
	})!
	defer {
		bp.destroy()
	}

	h1 := bp.pin(mut pg, p1_id, 100)!
	h2 := bp.pin(mut pg, p2_id, 100)!
	// All pinned -> pin(p3) fails with err_pool_pinned.
	if _ := bp.pin(mut pg, p3_id, 100) {
		assert false
	} else {
		assert_err_code(err, err_pool_pinned, .unavailable)
	}

	// Unpin p2 dirty at lsn=5, keep p1 pinned.
	d2 := [u8(`p`), `2`]
	defer {
		unsafe { d2.free() }
	}
	bp.write_frame_payload(h2, d2, 5)!
	assert bp.min_dirty_lsn() == 5
	bp.unpin(mut pg, h2, false, 0, 100)!

	// Stale handle fails err_not_pinned.
	if _ := bp.frame_payload_view(h2) {
		assert false
	} else {
		assert_err_code(err, err_not_pinned, .invalid_input)
	}

	// Evicting dirty p2 with durable_wal_lsn=3 fails with err_wal_order_violation!
	if _ := bp.pin(mut pg, p3_id, 3) {
		assert false
	} else {
		assert_err_code(err, err_wal_order_violation, .conflict)
	}
	assert bp.is_resident(p2_id)

	// With durable_wal_lsn=5, p2 is flushed and evicted; p1 stays resident!
	h3 := bp.pin(mut pg, p3_id, 5)!
	assert bp.is_resident(p1_id)
	assert !bp.is_resident(p2_id)
	assert bp.is_resident(p3_id)
	bp.unpin(mut pg, h3, false, 0, 5)!
	bp.unpin(mut pg, h1, false, 0, 5)!

	mut p2_disk := pg.read_page(p2_id)!
	defer {
		p2_disk.destroy()
	}
	assert p2_disk.lsn() == 5
	assert equal_bytes(p2_disk.payload_view(), d2)

	// Test write_through policy WAL check on dirty unpin.
	mut bp_wt := new_buffer_pool(&pg, BufferPoolConfig{
		pool_capacity:      2
		dirty_flush_policy: .write_through
		hash_seed:          hash.HashSeed{
			k0: 33
			k1: 44
		}
	})!
	defer {
		bp_wt.destroy()
	}
	hw := bp_wt.pin(mut pg, p1_id, 10)!
	d1 := [u8(`w`), `t`]
	defer {
		unsafe { d1.free() }
	}
	bp_wt.write_frame_payload(hw, d1, 10)!
	if _ := bp_wt.unpin(mut pg, hw, true, 12, 8) {
		assert false
	} else {
		assert_err_code(err, err_wal_order_violation, .conflict)
	}
	// Frame must still be pinned!
	pv := bp_wt.frame_payload_view(hw)!
	assert equal_bytes(pv, d1)
	bp_wt.unpin(mut pg, hw, true, 12, 12)!
	assert bp_wt.min_dirty_lsn() == 0
}

fn test_buffer_pool_unique_pin_tokens_and_invalidation() ! {
	mut pg := open_memory(mem_cfg(512, 8, .crc32c, true))!
	defer {
		pg.destroy()
	}
	id1 := pg.allocate_page(.data_page)!
	id2 := pg.allocate_page(.data_page)!

	mut bp := new_buffer_pool(&pg, BufferPoolConfig{
		pool_capacity:      1
		dirty_flush_policy: .write_back
		hash_seed:          hash.HashSeed{
			k0: 55
			k1: 66
		}
	})!
	defer {
		bp.destroy()
	}

	// Double-pin same page returns 2 distinct handles.
	h1 := bp.pin(mut pg, id1, 10)!
	h2 := bp.pin(mut pg, id1, 10)!
	assert h1.is_valid()
	assert h2.is_valid()
	assert h1.generation != h2.generation

	// Unpin h1 once succeeds; double-unpin h1 fails with err_not_pinned without consuming h2!
	bp.unpin(mut pg, h1, false, 0, 10)!
	if _ := bp.unpin(mut pg, h1, false, 0, 10) {
		assert false
	} else {
		assert_err_code(err, err_not_pinned, .invalid_input)
	}

	// h2 is still pinned and prevents eviction of id1.
	if _ := bp.pin(mut pg, id2, 10) {
		assert false
	} else {
		assert_err_code(err, err_pool_pinned, .unavailable)
	}
	assert bp.stats().pinned_frames == 1

	// invalidate() fails with err_pool_pinned while h2 is pinned.
	if _ := bp.invalidate(id1) {
		assert false
	} else {
		assert_err_code(err, err_pool_pinned, .unavailable)
	}

	// Unpin h2, then repin id1: old h1 and h2 must not be revived.
	bp.unpin(mut pg, h2, false, 0, 10)!
	h3 := bp.pin(mut pg, id1, 10)!
	assert h3.generation != h1.generation
	assert h3.generation != h2.generation
	if _ := bp.frame_payload_view(h1) {
		assert false
	} else {
		assert_err_code(err, err_not_pinned, .invalid_input)
	}
	if _ := bp.frame_payload_view(h2) {
		assert false
	} else {
		assert_err_code(err, err_not_pinned, .invalid_input)
	}
	bp.unpin(mut pg, h3, false, 0, 10)!

	// Freeing and reallocating id1 bumps alloc_gen; stale pool frame is dropped without flushing.
	gen_before := pg.alloc_gen(id1)
	d_stale := [u8(`o`), `l`, `d`]
	defer {
		unsafe { d_stale.free() }
	}
	h_stale := bp.pin(mut pg, id1, 20)!
	bp.write_frame_payload(h_stale, d_stale, 15)!
	bp.unpin(mut pg, h_stale, false, 0, 20)!
	pg.free_page(id1)!
	assert pg.alloc_gen(id1) > gen_before
	id1_re := pg.allocate_page(.data_page)!
	assert id1_re.raw() == id1.raw()
	assert pg.alloc_gen(id1_re) > gen_before + 1

	// Pinning id1_re drops stale frame without flushing d_stale, and reloads fresh empty page.
	h_fresh := bp.pin(mut pg, id1_re, 20)!
	assert bp.frame_payload_view(h_fresh)!.len == 0
	bp.unpin(mut pg, h_fresh, false, 0, 20)!
}

fn test_buffer_pool_failed_miss_preserves_dirty_victim() ! {
	mut pg := open_memory(mem_cfg(512, 4, .crc32c, true))!
	defer {
		pg.destroy()
	}
	id1 := pg.allocate_page(.data_page)!
	id2 := pg.allocate_page(.data_page)!

	mut bp := new_buffer_pool(&pg, BufferPoolConfig{
		pool_capacity:      1
		dirty_flush_policy: .write_back
		hash_seed:          hash.HashSeed{
			k0: 77
			k1: 88
		}
	})!
	defer {
		bp.destroy()
	}

	h1 := bp.pin(mut pg, id1, 100)!
	d1 := [u8(`d`), `i`, `r`, `t`]
	defer {
		unsafe { d1.free() }
	}
	bp.write_frame_payload(h1, d1, 25)!
	bp.unpin(mut pg, h1, false, 0, 100)!
	assert bp.is_resident(id1)
	assert bp.stats().dirty_frames == 1
	assert bp.min_dirty_lsn() == 25

	// Inject read error on incoming id2 miss -> dirty victim id1 must stay resident & dirty!
	pg.set_fault(FaultSpec{
		kind:      .io_read_error
		lifetime:  .one_shot
		after_ops: 1
	})!
	if _ := bp.pin(mut pg, id2, 100) {
		assert false
	} else {
		assert_err_code(err, err_io_failed, .unavailable)
	}
	assert bp.is_resident(id1)
	assert !bp.is_resident(id2)
	assert bp.stats().dirty_frames == 1
	assert bp.min_dirty_lsn() == 25
}

fn test_free_page_error_atomicity_and_relative_set_fault() ! {
	mut pg := open_memory(mem_cfg(512, 4, .crc32c, false))!
	defer {
		pg.destroy()
	}
	id := pg.allocate_page(.data_page)!
	mut p := new_page(id, .data_page, 512)!
	defer {
		p.destroy()
	}
	payload := [u8(`k`), `e`, `e`, `p`]
	defer {
		unsafe { payload.free() }
	}
	p.set_payload(payload, 7)!
	pg.write_page(&p)!
	// Perform additional prior writes so lifetime writes > 2.
	pg.write_page(&p)!
	pg.write_page(&p)!

	// free_page write fault leaves bitmap allocated and page intact.
	pg.set_fault(FaultSpec{
		kind:      .io_write_error
		lifetime:  .one_shot
		after_ops: 1
	})!
	if _ := pg.free_page(id) {
		assert false
	} else {
		assert_err_code(err, err_io_failed, .unavailable)
	}
	assert pg.is_page_allocated(id)
	mut got := pg.read_page(id)!
	defer {
		got.destroy()
	}
	assert got.lsn() == 7
	assert equal_bytes(got.payload_view(), payload)

	// set_fault with after_ops: 2 after prior writes counts relative to set_fault:
	// 1st post-install write succeeds, 2nd post-install write fails.
	pg.set_fault(FaultSpec{
		kind:      .disk_full
		lifetime:  .one_shot
		after_ops: 2
	})!
	pg.write_page(&p)!
	if _ := pg.write_page(&p) {
		assert false
	} else {
		assert_err_code(err, err_disk_full, .limit_exceeded)
	}
}

fn test_corrupt_u32_payload_len_no_negative_narrowing() ! {
	mut pg := open_memory(mem_cfg(512, 4, .none_checksum, true))!
	defer {
		pg.destroy()
	}
	id := pg.allocate_page(.data_page)!
	raw_len := int(pg.raw_size_bytes())
	mut raw := []u8{len: raw_len, cap: raw_len}
	defer {
		unsafe { raw.free() }
	}
	_ = pg.copy_raw_bytes_into(mut raw)!

	// Overwrite payload_len (bytes 24..28) with 0xffffffff (would narrow to -1 if cast before check).
	raw[24] = 0xff
	raw[25] = 0xff
	raw[26] = 0xff
	raw[27] = 0xff

	mut pg_bad := open_memory_from_bytes(raw, mem_cfg(512, 4, .none_checksum, true))!
	defer {
		pg_bad.destroy()
	}
	if mut bad := pg_bad.read_page(id) {
		bad.destroy()
		assert false
	} else {
		assert_err_code(err, err_corrupt_page, .corrupt)
	}
}
