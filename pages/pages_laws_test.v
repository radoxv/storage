module pages

import base.errors
import collections.hash

fn next_prng(state u64) u64 {
	mut s := state
	s ^= s << 13
	s ^= s >> 7
	s ^= s << 17
	return s
}

fn law_cfg(page_size int, max_pages u64) PagerConfig {
	return PagerConfig{
		page_size:    page_size
		max_pages:    max_pages
		durability:   .memory_only
		checksum:     .crc32c
		zero_on_free: true
	}
}

fn test_law_crc32c_and_corruption_sensitivity() ! {
	golden := [u8(`1`), `2`, `3`, `4`, `5`, `6`, `7`, `8`, `9`]
	defer {
		unsafe { golden.free() }
	}
	assert crc32c(golden) == u32(0xe3069283)

	sizes := [512, 1024, 4096, 65536]
	defer {
		unsafe { sizes.free() }
	}
	for sz in sizes {
		mut pg := open_memory(law_cfg(sz, 4))!
		defer {
			pg.destroy()
		}
		id := pg.allocate_page(.data_page)!
		mut p := new_page(id, .data_page, sz)!
		defer {
			p.destroy()
		}
		cap := p.payload_cap()
		mut payload := []u8{len: cap, cap: cap}
		defer {
			unsafe { payload.free() }
		}
		mut payload2 := []u8{len: cap, cap: cap}
		defer {
			unsafe { payload2.free() }
		}
		for i in 0 .. cap {
			payload[i] = u8(((i * 31 + sz) & 0xfe) | 0x01)
			payload2[i] = u8(((i * 17 + 5) & 0xfe))
		}
		p.set_payload(payload, 9)!
		pg.write_page(&p)!

		raw_len := int(pg.raw_size_bytes())
		mut raw := []u8{len: raw_len, cap: raw_len}
		defer {
			unsafe { raw.free() }
		}
		_ = pg.copy_raw_bytes_into(mut raw)!

		// Bit flips at header, page_id, page_lsn, payload, and checksum trailer must all fail.
		flip_offsets := [0, 6, 8, 16, 28, 31, page_header_bytes, page_header_bytes + 32, sz - 1]
		defer {
			unsafe { flip_offsets.free() }
		}
		mut bad := []u8{len: raw_len, cap: raw_len}
		defer {
			unsafe { bad.free() }
		}
		for i in 0 .. raw_len {
			bad[i] = raw[i]
		}
		for off in flip_offsets {
			bad[off] ^= 0x01
			mut pg_bad := open_memory_from_bytes(bad, law_cfg(sz, 4))!
			if mut got := pg_bad.read_page(id) {
				got.destroy()
				pg_bad.destroy()
				assert false
			} else {
				assert errors.code_of(err) == err_corrupt_page
				errors.destroy_error(err)
			}
			pg_bad.destroy()
			bad[off] ^= 0x01
		}

		// Torn writes at boundary lengths must be detected as err_corrupt_page.
		torn_lens := [1, 16, 31, 32, 48, sz - 1]
		defer {
			unsafe { torn_lens.free() }
		}
		for tl in torn_lens {
			pg.set_fault(FaultSpec{
				kind:       .torn_write
				lifetime:   .one_shot
				after_ops:  1
				torn_bytes: tl
			})!
			p.set_payload(payload2, 10)!
			if _ := pg.write_page(&p) {
				assert false
			} else {
				assert errors.code_of(err) == err_io_failed
				errors.destroy_error(err)
			}
			if mut got := pg.read_page(id) {
				// Only possible if torn prefix [0..tl) matched the old page's [0..tl) bytes;
				// must never expose the new partial write.
				assert tl < 24
				assert got.lsn() == 9
				assert equal_bytes(got.payload_view(), payload)
				got.destroy()
			} else {
				assert errors.code_of(err) == err_corrupt_page
				errors.destroy_error(err)
			}
			// Restore valid page for next torn test.
			p.set_payload(payload, 9)!
			pg.write_page(&p)!
		}
	}
}

