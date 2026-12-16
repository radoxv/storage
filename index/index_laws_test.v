module index

import base.errors
import base.resources
import collections.hash
import os
import storage.pages

struct LawPrng {
mut:
	state u64
}

fn (mut r LawPrng) next_u64() u64 {
	mut x := r.state
	x ^= x << 13
	x ^= x >> 7
	x ^= x << 17
	r.state = x
	return x
}

fn (mut r LawPrng) next_int(bound int) int {
	return int(r.next_u64() % u64(bound))
}

struct OracleEntry {
mut:
	key []u8
	val []u8
}

fn (mut e OracleEntry) destroy() {
	if e.key.cap > 0 {
		unsafe { e.key.free() }
	}
	if e.val.cap > 0 {
		unsafe { e.val.free() }
	}
	e.key = []u8{}
	e.val = []u8{}
}

fn oracle_put(mut entries []OracleEntry, key []u8, val []u8) {
	for i in 0 .. entries.len {
		cmp := compare_bytes_lex(entries[i].key, key)
		if cmp == 0 {
			if entries[i].val.cap > 0 {
				unsafe { entries[i].val.free() }
			}
			entries[i].val = clone_bytes(val)
			return
		}
		if cmp > 0 {
			entries.insert(i, OracleEntry{
				key: clone_bytes(key)
				val: clone_bytes(val)
			})
			return
		}
	}
	entries << OracleEntry{
		key: clone_bytes(key)
		val: clone_bytes(val)
	}
}

fn oracle_remove(mut entries []OracleEntry, key []u8) bool {
	for i in 0 .. entries.len {
		if compare_bytes_lex(entries[i].key, key) == 0 {
			entries[i].destroy()
			entries.delete(i)
			return true
		}
	}
	return false
}

fn oracle_get(entries []OracleEntry, key []u8) (bool, []u8) {
	for i in 0 .. entries.len {
		if compare_bytes_lex(entries[i].key, key) == 0 {
			return true, entries[i].val
		}
	}
	return false, []u8{}
}

fn make_law_key(mut rng LawPrng, idx int) []u8 {
	// Include 0x00 bytes to test binary key ordering
	mut out := []u8{len: 4, cap: 4}
	out[0] = u8(`a` + (idx % 10))
	out[1] = 0x00
	out[2] = u8(idx / 10)
	out[3] = u8(0x30 + (rng.next_int(4)))
	return out
}

fn make_law_val(mut rng LawPrng, step int) []u8 {
	vlen := 4 + rng.next_int(24)
	mut out := []u8{len: vlen, cap: vlen}
	for i in 0 .. vlen {
		out[i] = u8((step + i) & 0xff)
	}
	return out
}

