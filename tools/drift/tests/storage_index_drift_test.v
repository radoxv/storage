module main

import base.errors
import base.resources
import collections.hash
import drift_v
import storage.index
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
	res := unsafe { buf.bytestr() }
	unsafe { buf.free() }
	return res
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

fn btree_cfg(max_entries u64) index.BPlusTreeConfig {
	return index.BPlusTreeConfig{
		max_key_bytes:   64
		max_value_bytes: 128
		max_entries:     max_entries
	}
}

fn lsm_cfg(max_entries int, max_snaps int) index.LsmConfig {
	return index.LsmConfig{
		memtable_max_entries: max_entries
		memtable_max_bytes:   4096
		max_key_bytes:        64
		max_value_bytes:      128
		max_levels:           4
		max_snapshots:        max_snaps
		durability:           .memory_only
		checksum:             .crc32c
	}
}

fn man_cfg() index.ManifestConfig {
	return index.ManifestConfig{
		durability:             .memory_only
		checksum:               .crc32c
		max_tables_per_version: 16
	}
}

fn run_index_case(mut ctx drift_v.DriftContext, case_id string) ! {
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
		'btree_insert_dup' {
			k_str := ctx.when_str(case_id, 'text_arg')!
			v_str := ctx.when_str(case_id, 'text_extra')!
			mut pg := pages.open_memory(mem_pager_cfg(512, 16))!
			defer {
				pg.destroy()
			}
			mut bp_anchor := pages.new_buffer_pool(&pg, pages.BufferPoolConfig{
				pool_capacity:      1
				dirty_flush_policy: .write_back
				hash_seed:          hash.HashSeed{
					k0: 1
					k1: 2
				}
			})!
			bp_anchor.destroy()

			mut bt := index.create_bplus_tree(mut pg, btree_cfg(64))!
			defer {
				bt.destroy()
			}
			kb := bytes_from_text(k_str)
			vb1 := bytes_from_text(v_str)
			vb2 := bytes_from_text('v2')
			defer {
				unsafe {
					kb.free()
					vb1.free()
					vb2.free()
				}
			}
			bt.insert(mut pg, kb, vb1)!
			if _ := bt.insert(mut pg, kb, vb2) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			int_out = i64(bt.len())
			mut got := bt.get(mut pg, kb)!
			defer {
				got.destroy()
			}
			text_out = text_from_bytes(got.value_view())
		}
		'btree_range_reopen' {
			lim := int(ctx.when_int(case_id, 'int_limit')!)
			mut pg := pages.open_memory(mem_pager_cfg(512, 64))!
			defer {
				pg.destroy()
			}
			mut bt := index.create_bplus_tree(mut pg, btree_cfg(128))!
			defer {
				bt.destroy()
			}
			for step in 0 .. lim {
				idx := (step * 7) % lim
				ks := if idx < 10 { 'k0${idx}' } else { 'k${idx}' }
				vs := if idx < 10 { 'v0${idx}' } else { 'v${idx}' }
				kb := bytes_from_text(ks)
				vb := bytes_from_text(vs)
				bt.put(mut pg, kb, vb)!
				unsafe {
					kb.free()
					vb.free()
					ks.free()
					vs.free()
				}
			}
			raw_sz := int(pg.raw_size_bytes())
			mut raw := []u8{len: raw_sz, cap: raw_sz}
			defer {
				unsafe { raw.free() }
			}
			_ = pg.copy_raw_bytes_into(mut raw)!

			mut fresh_pg := pages.open_memory_from_bytes(raw, mem_pager_cfg(512, 64))!
			defer {
				fresh_pg.destroy()
			}
			mut bt2 := index.open_bplus_tree(mut fresh_pg, bt.meta_page_id(), btree_cfg(128))!
			defer {
				bt2.destroy()
			}
			sk := bytes_from_text('k02')
			ek := bytes_from_text('k08')
			defer {
				unsafe {
					sk.free()
					ek.free()
				}
			}
			mut cur := bt2.range(mut fresh_pg, index.inclusive_bound(sk), index.exclusive_bound(ek))!
			defer {
				cur.destroy()
			}
			items_out = []json2.Any{cap: 6}
			for {
				mut entry, has_next := cur.next(mut fresh_pg)!
				if !has_next {
					break
				}
				ks := text_from_bytes(entry.key_view())
				vs := text_from_bytes(entry.value_view())
				items_out << json2.Any('${ks}=${vs}')
				unsafe {
					ks.free()
					vs.free()
				}
				entry.destroy()
				int_out += 1
			}
		}
		'btree_corrupt_page' {
			mut pg := pages.open_memory(mem_pager_cfg(512, 64))!
			defer {
				pg.destroy()
			}
			mut bt := index.create_bplus_tree(mut pg, btree_cfg(200))!
			defer {
				bt.destroy()
			}
			for i in 0 .. 20 {
				ks := if i < 10 { 'k0${i}' } else { 'k${i}' }
				vs := 'payload_padding_${i}_abcdefgh'
				kb := bytes_from_text(ks)
				vb := bytes_from_text(vs)
				bt.insert(mut pg, kb, vb)!
				unsafe {
					kb.free()
					vb.free()
					ks.free()
					vs.free()
				}
			}
			pre_gen := bt.generation()
			pre_len := bt.len()

			pg.set_fault(pages.FaultSpec{
				kind:      .io_write_error
				lifetime:  .one_shot
				after_ops: 2
			})!
			k_new := bytes_from_text('k99')
			v_new := bytes_from_text('val99')
			defer {
				unsafe {
					k_new.free()
					v_new.free()
				}
			}
			if _ := bt.insert(mut pg, k_new, v_new) {
				bool_out = false
			} else {
				assert errors.code_of(err) == index.err_io_failed
				errors.destroy_error(err)
			}
			pg.clear_fault()

			pre_sz := int(pg.raw_size_bytes())
			mut pre_raw := []u8{len: pre_sz, cap: pre_sz}
			defer {
				unsafe { pre_raw.free() }
			}
			_ = pg.copy_raw_bytes_into(mut pre_raw)!
			mut pg_re := pages.open_memory_from_bytes(pre_raw, mem_pager_cfg(512, 64))!
			defer {
				pg_re.destroy()
			}
			mut bt_re := index.open_bplus_tree(mut pg_re, bt.meta_page_id(), btree_cfg(200))!
			defer {
				bt_re.destroy()
			}
			mut all_intact := bt_re.generation() == pre_gen && bt_re.len() == pre_len
			mut lr_new := bt_re.get(mut pg_re, k_new)!
			if lr_new.is_found() {
				all_intact = false
			}
			lr_new.destroy()
			for i in 0 .. 20 {
				ks := if i < 10 { 'k0${i}' } else { 'k${i}' }
				vs := 'payload_padding_${i}_abcdefgh'
				kb := bytes_from_text(ks)
				mut lr := bt_re.get(mut pg_re, kb)!
				got_v := text_from_bytes(lr.value_view())
				if !lr.is_found() || got_v != vs {
					all_intact = false
				}
				lr.destroy()
				unsafe {
					got_v.free()
					kb.free()
					ks.free()
					vs.free()
				}
			}
			bool_out = all_intact

			raw_sz := int(pg.raw_size_bytes())
			mut raw := []u8{len: raw_sz, cap: raw_sz}
			defer {
				unsafe { raw.free() }
			}
			_ = pg.copy_raw_bytes_into(mut raw)!

			// Corrupt a non-meta page (scan pages 1..page_count for an index_leaf)
			mut corrupted_pid := u64(0)
			for pnum in u64(1) .. pg.page_count() + 1 {
				pid := pages.new_page_id(pnum)!
				if pg.is_page_allocated(pid) {
					mut lpg := pg.read_page(pid)!
					is_leaf := lpg.kind() == .index_leaf
					lpg.destroy()
					if is_leaf {
						corrupted_pid = pnum
						break
					}
				}
			}
			off := int(corrupted_pid - 1) * 512 + pages.page_header_bytes + 2
			raw[off] ^= 0xff

			mut pg_bad := pages.open_memory_from_bytes(raw, mem_pager_cfg(512, 64))!
			defer {
				pg_bad.destroy()
			}
			mut bt_bad := index.open_bplus_tree(mut pg_bad, bt.meta_page_id(), btree_cfg(200))!
			defer {
				bt_bad.destroy()
			}
			// Scan until we hit the corrupted leaf or check all keys
			for i in 0 .. 20 {
				ks := if i < 10 { 'k0${i}' } else { 'k${i}' }
				kb := bytes_from_text(ks)
				if mut lr := bt_bad.get(mut pg_bad, kb) {
					lr.destroy()
				} else {
					ok = false
					err_code = '${errors.code_of(err)}'
					category = errors.code_name(errors.category_of(err))
					errors.destroy_error(err)
					unsafe {
						kb.free()
						ks.free()
					}
					break
				}
				unsafe {
					kb.free()
					ks.free()
				}
			}
		}
		'btree_invalid_range_and_zero' {
			mut pg := pages.open_memory(mem_pager_cfg(512, 8))!
			defer {
				pg.destroy()
			}
			mut zt := index.BPlusTree{}
			defer {
				zt.destroy()
			}
			kz := bytes_from_text('k1')
			defer {
				unsafe { kz.free() }
			}
			if mut lr := zt.get(mut pg, kz) {
				lr.destroy()
			} else {
				int_out = i64(errors.code_of(err))
				errors.destroy_error(err)
			}

			mut bt := index.create_bplus_tree(mut pg, btree_cfg(16))!
			defer {
				bt.destroy()
			}
			ks := bytes_from_text('z')
			ke := bytes_from_text('a')
			defer {
				unsafe {
					ks.free()
					ke.free()
				}
			}
			if mut cur := bt.range(mut pg, index.inclusive_bound(ks), index.inclusive_bound(ke)) {
				cur.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'manifest_monotonic_publish' {
			mut m := index.open_manifest_memory(man_cfg())!
			defer {
				m.destroy()
			}
			ka := bytes_from_text('a')
			kz := bytes_from_text('z')
			defer {
				unsafe {
					ka.free()
					kz.free()
				}
			}
			mut v1 := index.ManifestVersion{
				version:       1
				next_table_id: 3
				tables:        [
					index.TableRef{
						table_id:    1
						level:       0
						min_key:     ka
						max_key:     kz
						entry_count: 1
						byte_size:   10
						checksum:    1
					},
					index.TableRef{
						table_id:    2
						level:       0
						min_key:     ka
						max_key:     kz
						entry_count: 1
						byte_size:   10
						checksum:    2
					},
				]
			}
			defer {
				unsafe { v1.tables.free() }
			}
			valid_123 := [u64(1), 2, 3]
			defer {
				unsafe { valid_123.free() }
			}
			m.publish(&v1, valid_123)!

			mut v2 := index.ManifestVersion{
				version:       2
				next_table_id: 4
				tables:        [
					index.TableRef{
						table_id:    2
						level:       0
						min_key:     ka
						max_key:     kz
						entry_count: 1
						byte_size:   10
						checksum:    2
					},
					index.TableRef{
						table_id:    3
						level:       0
						min_key:     ka
						max_key:     kz
						entry_count: 1
						byte_size:   10
						checksum:    3
					},
				]
			}
			defer {
				unsafe { v2.tables.free() }
			}
			m.publish(&v2, valid_123)!

			if _ := m.publish(&v2, valid_123) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			int_out = i64(m.current_version())
			mut cur := m.current()!
			defer {
				cur.destroy()
			}
			items_out = []json2.Any{cap: cur.tables.len}
			for i in 0 .. cur.tables.len {
				items_out << json2.Any(i64(cur.tables[i].table_id))
			}
		}
		'manifest_invalid_ref' {
			bad_tid := u64(ctx.when_int(case_id, 'int_arg')!)
			mut m := index.open_manifest_memory(man_cfg())!
			defer {
				m.destroy()
			}
			ka := bytes_from_text('a')
			kz := bytes_from_text('z')
			defer {
				unsafe {
					ka.free()
					kz.free()
				}
			}
			mut v1 := index.ManifestVersion{
				version:       1
				next_table_id: 3
				tables:        [
					index.TableRef{
						table_id:    1
						level:       0
						min_key:     ka
						max_key:     kz
						entry_count: 1
						byte_size:   10
						checksum:    1
					},
					index.TableRef{
						table_id:    2
						level:       0
						min_key:     ka
						max_key:     kz
						entry_count: 1
						byte_size:   10
						checksum:    2
					},
				]
			}
			defer {
				unsafe { v1.tables.free() }
			}
			valid_12 := [u64(1), 2]
			defer {
				unsafe { valid_12.free() }
			}
			m.publish(&v1, valid_12)!

			mut v2_bad := index.ManifestVersion{
				version:       2
				next_table_id: bad_tid + 1
				tables:        [
					index.TableRef{
						table_id:    bad_tid
						level:       0
						min_key:     ka
						max_key:     kz
						entry_count: 1
						byte_size:   10
						checksum:    9
					},
				]
			}
			defer {
				unsafe { v2_bad.tables.free() }
			}
			if _ := m.publish(&v2_bad, valid_12) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			int_out = i64(m.current_version())
			mut cur := m.current()!
			defer {
				cur.destroy()
			}
			items_out = []json2.Any{cap: cur.tables.len}
			for i in 0 .. cur.tables.len {
				items_out << json2.Any(i64(cur.tables[i].table_id))
			}
		}
		'manifest_corrupt_reopen' {
			mut m := index.open_manifest_memory(man_cfg())!
			defer {
				m.destroy()
			}
			mut raw := []u8{len: 256, cap: 256}
			defer {
				unsafe { raw.free() }
			}
			n := m.copy_raw_bytes_into(mut raw)!
			raw[4] ^= 0xff
			if mut bad := index.open_manifest_memory_from_bytes(raw[..n], man_cfg()) {
				bad.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'lsm_tombstone_compact' {
			k_str := ctx.when_str(case_id, 'text_arg')!
			mut lsm := index.open_lsm_memory(lsm_cfg(8, 4))!
			defer {
				lsm.destroy()
			}
			kb := bytes_from_text(k_str)
			v1 := bytes_from_text('1')
			defer {
				unsafe {
					kb.free()
					v1.free()
				}
			}
			lsm.put(kb, v1)!
			_ = lsm.flush_memtable()!
			mut snap := lsm.snapshot()!

			lsm.delete(kb)!
			_ = lsm.flush_memtable()!

			mut live_r := lsm.get(kb)!
			bool_out = live_r.is_found()
			live_r.destroy()

			rep := lsm.compact(resources.unlimited_limit())!
			int_out = i64(rep.runs_merged)
			int_sec = i64(lsm.run_count())
			bool_sec = rep.tombstones_preserved == 1
			lsm.release_snapshot(mut snap)!
		}
		'lsm_snapshot_compact' {
			k_str := ctx.when_str(case_id, 'text_arg')!
			v1_str := ctx.when_str(case_id, 'text_extra')!
			mut lsm := index.open_lsm_memory(lsm_cfg(8, 4))!
			defer {
				lsm.destroy()
			}
			kb := bytes_from_text(k_str)
			v1 := bytes_from_text(v1_str)
			v2 := bytes_from_text('v2')
			defer {
				unsafe {
					kb.free()
					v1.free()
					v2.free()
				}
			}
			lsm.put(kb, v1)!
			mut snap := lsm.snapshot()!
			lsm.put(kb, v2)!
			_ = lsm.flush_memtable()!
			lsm.delete(kb)!
			_ = lsm.flush_memtable()!

			rep := lsm.compact(resources.unlimited_limit())!
			int_out = i64(rep.runs_merged)

			mut sr := lsm.get_at(snap, kb)!
			text_out = text_from_bytes(sr.value_view())
			sr.destroy()

			mut lr := lsm.get(kb)!
			bool_out = lr.is_found()
			lr.destroy()
			lsm.release_snapshot(mut snap)!
		}
		'lsm_budget_exceeded' {
			lim := u64(ctx.when_int(case_id, 'int_limit')!)
			mut lsm := index.open_lsm_memory(lsm_cfg(8, 4))!
			defer {
				lsm.destroy()
			}
			k1 := bytes_from_text('k1')
			k2 := bytes_from_text('k2')
			v1 := bytes_from_text('v1')
			v2 := bytes_from_text('v2')
			defer {
				unsafe {
					k1.free()
					k2.free()
					v1.free()
					v2.free()
				}
			}
			lsm.put(k1, v1)!
			_ = lsm.flush_memtable()!
			lsm.put(k2, v2)!
			_ = lsm.flush_memtable()!

			if _ := lsm.compact(resources.finite_limit(lim)) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			int_out = i64(lsm.run_count())
			mut r1 := lsm.get(k1)!
			mut r2 := lsm.get(k2)!
			bool_out = r1.is_found() && r2.is_found()
			r1.destroy()
			r2.destroy()
		}
		'lsm_bloom_v2' {
			bpk := int(ctx.when_int(case_id, 'int_input')!)
			k_str := ctx.when_str(case_id, 'text_arg')!
			v1_str := ctx.when_str(case_id, 'text_extra')!
			// 1. Unset bloom policy fails closed.
			bad_cfg := index.LsmConfig{
				memtable_max_entries: 8
				memtable_max_bytes:   2048
				max_key_bytes:        64
				max_value_bytes:      64
				max_levels:           4
				max_snapshots:        4
				durability:           .memory_only
				checksum:             .crc32c
				bloom_policy:         .unset
			}
			if _ := index.open_lsm_memory(bad_cfg) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}

			mut lsm := index.open_lsm_memory(index.LsmConfig{
				memtable_max_entries: 32
				memtable_max_bytes:   8192
				max_key_bytes:        64
				max_value_bytes:      64
				max_levels:           4
				max_snapshots:        4
				durability:           .memory_only
				checksum:             .crc32c
				bloom_policy:         .blocked_64b
				bloom_bits_per_key:   bpk
			})!
			defer {
				lsm.destroy()
			}
			kb := bytes_from_text(k_str)
			v1 := bytes_from_text(v1_str)
			defer {
				unsafe {
					kb.free()
					v1.free()
				}
			}
			lsm.put(kb, v1)!
			mut pk := [u8(`p`), `_`, `0`, `0`]
			mut pv := [u8(`v`), `a`, `l`]
			defer {
				unsafe {
					pk.free()
					pv.free()
				}
			}
			for i in 0 .. 16 {
				pk[2] = u8(`0` + (i / 10))
				pk[3] = u8(`0` + (i % 10))
				lsm.put(pk, pv)!
			}
			_ = lsm.flush_memtable()!
			mut snap := lsm.snapshot()!

			// Tombstone in newer Bloom-indexed run must shadow older run (0 FN on tombstones!).
			lsm.delete(kb)!
			_ = lsm.flush_memtable()!

			mut live_r := lsm.get(kb)!
			bool_out = live_r.is_found()
			live_r.destroy()

			mut snap_r := lsm.get_at(snap, kb)!
			text_out = text_from_bytes(snap_r.value_view())
			snap_r.destroy()

			// Verify 0 false negatives across all 16 present keys.
			mut fn_cnt := i64(0)
			for i in 0 .. 16 {
				pk[2] = u8(`0` + (i / 10))
				pk[3] = u8(`0` + (i % 10))
				mut r := lsm.get(pk)!
				if !r.is_found() {
					fn_cnt += 1
				}
				r.destroy()
			}
			int_out = fn_cnt

			// Probe 64 absent keys inside [alpha .. p_15] to confirm Bloom rejects misses.
			mut mk := [u8(`m`), `_`, `0`, `0`]
			defer {
				unsafe { mk.free() }
			}
			for i in 0 .. 64 {
				mk[2] = u8(`0` + (i / 10))
				mk[3] = u8(`0` + (i % 10))
				mut mr := lsm.get(mk)!
				mr.destroy()
			}
			st := lsm.stats()
			bool_sec = st.bloom_bytes > 0 && st.bloom_rejects > 0
			lsm.release_snapshot(mut snap)!
		}
		'btree_prefix_v2' {
			ri := int(ctx.when_int(case_id, 'int_input')!)
			lim := int(ctx.when_int(case_id, 'int_limit')!)
			bad_cfg := index.BPlusTreeConfig{
				max_key_bytes:         128
				max_value_bytes:       64
				max_entries:           256
				leaf_encoding:         .prefix_v2
				leaf_restart_interval: 0
			}
			if _ := bad_cfg.validate() {
			} else {
				int_out = i64(errors.code_of(err))
				errors.destroy_error(err)
			}

			mut pg1 := pages.open_memory(mem_pager_cfg(1024, 128))!
			defer {
				pg1.destroy()
			}
			mut pg2 := pages.open_memory(mem_pager_cfg(1024, 128))!
			defer {
				pg2.destroy()
			}
			v1_c := index.BPlusTreeConfig{
				max_key_bytes:   128
				max_value_bytes: 64
				max_entries:     256
				leaf_encoding:   .plain_v1
			}
			v2_c := index.BPlusTreeConfig{
				max_key_bytes:         128
				max_value_bytes:       64
				max_entries:           256
				leaf_encoding:         .prefix_v2
				leaf_restart_interval: ri
			}
			mut bt1 := index.create_bplus_tree(mut pg1, v1_c)!
			defer {
				bt1.destroy()
			}
			mut bt2 := index.create_bplus_tree(mut pg2, v2_c)!
			defer {
				bt2.destroy()
			}
			mut kb := bytes_from_text('https://example.org/v1/tenants/t00/item-000')
			mut vb := bytes_from_text('payload-00')
			defer {
				unsafe {
					kb.free()
					vb.free()
				}
			}
			for i in 0 .. lim {
				kb[33] = u8(`0` + ((i / 20) % 10))
				kb[40] = u8(`0` + ((i / 100) % 10))
				kb[41] = u8(`0` + ((i / 10) % 10))
				kb[42] = u8(`0` + (i % 10))
				vb[8] = u8(`0` + ((i / 10) % 10))
				vb[9] = u8(`0` + (i % 10))
				bt1.put(mut pg1, kb, vb)!
				bt2.put(mut pg2, kb, vb)!
			}
			mut all_match := pg2.stats().allocated_pages < pg1.stats().allocated_pages
			for i in 0 .. lim {
				kb[33] = u8(`0` + ((i / 20) % 10))
				kb[40] = u8(`0` + ((i / 100) % 10))
				kb[41] = u8(`0` + ((i / 10) % 10))
				kb[42] = u8(`0` + (i % 10))
				mut g1 := bt1.get(mut pg1, kb)!
				mut g2 := bt2.get(mut pg2, kb)!
				if !g1.is_found() || !g2.is_found()
					|| !pages.equal_bytes(g1.value_view(), g2.value_view()) {
					all_match = false
				}
				g1.destroy()
				g2.destroy()
			}
			bool_out = all_match

			// Count v2 range scan entries.
			mut cur := bt2.range(mut pg2, index.unbounded_bound(), index.unbounded_bound())!
			defer {
				cur.destroy()
			}
			mut scanned := i64(0)
			for {
				mut row, has_next := cur.next(mut pg2)!
				if !has_next {
					break
				}
				scanned += 1
				row.destroy()
			}
			int_sec = scanned

			// Backward-compatible reopen of v1 tree under v2 config.
			mut bt1_re := index.open_bplus_tree(mut pg1, bt1.meta_page_id(), v2_c)!
			defer {
				bt1_re.destroy()
			}
			mut gre := bt1_re.get(mut pg1, kb)!
			bool_sec = gre.is_found()
			gre.destroy()

			// Corrupt v2 leaf page payload on fresh pager reopen fails closed with err_corrupt_index.
			raw_sz := int(pg2.raw_size_bytes())
			mut raw := []u8{len: raw_sz, cap: raw_sz}
			defer {
				unsafe { raw.free() }
			}
			_ = pg2.copy_raw_bytes_into(mut raw)!
			leaf_off := int(bt2.root_page_id().raw() - 1) * 1024 + pages.page_header_bytes + 4
			raw[leaf_off] ^= 0xff
			mut pg2_bad := pages.open_memory_from_bytes(raw, mem_pager_cfg(1024, 128))!
			defer {
				pg2_bad.destroy()
			}
			mut bt2_bad := index.open_bplus_tree(mut pg2_bad, bt2.meta_page_id(), v2_c)!
			defer {
				bt2_bad.destroy()
			}
			if mut bad_r := bt2_bad.get(mut pg2_bad, kb) {
				bad_r.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'lsm_leveled_compact' {
			lim := u64(ctx.when_int(case_id, 'int_limit')!)
			tkey_str := ctx.when_str(case_id, 'text_arg')!
			bad_cfg := index.LsmConfig{
				memtable_max_entries:  8
				memtable_max_bytes:    2048
				max_key_bytes:         64
				max_value_bytes:       64
				max_levels:            3
				max_snapshots:         4
				durability:            .memory_only
				checksum:              .crc32c
				compaction_policy:     .leveled
				l0_compaction_trigger: 2
				level_base_bytes:      600
				level_size_multiplier: 4
				target_run_bytes:      0
			}
			if _ := bad_cfg.validate() {
			} else {
				int_out = i64(errors.code_of(err))
				errors.destroy_error(err)
			}

			mut lsm := index.open_lsm_memory(index.LsmConfig{
				memtable_max_entries:  8
				memtable_max_bytes:    4096
				max_key_bytes:         64
				max_value_bytes:       64
				max_levels:            3
				max_snapshots:         4
				durability:            .memory_only
				checksum:              .crc32c
				bloom_policy:          .blocked_64b
				bloom_bits_per_key:    10
				compaction_policy:     .leveled
				l0_compaction_trigger: 2
				level_base_bytes:      600
				level_size_multiplier: 4
				target_run_bytes:      300
			})!
			defer {
				lsm.destroy()
			}
			mut kb := [u8(`k`), `0`, `0`]
			mut vb := bytes_from_text('val_payload_01234567')
			defer {
				unsafe {
					kb.free()
					vb.free()
				}
			}
			for i in 0 .. 24 {
				kb[1] = u8(`0` + (i / 10))
				kb[2] = u8(`0` + (i % 10))
				lsm.put(kb, vb)!
			}
			_ = lsm.flush_memtable()!
			for {
				rep := lsm.compact(resources.unlimited_limit())!
				if rep.runs_merged == 0 {
					break
				}
			}

			// Delete tkey_str in L0 + flush disjoint key so L0->L1 triggers while L2 stays uncompacted!
			tk := bytes_from_text(tkey_str)
			k_hi := bytes_from_text('k99')
			defer {
				unsafe {
					tk.free()
					k_hi.free()
				}
			}
			lsm.delete(tk)!
			_ = lsm.flush_memtable()!
			lsm.put(k_hi, vb)!
			_ = lsm.flush_memtable()!

			// Tiny budget fails atomically with err_budget_exceeded.
			if _ := lsm.compact(resources.finite_limit(lim)) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}

			// Drain leveled compaction: tombstone MUST be preserved against uncompacted L2 (no resurrection!).
			mut preserved := u64(0)
			for {
				rep := lsm.compact(resources.unlimited_limit())!
				preserved += rep.tombstones_preserved
				if rep.runs_merged == 0 {
					break
				}
			}
			mut after_r := lsm.get(tk)!
			bool_out = after_r.is_found()
			after_r.destroy()
			bool_sec = preserved >= 1 && lsm.level_run_count(2) >= 1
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

fn test_storage_index_contract() ! {
	cases := [
		'btree-insert-duplicate-rejected-atomically',
		'btree-put-range-order-and-fresh-pager-reopen',
		'btree-corrupt-page-and-cow-split-interrupt-atomic',
		'btree-invalid-range-and-zero-value-rejected',
		'manifest-atomic-publish-strict-v-plus-one',
		'manifest-invalid-table-reference-preserves-prior-tables',
		'manifest-corrupt-checksum-rejected-on-reopen',
		'lsm-tombstone-hides-older-run-and-merges-runs',
		'lsm-snapshot-preserved-across-overwrite-delete-and-compact',
		'lsm-compaction-budget-exceeded-rejected-atomically',
		'lsm-blocked-bloom-v2-zero-fn-tombstone-and-unset-rejected',
		'btree-prefix-v2-restart-seek-compat-and-corrupt-rejected',
		'lsm-leveled-compaction-tombstone-safety-and-budget-rejected',
	]
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'storage-index'
		test:     'tools.drift.tests.storage_index_drift_test#test_storage_index_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			run_index_case(mut ctx, cid)!
		}
	})!
	assert outcome == 'passed'
}