fn test_law_free_page_map_conservation_and_no_double_alloc() ! {
	capacities := [1, 7, 64, 65, 130]
	defer {
		unsafe { capacities.free() }
	}
	mut seed := u64(0x9e3779b97f4a7c15)
	for cap in capacities {
		mut fm := new_free_page_map(cap)!
		defer {
			fm.destroy()
		}
		mut oracle := []bool{len: cap, cap: cap}
		defer {
			unsafe { oracle.free() }
		}
		mut oracle_alloc := 0

		for _ in 0 .. (cap * 6 + 20) {
			assert fm.allocated_count() + fm.free_count() == cap
			assert fm.allocated_count() == oracle_alloc

			seed = next_prng(seed)
			op := seed % 3
			if op != 2 {
				// Allocate
				if oracle_alloc == cap {
					if _ := fm.allocate() {
						assert false
					} else {
						assert errors.code_of(err) == err_disk_full
						errors.destroy_error(err)
					}
				} else {
					id := fm.allocate()!
					idx := int(id.raw() - 1)
					assert idx >= 0 && idx < cap
					assert !oracle[idx]
					oracle[idx] = true
					oracle_alloc++
					assert fm.is_allocated(id)
				}
			} else {
				// Release random slot
				seed = next_prng(seed)
				idx := int(seed % u64(cap))
				pid := new_page_id(u64(idx + 1))!
				if oracle[idx] {
					fm.release(pid)!
					oracle[idx] = false
					oracle_alloc--
					assert !fm.is_allocated(pid)
				} else {
					if _ := fm.release(pid) {
						assert false
					} else {
						assert errors.code_of(err) == err_double_free
						errors.destroy_error(err)
					}
				}
			}
		}

		// Drain and refill full cycle.
		for i in 0 .. cap {
			pid := new_page_id(u64(i + 1))!
			if oracle[i] {
				fm.release(pid)!
				oracle[i] = false
				oracle_alloc--
			}
		}
		assert fm.allocated_count() == 0
		assert fm.free_count() == cap
		for _ in 0 .. cap {
			_ = fm.allocate()!
		}
		assert fm.allocated_count() == cap
		if _ := fm.allocate() {
			assert false
		} else {
			assert errors.code_of(err) == err_disk_full
			errors.destroy_error(err)
		}
	}
}

fn run_pool_law_steps(mut pg Pager, mut bp BufferPool, cap int, num_pages int, init_seed u64) ! {
	mut seed := init_seed
	mut oracle := [][]u8{len: num_pages, cap: num_pages}
	defer {
		unsafe {
			for i in 0 .. oracle.len {
				if oracle[i].cap > 0 {
					oracle[i].free()
					oracle[i] = []u8{}
				}
			}
			oracle.clear()
			oracle.free()
		}
	}
	mut oracle_lsn := []u64{len: num_pages, cap: num_pages}
	defer {
		unsafe { oracle_lsn.free() }
	}
	for i in 0 .. num_pages {
		pid := pg.allocate_page(.data_page)!
		mut p := new_page(pid, .data_page, 512)!
		mut init_data := []u8{len: 16, cap: 16}
		for j in 0 .. 16 {
			init_data[j] = u8((i + j) & 0xff)
		}
		p.set_payload(init_data, 1) or {
			unsafe { init_data.free() }
			p.destroy()
			return err
		}
		pg.write_page(&p) or {
			unsafe { init_data.free() }
			p.destroy()
			return err
		}
		p.destroy()
		idx := int(pid.raw() - 1)
		oracle[idx] = init_data
		oracle_lsn[idx] = 1
	}

	mut durable_lsn := u64(1)
	mut pinned_handles := []FrameHandle{cap: cap}
	defer {
		unsafe { pinned_handles.free() }
	}

	for step in 0 .. (cap * 25) {
		st := bp.stats()
		assert st.resident <= st.capacity
		assert st.pinned_frames <= st.resident

		for h in pinned_handles {
			pv := bp.frame_payload_view(h)!
			exp := oracle[int(h.page_id().raw() - 1)]
			assert equal_bytes(pv, exp)
		}

		seed = next_prng(seed)
		do_pin := pinned_handles.len == 0 || (pinned_handles.len < cap && (seed % 3 != 0))
		if do_pin {
			seed = next_prng(seed)
			target := u64((seed % u64(num_pages)) + 1)
			pid := new_page_id(target)!
			if h := bp.pin(mut pg, pid, durable_lsn) {
				pinned_handles << h
			} else {
				assert errors.code_of(err) == err_pool_pinned
				errors.destroy_error(err)
			}
		} else {
			seed = next_prng(seed)
			idx := int(seed % u64(pinned_handles.len))
			h := pinned_handles[idx]
			raw_id := h.page_id().raw()
			oidx := int(raw_id - 1)
			seed = next_prng(seed)
			make_dirty := (seed % 2) == 0
			if make_dirty {
				next_lsn := oracle_lsn[oidx] + 1
				if next_lsn > durable_lsn {
					durable_lsn = next_lsn
				}
				mut new_data := []u8{len: 16, cap: 16}
				for j in 0 .. 16 {
					new_data[j] = u8((step + j + int(raw_id)) & 0xff)
				}
				bp.write_frame_payload(h, new_data, next_lsn) or {
					unsafe { new_data.free() }
					return err
				}
				unsafe { oracle[oidx].free() }
				oracle[oidx] = new_data
				oracle_lsn[oidx] = next_lsn
				bp.unpin(mut pg, h, true, next_lsn, durable_lsn)!
			} else {
				bp.unpin(mut pg, h, false, 0, durable_lsn)!
			}
			pinned_handles.delete(idx)
		}
	}

	for h in pinned_handles {
		bp.unpin(mut pg, h, false, 0, durable_lsn)!
	}
	bp.flush_all(mut pg, durable_lsn)!

	for i in 0 .. num_pages {
		mut got := pg.read_page(new_page_id(u64(i + 1))!)!
		assert got.lsn() == oracle_lsn[i]
		assert equal_bytes(got.payload_view(), oracle[i])
		got.destroy()
	}
}