fn test_law_btree_cow_order_and_fresh_reopen() ! {
	seed := u64(0x9e3779b97f4a7c15)
	mut rng := LawPrng{
		state: seed
	}
	mut pg := pages.open_memory(pages.PagerConfig{
		page_size:    512
		max_pages:    256
		durability:   .memory_only
		checksum:     .crc32c
		zero_on_free: true
	})!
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

	cfg := BPlusTreeConfig{
		max_key_bytes:   32
		max_value_bytes: 64
		max_entries:     500
	}
	mut bt := create_bplus_tree(mut pg, cfg)!
	defer {
		bt.destroy()
	}

	mut oracle := []OracleEntry{cap: 128}
	defer {
		for i in 0 .. oracle.len {
			oracle[i].destroy()
		}
		if oracle.cap > 0 {
			unsafe { oracle.free() }
		}
	}

	for step in 0 .. 120 {
		kidx := rng.next_int(50)
		mut kb := []u8{len: 4, cap: 4}
		kb[0] = u8(`k`)
		kb[1] = 0x00
		kb[2] = u8(kidx / 10)
		kb[3] = u8(kidx % 10)
		vb := make_law_val(mut rng, step)
		mut kv_freed := false
		defer {
			if !kv_freed {
				unsafe {
					kb.free()
					vb.free()
				}
			}
		}

		op := rng.next_int(10)
		if op < 5 {
			bt.put(mut pg, kb, vb)!
			oracle_put(mut oracle, kb, vb)
		} else if op < 8 {
			had, _ := oracle_get(oracle, kb)
			if had {
				if _ := bt.insert(mut pg, kb, vb) {
					assert false
				} else {
					assert errors.code_of(err) == err_duplicate_key
					errors.destroy_error(err)
				}
			} else {
				bt.insert(mut pg, kb, vb)!
				oracle_put(mut oracle, kb, vb)
			}
		} else {
			res := bt.remove(mut pg, kb)!
			exp := oracle_remove(mut oracle, kb)
			assert res.removed == exp
		}
		kv_freed = true
		unsafe {
			kb.free()
			vb.free()
		}

		// Periodically inject write fault mid-CoW and verify old state is 100% preserved
		if step == 45 || step == 90 {
			pg.set_fault(pages.FaultSpec{
				kind:      .io_write_error
				lifetime:  .one_shot
				after_ops: 2
			})!
			fk := make_law_key(mut rng, 99)
			fv := make_law_val(mut rng, 999)
			if _ := bt.put(mut pg, fk, fv) {
				// Might succeed if 1 write (height 1) - only fail if >1 write
				oracle_put(mut oracle, fk, fv)
			} else {
				assert errors.code_of(err) == err_io_failed
				errors.destroy_error(err)
			}
			pg.clear_fault()
			unsafe {
				fk.free()
				fv.free()
			}
		}

		// Every 30 steps, reopen on a fresh pager and verify full range scan == oracle
		if step % 30 == 29 {
			raw_sz := int(pg.raw_size_bytes())
			mut raw := []u8{len: raw_sz, cap: raw_sz}
			mut raw_freed := false
			defer {
				if !raw_freed {
					unsafe { raw.free() }
				}
			}
			_ = pg.copy_raw_bytes_into(mut raw)!
			mut fresh_pg := pages.open_memory_from_bytes(raw, pages.PagerConfig{
				page_size:    512
				max_pages:    256
				durability:   .memory_only
				checksum:     .crc32c
				zero_on_free: true
			})!
			raw_freed = true
			unsafe { raw.free() }
			mut bt2 := open_bplus_tree(mut fresh_pg, bt.meta_page_id(), cfg)!
			assert bt2.len() == u64(oracle.len)

			mut cur := bt2.range(mut fresh_pg, unbounded_bound(), unbounded_bound())!
			mut idx := 0
			for {
				mut entry, has_next := cur.next(mut fresh_pg)!
				if !has_next {
					break
				}
				assert idx < oracle.len
				assert pages.equal_bytes(entry.key_view(), oracle[idx].key)
				assert pages.equal_bytes(entry.value_view(), oracle[idx].val)
				entry.destroy()
				idx += 1
			}
			assert idx == oracle.len
			cur.destroy()
			bt2.destroy()
			fresh_pg.destroy()
		}
	}
}

struct LsmOracleVer {
mut:
	key     []u8
	seq     u64
	deleted bool
	val     []u8
}

fn (mut v LsmOracleVer) destroy() {
	if v.key.cap > 0 {
		unsafe { v.key.free() }
	}
	if v.val.cap > 0 {
		unsafe { v.val.free() }
	}
	v.key = []u8{}
	v.val = []u8{}
}

fn lsm_oracle_get_at(hist []LsmOracleVer, key []u8, max_seq u64) (bool, []u8) {
	mut best_found := false
	mut best_seq := u64(0)
	mut best_del := false
	mut best_val := []u8{}
	for i in 0 .. hist.len {
		if hist[i].seq <= max_seq && compare_bytes_lex(hist[i].key, key) == 0 {
			if !best_found || hist[i].seq > best_seq {
				best_found = true
				best_seq = hist[i].seq
				best_del = hist[i].deleted
				best_val = hist[i].val
			}
		}
	}
	if !best_found || best_del {
		return false, []u8{}
	}
	return true, best_val
}

