module main

import base.errors
import collections.hash
import drift_v
import storage.pages
import x.json2

fn bytes_from_text(s string) []u8 {
	mut out := []u8{len: s.len, cap: s.len}
	for i in 0 .. s.len {
		out[i] = s[i]
	}
	return out
}

fn text_from_bytes(b []u8) string {
	if b.len == 0 {
		return ''
	}
	mut buf := []u8{len: b.len, cap: b.len}
	for i in 0 .. b.len {
		buf[i] = b[i]
	}
	return unsafe { buf.bytestr() }
}

fn mem_pager_cfg(page_size int, max_pages u64) pages.PagerConfig {
	return pages.PagerConfig{
		page_size:    page_size
		max_pages:    max_pages
		durability:   .memory_only
		checksum:     .crc32c
		zero_on_free: true
	}
}

fn run_pages_case(mut ctx drift_v.DriftContext, case_id string) ! {
	op := ctx.when_str(case_id, 'operation')!
	mut ok := true
	mut err_code := ''
	mut category := ''
	mut int_out := i64(0)
	mut int_sec := i64(0)
	mut bool_out := false
	mut bool_sec := false
	mut text_out := ''
	mut items_out := []json2.Any{}

	match op {
		'crc32c_and_bitflip' {
			txt := ctx.when_str(case_id, 'text_arg')!
			pg_sz := int(ctx.when_int(case_id, 'int_input')!)
			tbytes := bytes_from_text(txt)
			defer {
				unsafe { tbytes.free() }
			}
			int_out = i64(pages.crc32c(tbytes))

			mut pg := pages.open_memory(mem_pager_cfg(pg_sz, 4))!
			defer {
				pg.destroy()
			}
			id1 := pg.allocate_page(.data_page)!
			mut p := pages.new_page(id1, .data_page, pg_sz)!
			defer {
				p.destroy()
			}
			p.set_payload(tbytes, 1)!
			pg.write_page(&p)!

			raw_len := int(pg.raw_size_bytes())
			mut raw := []u8{len: raw_len, cap: raw_len}
			defer {
				unsafe { raw.free() }
			}
			_ = pg.copy_raw_bytes_into(mut raw)!
			raw[pages.page_header_bytes] ^= 0x01

			mut pg2 := pages.open_memory_from_bytes(raw, mem_pager_cfg(pg_sz, 4))!
			defer {
				pg2.destroy()
			}
			if mut bad := pg2.read_page(id1) {
				bad.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'page_swap_mismatch' {
			pg_sz := int(ctx.when_int(case_id, 'int_input')!)
			mut pg := pages.open_memory(mem_pager_cfg(pg_sz, 4))!
			defer {
				pg.destroy()
			}
			id1 := pg.allocate_page(.data_page)!
			id2 := pg.allocate_page(.data_page)!
			mut p1 := pages.new_page(id1, .data_page, pg_sz)!
			defer {
				p1.destroy()
			}
			mut p2 := pages.new_page(id2, .data_page, pg_sz)!
			defer {
				p2.destroy()
			}
			b1 := bytes_from_text('page_one')
			defer {
				unsafe { b1.free() }
			}
			b2 := bytes_from_text('page_two')
			defer {
				unsafe { b2.free() }
			}
			p1.set_payload(b1, 1)!
			p2.set_payload(b2, 2)!
			pg.write_page(&p1)!
			pg.write_page(&p2)!

			raw_len := int(pg.raw_size_bytes())
			mut raw := []u8{len: raw_len, cap: raw_len}
			defer {
				unsafe { raw.free() }
			}
			_ = pg.copy_raw_bytes_into(mut raw)!
			for i in 0 .. pg_sz {
				tmp := raw[i]
				raw[i] = raw[pg_sz + i]
				raw[pg_sz + i] = tmp
			}

			mut pg2 := pages.open_memory_from_bytes(raw, mem_pager_cfg(pg_sz, 4))!
			defer {
				pg2.destroy()
			}
			int_out = i64(pg2.page_count())
			if mut bad := pg2.read_page(id1) {
				bad.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'pager_torn_write' {
			pg_sz := int(ctx.when_int(case_id, 'int_input')!)
			torn_b := int(ctx.when_int(case_id, 'int_arg')!)
			mut pg := pages.open_memory(mem_pager_cfg(pg_sz, 4))!
			defer {
				pg.destroy()
			}
			id1 := pg.allocate_page(.data_page)!
			mut p1 := pages.new_page(id1, .data_page, pg_sz)!
			defer {
				p1.destroy()
			}
			cap := p1.payload_cap()
			mut pat1 := []u8{len: cap, cap: cap}
			defer {
				unsafe { pat1.free() }
			}
			mut pat2 := []u8{len: cap, cap: cap}
			defer {
				unsafe { pat2.free() }
			}
			for i in 0 .. cap {
				pat1[i] = u8(0x11)
				pat2[i] = u8(0x22)
			}
			p1.set_payload(pat1, 1)!
			pg.write_page(&p1)!

			pg.set_fault(pages.FaultSpec{
				kind:       .torn_write
				lifetime:   .one_shot
				after_ops:  1
				torn_bytes: torn_b
			})!
			p1.set_payload(pat2, 2)!
			if _ := pg.write_page(&p1) {
			} else {
				int_out = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
			if mut bad := pg.read_page(id1) {
				bad.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			pg.clear_fault()
			pg.write_page(&p1)!
			mut good := pg.read_page(id1)!
			defer {
				good.destroy()
			}
			bool_out = pages.equal_bytes(good.payload_view(), pat2)
		}
		'pager_wal_order' {
			page_lsn := u64(ctx.when_int(case_id, 'int_input')!)
			durable_lsn := u64(ctx.when_int(case_id, 'int_limit')!)
			txt := ctx.when_str(case_id, 'text_arg')!
			mut pg := pages.open_memory(mem_pager_cfg(512, 4))!
			defer {
				pg.destroy()
			}
			id1 := pg.allocate_page(.data_page)!
			mut p1 := pages.new_page(id1, .data_page, 512)!
			defer {
				p1.destroy()
			}
			orig_b := bytes_from_text(txt)
			defer {
				unsafe { orig_b.free() }
			}
			new_b := bytes_from_text('newer_v2')
			defer {
				unsafe { new_b.free() }
			}
			p1.set_payload(orig_b, 1)!
			pg.write_page_checked(&p1, durable_lsn)!

			p1.set_payload(new_b, page_lsn)!
			if _ := pg.write_page_checked(&p1, durable_lsn) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			mut got := pg.read_page(id1)!
			defer {
				got.destroy()
			}
			int_out = i64(got.lsn())
			text_out = text_from_bytes(got.payload_view())
		}
		'pager_invalid_config' {
			bad_sz := int(ctx.when_int(case_id, 'int_input')!)
			unset_cfg := pages.PagerConfig{
				page_size:  512
				max_pages:  4
				durability: .unset
				checksum:   .crc32c
			}
			if mut p_unset := pages.open_memory(unset_cfg) {
				p_unset.destroy()
			} else {
				bool_out = errors.code_of(err) == pages.err_invalid_config
				errors.destroy_error(err)
			}
			bad_cfg := pages.PagerConfig{
				page_size:  bad_sz
				max_pages:  4
				durability: .memory_only
				checksum:   .crc32c
			}
			if mut p_bad := pages.open_memory(bad_cfg) {
				p_bad.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'pager_zero_value' {
			mut zp := pages.Pager{}
			defer {
				zp.destroy()
			}
			if _ := zp.allocate_page(.data_page) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'free_map_alloc_exhaust' {
			lim := int(ctx.when_int(case_id, 'int_limit')!)
			rel := u64(ctx.when_int(case_id, 'int_arg')!)
			mut fm := pages.new_free_page_map(lim)!
			defer {
				fm.destroy()
			}
			items_out = []json2.Any{cap: lim}
			for _ in 0 .. lim {
				pid := fm.allocate()!
				items_out << json2.Any(i64(pid.raw()))
			}
			int_sec = i64(fm.allocated_count())
			if _ := fm.allocate() {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			fm.release(pages.new_page_id(rel)!)!
			realloc := fm.allocate()!
			int_out = i64(realloc.raw())
		}
		'free_map_double_free' {
			lim := int(ctx.when_int(case_id, 'int_limit')!)
			mut fm := pages.new_free_page_map(lim)!
			defer {
				fm.destroy()
			}
			p1 := fm.allocate()!
			fm.release(p1)!
			if _ := fm.release(p1) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			int_out = i64(fm.allocated_count())
			int_sec = i64(fm.free_count())
		}
		'pool_pin_eviction' {
			lim := int(ctx.when_int(case_id, 'int_limit')!)
			mut pg := pages.open_memory(mem_pager_cfg(512, 8))!
			defer {
				pg.destroy()
			}
			id1 := pg.allocate_page(.data_page)!
			id2 := pg.allocate_page(.data_page)!
			id3 := pg.allocate_page(.data_page)!

			mut bp := pages.new_buffer_pool(&pg, pages.BufferPoolConfig{
				pool_capacity:      lim
				dirty_flush_policy: .write_back
				hash_seed:          hash.HashSeed{
					k0: 1
					k1: 2
				}
			})!
			defer {
				bp.destroy()
			}
			h1 := bp.pin(mut pg, id1, 10)!
			h2 := bp.pin(mut pg, id2, 10)!
			bp.unpin(mut pg, h2, false, 0, 10)!
			h3 := bp.pin(mut pg, id3, 10)!

			st := bp.stats()
			int_out = i64(st.evictions)
			int_sec = i64(st.resident)
			bool_out = bp.is_resident(id1)
			bool_sec = bp.is_resident(id2)

			if _ := bp.frame_payload_view(h2) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			bp.unpin(mut pg, h3, false, 0, 10)!
			bp.unpin(mut pg, h1, false, 0, 10)!
		}
		'pool_all_pinned' {
			lim := int(ctx.when_int(case_id, 'int_limit')!)
			txt := ctx.when_str(case_id, 'text_arg')!
			mut pg := pages.open_memory(mem_pager_cfg(512, 8))!
			defer {
				pg.destroy()
			}
			id1 := pg.allocate_page(.data_page)!
			id2 := pg.allocate_page(.data_page)!
			id3 := pg.allocate_page(.data_page)!

			mut p1 := pages.new_page(id1, .data_page, 512)!
			defer {
				p1.destroy()
			}
			tb := bytes_from_text(txt)
			defer {
				unsafe { tb.free() }
			}
			p1.set_payload(tb, 1)!
			pg.write_page(&p1)!

			mut bp := pages.new_buffer_pool(&pg, pages.BufferPoolConfig{
				pool_capacity:      lim
				dirty_flush_policy: .write_through
				hash_seed:          hash.HashSeed{
					k0: 3
					k1: 4
				}
			})!
			defer {
				bp.destroy()
			}
			h1 := bp.pin(mut pg, id1, 10)!
			h2 := bp.pin(mut pg, id2, 10)!
			if _ := bp.pin(mut pg, id3, 10) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			st := bp.stats()
			int_out = i64(st.pinned_frames)
			text_out = text_from_bytes(bp.frame_payload_view(h1)!)
			if _ := bp.unpin(mut pg, h1, true, 20, 5) {
			} else {
				bool_out = errors.code_of(err) == pages.err_wal_order_violation
				errors.destroy_error(err)
			}
			bp.unpin(mut pg, h1, false, 0, 10)!
			bp.unpin(mut pg, h2, false, 0, 10)!
		}
		'pool_clock_pro' {
			lim := int(ctx.when_int(case_id, 'int_limit')!)
			txt := ctx.when_str(case_id, 'text_arg')!
			// 1. Unset replacement policy fails closed.
			bad_cfg := pages.BufferPoolConfig{
				pool_capacity:      lim
				dirty_flush_policy: .write_back
				replacement:        .unset
			}
			if _ := bad_cfg.validate() {
			} else {
				int_out = i64(errors.code_of(err))
				errors.destroy_error(err)
			}

			mut pg := pages.open_memory(mem_pager_cfg(512, 32))!
			defer {
				pg.destroy()
			}
			id1 := pg.allocate_page(.data_page)!
			id2 := pg.allocate_page(.data_page)!
			id3 := pg.allocate_page(.data_page)!
			mut p1 := pages.new_page(id1, .data_page, 512)!
			defer {
				p1.destroy()
			}
			tb := bytes_from_text(txt)
			defer {
				unsafe { tb.free() }
			}
			p1.set_payload(tb, 1)!
			pg.write_page(&p1)!

			// 2. Pin protection + write-through WAL enforcement under CLOCK-Pro.
			mut bp := pages.new_buffer_pool(&pg, pages.BufferPoolConfig{
				pool_capacity:      lim
				dirty_flush_policy: .write_through
				replacement:        .clock_pro
				hash_seed:          hash.HashSeed{
					k0: 13
					k1: 17
				}
			})!
			defer {
				bp.destroy()
			}
			h1 := bp.pin(mut pg, id1, 10)!
			h2 := bp.pin(mut pg, id2, 10)!
			if _ := bp.pin(mut pg, id3, 10) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			text_out = text_from_bytes(bp.frame_payload_view(h1)!)
			if _ := bp.unpin(mut pg, h1, true, 20, 5) {
			} else {
				int_sec = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
			// Unpin h1 (cold->hot candidate) while keeping h2 pinned; pinning id3 evicts id1 and preserves h2.
			bp.unpin(mut pg, h1, false, 0, 10)!
			h3 := bp.pin(mut pg, id3, 10)!
			bool_out = bp.is_resident(id2) && bp.is_resident(id3) && !bp.is_resident(id1)
			bp.unpin(mut pg, h3, false, 0, 10)!
			bp.unpin(mut pg, h2, false, 0, 10)!

			// 3. Scan-resistance dominance: CLOCK-Pro beats Clock on cyclic loop > capacity.
			for _ in 0 .. 17 {
				_ = pg.allocate_page(.data_page)!
			}
			mut bp_clk := pages.new_buffer_pool(&pg, pages.BufferPoolConfig{
				pool_capacity:      9
				dirty_flush_policy: .write_back
				replacement:        .clock
				hash_seed:          hash.HashSeed{
					k0: 21
					k1: 22
				}
			})!
			defer {
				bp_clk.destroy()
			}
			mut bp_cp := pages.new_buffer_pool(&pg, pages.BufferPoolConfig{
				pool_capacity:      8
				dirty_flush_policy: .write_back
				replacement:        .clock_pro
				hash_seed:          hash.HashSeed{
					k0: 21
					k1: 22
				}
			})!
			defer {
				bp_cp.destroy()
			}
			for step in 0 .. 200 {
				pid := pages.new_page_id(u64((step % 10) + 1))!
				hc := bp_clk.pin(mut pg, pid, 100)!
				bp_clk.unpin(mut pg, hc, false, 0, 100)!
				hp := bp_cp.pin(mut pg, pid, 100)!
				bp_cp.unpin(mut pg, hp, false, 0, 100)!
			}
			bool_sec = bp_cp.stats().hits > bp_clk.stats().hits
		}
		else {
			return error('unsupported operation: ${op}')
		}
	}

	mut obs_map := map[string]json2.Any{}
	obs_map['ok'] = json2.Any(ok)
	obs_map['error_code'] = json2.Any(err_code)
	obs_map['category'] = json2.Any(category)
	obs_map['int_output'] = json2.Any(int_out)
	obs_map['int_secondary'] = json2.Any(int_sec)
	obs_map['bool_output'] = json2.Any(bool_out)
	obs_map['bool_secondary'] = json2.Any(bool_sec)
	obs_map['text_output'] = json2.Any(text_out)
	obs_map['items'] = json2.Any(items_out)
	obs := json2.Any(obs_map).json_str()
	defer {
		unsafe {
			if items_out.cap > 0 {
				items_out.free()
			}
			obs.free()
			if err_code != '' {
				err_code.free()
			}
			if text_out != '' {
				text_out.free()
			}
		}
	}
	ctx.check_projection(case_id, obs)!
	if !ctx.in_mutation {
		payload := json2.decode[json2.Any](obs)!
		ctx.record_observation_with_writes(case_id, payload, []string{})
	}
}

fn test_storage_pages_contract() ! {
	cases := [
		'crc32c-golden-vector-and-bitflip-detected',
		'page-id-mismatch-swap-detected',
		'pager-torn-write-and-max-page-size',
		'pager-wal-order-violation-rejected',
		'pager-unset-policy-and-bad-size-rejected',
		'pager-zero-value-rejected',
		'free-page-map-no-double-alloc-and-exhaustion',
		'free-page-map-double-free-rejected',
		'buffer-pool-pin-prevents-clock-eviction-and-stale-handle',
		'buffer-pool-all-pinned-and-write-through-wal-checked',
		'buffer-pool-clock-pro-pin-wal-and-unset-policy',
	]
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'storage-pages'
		test:     'tools.drift.tests.storage_pages_drift_test#test_storage_pages_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			run_pages_case(mut ctx, cid)!
		}
	})!
	assert outcome == 'passed'
}