fn run_pool_law_for_cap(cap int, replacement ReplacementPolicy, init_seed u64) ! {
	num_pages := cap * 3
	mut pg := open_memory(law_cfg(512, u64(num_pages + 2)))!
	defer {
		pg.destroy()
	}
	policy := if cap % 2 == 0 {
		DirtyFlushPolicy.write_back
	} else {
		DirtyFlushPolicy.write_through
	}
	mut bp := new_buffer_pool(&pg, BufferPoolConfig{
		pool_capacity:      cap
		dirty_flush_policy: policy
		replacement:        replacement
		hash_seed:          hash.HashSeed{
			k0: 0xaa
			k1: 0xbb
		}
	})!
	defer {
		bp.destroy()
	}
	run_pool_law_steps(mut pg, mut bp, cap, num_pages, init_seed)!
}

fn test_law_buffer_pool_oracle_and_pin_protection() ! {
	pool_caps := [1, 2, 4, 8]
	defer {
		unsafe { pool_caps.free() }
	}
	mut seed := u64(0x123456789abcdef1)
	for cap in pool_caps {
		seed = next_prng(seed)
		run_pool_law_for_cap(cap, .clock, seed)!
		seed = next_prng(seed)
		run_pool_law_for_cap(cap, .clock_pro, seed)!
	}
}

fn test_law_clock_pro_scan_and_loop_dominance_over_clock() ! {
	total_pages := 128
	mut pg := open_memory(law_cfg(4096, u64(total_pages + 4)))!
	defer {
		pg.destroy()
	}
	mut buf := []u8{len: 16, cap: 16}
	defer {
		unsafe { buf.free() }
	}
	for i in 1 .. total_pages + 1 {
		pid := pg.allocate_page(.data_page)!
		mut p := new_page(pid, .data_page, 4096)!
		buf[0] = u8(i & 0xff)
		p.set_payload(buf, 1)!
		pg.write_page(&p)!
		p.destroy()
	}

	// Strict equal-total-memory comparison: Clock gets 17 frames (> 16 frames + 16 ghosts).
	mut bp_c := new_buffer_pool(&pg, BufferPoolConfig{
		pool_capacity:      17
		dirty_flush_policy: .write_back
		replacement:        .clock
		hash_seed:          hash.HashSeed{
			k0: 11
			k1: 22
		}
	})!
	defer {
		bp_c.destroy()
	}
	mut bp_p := new_buffer_pool(&pg, BufferPoolConfig{
		pool_capacity:      16
		dirty_flush_policy: .write_back
		replacement:        .clock_pro
		hash_seed:          hash.HashSeed{
			k0: 11
			k1: 22
		}
	})!
	defer {
		bp_p.destroy()
	}

	// Hot working set (10 pages, 70%) + sequential scan over pages 11..128 (30%).
	mut seed := u64(0xdeadbeefcafebabe)
	mut scan_pg := u64(11)
	for _ in 0 .. 4000 {
		seed = next_prng(seed)
		target := if (seed % 10) < 7 {
			(seed / 10) % 10 + 1
		} else {
			cur := scan_pg
			scan_pg += 1
			if scan_pg > u64(total_pages) {
				scan_pg = 11
			}
			cur
		}
		pid := new_page_id(target)!
		hc := bp_c.pin(mut pg, pid, 100)!
		vc := bp_c.frame_payload_view(hc)![0]
		bp_c.unpin(mut pg, hc, false, 0, 100)!

		hp := bp_p.pin(mut pg, pid, 100)!
		vp := bp_p.frame_payload_view(hp)![0]
		bp_p.unpin(mut pg, hp, false, 0, 100)!
		assert vc == vp
	}
	assert bp_p.stats().hits > bp_c.stats().hits
}