fn run_lsm_law_steps(mut lsm LsmTree, mut rng LawPrng, mut hist []LsmOracleVer, mut snaps []LsmSnapshot) ! {
	mut cur_seq := u64(0)

	for step in 0 .. 40 {
		kidx := rng.next_int(8)
		mut kb := []u8{len: 2, cap: 2}
		kb[0] = u8(`a` + kidx)
		kb[1] = 0x00
		op := rng.next_int(10)
		if op < 5 {
			vb := make_law_val(mut rng, step)
			lsm.put(kb, vb) or {
				unsafe {
					kb.free()
					vb.free()
				}
				return err
			}
			cur_seq += 1
			hist << LsmOracleVer{
				key:     clone_bytes(kb)
				seq:     cur_seq
				deleted: false
				val:     clone_bytes(vb)
			}
			unsafe { vb.free() }
		} else if op < 8 {
			lsm.delete(kb) or {
				unsafe { kb.free() }
				return err
			}
			cur_seq += 1
			hist << LsmOracleVer{
				key:     clone_bytes(kb)
				seq:     cur_seq
				deleted: true
				val:     []u8{}
			}
		} else {
			_ = lsm.flush_memtable() or {
				unsafe { kb.free() }
				return err
			}
		}
		unsafe { kb.free() }

		if step % 10 == 4 && snaps.len < 4 {
			s := lsm.snapshot()!
			snaps << s
		}
		if step % 12 == 11 && lsm.run_count() >= 2 {
			_ = lsm.compact(resources.unlimited_limit())!
		}

		// Verify live get & all active snapshots against independent history oracle
		for k in 0 .. 8 {
			mut qk := []u8{len: 2, cap: 2}
			qk[0] = u8(`a` + k)
			qk[1] = 0x00
			exp_f, exp_v := lsm_oracle_get_at(hist, qk, u64(0xffffffffffffffff))
			mut got := lsm.get(qk) or {
				unsafe { qk.free() }
				return err
			}
			assert got.is_found() == exp_f
			if exp_f {
				assert pages.equal_bytes(got.value_view(), exp_v)
			}
			got.destroy()

			for si in 0 .. snaps.len {
				sf, sv := lsm_oracle_get_at(hist, qk, snaps[si].seq())
				mut sgot := lsm.get_at(snaps[si], qk) or {
					unsafe { qk.free() }
					return err
				}
				assert sgot.is_found() == sf
				if sf {
					assert pages.equal_bytes(sgot.value_view(), sv)
				}
				sgot.destroy()
			}
			unsafe { qk.free() }
		}
	}

	for i in 0 .. snaps.len {
		mut sn := snaps[i]
		lsm.release_snapshot(mut sn)!
	}
	_ = lsm.flush_memtable()!
	lsm.close()!
}

