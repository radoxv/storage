module pages

import base.errors
import codec
import collections.hash
import memory
import os
import sync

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
	$if !windows {
		link_path := '.build/test_pager_link.db'
		os.symlink('test_pager.db', link_path)!
		defer {
			os.rm(link_path) or { errors.destroy_error(err) }
		}
		if mut linked := open_file(link_path, cfg) {
			linked.destroy()
			assert false
		} else {
			assert errors.code_of(err) == err_io_failed
			errors.destroy_error(err)
		}
		assert !os.exists(path)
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

fn test_buffer_pool_clock_pro_unset_rejected() ! {
	mut pg := open_memory(mem_cfg(512, 4, .crc32c, true))!
	defer {
		pg.destroy()
	}
	cfg := BufferPoolConfig{
		pool_capacity:      2
		dirty_flush_policy: .write_back
		replacement:        .unset
	}
	if _ := cfg.validate() {
		assert false
	} else {
		assert_err_code(err, err_invalid_config, .invalid_input)
	}
	if _ := new_buffer_pool(&pg, cfg) {
		assert false
	} else {
		assert_err_code(err, err_invalid_config, .invalid_input)
	}
}

fn run_clock_pro_pin_wal_checks(mut pg Pager) ! {
	mut ids := []PageId{cap: 6}
	defer {
		unsafe { ids.free() }
	}
	mut d_init := [u8(`a`), `0`]
	defer {
		unsafe { d_init.free() }
	}
	for i in 0 .. 6 {
		pid := pg.allocate_page(.data_page)!
		mut p := new_page(pid, .data_page, 512)!
		d_init[0] = u8(`a` + i)
		d_init[1] = u8(`0` + i)
		p.set_payload(d_init, 1)!
		pg.write_page(&p)!
		p.destroy()
		ids << pid
	}

	// Capacity = 1 boundary + write-through WAL enforcement + atomicity on WAL violation.
	mut bp1 := new_buffer_pool(&pg, BufferPoolConfig{
		pool_capacity:      1
		dirty_flush_policy: .write_through
		replacement:        .clock_pro
		hash_seed:          hash.HashSeed{
			k0: 5
			k1: 6
		}
	})!
	defer {
		bp1.destroy()
	}
	assert bp1.replacement_policy() == .clock_pro
	h0 := bp1.pin(mut pg, ids[0], 10)!
	// All frames pinned -> err_pool_pinned.
	if _ := bp1.pin(mut pg, ids[1], 10) {
		assert false
	} else {
		assert_err_code(err, err_pool_pinned, .unavailable)
	}
	d_wt := [u8(`w`), `t`]
	defer {
		unsafe { d_wt.free() }
	}
	bp1.write_frame_payload(h0, d_wt, 20)!
	// Write-through dirty unpin with LSN > durable_wal_lsn fails atomically without dropping pin.
	if _ := bp1.unpin(mut pg, h0, true, 20, 10) {
		assert false
	} else {
		assert_err_code(err, err_wal_order_violation, .conflict)
	}
	assert bp1.stats().pinned_frames == 1
	bp1.unpin(mut pg, h0, true, 20, 20)!
	assert bp1.stats().flushes == 1

	// Capacity = 2: promote ids[0] to HOT, keep ids[1] as COLD and PINNED; pinning ids[2]
	// must demote & evict unpinned HOT ids[0] instead of returning err_pool_pinned!
	mut bp2 := new_buffer_pool(&pg, BufferPoolConfig{
		pool_capacity:      2
		dirty_flush_policy: .write_back
		replacement:        .clock_pro
		hash_seed:          hash.HashSeed{
			k0: 9
			k1: 10
		}
	})!
	defer {
		bp2.destroy()
	}
	ha := bp2.pin(mut pg, ids[0], 100)!
	bp2.unpin(mut pg, ha, false, 0, 100)!
	ha2 := bp2.pin(mut pg, ids[0], 100)!
	bp2.unpin(mut pg, ha2, false, 0, 100)!
	hb := bp2.pin(mut pg, ids[1], 100)!
	hc := bp2.pin(mut pg, ids[2], 100)!
	assert bp2.is_resident(ids[1])
	assert bp2.is_resident(ids[2])
	assert !bp2.is_resident(ids[0])
	d_dir := [u8(`d`), `5`]
	defer {
		unsafe { d_dir.free() }
	}
	bp2.write_frame_payload(hc, d_dir, 50)!
	bp2.unpin(mut pg, hc, true, 50, 100)!
	if _ := bp2.pin(mut pg, ids[3], 20) {
		assert false
	} else {
		assert_err_code(err, err_wal_order_violation, .conflict)
	}
	assert bp2.is_resident(ids[2])
	assert !bp2.is_resident(ids[3])
	assert bp2.stats().dirty_frames == 1

	hd := bp2.pin(mut pg, ids[3], 50)!
	assert !bp2.is_resident(ids[2])
	assert bp2.is_resident(ids[3])
	bp2.invalidate(ids[2])!
	bp2.unpin(mut pg, hd, false, 0, 50)!
	bp2.unpin(mut pg, hb, false, 0, 50)!
	bp2.destroy()
	bp2.destroy()
}

fn test_buffer_pool_clock_pro_policy_pin_wal_and_invalidation() ! {
	mut pg := open_memory(mem_cfg(512, 12, .crc32c, true))!
	defer {
		pg.destroy()
	}
	run_clock_pro_pin_wal_checks(mut pg)!
}

struct ClockProThreadArg {
	seed      u64
	shared_mu &sync.Mutex = unsafe { nil }
	shared_pg &Pager      = unsafe { nil }
	shared_bp &BufferPool = unsafe { nil }
}

fn clock_pro_worker(arg ClockProThreadArg) bool {
	mut pg := open_memory(mem_cfg(512, 16, .crc32c, false)) or {
		errors.destroy_error(err)
		return false
	}
	defer {
		pg.destroy()
	}
	for i in 0 .. 10 {
		pid := pg.allocate_page(.data_page) or {
			errors.destroy_error(err)
			return false
		}
		mut p := new_page(pid, .data_page, 512) or {
			errors.destroy_error(err)
			return false
		}
		d := [u8(i), u8(arg.seed & 0xff)]
		p.set_payload(d, 1) or {
			unsafe { d.free() }
			p.destroy()
			errors.destroy_error(err)
			return false
		}
		unsafe { d.free() }
		pg.write_page(&p) or {
			p.destroy()
			errors.destroy_error(err)
			return false
		}
		p.destroy()
	}
	mut bp := new_buffer_pool(&pg, BufferPoolConfig{
		pool_capacity:      4
		dirty_flush_policy: .write_back
		replacement:        .clock_pro
		hash_seed:          hash.HashSeed{
			k0: arg.seed
			k1: arg.seed ^ 0x55
		}
	}) or {
		errors.destroy_error(err)
		return false
	}
	defer {
		bp.destroy()
	}
	mut s := arg.seed
	for _ in 0 .. 80 {
		s = s * u64(6364136223846793005) + u64(1442695040888963407)
		pid := new_page_id((s >> 33) % 10 + 1) or {
			errors.destroy_error(err)
			return false
		}
		h := bp.pin(mut pg, pid, 100) or {
			errors.destroy_error(err)
			return false
		}
		_ = bp.frame_payload_view(h) or {
			errors.destroy_error(err)
			return false
		}
		bp.unpin(mut pg, h, false, 0, 100) or {
			errors.destroy_error(err)
			return false
		}
	}

	mut mu := unsafe { arg.shared_mu }
	mut spg := unsafe { arg.shared_pg }
	mut sbp := unsafe { arg.shared_bp }
	for _ in 0 .. 40 {
		s = s * u64(6364136223846793005) + u64(1442695040888963407)
		pid := new_page_id((s >> 33) % 8 + 1) or {
			errors.destroy_error(err)
			return false
		}
		mu.lock()
		h := sbp.pin(mut spg, pid, 100) or {
			mu.unlock()
			errors.destroy_error(err)
			return false
		}
		_ = sbp.frame_payload_view(h) or {
			mu.unlock()
			errors.destroy_error(err)
			return false
		}
		sbp.unpin(mut spg, h, false, 0, 100) or {
			mu.unlock()
			errors.destroy_error(err)
			return false
		}
		mu.unlock()
	}
	return true
}

fn run_clock_pro_tsan_workers(mut mu sync.Mutex, mut shared_pg Pager, mut shared_bp BufferPool) {
	t0 := spawn clock_pro_worker(ClockProThreadArg{
		seed:      1337
		shared_mu: &mu
		shared_pg: &shared_pg
		shared_bp: &shared_bp
	})
	t1 := spawn clock_pro_worker(ClockProThreadArg{
		seed:      2674
		shared_mu: &mu
		shared_pg: &shared_pg
		shared_bp: &shared_bp
	})
	t2 := spawn clock_pro_worker(ClockProThreadArg{
		seed:      4011
		shared_mu: &mu
		shared_pg: &shared_pg
		shared_bp: &shared_bp
	})
	t3 := spawn clock_pro_worker(ClockProThreadArg{
		seed:      5348
		shared_mu: &mu
		shared_pg: &shared_pg
		shared_bp: &shared_bp
	})
	assert t0.wait()
	assert t1.wait()
	assert t2.wait()
	assert t3.wait()
}

fn test_buffer_pool_clock_pro_concurrent_tsan() ! {
	mut shared_pg := open_memory(mem_cfg(512, 12, .crc32c, false))!
	defer {
		shared_pg.destroy()
	}
	mut d_sh := [u8(0)]
	defer {
		unsafe { d_sh.free() }
	}
	for i in 0 .. 8 {
		pid := shared_pg.allocate_page(.data_page)!
		mut p := new_page(pid, .data_page, 512)!
		d_sh[0] = u8(i)
		p.set_payload(d_sh, 1)!
		shared_pg.write_page(&p)!
		p.destroy()
	}
	mut shared_bp := new_buffer_pool(&shared_pg, BufferPoolConfig{
		pool_capacity:      4
		dirty_flush_policy: .write_back
		replacement:        .clock_pro
		hash_seed:          hash.HashSeed{
			k0: 42
			k1: 99
		}
	})!
	defer {
		shared_bp.destroy()
	}
	mut mu := sync.new_mutex()
	defer {
		mu.destroy()
		unsafe { free(mu) }
	}
	run_clock_pro_tsan_workers(mut mu, mut shared_pg, mut shared_bp)
	assert shared_bp.stats().pinned_frames == 0
}

fn test_buffer_pool_clock_pro_failed_miss_bit_exact_state_rollback() ! {
	mut pg := open_memory(mem_cfg(512, 8, .crc32c, false))!
	defer {
		pg.destroy()
	}
	id_a := pg.allocate_page(.data_page)!
	id_b := pg.allocate_page(.data_page)!
	id_c := pg.allocate_page(.data_page)!
	id_d := pg.allocate_page(.data_page)!
	mut d_init := [u8(`v`), `0`]
	defer {
		unsafe { d_init.free() }
	}
	for pid in [id_a, id_b, id_c, id_d] {
		mut p := new_page(pid, .data_page, 512)!
		d_init[1] = u8(`0` + int(pid.raw()))
		p.set_payload(d_init, 1)!
		pg.write_page(&p)!
		p.destroy()
	}

	cfg := BufferPoolConfig{
		pool_capacity:      2
		dirty_flush_policy: .write_back
		replacement:        .clock_pro
		hash_seed:          hash.HashSeed{
			k0: 31
			k1: 37
		}
	}
	mut bp_clean := new_buffer_pool(&pg, cfg)!
	defer {
		bp_clean.destroy()
	}
	mut bp_fail := new_buffer_pool(&pg, cfg)!
	defer {
		bp_fail.destroy()
	}

	// Put both pools in identical state: cold A (referenced), cold B (dirty at LSN 50).
	d_dirty := [u8(`d`), `b`]
	defer {
		unsafe { d_dirty.free() }
	}
	for i in 0 .. 2 {
		if i == 0 {
			ha := bp_clean.pin(mut pg, id_a, 100)!
			bp_clean.unpin(mut pg, ha, false, 0, 100)!
			ha2 := bp_clean.pin(mut pg, id_a, 100)!
			bp_clean.unpin(mut pg, ha2, false, 0, 100)!
			hb := bp_clean.pin(mut pg, id_b, 100)!
			bp_clean.write_frame_payload(hb, d_dirty, 50)!
			bp_clean.unpin(mut pg, hb, true, 50, 100)!
		} else {
			ha := bp_fail.pin(mut pg, id_a, 100)!
			bp_fail.unpin(mut pg, ha, false, 0, 100)!
			ha2 := bp_fail.pin(mut pg, id_a, 100)!
			bp_fail.unpin(mut pg, ha2, false, 0, 100)!
			hb := bp_fail.pin(mut pg, id_b, 100)!
			bp_fail.write_frame_payload(hb, d_dirty, 50)!
			bp_fail.unpin(mut pg, hb, true, 50, 100)!
		}
	}

	// Trigger WAL violation on bp_fail when missing C at durable_wal_lsn = 10 < 50.
	if _ := bp_fail.pin(mut pg, id_c, 10) {
		assert false
	} else {
		assert_err_code(err, err_wal_order_violation, .conflict)
	}

	// Verify bit-exact CLOCK-Pro internal state parity after rollback!
	assert bp_fail.cp.hand_hot == bp_clean.cp.hand_hot
	assert bp_fail.cp.hand_cold == bp_clean.cp.hand_cold
	assert bp_fail.cp.hot_count == bp_clean.cp.hot_count
	assert bp_fail.cp.cold_resident == bp_clean.cp.cold_resident
	assert bp_fail.cp.ghost_count == bp_clean.cp.ghost_count
	for i in 0 .. bp_clean.cp.nodes.len {
		assert bp_fail.cp.nodes[i].status == bp_clean.cp.nodes[i].status
		assert bp_fail.cp.nodes[i].ref_bit == bp_clean.cp.nodes[i].ref_bit
		assert bp_fail.cp.nodes[i].in_test == bp_clean.cp.nodes[i].in_test
	}

	// Identical subsequent operations must select identical victims.
	hc1 := bp_clean.pin(mut pg, id_c, 100)!
	bp_clean.unpin(mut pg, hc1, false, 0, 100)!
	hc2 := bp_fail.pin(mut pg, id_c, 100)!
	bp_fail.unpin(mut pg, hc2, false, 0, 100)!
	assert bp_clean.is_resident(id_a) == bp_fail.is_resident(id_a)
	assert bp_clean.is_resident(id_b) == bp_fail.is_resident(id_b)
	assert bp_clean.is_resident(id_c) == bp_fail.is_resident(id_c)

	// Stress backward-shift deletion in PoolSlotMap over 300 eviction/invalidate cycles.
	for step in 0 .. 300 {
		pid := new_page_id(u64((step % 4) + 1))!
		h := bp_clean.pin(mut pg, pid, 100)!
		bp_clean.unpin(mut pg, h, false, 0, 100)!
		if step % 11 == 0 {
			bp_clean.invalidate(pid)!
		}
	}
	assert bp_clean.stats().resident <= 2
}

fn test_pager_file_path_owned_after_caller_frees_path() ! {
	tmp_dir := os.temp_dir()
	defer {
		unsafe { tmp_dir.free() }
	}
	mut path := '${tmp_dir}${os.path_separator}radoxv_storage_pager_path_uaf_${os.getpid()}.db'
	clean_path := path.clone()
	defer {
		if os.exists(clean_path) {
			os.rm(clean_path) or { errors.destroy_error(err) }
		}
		unsafe { clean_path.free() }
	}
	if os.exists(clean_path) {
		os.rm(clean_path) or { errors.destroy_error(err) }
	}

	cfg := PagerConfig{
		page_size:    512
		max_pages:    8
		durability:   .fsync_data
		checksum:     .crc32c
		zero_on_free: true
	}
	mut pg := open_file(path, cfg)!
	defer {
		pg.destroy()
	}
	// Caller releases its path string under -gc none before inspect_file_mapped().
	unsafe { path.free() }

	id := pg.allocate_page(.data_page)!
	mut p := new_page(id, .data_page, 512)!
	defer {
		p.destroy()
	}
	d := [u8(`o`), `k`]
	defer {
		unsafe { d.free() }
	}
	p.set_payload(d, 1)!
	pg.write_page(&p)!
	pg.sync()!

	mut mapped_len := u64(0)
	pg.inspect_file_mapped(.portable_copy, mapped_cb_verify, voidptr(&mapped_len))!
	assert mapped_len == 512
}

fn test_pager_free_page_zeroes_torn_tail_page_on_reopen() ! {
	cfg := mem_cfg(512, 8, .crc32c, true)
	mut pg := open_memory(cfg)!
	defer {
		pg.destroy()
	}
	p1 := pg.allocate_page(.data_page)!
	mut pg1 := new_page(p1, .data_page, 512)!
	defer {
		pg1.destroy()
	}
	v1 := [u8(`p`), `1`]
	defer {
		unsafe { v1.free() }
	}
	pg1.set_payload(v1, 1)!
	pg.write_page(&pg1)!

	// Simulate a 100-byte torn write at slot 2 (bytes 512..612) appended to page 1.
	mut raw := []u8{len: 612, cap: 612}
	defer {
		unsafe { raw.free() }
	}
	n1 := pg.copy_raw_bytes_into(mut raw)!
	assert n1 == 512
	for i in 512 .. 612 {
		raw[i] = u8(0xab)
	}

	mut pg_rec := open_memory_from_bytes(raw, cfg)!
	defer {
		pg_rec.destroy()
	}
	p2 := new_page_id(2)!
	assert pg_rec.is_page_allocated(p2)
	assert pg_rec.page_count() == 2

	// Freeing torn tail page under zero_on_free: true must zero its bytes so it stays free on reopen.
	pg_rec.free_page(p2)!
	assert !pg_rec.is_page_allocated(p2)
	assert pg_rec.page_count() == 1

	sz2 := int(pg_rec.raw_size_bytes())
	mut after := []u8{len: sz2, cap: sz2}
	defer {
		unsafe { after.free() }
	}
	_ = pg_rec.copy_raw_bytes_into(mut after)!

	mut pg_reopen := open_memory_from_bytes(after, cfg)!
	defer {
		pg_reopen.destroy()
	}
	assert !pg_reopen.is_page_allocated(p2)
	assert pg_reopen.page_count() == 1
}

fn test_buffer_pool_write_through_unpin_rejects_stale_alloc_gen() ! {
	mut pg := open_memory(mem_cfg(512, 8, .crc32c, true))!
	defer {
		pg.destroy()
	}
	id := pg.allocate_page(.data_page)!
	mut bp := new_buffer_pool(&pg, BufferPoolConfig{
		pool_capacity:      2
		dirty_flush_policy: .write_through
		hash_seed:          hash.HashSeed{
			k0: 11
			k1: 22
		}
	})!
	defer {
		bp.destroy()
	}

	h := bp.pin(mut pg, id, 100)!
	stale_data := [u8(`s`), `t`, `a`, `l`, `e`]
	defer {
		unsafe { stale_data.free() }
	}
	bp.write_frame_payload(h, stale_data, 5)!

	// Externally free and reallocate the same PageId with fresh content.
	pg.free_page(id)!
	id2 := pg.allocate_page(.data_page)!
	assert id2.raw() == id.raw()
	mut fresh := new_page(id2, .data_page, 512)!
	defer {
		fresh.destroy()
	}
	fresh_data := [u8(`f`), `r`, `e`, `s`, `h`]
	defer {
		unsafe { fresh_data.free() }
	}
	fresh.set_payload(fresh_data, 20)!
	pg.write_page(&fresh)!

	// Dirty write-through unpin on stale alloc_gen must fail closed without clobbering fresh page.
	if _ := bp.unpin(mut pg, h, true, 5, 100) {
		assert false
	} else {
		assert_err_code(err, err_pool_pinned, .unavailable)
	}

	mut check_pg := pg.read_page(id2)!
	defer {
		check_pg.destroy()
	}
	assert equal_bytes(check_pg.payload_view(), fresh_data)
	assert check_pg.lsn() == 20
}

fn test_pager_write_epoch_fault_and_backing_observers() ! {
	zero_pg := Pager{}
	assert zero_pg.write_epoch() == 0
	assert !zero_pg.has_active_fault()
	assert !zero_pg.is_file_backed()

	mut pg := open_memory(mem_cfg(512, 8, .crc32c, true))!
	defer {
		pg.destroy()
	}
	assert !pg.is_file_backed()
	assert !pg.has_active_fault()
	e0 := pg.write_epoch()
	assert e0 == 1

	id := pg.allocate_page(.data_page)!
	e1 := pg.write_epoch()
	assert e1 > e0

	mut p := new_page(id, .data_page, 512)!
	defer {
		p.destroy()
	}
	d := [u8(`e`), `p`]
	defer {
		unsafe { d.free() }
	}
	p.set_payload(d, 1)!
	pg.write_page(&p)!
	e2 := pg.write_epoch()
	assert e2 > e1

	// Clean reads do not advance write_epoch.
	mut got := pg.read_page(id)!
	got.destroy()
	assert pg.write_epoch() == e2

	// Fault configuration changes advance write_epoch and toggle has_active_fault.
	pg.set_fault(FaultSpec{
		kind:      .io_write_error
		lifetime:  .one_shot
		after_ops: 1
	})!
	e3 := pg.write_epoch()
	assert e3 > e2
	assert pg.has_active_fault()

	// Even a failing write advances write_epoch and consumes the one-shot fault.
	if _ := pg.write_page(&p) {
		assert false
	} else {
		assert_err_code(err, err_io_failed, .unavailable)
	}
	e4 := pg.write_epoch()
	assert e4 > e3
	assert !pg.has_active_fault()

	pg.free_page(id)!
	e5 := pg.write_epoch()
	assert e5 > e4

	// Epoch saturates permanently at 0 upon max_u64 exhaustion (no wraparound).
	pg.write_epoch = max_u64 - 1
	pg.clear_fault()
	assert pg.write_epoch() == max_u64
	pg.clear_fault()
	assert pg.write_epoch() == 0
	pg.clear_fault()
	assert pg.write_epoch() == 0

	pg.close()!
	assert pg.write_epoch() == 0
	assert !pg.has_active_fault()

	// File-backed pager reports is_file_backed() == true until destroyed.
	tmp_dir := os.temp_dir()
	defer {
		unsafe { tmp_dir.free() }
	}
	fpath := '${tmp_dir}${os.path_separator}radoxv_storage_pager_epoch_${os.getpid()}.db'
	defer {
		if os.exists(fpath) {
			os.rm(fpath) or { errors.destroy_error(err) }
		}
		unsafe { fpath.free() }
	}
	if os.exists(fpath) {
		os.rm(fpath) or { errors.destroy_error(err) }
	}
	mut fpg := open_file(fpath, PagerConfig{
		page_size:    512
		max_pages:    8
		durability:   .buffered_write
		checksum:     .crc32c
		zero_on_free: true
	})!
	assert fpg.is_file_backed()
	assert fpg.write_epoch() == 1
	p1 := fpg.allocate_page(.data_page)!
	p2_id := new_page_id(2)!
	assert fpg.is_page_present_on_disk(p1)
	assert !fpg.is_page_present_on_disk(p2_id)
	// Write page 2 through a second handle on the same file: absent from fpg's free_map,
	// yet fpg.is_page_present_on_disk(p2_id) detects the external on-disk page!
	mut fpg_ext := open_file(fpath, PagerConfig{
		page_size:    512
		max_pages:    8
		durability:   .buffered_write
		checksum:     .crc32c
		zero_on_free: true
	})!
	p2_ext := fpg_ext.allocate_page(.data_page)!
	assert p2_ext == p2_id
	fpg_ext.close()!
	fpg_ext.destroy()
	assert !fpg.is_page_allocated(p2_id)
	assert fpg.is_page_present_on_disk(p2_id)
	// Inverse check: externally free & zero locally allocated page p1 via a second handle ->
	// fpg.is_page_present_on_disk(p1) must reflect real backing disk state (false)!
	mut fpg_ext2 := open_file(fpath, PagerConfig{
		page_size:    512
		max_pages:    8
		durability:   .buffered_write
		checksum:     .crc32c
		zero_on_free: true
	})!
	fpg_ext2.free_page(p1)!
	fpg_ext2.close()!
	fpg_ext2.destroy()
	assert fpg.is_page_allocated(p1)
	assert !fpg.is_page_present_on_disk(p1)
	fpg.close()!
	assert fpg.write_epoch() == 0
	assert !fpg.is_page_present_on_disk(p1)
	fpg.destroy()
	assert !fpg.is_file_backed()
}
