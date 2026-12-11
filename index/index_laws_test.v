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