fn test_law_lsm_tombstones_snapshots_and_compaction() ! {
	seed := u64(0x517cc1b727220a95)
	mut rng := LawPrng{
		state: seed
	}
	tmp_dir := '.build/test_law_lsm_${os.getpid()}'
	idx_ensure_dir(tmp_dir)!
	mpath := join_path_owned(tmp_dir, 'MANIFEST')
	lpath := join_path_owned(tmp_dir, 'lsm.lock')
	defer {
		// Remove any sst_1..sst_20 files created during law test
		for tid in 1 .. 30 {
			sp := sst_path_owned(tmp_dir, u64(tid))
			idx_remove_file(sp)
			unsafe { sp.free() }
		}
		idx_remove_file(mpath)
		idx_remove_file(lpath)
		unsafe {
			mpath.free()
			lpath.free()
		}
		os.rmdir(tmp_dir) or { errors.destroy_error(err) }
		unsafe { tmp_dir.free() }
	}

	cfg := LsmConfig{
		memtable_max_entries: 6
		memtable_max_bytes:   512
		max_key_bytes:        32
		max_value_bytes:      64
		max_levels:           4
		max_snapshots:        4
		durability:           .fsync_data
		checksum:             .crc32c
	}
	mut lsm := open_lsm_dir(tmp_dir, cfg)!

	mut hist := []LsmOracleVer{cap: 64}
	defer {
		for i in 0 .. hist.len {
			hist[i].destroy()
		}
		if hist.cap > 0 {
			unsafe { hist.free() }
		}
	}
	mut snaps := []LsmSnapshot{cap: 8}
	defer {
		if snaps.cap > 0 {
			unsafe { snaps.free() }
		}
	}
	run_lsm_law_steps(mut lsm, mut rng, mut hist, mut snaps)!
	lsm.destroy()

	// Reopen from directory and verify live state
	mut lsm2 := open_lsm_dir(tmp_dir, cfg)!
	for k in 0 .. 8 {
		mut qk := []u8{len: 2, cap: 2}
		qk[0] = u8(`a` + k)
		qk[1] = 0x00
		exp_f, exp_v := lsm_oracle_get_at(hist, qk, u64(0xffffffffffffffff))
		mut got := lsm2.get(qk) or {
			unsafe { qk.free() }
			lsm2.destroy()
			return err
		}
		assert got.is_found() == exp_f
		if exp_f {
			assert pages.equal_bytes(got.value_view(), exp_v)
		}
		got.destroy()
		unsafe { qk.free() }
	}
	lsm2.destroy()
}

fn law_oracle_pins_need_version(snaps []LsmSnapshotState, cur_seq u64, prev_seq u64) bool {
	for i in 0 .. snaps.len {
		pin := snaps[i].seq
		if cur_seq <= pin && prev_seq > pin {
			return true
		}
	}
	return false
}

fn law_oracle_merge_linear(runs []LsmRun, snaps []LsmSnapshotState) LsmMergeOutput {
	mut total := 0
	for i in 0 .. runs.len {
		total += runs[i].entries.len
	}
	if total == 0 || runs.len == 0 {
		return LsmMergeOutput{}
	}
	mut pos := []int{len: runs.len, cap: runs.len}
	defer {
		unsafe { pos.free() }
	}
	mut ordered := []LsmEntry{cap: total}
	defer {
		for i in 0 .. ordered.len {
			ordered[i].destroy()
		}
		unsafe { ordered.free() }
	}
	for _ in 0 .. total {
		mut best_r := -1
		for r in 0 .. runs.len {
			if pos[r] >= runs[r].entries.len {
				continue
			}
			if best_r < 0 {
				best_r = r
				continue
			}
			cmp := compare_lsm_entries_val(runs[r].entries[pos[r]], runs[best_r].entries[pos[best_r]])
			if cmp < 0 || (cmp == 0 && r > best_r) {
				best_r = r
			}
		}
		be := &runs[best_r].entries[pos[best_r]]
		ordered << LsmEntry{
			key:     clone_bytes(be.key)
			seq:     be.seq
			deleted: be.deleted
			val:     clone_bytes(be.val)
		}
		pos[best_r] += 1
	}

	mut merged := []LsmEntry{cap: total}
	mut tp := u64(0)
	mut td := u64(0)
	mut gs := 0
	for gs < ordered.len {
		mut ge := gs + 1
		for ge < ordered.len && compare_bytes_lex(ordered[gs].key, ordered[ge].key) == 0 {
			ge += 1
		}
		mut keep := []bool{len: ge - gs, cap: ge - gs}
		mut any_older := false
		for idx := gs + 1; idx < ge; idx++ {
			if law_oracle_pins_need_version(snaps, ordered[idx].seq, ordered[idx - 1].seq) {
				keep[idx - gs] = true
				any_older = true
				if ordered[idx].deleted {
					tp += 1
				}
			} else if ordered[idx].deleted {
				td += 1
			}
		}
		if !ordered[gs].deleted {
			keep[0] = true
		} else if any_older {
			keep[0] = true
			tp += 1
		} else {
			keep[0] = false
			td += 1
		}
		for idx in gs .. ge {
			if keep[idx - gs] {
				merged << LsmEntry{
					key:     clone_bytes(ordered[idx].key)
					seq:     ordered[idx].seq
					deleted: ordered[idx].deleted
					val:     clone_bytes(ordered[idx].val)
				}
			}
		}
		unsafe { keep.free() }
		gs = ge
	}
	if merged.len == 0 {
		unsafe { merged.free() }
		return LsmMergeOutput{
			entries:              []LsmEntry{}
			tombstones_preserved: tp
			tombstones_dropped:   td
		}
	}
	return LsmMergeOutput{
		entries:              merged
		tombstones_preserved: tp
		tombstones_dropped:   td
	}
}

fn run_lsm_kway_parity_steps(mut lsm LsmTree, mut rng LawPrng, mut hist []LsmOracleVer, mut snaps []LsmSnapshot) ! {
	mut cur_seq := u64(0)
	for round in 0 .. 3 {
		runs_target := if round == 0 {
			3
		} else if round == 1 {
			9
		} else {
			33
		}
		for lsm.run_count() < runs_target {
			n_ops := 2 + rng.next_int(8)
			for _ in 0 .. n_ops {
				kidx := rng.next_int(14)
				mut kb := []u8{len: 3, cap: 3}
				kb[0] = u8(`a` + (kidx % 7))
				kb[1] = 0x00
				kb[2] = u8(kidx / 7)
				if rng.next_int(10) < 4 {
					lsm.delete(kb) or {
						unsafe { kb.free() }
						return err
					}
					cur_seq += 1
					hist << LsmOracleVer{
						key:     clone_bytes(kb)
						seq:     cur_seq
						deleted: true
						val:     []u8{}
					}
				} else {
					vb := make_law_val(mut rng, int(cur_seq))
					lsm.put(kb, vb) or {
						unsafe {
							kb.free()
							vb.free()
						}
						return err
					}
					cur_seq += 1
					hist << LsmOracleVer{
						key:     clone_bytes(kb)
						seq:     cur_seq
						deleted: false
						val:     clone_bytes(vb)
					}
					unsafe { vb.free() }
				}
				unsafe { kb.free() }
				if snaps.len < 128 && rng.next_int(3) == 0 {
					s := lsm.snapshot()!
					snaps << s
					// Duplicate pin at same seq to stress dedup/binary search.
					if snaps.len < 128 && rng.next_int(4) == 0 {
						s2 := lsm.snapshot()!
						snaps << s2
					}
				}
			}
			_ = lsm.flush_memtable()!
		}

		// Randomly release ~25% of snapshots from interior positions before compacting.
		for _ in 0 .. snaps.len / 4 {
			if snaps.len == 0 {
				break
			}
			drop_idx := rng.next_int(snaps.len)
			mut sn := snaps[drop_idx]
			lsm.release_snapshot(mut sn)!
			snaps.delete(drop_idx)
		}

		// Differential check: k-way loser tree + binary search == O(K) linear merge + linear pin scan.
		mut total_e := 0
		mut all_idxs := []int{len: lsm.runs.len, cap: lsm.runs.len}
		for i in 0 .. lsm.runs.len {
			total_e += lsm.runs[i].entries.len
			all_idxs[i] = i
		}
		mut got := merge_lsm_runs_indexed(lsm.runs, all_idxs, []int{}, total_e, lsm.snapshots)
		unsafe { all_idxs.free() }
		mut exp := law_oracle_merge_linear(lsm.runs, lsm.snapshots)
		assert got.tombstones_preserved == exp.tombstones_preserved
		assert got.tombstones_dropped == exp.tombstones_dropped
		assert got.entries.len == exp.entries.len
		for i in 0 .. got.entries.len {
			assert pages.equal_bytes(got.entries[i].key, exp.entries[i].key)
			assert got.entries[i].seq == exp.entries[i].seq
			assert got.entries[i].deleted == exp.entries[i].deleted
			assert pages.equal_bytes(got.entries[i].val, exp.entries[i].val)
		}
		got.destroy_entries()
		exp.destroy_entries()

		rep := lsm.compact(resources.unlimited_limit())!
		assert rep.runs_merged >= runs_target

		// Verify live and every active snapshot read against full MVCC history oracle.
		for kidx in 0 .. 14 {
			mut qk := []u8{len: 3, cap: 3}
			qk[0] = u8(`a` + (kidx % 7))
			qk[1] = 0x00
			qk[2] = u8(kidx / 7)
			ef, ev := lsm_oracle_get_at(hist, qk, u64(0xffffffffffffffff))
			mut lr := lsm.get(qk) or {
				unsafe { qk.free() }
				return err
			}
			assert lr.is_found() == ef
			if ef {
				assert pages.equal_bytes(lr.value_view(), ev)
			}
			lr.destroy()
			for si in 0 .. snaps.len {
				sf, sv := lsm_oracle_get_at(hist, qk, snaps[si].seq())
				mut sr := lsm.get_at(snaps[si], qk) or {
					unsafe { qk.free() }
					return err
				}
				assert sr.is_found() == sf
				if sf {
					assert pages.equal_bytes(sr.value_view(), sv)
				}
				sr.destroy()
			}
			unsafe { qk.free() }
		}
	}

	for i in 0 .. snaps.len {
		mut sn := snaps[i]
		lsm.release_snapshot(mut sn)!
	}
	lsm.close()!
}

fn test_law_lsm_kway_compaction_and_pin_parity() ! {
	mut rng := LawPrng{
		state: u64(0xa0761d6478bd642f)
	}
	cfg := LsmConfig{
		memtable_max_entries: 12
		memtable_max_bytes:   2048
		max_key_bytes:        32
		max_value_bytes:      64
		max_levels:           6
		max_snapshots:        160
		durability:           .memory_only
		checksum:             .crc32c
	}
	mut lsm := open_lsm_memory(cfg)!

	mut hist := []LsmOracleVer{cap: 512}
	defer {
		for i in 0 .. hist.len {
			hist[i].destroy()
		}
		unsafe { hist.free() }
	}
	mut snaps := []LsmSnapshot{cap: 160}
	defer {
		unsafe { snaps.free() }
	}

	run_lsm_kway_parity_steps(mut lsm, mut rng, mut hist, mut snaps) or {
		lsm.destroy()
		return err
	}
	lsm.destroy()
}

fn make_law_prefixed_key(mut rng LawPrng, bucket int) []u8 {
	sub := rng.next_int(16)
	s := 'tenant-${bucket:02d}/collection/item-${sub:03d}'
	mut out := []u8{len: s.len, cap: s.len}
	for i in 0 .. s.len {
		out[i] = s[i]
	}
	unsafe { s.free() }
	return out
}

fn test_law_btree_prefix_v2_matches_v1_oracle() ! {
	intervals := [1, 4, 16]
	defer {
		unsafe { intervals.free() }
	}
	for ri in intervals {
		mut pg1 := pages.open_memory(pages.PagerConfig{
			page_size:    512
			max_pages:    256
			durability:   .memory_only
			checksum:     .crc32c
			zero_on_free: true
		})!
		mut pg2 := pages.open_memory(pages.PagerConfig{
			page_size:    512
			max_pages:    256
			durability:   .memory_only
			checksum:     .crc32c
			zero_on_free: true
		})!
		v1_cfg := BPlusTreeConfig{
			max_key_bytes:   64
			max_value_bytes: 64
			max_entries:     512
			leaf_encoding:   .plain_v1
		}
		v2_cfg := BPlusTreeConfig{
			max_key_bytes:         64
			max_value_bytes:       64
			max_entries:           512
			leaf_encoding:         .prefix_v2
			leaf_restart_interval: ri
		}
		mut bt1 := create_bplus_tree(mut pg1, v1_cfg)!
		mut bt2 := create_bplus_tree(mut pg2, v2_cfg)!
		mut rng := LawPrng{
			state: u64(0xfeedface00000001 + u64(ri) * 97)
		}

		for step in 0 .. 180 {
			bucket := rng.next_int(4)
			kb := make_law_prefixed_key(mut rng, bucket)
			op := rng.next_int(10)
			if op < 6 {
				vb := make_law_val(mut rng, step)
				bt1.put(mut pg1, kb, vb)!
				bt2.put(mut pg2, kb, vb)!
				unsafe { vb.free() }
			} else if op < 8 {
				r1 := bt1.remove(mut pg1, kb)!
				r2 := bt2.remove(mut pg2, kb)!
				assert r1.removed == r2.removed
			} else {
				mut g1 := bt1.get(mut pg1, kb)!
				mut g2 := bt2.get(mut pg2, kb)!
				assert g1.is_found() == g2.is_found()
				if g1.is_found() {
					assert pages.equal_bytes(g1.value_view(), g2.value_view())
				}
				g1.destroy()
				g2.destroy()
			}
			assert bt1.len() == bt2.len()
			unsafe { kb.free() }
		}

		// Full ordered range scan differential parity between v1 and v2.
		mut c1 := bt1.range(mut pg1, unbounded_bound(), unbounded_bound())!
		mut c2 := bt2.range(mut pg2, unbounded_bound(), unbounded_bound())!
		mut count := u64(0)
		for {
			mut e1, ok1 := c1.next(mut pg1)!
			mut e2, ok2 := c2.next(mut pg2)!
			assert ok1 == ok2
			if !ok1 {
				break
			}
			assert pages.equal_bytes(e1.key_view(), e2.key_view())
			assert pages.equal_bytes(e1.value_view(), e2.value_view())
			e1.destroy()
			e2.destroy()
			count += 1
		}
		assert count == bt1.len()
		c1.destroy()
		c2.destroy()
		bt1.destroy()
		bt2.destroy()
		pg1.destroy()
		pg2.destroy()
	}
}

fn assert_leveled_disjoint_levels(l &LsmTree) {
	for lv in 1 .. l.cfg.max_levels {
		start := l.level_starts[lv]
		end := l.level_ends[lv]
		if end > start {
			assert l.level_disjoint[lv]
			for i := start + 1; i < end; i++ {
				assert compare_bytes_lex(l.runs[i - 1].max_key, l.runs[i].min_key) < 0
			}
		}
	}
}

fn run_lsm_leveled_bloom_oracle_steps(mut lsm LsmTree, mut rng LawPrng, mut hist []LsmOracleVer, mut snaps []LsmSnapshot) ! {
	mut cur_seq := u64(0)
	for round in 0 .. 20 {
		for _ in 0 .. 18 {
			kid := rng.next_int(32)
			mut kb := []u8{len: 5, cap: 5}
			kb[0] = `k`
			kb[1] = `_`
			kb[2] = u8(`0` + (kid / 10))
			kb[3] = u8(`0` + (kid % 10))
			kb[4] = u8(`a` + (kid % 3))
			if rng.next_int(4) == 0 {
				lsm.delete(kb) or {
					unsafe { kb.free() }
					return err
				}
				cur_seq += 1
				hist << LsmOracleVer{
					key:     clone_bytes(kb)
					seq:     cur_seq
					deleted: true
					val:     []u8{}
				}
			} else {
				vb := make_law_val(mut rng, int(cur_seq))
				lsm.put(kb, vb) or {
					unsafe {
						kb.free()
						vb.free()
					}
					return err
				}
				cur_seq += 1
				hist << LsmOracleVer{
					key:     clone_bytes(kb)
					seq:     cur_seq
					deleted: false
					val:     clone_bytes(vb)
				}
				unsafe { vb.free() }
			}
			unsafe { kb.free() }
			if snaps.len < 24 && rng.next_int(6) == 0 {
				s := lsm.snapshot()!
				snaps << s
			}
		}
		_ = lsm.flush_memtable()!
		// Drain pending leveled compactions and verify strict disjointness at every level >= 1.
		for {
			rep := lsm.compact(resources.unlimited_limit())!
			assert_leveled_disjoint_levels(&lsm)
			if rep.runs_merged == 0 {
				break
			}
		}
		// Release some snapshots periodically so tombstones & old versions can be reclaimed.
		if round % 3 == 2 && snaps.len > 2 {
			drop_idx := rng.next_int(snaps.len)
			mut sn := snaps[drop_idx]
			lsm.release_snapshot(mut sn)!
			snaps.delete(drop_idx)
		}

		// Verify live and every active snapshot read across all 32 keys + 4 absent keys!
		for kid in 0 .. 36 {
			mut qk := []u8{len: 5, cap: 5}
			qk[0] = `k`
			qk[1] = `_`
			qk[2] = u8(`0` + (kid / 10))
			qk[3] = u8(`0` + (kid % 10))
			qk[4] = u8(`a` + (kid % 3))
			ef, ev := lsm_oracle_get_at(hist, qk, u64(0xffffffffffffffff))
			mut lr := lsm.get(qk) or {
				unsafe { qk.free() }
				return err
			}
			assert lr.is_found() == ef
			if ef {
				assert pages.equal_bytes(lr.value_view(), ev)
			}
			lr.destroy()
			for si in 0 .. snaps.len {
				sf, sv := lsm_oracle_get_at(hist, qk, snaps[si].seq())
				mut sr := lsm.get_at(snaps[si], qk) or {
					unsafe { qk.free() }
					return err
				}
				assert sr.is_found() == sf
				if sf {
					assert pages.equal_bytes(sr.value_view(), sv)
				}
				sr.destroy()
			}
			unsafe { qk.free() }
		}
	}
	for i in 0 .. snaps.len {
		mut sn := snaps[i]
		lsm.release_snapshot(mut sn)!
	}
	lsm.close()!
}

fn test_law_lsm_leveled_and_bloom_mvcc_oracle() ! {
	mut rng := LawPrng{
		state: u64(0x9e3779b97f4a7c15)
	}
	cfg := LsmConfig{
		memtable_max_entries:  10
		memtable_max_bytes:    4096
		max_key_bytes:         32
		max_value_bytes:       64
		max_levels:            4
		max_snapshots:         32
		durability:            .memory_only
		checksum:              .crc32c
		bloom_policy:          .blocked_64b
		bloom_bits_per_key:    10
		compaction_policy:     .leveled
		l0_compaction_trigger: 2
		level_base_bytes:      700
		level_size_multiplier: 3
		target_run_bytes:      350
	}
	mut lsm := open_lsm_memory(cfg)!
	mut hist := []LsmOracleVer{cap: 512}
	defer {
		for i in 0 .. hist.len {
			hist[i].destroy()
		}
		unsafe { hist.free() }
	}
	mut snaps := []LsmSnapshot{cap: 32}
	defer {
		unsafe { snaps.free() }
	}
	run_lsm_leveled_bloom_oracle_steps(mut lsm, mut rng, mut hist, mut snaps) or {
		lsm.destroy()
		return err
	}
	lsm.destroy()
}
