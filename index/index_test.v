module index

import base.errors
import base.resources
import codec
import collections.hash
import os
import storage.pages

fn merge_lsm_runs(runs []LsmRun, total_entries int, snaps []LsmSnapshotState) LsmMergeOutput {
	if total_entries == 0 || runs.len == 0 {
		return LsmMergeOutput{}
	}
	mut selected := []int{len: runs.len, cap: runs.len}
	defer {
		unsafe { selected.free() }
	}
	for i in 0 .. runs.len {
		selected[i] = i
	}
	return merge_lsm_runs_indexed(runs, selected, []int{}, total_entries, snaps)
}

fn encode_lsst_bytes(table_id u64, level u8, entries []LsmEntry, checksum codec.ChecksumPolicy) ![]u8 {
	empty := LsmBloomFilter{}
	return encode_lsst_bytes_with_bloom(table_id, level, entries, &empty, checksum)
}

fn bytes_of(s string) []u8 {
	mut out := []u8{len: s.len, cap: s.len}
	for i in 0 .. s.len {
		out[i] = s[i]
	}
	return out
}

fn numbered_key(i int) []u8 {
	mut out := []u8{len: 3, cap: 3}
	out[0] = `k`
	out[1] = u8(`0` + (i / 10))
	out[2] = u8(`0` + (i % 10))
	return out
}

fn numbered_val(i int) []u8 {
	mut out := []u8{len: 20, cap: 20}
	for j in 0 .. 20 {
		out[j] = u8(`a` + ((i + j) % 26))
	}
	return out
}

fn str_of(b []u8) string {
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

fn make_mem_pager(page_size int, max_pages u64) !pages.Pager {
	return pages.open_memory(pages.PagerConfig{
		page_size:    page_size
		max_pages:    max_pages
		durability:   .memory_only
		checksum:     .crc32c
		zero_on_free: true
	})
}

fn make_btree_cfg(max_entries u64) BPlusTreeConfig {
	return BPlusTreeConfig{
		max_key_bytes:   64
		max_value_bytes: 128
		max_entries:     max_entries
	}
}

fn make_lsm_cfg(max_entries int, max_bytes u64, max_snaps int) LsmConfig {
	return LsmConfig{
		memtable_max_entries: max_entries
		memtable_max_bytes:   max_bytes
		max_key_bytes:        64
		max_value_bytes:      128
		max_levels:           4
		max_snapshots:        max_snaps
		durability:           .memory_only
		checksum:             .crc32c
	}
}

fn make_dir_lsm_cfg(max_entries int, max_bytes u64, max_snaps int) LsmConfig {
	return LsmConfig{
		memtable_max_entries: max_entries
		memtable_max_bytes:   max_bytes
		max_key_bytes:        64
		max_value_bytes:      128
		max_levels:           4
		max_snapshots:        max_snaps
		durability:           .fsync_data
		checksum:             .crc32c
	}
}

fn test_btree_zero_and_invalid_inputs() ! {
	mut pg := make_mem_pager(512, 16)!
	defer {
		pg.destroy()
	}
	mut bp_type_anchor := pages.new_buffer_pool(&pg, pages.BufferPoolConfig{
		pool_capacity:      1
		dirty_flush_policy: .write_back
		hash_seed:          hash.HashSeed{
			k0: 1
			k1: 2
		}
	})!
	bp_type_anchor.destroy()

	// Zero-value BPlusTree fails closed
	mut zt := BPlusTree{}
	defer {
		zt.destroy()
	}
	k1 := bytes_of('k1')
	defer {
		unsafe { k1.free() }
	}
	if mut lr := zt.get(mut pg, k1) {
		lr.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}

	// Zero-value RangeCursor fails closed
	mut zc := RangeCursor{}
	defer {
		zc.destroy()
	}
	if mut e, _ := zc.next(mut pg) {
		e.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}

	// Invalid config
	if mut bt := create_bplus_tree(mut pg, BPlusTreeConfig{}) {
		bt.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	// Invalid meta_page_id
	if mut bt := open_bplus_tree(mut pg, pages.PageId{}, make_btree_cfg(10)) {
		bt.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	mut bt := create_bplus_tree(mut pg, make_btree_cfg(2))!
	defer {
		bt.destroy()
	}

	// Empty key rejected
	empty := []u8{}
	v1 := bytes_of('v1')
	defer {
		unsafe { v1.free() }
	}
	if _ := bt.insert(mut pg, empty, v1) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_key
		errors.destroy_error(err)
	}

	// Cross-pager mismatch rejected
	mut pg2 := make_mem_pager(512, 8)!
	defer {
		pg2.destroy()
	}
	if _ := bt.insert(mut pg2, k1, v1) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	// Duplicate insert & max_entries budget
	bt.insert(mut pg, k1, v1)!
	v2 := bytes_of('v2')
	defer {
		unsafe { v2.free() }
	}
	if _ := bt.insert(mut pg, k1, v2) {
		assert false
	} else {
		assert errors.code_of(err) == err_duplicate_key
		errors.destroy_error(err)
	}
	k2 := bytes_of('k2')
	defer {
		unsafe { k2.free() }
	}
	k3 := bytes_of('k3')
	defer {
		unsafe { k3.free() }
	}
	bt.insert(mut pg, k2, v2)!
	if _ := bt.insert(mut pg, k3, v1) {
		assert false
	} else {
		assert errors.code_of(err) == err_budget_exceeded
		errors.destroy_error(err)
	}
	assert bt.len() == 2
}

fn test_btree_splits_remove_and_fresh_pager_reopen() ! {
	mut pg := make_mem_pager(512, 128)!
	defer {
		pg.destroy()
	}
	mut bt := create_bplus_tree(mut pg, make_btree_cfg(500))!
	defer {
		bt.destroy()
	}

	// Insert 60 entries (forcing height >= 3 on 512B pages)
	for i := 59; i >= 0; i-- {
		kb := numbered_key(i)
		vb := numbered_val(i)
		bt.put(mut pg, kb, vb)!
		unsafe {
			kb.free()
			vb.free()
		}
	}
	assert bt.len() == 60
	assert bt.height() >= 2

	// Remove half of the entries and update some
	for i := 0; i < 60; i += 2 {
		kb := numbered_key(i)
		res := bt.remove(mut pg, kb)!
		assert res.removed
		unsafe {
			kb.free()
		}
	}
	assert bt.len() == 30

	// Removing absent key returns removed: false
	absent := bytes_of('zzz')
	defer {
		unsafe { absent.free() }
	}
	rem_abs := bt.remove(mut pg, absent)!
	assert !rem_abs.removed

	// Export raw bytes to a fresh Pager and reopen
	raw_sz := int(pg.raw_size_bytes())
	mut raw := []u8{len: raw_sz, cap: raw_sz}
	defer {
		unsafe { raw.free() }
	}
	_ = pg.copy_raw_bytes_into(mut raw)!

	mut pg2 := pages.open_memory_from_bytes(raw, pages.PagerConfig{
		page_size:    512
		max_pages:    128
		durability:   .memory_only
		checksum:     .crc32c
		zero_on_free: true
	})!
	defer {
		pg2.destroy()
	}
	mut bt2 := open_bplus_tree(mut pg2, bt.meta_page_id(), make_btree_cfg(500))!
	defer {
		bt2.destroy()
	}
	assert bt2.len() == 30

	// Range scan [k11, k21)
	s_k := bytes_of('k11')
	e_k := bytes_of('k21')
	defer {
		unsafe {
			s_k.free()
			e_k.free()
		}
	}
	mut cur := bt2.range(mut pg2, inclusive_bound(s_k), exclusive_bound(e_k))!
	defer {
		cur.destroy()
	}
	mut count := 0
	expected_idx := [11, 13, 15, 17, 19]
	defer {
		unsafe { expected_idx.free() }
	}
	for {
		mut entry, has_next := cur.next(mut pg2)!
		if !has_next {
			break
		}
		exp_k := numbered_key(expected_idx[count])
		exp_v := numbered_val(expected_idx[count])
		assert pages.equal_bytes(entry.key_view(), exp_k)
		assert pages.equal_bytes(entry.value_view(), exp_v)
		unsafe {
			exp_k.free()
			exp_v.free()
		}
		entry.destroy()
		count += 1
	}
	assert count == 5
}

fn test_btree_cow_split_fault_and_lazy_cursor_corruption() ! {
	mut pg := make_mem_pager(512, 64)!
	defer {
		pg.destroy()
	}
	mut bt := create_bplus_tree(mut pg, make_btree_cfg(200))!
	defer {
		bt.destroy()
	}

	// Fill enough entries to span multiple leaves
	for i in 0 .. 20 {
		kb := numbered_key(i)
		vb := numbered_val(i)
		bt.insert(mut pg, kb, vb)!
		unsafe {
			kb.free()
			vb.free()
		}
	}
	assert bt.height() >= 2
	pre_gen := bt.generation()
	pre_len := bt.len()

	// Inject write error on 2nd write during a CoW update (leaf succeeds, internal/meta fails)
	pg.set_fault(pages.FaultSpec{
		kind:      .io_write_error
		lifetime:  .one_shot
		after_ops: 2
	})!
	k_new := bytes_of('k99')
	v_new := bytes_of('new_val')
	defer {
		unsafe {
			k_new.free()
			v_new.free()
		}
	}
	if _ := bt.insert(mut pg, k_new, v_new) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	pg.clear_fault()

	// Tree must remain 100% intact at pre_gen
	assert bt.generation() == pre_gen
	assert bt.len() == pre_len
	mut bt_reopen := open_bplus_tree(mut pg, bt.meta_page_id(), make_btree_cfg(200))!
	defer {
		bt_reopen.destroy()
	}
	assert bt_reopen.generation() == pre_gen
	assert bt_reopen.len() == pre_len
	mut lr_absent := bt_reopen.get(mut pg, k_new)!
	assert !lr_absent.is_found()
	lr_absent.destroy()

	// Cursor invalidation on mutation
	mut cur_inv := bt.range(mut pg, unbounded_bound(), unbounded_bound())!
	defer {
		cur_inv.destroy()
	}
	mut e0, has0 := cur_inv.next(mut pg)!
	assert has0
	e0.destroy()

	bt.insert(mut pg, k_new, v_new)!
	if mut _, _ := cur_inv.next(mut pg) {
		assert false
	} else {
		assert errors.code_of(err) == err_cursor_invalidated
		errors.destroy_error(err)
	}

	// Lazy mid-scan corruption: corrupt a leaf page on raw image and verify cursor surfaces err_corrupt_index
	// Find a leaf page other than the first leaf
	mut cur := bt.range(mut pg, unbounded_bound(), unbounded_bound())!
	defer {
		cur.destroy()
	}
	// Read root internal node to find last child leaf page id
	mut pbuf := []u8{len: pg.page_size(), cap: pg.page_size()}
	defer {
		unsafe { pbuf.free() }
	}
	rk, rlen := read_page_payload_into(mut pg, bt.root_page_id(), mut pbuf)!
	mut rnode := decode_internal_payload(rk, pbuf[..rlen])!
	mut target_leaf_pid := rnode.children[rnode.children.len - 1]
	rnode.destroy()
	// Descend if height > 2
	for _ in 2 .. int(bt.height()) {
		ik, ilen := read_page_payload_into(mut pg, target_leaf_pid, mut pbuf)!
		mut inode := decode_internal_payload(ik, pbuf[..ilen])!
		target_leaf_pid = inode.children[inode.children.len - 1]
		inode.destroy()
	}

	raw_sz := int(pg.raw_size_bytes())
	mut raw := []u8{len: raw_sz, cap: raw_sz}
	defer {
		unsafe { raw.free() }
	}
	_ = pg.copy_raw_bytes_into(mut raw)!
	off := int(target_leaf_pid.raw() - 1) * 512 + pages.page_header_bytes + 1
	raw[off] ^= 0xff

	mut pg_bad := pages.open_memory_from_bytes(raw, pages.PagerConfig{
		page_size:    512
		max_pages:    64
		durability:   .memory_only
		checksum:     .crc32c
		zero_on_free: true
	})!
	defer {
		pg_bad.destroy()
	}
	mut bt_bad := open_bplus_tree(mut pg_bad, bt.meta_page_id(), make_btree_cfg(200))!
	defer {
		bt_bad.destroy()
	}
	mut cur_bad := bt_bad.range(mut pg_bad, unbounded_bound(), unbounded_bound())!
	defer {
		cur_bad.destroy()
	}
	mut saw_corrupt := false
	mut yielded := 0
	for {
		if mut entry, has_next := cur_bad.next(mut pg_bad) {
			if !has_next {
				break
			}
			yielded += 1
			entry.destroy()
		} else {
			assert errors.code_of(err) == err_corrupt_index
			errors.destroy_error(err)
			saw_corrupt = true
			break
		}
	}
	assert yielded > 0
	assert saw_corrupt
}

fn test_manifest_atomic_publish_and_faults() ! {
	cfg := ManifestConfig{
		durability:             .memory_only
		checksum:               .crc32c
		max_tables_per_version: 4
	}
	mut m := open_manifest_memory(cfg)!
	defer {
		m.destroy()
	}
	assert m.current_version() == 0
	assert m.table_count() == 0

	ka := bytes_of('a')
	kz := bytes_of('z')
	defer {
		unsafe {
			ka.free()
			kz.free()
		}
	}
	mut v1 := ManifestVersion{
		version:       1
		next_table_id: 3
		tables:        [
			TableRef{
				table_id:    1
				level:       0
				min_key:     ka
				max_key:     kz
				entry_count: 5
				byte_size:   100
				checksum:    123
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
	assert m.current_version() == 1
	assert m.table_count() == 1

	// Version skip rejected atomically
	mut v3 := ManifestVersion{
		version:       3
		next_table_id: 4
		tables:        []TableRef{}
	}
	if _ := m.publish(&v3, []u64{}) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_manifest_ref
		errors.destroy_error(err)
	}
	assert m.current_version() == 1

	// Unknown table ref rejected atomically
	mut v2_bad := ManifestVersion{
		version:       2
		next_table_id: 100
		tables:        [
			TableRef{
				table_id:    99
				level:       0
				min_key:     ka
				max_key:     kz
				entry_count: 1
				byte_size:   10
				checksum:    1
			},
		]
	}
	defer {
		unsafe { v2_bad.tables.free() }
	}
	if _ := m.publish(&v2_bad, valid_12) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_manifest_ref
		errors.destroy_error(err)
	}
	mut cur := m.current()!
	assert cur.version == 1
	assert cur.tables.len == 1
	assert cur.tables[0].table_id == 1
	cur.destroy()

	// File-backed manifest with torn_write fault before rename
	tmp_dir := '.build/test_idx_man_${os.getpid()}'
	idx_ensure_dir(tmp_dir)!
	mpath := join_path_owned(tmp_dir, 'MANIFEST')
	mtmp := join_path_owned(tmp_dir, 'MANIFEST.tmp')
	defer {
		idx_remove_file(mtmp)
		idx_remove_file(mpath)
		unsafe {
			mtmp.free()
			mpath.free()
		}
		os.rmdir(tmp_dir) or { errors.destroy_error(err) }
		unsafe { tmp_dir.free() }
	}
	fcfg := ManifestConfig{
		durability:             .fsync_data
		checksum:               .crc32c
		max_tables_per_version: 4
	}
	mut fm := open_manifest_file(mpath, fcfg)!
	fm.publish(&v1, valid_12)!
	fm.set_fault(pages.FaultSpec{
		kind:       .torn_write
		lifetime:   .one_shot
		after_ops:  1
		torn_bytes: 12
	})!
	mut v2_ok := ManifestVersion{
		version:       2
		next_table_id: 4
		tables:        []TableRef{}
	}
	if _ := fm.publish(&v2_ok, []u64{}) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	fm.destroy()

	mut fm2 := open_manifest_file(mpath, fcfg)!
	defer {
		fm2.destroy()
	}
	assert fm2.current_version() == 1
	assert fm2.table_count() == 1
}

fn test_lsm_tombstones_snapshots_budget_and_dir_reopen() ! {
	// In-memory LSM with snapshots, tombstones, and budget
	mut lsm := open_lsm_memory(make_lsm_cfg(8, 4096, 2))!
	defer {
		lsm.destroy()
	}

	kx := bytes_of('x')
	v1 := bytes_of('v1')
	v2 := bytes_of('v2')
	defer {
		unsafe {
			kx.free()
			v1.free()
			v2.free()
		}
	}

	lsm.put(kx, v1)!
	_ = lsm.flush_memtable()!
	mut snap := lsm.snapshot()!

	lsm.put(kx, v2)!
	_ = lsm.flush_memtable()!
	lsm.delete(kx)!
	_ = lsm.flush_memtable()!
	assert lsm.run_count() == 3

	// Tight budget rejected atomically
	if _ := lsm.compact(resources.finite_limit(1)) {
		assert false
	} else {
		assert errors.code_of(err) == err_budget_exceeded
		errors.destroy_error(err)
	}
	assert lsm.run_count() == 3

	// Compact with unlimited budget preserves v1 for snap + tombstone for live get
	rep := lsm.compact(resources.unlimited_limit())!
	assert rep.runs_merged == 3
	assert rep.tombstones_preserved == 1
	assert lsm.run_count() == 1

	mut r_snap := lsm.get_at(snap, kx)!
	assert r_snap.is_found()
	s_snap := str_of(r_snap.value_view())
	assert s_snap == 'v1'
	unsafe { s_snap.free() }
	r_snap.destroy()

	mut r_live := lsm.get(kx)!
	assert !r_live.is_found()
	r_live.destroy()

	lsm.release_snapshot(mut snap)!
	assert lsm.active_snapshots() == 0

	// Directory-backed LSM close + reopen + corrupt run detection
	tmp_dir := '.build/test_idx_lsm_${os.getpid()}'
	idx_ensure_dir(tmp_dir)!
	mpath := join_path_owned(tmp_dir, 'MANIFEST')
	lpath := join_path_owned(tmp_dir, 'lsm.lock')
	sst_file := join_path_owned(tmp_dir, 'sst_1.lsst')
	defer {
		idx_remove_file(sst_file)
		idx_remove_file(mpath)
		idx_remove_file(lpath)
		unsafe {
			sst_file.free()
			mpath.free()
			lpath.free()
		}
		os.rmdir(tmp_dir) or { errors.destroy_error(err) }
		unsafe { tmp_dir.free() }
	}
	dcfg := make_dir_lsm_cfg(8, 4096, 4)
	mut dlsm := open_lsm_dir(tmp_dir, dcfg)!
	ka := bytes_of('alpha')
	va := bytes_of('one')
	defer {
		unsafe {
			ka.free()
			va.free()
		}
	}
	dlsm.put(ka, va)!
	tid := dlsm.flush_memtable()!
	assert tid == 1
	dlsm.close()!
	dlsm.destroy()

	mut dlsm2 := open_lsm_dir(tmp_dir, dcfg)!
	mut got := dlsm2.get(ka)!
	assert got.is_found()
	gs := str_of(got.value_view())
	assert gs == 'one'
	unsafe { gs.free() }
	got.destroy()
	dlsm2.close()!
	dlsm2.destroy()

	// Corrupt the SSTable file on disk and verify open_lsm_dir fails closed
	mut raw_sst := idx_read_entire_file(sst_file)!
	raw_sst[raw_sst.len - 5] ^= 0x01
	idx_write_file_sync(sst_file, raw_sst, .buffered_write)!
	unsafe { raw_sst.free() }

	if mut dlsm3 := open_lsm_dir(tmp_dir, dcfg) {
		dlsm3.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}
}

fn test_btree_height3_nonroot_delete_and_reopen() ! {
	mut pg := make_mem_pager(512, 256)!
	defer {
		pg.destroy()
	}
	cfg := BPlusTreeConfig{
		max_key_bytes:   64
		max_value_bytes: 128
		max_entries:     500
	}
	mut bt := create_bplus_tree(mut pg, cfg)!
	defer {
		bt.destroy()
	}

	// Insert 180 entries with 48B values on 512B pages to force height == 3.
	total := 180
	for i in 0 .. total {
		mut kb := []u8{len: 4, cap: 4}
		kb[0] = `k`
		kb[1] = u8(`0` + (i / 100))
		kb[2] = u8(`0` + ((i / 10) % 10))
		kb[3] = u8(`0` + (i % 10))
		mut vb := []u8{len: 48, cap: 48}
		for j in 0 .. 48 {
			vb[j] = u8((i + j) & 0xff)
		}
		bt.insert(mut pg, kb, vb) or {
			unsafe {
				kb.free()
				vb.free()
			}
			return err
		}
		unsafe {
			kb.free()
			vb.free()
		}
	}
	assert bt.height() == 3

	// Delete a contiguous range of keys (40..70) to empty multiple non-root leaves.
	for i in 40 .. 70 {
		mut kb := []u8{len: 4, cap: 4}
		kb[0] = `k`
		kb[1] = u8(`0` + (i / 100))
		kb[2] = u8(`0` + ((i / 10) % 10))
		kb[3] = u8(`0` + (i % 10))
		res := bt.remove(mut pg, kb) or {
			unsafe { kb.free() }
			return err
		}
		assert res.removed
		unsafe { kb.free() }
	}
	assert bt.len() == u64(total - 30)

	raw_sz := int(pg.raw_size_bytes())
	mut raw := []u8{len: raw_sz, cap: raw_sz}
	defer {
		unsafe { raw.free() }
	}
	_ = pg.copy_raw_bytes_into(mut raw)!
	mut pg2 := pages.open_memory_from_bytes(raw, pages.PagerConfig{
		page_size:    512
		max_pages:    256
		durability:   .memory_only
		checksum:     .crc32c
		zero_on_free: true
	})!
	defer {
		pg2.destroy()
	}
	mut bt2 := open_bplus_tree(mut pg2, bt.meta_page_id(), cfg)!
	defer {
		bt2.destroy()
	}
	assert bt2.len() == u64(total - 30)
	for i in 0 .. total {
		mut kb := []u8{len: 4, cap: 4}
		kb[0] = `k`
		kb[1] = u8(`0` + (i / 100))
		kb[2] = u8(`0` + ((i / 10) % 10))
		kb[3] = u8(`0` + (i % 10))
		mut lr := bt2.get(mut pg2, kb) or {
			unsafe { kb.free() }
			return err
		}
		if i >= 40 && i < 70 {
			assert !lr.is_found()
		} else {
			assert lr.is_found()
			mut exp_v := []u8{len: 48, cap: 48}
			for j in 0 .. 48 {
				exp_v[j] = u8((i + j) & 0xff)
			}
			assert pages.equal_bytes(lr.value_view(), exp_v)
			unsafe { exp_v.free() }
		}
		lr.destroy()
		unsafe { kb.free() }
	}
}

fn test_btree_two_separator_internal_split_240b_keys() ! {
	mut pg := make_mem_pager(512, 64)!
	defer {
		pg.destroy()
	}
	cfg := BPlusTreeConfig{
		max_key_bytes:   256
		max_value_bytes: 64
		max_entries:     64
	}
	mut bt := create_bplus_tree(mut pg, cfg)!
	defer {
		bt.destroy()
	}
	// 3 distinct 240-byte keys on 512B pages force 2-separator internal node split.
	for i in 0 .. 3 {
		mut kb := []u8{len: 240, cap: 240}
		for j in 0 .. 240 {
			kb[j] = u8(`a` + i)
		}
		mut vb := []u8{len: 16, cap: 16}
		for j in 0 .. 16 {
			vb[j] = u8(`0` + i)
		}
		bt.insert(mut pg, kb, vb) or {
			unsafe {
				kb.free()
				vb.free()
			}
			return err
		}
		unsafe {
			kb.free()
			vb.free()
		}
	}
	assert bt.len() == 3
	mut cur := bt.range(mut pg, unbounded_bound(), unbounded_bound())!
	defer {
		cur.destroy()
	}
	mut seen := 0
	for {
		mut entry, has_next := cur.next(mut pg)!
		if !has_next {
			break
		}
		assert entry.key_view().len == 240
		assert entry.key_view()[0] == u8(`a` + seen)
		assert entry.value_view().len == 16
		assert entry.value_view()[0] == u8(`0` + seen)
		entry.destroy()
		seen += 1
	}
	assert seen == 3
}

fn test_btree_destroy_pages_reclaims_all() ! {
	mut pg := make_mem_pager(512, 64)!
	defer {
		pg.destroy()
	}
	mut bt := create_bplus_tree(mut pg, make_btree_cfg(64))!
	for i in 0 .. 20 {
		kb := numbered_key(i)
		vb := numbered_val(i)
		bt.insert(mut pg, kb, vb)!
		unsafe {
			kb.free()
			vb.free()
		}
	}
	assert pg.page_count() > 2
	bt.destroy_pages(mut pg)!
	assert pg.page_count() == 0
}

fn test_manifest_empty_file_rejected() ! {
	tmp_dir := '.build/test_idx_man_empty_${os.getpid()}'
	idx_ensure_dir(tmp_dir)!
	mpath := join_path_owned(tmp_dir, 'MANIFEST')
	defer {
		idx_remove_file(mpath)
		unsafe { mpath.free() }
		os.rmdir(tmp_dir) or { errors.destroy_error(err) }
		unsafe { tmp_dir.free() }
	}
	idx_write_file_sync(mpath, []u8{}, .buffered_write)!
	fcfg := ManifestConfig{
		durability:             .fsync_data
		checksum:               .crc32c
		max_tables_per_version: 4
	}
	if mut m := open_manifest_file(mpath, fcfg) {
		m.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}
}

fn test_lsm_dir_exclusive_lock() ! {
	tmp_dir := '.build/test_idx_lsm_lock_${os.getpid()}'
	idx_ensure_dir(tmp_dir)!
	mpath := join_path_owned(tmp_dir, 'MANIFEST')
	lpath := join_path_owned(tmp_dir, 'lsm.lock')
	defer {
		idx_remove_file(mpath)
		idx_remove_file(lpath)
		unsafe {
			mpath.free()
			lpath.free()
		}
		os.rmdir(tmp_dir) or { errors.destroy_error(err) }
		unsafe { tmp_dir.free() }
	}
	dcfg := make_dir_lsm_cfg(8, 4096, 4)
	mut lsm1 := open_lsm_dir(tmp_dir, dcfg)!
	if mut lsm2 := open_lsm_dir(tmp_dir, dcfg) {
		lsm2.destroy()
		lsm1.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	lsm1.close()!
	lsm1.destroy()

	mut lsm3 := open_lsm_dir(tmp_dir, dcfg)!
	lsm3.close()!
	lsm3.destroy()
}

fn oracle_pins_need_version(snaps []LsmSnapshotState, cur_seq u64, prev_seq u64) bool {
	for i in 0 .. snaps.len {
		pin := snaps[i].seq
		if cur_seq <= pin && prev_seq > pin {
			return true
		}
	}
	return false
}

fn oracle_merge_lsm_runs_linear(runs []LsmRun, snaps []LsmSnapshotState) LsmMergeOutput {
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
	// Reference O(K) linear scan across run cursors (key ASC, seq DESC, run_idx DESC).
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
		assert best_r >= 0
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
	mut tombs_preserved := u64(0)
	mut tombs_dropped := u64(0)
	mut g_start := 0
	for g_start < ordered.len {
		mut g_end := g_start + 1
		for g_end < ordered.len && compare_bytes_lex(ordered[g_start].key, ordered[g_end].key) == 0 {
			g_end += 1
		}
		mut keep := []bool{len: g_end - g_start, cap: g_end - g_start}
		mut any_older := false
		for idx := g_start + 1; idx < g_end; idx++ {
			if oracle_pins_need_version(snaps, ordered[idx].seq, ordered[idx - 1].seq) {
				keep[idx - g_start] = true
				any_older = true
				if ordered[idx].deleted {
					tombs_preserved += 1
				}
			} else if ordered[idx].deleted {
				tombs_dropped += 1
			}
		}
		if !ordered[g_start].deleted {
			keep[0] = true
		} else if any_older {
			keep[0] = true
			tombs_preserved += 1
		} else {
			keep[0] = false
			tombs_dropped += 1
		}
		for idx in g_start .. g_end {
			if keep[idx - g_start] {
				merged << LsmEntry{
					key:     clone_bytes(ordered[idx].key)
					seq:     ordered[idx].seq
					deleted: ordered[idx].deleted
					val:     clone_bytes(ordered[idx].val)
				}
			}
		}
		unsafe { keep.free() }
		g_start = g_end
	}
	if merged.len == 0 {
		unsafe { merged.free() }
		return LsmMergeOutput{
			entries:              []LsmEntry{}
			tombstones_preserved: tombs_preserved
			tombstones_dropped:   tombs_dropped
		}
	}
	return LsmMergeOutput{
		entries:              merged
		tombstones_preserved: tombs_preserved
		tombstones_dropped:   tombs_dropped
	}
}

fn assert_merge_outputs_equal(got &LsmMergeOutput, exp &LsmMergeOutput) {
	assert got.tombstones_preserved == exp.tombstones_preserved
	assert got.tombstones_dropped == exp.tombstones_dropped
	assert got.entries.len == exp.entries.len
	for i in 0 .. got.entries.len {
		assert pages.equal_bytes(got.entries[i].key, exp.entries[i].key)
		assert got.entries[i].seq == exp.entries[i].seq
		assert got.entries[i].deleted == exp.entries[i].deleted
		assert pages.equal_bytes(got.entries[i].val, exp.entries[i].val)
		if i > 0 {
			assert compare_lsm_entries_val(got.entries[i - 1], got.entries[i]) < 0
		}
	}
}

fn check_pin_grid(pin_vals []u64, grid []u64) {
	mut snaps := []LsmSnapshotState{cap: pin_vals.len}
	defer {
		if snaps.cap > 0 {
			unsafe { snaps.free() }
		}
	}
	for i in 0 .. pin_vals.len {
		snaps << LsmSnapshotState{
			snap_id: u64(i + 1)
			seq:     pin_vals[i]
		}
	}
	mut sorted := prepare_sorted_snapshot_pins(snaps)
	defer {
		sorted.destroy()
	}
	for i in 1 .. sorted.len {
		assert sorted.data[i - 1] < sorted.data[i]
	}
	for ci in 0 .. grid.len {
		for pi in 0 .. grid.len {
			cur_seq := grid[ci]
			prev_seq := grid[pi]
			got := snapshot_pins_need_version(sorted.data, sorted.len, cur_seq, prev_seq)
			exp := oracle_pins_need_version(snaps, cur_seq, prev_seq)
			assert got == exp
		}
	}
}

fn test_lsm_snapshot_pin_binary_search_oracle() {
	max_u := u64(0xffffffffffffffff)
	grid := [
		u64(0),
		1,
		2,
		4,
		5,
		6,
		49,
		50,
		51,
		99,
		100,
		101,
		max_u - 2,
		max_u - 1,
		max_u,
	]
	defer {
		unsafe { grid.free() }
	}

	empty := []u64{}
	check_pin_grid(empty, grid)

	singles := [u64(0), 1, 5, 50, max_u - 1, max_u]
	defer {
		unsafe { singles.free() }
	}
	for i in 0 .. singles.len {
		one := [singles[i]]
		check_pin_grid(one, grid)
		unsafe { one.free() }
	}

	dups := [u64(5), 5, 5]
	defer {
		unsafe { dups.free() }
	}
	check_pin_grid(dups, grid)

	extremes := [u64(0), 0, max_u, max_u]
	defer {
		unsafe { extremes.free() }
	}
	check_pin_grid(extremes, grid)

	unsorted := [u64(100), 5, 50, 5, 100, 0, max_u, 1, max_u - 1, 50]
	defer {
		unsafe { unsorted.free() }
	}
	check_pin_grid(unsorted, grid)

	reversed := [max_u, max_u - 1, 100, 50, 5, 1, 0]
	defer {
		unsafe { reversed.free() }
	}
	check_pin_grid(reversed, grid)
}

fn make_synth_entry(key_bytes []u8, seq u64, deleted bool, val_tag u8) LsmEntry {
	mut val := []u8{}
	if !deleted {
		val = []u8{len: 4, cap: 4}
		val[0] = val_tag
		val[1] = u8(seq & 0xff)
		val[2] = u8((seq >> 8) & 0xff)
		val[3] = 0x5a
	}
	return LsmEntry{
		key:     clone_bytes(key_bytes)
		seq:     seq
		deleted: deleted
		val:     val
	}
}

fn assert_lsst_roundtrip(entries []LsmEntry) {
	if entries.len == 0 {
		return
	}
	raw := encode_lsst_bytes(99, 1, entries, .crc32c) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		unsafe { raw.free() }
	}
	mut decoded := decode_lsst_bytes(raw, .crc32c) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert decoded.entries.len == entries.len
	decoded.destroy()
}

fn test_lsm_kway_merge_differential_oracle() {
	// 1. Non-power-of-2 and power-of-2 run counts, colliding keys across ALL runs even
	//    for small K (2, 3, 5, 7, 8), empty runs, multi-version runs, binary keys with
	//    0x00/0xff, tombstones, and dynamic unsorted/duplicate/extreme snapshot pins.
	run_counts := [1, 2, 3, 5, 7, 8, 17, 32, 64]
	defer {
		unsafe { run_counts.free() }
	}
	max_u := u64(0xffffffffffffffff)

	for ri in 0 .. run_counts.len {
		k := run_counts[ri]
		mut runs := []LsmRun{cap: k}
		mut total := 0
		mut seq := u64(1)
		for r in 0 .. k {
			mut entries := []LsmEntry{cap: 12}
			// Leave interior run empty when k >= 5 so small K=2,3 collide across every run.
			if k < 5 || r % 5 != 2 {
				for ki in 0 .. 4 {
					mut kb := []u8{len: 3, cap: 3}
					// Force cross-run key collisions for all K >= 2.
					kb[0] = u8(ki % 2)
					kb[1] = if ki < 2 { u8(0x00) } else { u8(0xff) }
					kb[2] = u8(`a` + (ki % 3))
					// Insert 2 versions of same key inside same run in strict seq DESC order.
					s_old := seq
					s_new := seq + 1
					seq += 2
					entries << make_synth_entry(kb, s_new, (r + ki) % 3 == 0, u8(`A` + (r % 26)))
					entries << make_synth_entry(kb, s_old, (r + ki) % 4 == 0, u8(`a` + (r % 26)))
					unsafe { kb.free() }
				}
				// Sort entries in-place by (key ASC, seq DESC) without array.insert memdup.
				for si in 1 .. entries.len {
					mut sj := si
					for sj > 0 && compare_lsm_entries_val(entries[sj - 1], entries[sj]) > 0 {
						tmp := entries[sj - 1]
						entries[sj - 1] = entries[sj]
						entries[sj] = tmp
						sj -= 1
					}
				}
			}
			total += entries.len
			runs << LsmRun{
				table_id: u64(r + 1)
				entries:  entries
			}
		}

		// Derive unsorted + duplicate + extreme pins landing directly inside [1..seq) for every K.
		mid_pin := if seq > 4 { seq / 2 } else { u64(1) }
		low_pin := if seq > 2 { u64(1) } else { u64(0) }
		hi_pin := if seq > 3 { seq - 2 } else { u64(1) }
		dyn_snaps := [
			LsmSnapshotState{
				snap_id: 1
				seq:     hi_pin
			},
			LsmSnapshotState{
				snap_id: 2
				seq:     low_pin
			},
			LsmSnapshotState{
				snap_id: 3
				seq:     low_pin
			},
			LsmSnapshotState{
				snap_id: 4
				seq:     0
			},
			LsmSnapshotState{
				snap_id: 5
				seq:     max_u
			},
			LsmSnapshotState{
				snap_id: 6
				seq:     mid_pin
			},
		]

		mut got := merge_lsm_runs(runs, total, dyn_snaps)
		mut exp := oracle_merge_lsm_runs_linear(runs, dyn_snaps)
		assert_merge_outputs_equal(&got, &exp)
		// Verify strict LSST encode/decode round-trip on merged output.
		assert_lsst_roundtrip(got.entries)
		got.destroy_entries()
		exp.destroy_entries()
		unsafe { dyn_snaps.free() }

		// Also verify with 0 snapshots (all unpinned tombstones dropped).
		mut got0 := merge_lsm_runs(runs, total, []LsmSnapshotState{})
		mut exp0 := oracle_merge_lsm_runs_linear(runs, []LsmSnapshotState{})
		assert_merge_outputs_equal(&got0, &exp0)
		got0.destroy_entries()
		exp0.destroy_entries()

		for r in 0 .. runs.len {
			runs[r].destroy()
		}
		unsafe { runs.free() }
	}

	// 2. Explicit K=3 deferred tombstone preservation: e0 deleted (seq=30), older live (seq=10),
	//    and intermediate tombstone (seq=20), with pins at seq=10 and seq=20.
	k3 := bytes_of('k3')
	defer {
		unsafe { k3.free() }
	}
	mut r3_0 := []LsmEntry{cap: 1}
	r3_0 << make_synth_entry(k3, u64(10), false, `A`)
	mut r3_1 := []LsmEntry{cap: 1}
	r3_1 << make_synth_entry(k3, u64(20), true, 0)
	mut r3_2 := []LsmEntry{cap: 1}
	r3_2 << make_synth_entry(k3, u64(30), true, 0)
	mut k3_runs := []LsmRun{cap: 3}
	k3_runs << LsmRun{
		table_id: 1
		entries:  r3_0
	}
	k3_runs << LsmRun{
		table_id: 2
		entries:  r3_1
	}
	k3_runs << LsmRun{
		table_id: 3
		entries:  r3_2
	}
	k3_snaps := [
		LsmSnapshotState{
			snap_id: 1
			seq:     20
		},
		LsmSnapshotState{
			snap_id: 2
			seq:     10
		},
	]
	mut got_k3 := merge_lsm_runs(k3_runs, 3, k3_snaps)
	mut exp_k3 := oracle_merge_lsm_runs_linear(k3_runs, k3_snaps)
	assert_merge_outputs_equal(&got_k3, &exp_k3)
	assert got_k3.entries.len == 3
	assert got_k3.entries[0].seq == 30 && got_k3.entries[0].deleted
	assert got_k3.entries[1].seq == 20 && got_k3.entries[1].deleted
	assert got_k3.entries[2].seq == 10 && !got_k3.entries[2].deleted && got_k3.entries[2].val[0] == `A`
	assert got_k3.tombstones_preserved == 2
	assert got_k3.tombstones_dropped == 0
	got_k3.destroy_entries()
	exp_k3.destroy_entries()
	unsafe { k3_snaps.free() }
	for r in 0 .. k3_runs.len {
		k3_runs[r].destroy()
	}
	unsafe { k3_runs.free() }

	// 3. All empty runs -> empty output, 0 tombstones.
	mut empty_runs := []LsmRun{cap: 3}
	for r in 0 .. 3 {
		empty_runs << LsmRun{
			table_id: u64(r + 1)
		}
	}
	mut got_e := merge_lsm_runs(empty_runs, 0, []LsmSnapshotState{})
	mut exp_e := oracle_merge_lsm_runs_linear(empty_runs, []LsmSnapshotState{})
	assert_merge_outputs_equal(&got_e, &exp_e)
	assert got_e.entries.len == 0
	got_e.destroy_entries()
	exp_e.destroy_entries()
	unsafe { empty_runs.free() }

	// 4. All four equal-(key, seq) tie combinations across runs (live/live, live/tomb,
	//    tomb/live, tomb/tomb), both with and without an older pinned version:
	//    newer run (higher index, matching get_with_max_seq) must win and duplicate dropped.
	k_dup := bytes_of('dup')
	defer {
		unsafe { k_dup.free() }
	}
	pin_old := [
		LsmSnapshotState{
			snap_id: 1
			seq:     5
		},
	]
	defer {
		unsafe { pin_old.free() }
	}
	for combo in 0 .. 4 {
		r0_del := (combo & 1) != 0
		r1_del := (combo & 2) != 0
		for with_older in 0 .. 2 {
			mut r0_e := []LsmEntry{cap: 2}
			r0_e << make_synth_entry(k_dup, u64(10), r0_del, `O`)
			if with_older == 1 {
				r0_e << make_synth_entry(k_dup, u64(5), false, `P`)
			}
			mut r1_e := []LsmEntry{cap: 1}
			r1_e << make_synth_entry(k_dup, u64(10), r1_del, `N`)
			mut tie_runs := []LsmRun{cap: 2}
			tie_runs << LsmRun{
				table_id: 1
				entries:  r0_e
			}
			tie_runs << LsmRun{
				table_id: 2
				entries:  r1_e
			}
			total_t := r0_e.len + r1_e.len
			mut got_t := if with_older == 1 {
				merge_lsm_runs(tie_runs, total_t, pin_old)
			} else {
				merge_lsm_runs(tie_runs, total_t, []LsmSnapshotState{})
			}
			mut exp_t := if with_older == 1 {
				oracle_merge_lsm_runs_linear(tie_runs, pin_old)
			} else {
				oracle_merge_lsm_runs_linear(tie_runs, []LsmSnapshotState{})
			}
			assert_merge_outputs_equal(&got_t, &exp_t)
			// Verify newer run (r1) wins and strict LSST decode succeeds.
			if !r1_del {
				assert got_t.entries.len == 1 + with_older
				assert !got_t.entries[0].deleted && got_t.entries[0].val[0] == `N`
			} else if with_older == 1 {
				assert got_t.entries.len == 2
				assert got_t.entries[0].deleted && got_t.entries[0].seq == 10
				assert !got_t.entries[1].deleted && got_t.entries[1].seq == 5
			} else {
				assert got_t.entries.len == 0
			}
			assert_lsst_roundtrip(got_t.entries)
			got_t.destroy_entries()
			exp_t.destroy_entries()
			for r in 0 .. tie_runs.len {
				tie_runs[r].destroy()
			}
			unsafe { tie_runs.free() }
		}
	}

	// 5. All-tombstone runs with 0 snapshots yield 0 entries and exact tombstones_dropped.
	kt := bytes_of('gone')
	defer {
		unsafe { kt.free() }
	}
	mut tomb_runs := []LsmRun{cap: 3}
	for r in 0 .. 3 {
		mut te := []LsmEntry{cap: 1}
		te << make_synth_entry(kt, u64(r + 1), true, 0)
		tomb_runs << LsmRun{
			table_id: u64(r + 1)
			entries:  te
		}
	}
	mut got_td := merge_lsm_runs(tomb_runs, 3, []LsmSnapshotState{})
	mut exp_td := oracle_merge_lsm_runs_linear(tomb_runs, []LsmSnapshotState{})
	assert_merge_outputs_equal(&got_td, &exp_td)
	assert got_td.entries.len == 0
	assert got_td.tombstones_dropped == 3
	assert got_td.tombstones_preserved == 0
	got_td.destroy_entries()
	exp_td.destroy_entries()
	for r in 0 .. tomb_runs.len {
		tomb_runs[r].destroy()
	}
	unsafe { tomb_runs.free() }
}

struct DirLsmHistEntry {
mut:
	key     []u8
	seq     u64
	deleted bool
	val     []u8
}

fn (mut e DirLsmHistEntry) destroy() {
	if e.key.cap > 0 {
		unsafe { e.key.free() }
	}
	if e.val.cap > 0 {
		unsafe { e.val.free() }
	}
	e.key = []u8{}
	e.val = []u8{}
}

fn dir_lsm_oracle_get(hist []DirLsmHistEntry, key []u8, max_seq u64) (bool, []u8) {
	mut found := false
	mut best_seq := u64(0)
	mut del := false
	mut val := []u8{}
	for i in 0 .. hist.len {
		if hist[i].seq <= max_seq && compare_bytes_lex(hist[i].key, key) == 0 {
			if !found || hist[i].seq > best_seq {
				found = true
				best_seq = hist[i].seq
				del = hist[i].deleted
				val = hist[i].val
			}
		}
	}
	if !found || del {
		return false, []u8{}
	}
	return true, val
}

fn run_dir_lsm_compaction_crash_steps(mut lsm LsmTree, mut hist []DirLsmHistEntry, mut snaps []LsmSnapshot) ! {
	// Build 17 overlapping runs with overwrites, tombstones, and 64 active snapshots (including duplicates).
	mut seq := u64(0)
	for r in 0 .. 17 {
		for j in 0 .. 8 {
			kid := (r * 3 + j) % 12
			kb := numbered_key(kid)
			seq += 1
			if (r + j) % 4 == 0 {
				lsm.delete(kb) or {
					unsafe { kb.free() }
					return err
				}
				hist << DirLsmHistEntry{
					key:     clone_bytes(kb)
					seq:     seq
					deleted: true
					val:     []u8{}
				}
			} else {
				vb := numbered_val(int(seq))
				lsm.put(kb, vb) or {
					unsafe {
						kb.free()
						vb.free()
					}
					return err
				}
				hist << DirLsmHistEntry{
					key:     clone_bytes(kb)
					seq:     seq
					deleted: false
					val:     clone_bytes(vb)
				}
				unsafe { vb.free() }
			}
			unsafe { kb.free() }
			if snaps.len < 64 && seq % 2 == 0 {
				s := lsm.snapshot()!
				snaps << s
				if snaps.len < 64 && seq % 8 == 0 {
					s_dup := lsm.snapshot()!
					snaps << s_dup
				}
			}
		}
		_ = lsm.flush_memtable()!
	}
	assert lsm.run_count() == 17
	assert snaps.len == 64

	// Inject write fault during compaction -> rejected atomically, all 17 runs intact.
	lsm.set_fault(pages.FaultSpec{
		kind:      .io_write_error
		lifetime:  .one_shot
		after_ops: 1
	})!
	if _ := lsm.compact(resources.unlimited_limit()) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	lsm.clear_fault()
	assert lsm.run_count() == 17

	// Verify pre-compaction parity against linear merge oracle directly on live runs.
	mut total_entries := 0
	for r in 0 .. lsm.runs.len {
		total_entries += lsm.runs[r].entries.len
	}
	mut got_m := merge_lsm_runs(lsm.runs, total_entries, lsm.snapshots)
	mut exp_m := oracle_merge_lsm_runs_linear(lsm.runs, lsm.snapshots)
	assert_merge_outputs_equal(&got_m, &exp_m)
	got_m.destroy_entries()
	exp_m.destroy_entries()

	// Inject manifest torn_write fault (crash before manifest rename) -> old runs stay intact.
	lsm.manifest.set_fault(pages.FaultSpec{
		kind:       .torn_write
		lifetime:   .one_shot
		after_ops:  1
		torn_bytes: 12
	})!
	if _ := lsm.compact(resources.unlimited_limit()) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	lsm.clear_fault()
	assert lsm.run_count() == 17

	// Now compact cleanly and verify all live reads and all 64 snapshot reads bit-for-bit.
	rep := lsm.compact(resources.unlimited_limit())!
	assert rep.runs_merged == 17
	assert lsm.run_count() == 1

	for kid in 0 .. 12 {
		kb := numbered_key(kid)
		exp_f, exp_v := dir_lsm_oracle_get(hist, kb, u64(0xffffffffffffffff))
		mut lr := lsm.get(kb) or {
			unsafe { kb.free() }
			return err
		}
		assert lr.is_found() == exp_f
		if exp_f {
			assert pages.equal_bytes(lr.value_view(), exp_v)
		}
		lr.destroy()
		for si in 0 .. snaps.len {
			sf, sv := dir_lsm_oracle_get(hist, kb, snaps[si].seq())
			mut sr := lsm.get_at(snaps[si], kb) or {
				unsafe { kb.free() }
				return err
			}
			assert sr.is_found() == sf
			if sf {
				assert pages.equal_bytes(sr.value_view(), sv)
			}
			sr.destroy()
		}
		unsafe { kb.free() }
	}

	for si in 0 .. snaps.len {
		mut sn := snaps[si]
		lsm.release_snapshot(mut sn)!
	}
	lsm.close()!
}

fn verify_dir_lsm_live_matches_oracle(mut lsm LsmTree, hist []DirLsmHistEntry) ! {
	for kid in 0 .. 12 {
		kb := numbered_key(kid)
		exp_f, exp_v := dir_lsm_oracle_get(hist, kb, u64(0xffffffffffffffff))
		mut lr := lsm.get(kb) or {
			unsafe { kb.free() }
			return err
		}
		assert lr.is_found() == exp_f
		if exp_f {
			assert pages.equal_bytes(lr.value_view(), exp_v)
		}
		lr.destroy()
		unsafe { kb.free() }
	}
}

fn run_dir_lsm_manifest_crash_boundary(mut lsm LsmTree, mut hist []DirLsmHistEntry) ! {
	k0 := numbered_key(0)
	v_new := numbered_val(999)
	lsm.put(k0, v_new) or {
		unsafe {
			k0.free()
			v_new.free()
		}
		return err
	}
	hist << DirLsmHistEntry{
		key:     clone_bytes(k0)
		seq:     u64(hist.len + 1)
		deleted: false
		val:     clone_bytes(v_new)
	}
	unsafe {
		k0.free()
		v_new.free()
	}
	_ = lsm.flush_memtable()!
	assert lsm.run_count() == 2
	lsm.manifest.set_fault(pages.FaultSpec{
		kind:       .torn_write
		lifetime:   .one_shot
		after_ops:  1
		torn_bytes: 12
	})!
	if _ := lsm.compact(resources.unlimited_limit()) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	lsm.close()!
}

fn test_lsm_compaction_many_runs_snapshots_and_crash_atomicity() ! {
	base_tmp := os.temp_dir()
	tmp_dir := '${base_tmp}${os.path_separator}radoxv_storage_lsm_v015_${os.getpid()}'
	unsafe { base_tmp.free() }
	idx_ensure_dir(tmp_dir) or {
		unsafe { tmp_dir.free() }
		return err
	}
	mpath := '${tmp_dir}${os.path_separator}MANIFEST'
	mtmp := '${tmp_dir}${os.path_separator}MANIFEST.tmp'
	lpath := '${tmp_dir}${os.path_separator}lsm.lock'
	defer {
		for tid in 1 .. 40 {
			sp := sst_path_owned(tmp_dir, u64(tid))
			idx_remove_file(sp)
			unsafe { sp.free() }
		}
		idx_remove_file(mtmp)
		idx_remove_file(mpath)
		idx_remove_file(lpath)
		unsafe {
			mtmp.free()
			mpath.free()
			lpath.free()
		}
		os.rmdir(tmp_dir) or { errors.destroy_error(err) }
		unsafe { tmp_dir.free() }
	}

	dcfg := make_dir_lsm_cfg(16, 8192, 128)
	mut lsm := open_lsm_dir(tmp_dir, dcfg)!

	mut hist := []DirLsmHistEntry{cap: 256}
	defer {
		for i in 0 .. hist.len {
			hist[i].destroy()
		}
		unsafe { hist.free() }
	}
	mut snaps := []LsmSnapshot{cap: 64}
	defer {
		unsafe { snaps.free() }
	}

	run_dir_lsm_compaction_crash_steps(mut lsm, mut hist, mut snaps) or {
		lsm.destroy()
		return err
	}
	lsm.destroy()

	// Reopen from directory and verify persisted compacted LSST file passes strict decode & matches oracle.
	mut lsm2 := open_lsm_dir(tmp_dir, dcfg)!
	assert lsm2.run_count() == 1
	verify_dir_lsm_live_matches_oracle(mut lsm2, hist) or {
		lsm2.destroy()
		return err
	}
	lsm2.close() or {
		lsm2.destroy()
		return err
	}
	lsm2.destroy()

	// Dedicated crash-at-manifest-boundary reopen check: add a second run, inject manifest
	// torn_write during compaction, immediately close & reopen WITHOUT running a recovery
	// compaction first, and verify both pre-crash runs and all keys survive intact on disk.
	mut lsm3 := open_lsm_dir(tmp_dir, dcfg)!
	run_dir_lsm_manifest_crash_boundary(mut lsm3, mut hist) or {
		lsm3.destroy()
		return err
	}
	lsm3.destroy()

	mut lsm4 := open_lsm_dir(tmp_dir, dcfg)!
	assert lsm4.run_count() == 2
	verify_dir_lsm_live_matches_oracle(mut lsm4, hist) or {
		lsm4.destroy()
		return err
	}
	lsm4.close() or {
		lsm4.destroy()
		return err
	}
	lsm4.destroy()
}

fn make_url_test_key(i int) []u8 {
	s := 'https://api.example.com/v1/tenants/t${i / 10:03d}/items/item-${i:05d}'
	mut out := []u8{len: s.len, cap: s.len}
	for j in 0 .. s.len {
		out[j] = s[j]
	}
	unsafe { s.free() }
	return out
}

fn test_lsm_blocked_bloom_v2_reopen_tombstones_and_corruption() ! {
	// 1. Fail-closed Bloom config validation.
	bad_cfgs := [
		LsmConfig{
			memtable_max_entries: 8
			memtable_max_bytes:   1024
			max_key_bytes:        64
			max_value_bytes:      64
			max_levels:           4
			max_snapshots:        4
			durability:           .memory_only
			checksum:             .crc32c
			bloom_policy:         .unset
		},
		LsmConfig{
			memtable_max_entries: 8
			memtable_max_bytes:   1024
			max_key_bytes:        64
			max_value_bytes:      64
			max_levels:           4
			max_snapshots:        4
			durability:           .memory_only
			checksum:             .crc32c
			bloom_policy:         .disabled
			bloom_bits_per_key:   10
		},
		LsmConfig{
			memtable_max_entries: 8
			memtable_max_bytes:   1024
			max_key_bytes:        64
			max_value_bytes:      64
			max_levels:           4
			max_snapshots:        4
			durability:           .memory_only
			checksum:             .crc32c
			bloom_policy:         .blocked_64b
			bloom_bits_per_key:   0
		},
		LsmConfig{
			memtable_max_entries: 8
			memtable_max_bytes:   1024
			max_key_bytes:        64
			max_value_bytes:      64
			max_levels:           4
			max_snapshots:        4
			durability:           .memory_only
			checksum:             .crc32c
			bloom_policy:         .blocked_64b
			bloom_bits_per_key:   65
		},
	]
	defer {
		unsafe { bad_cfgs.free() }
	}
	for cfg in bad_cfgs {
		if _ := open_lsm_memory(cfg) {
			assert false
		} else {
			assert errors.code_of(err) == err_invalid_config
			errors.destroy_error(err)
		}
	}

	// 2. 0 false negatives across present keys, tombstones shadowing older runs, and snapshots.
	base_tmp := os.temp_dir()
	tmp_dir := '${base_tmp}${os.path_separator}radoxv_storage_bloom_${os.getpid()}'
	unsafe { base_tmp.free() }
	idx_ensure_dir(tmp_dir) or {
		unsafe { tmp_dir.free() }
		return err
	}
	mpath := '${tmp_dir}${os.path_separator}MANIFEST'
	mtmp := '${tmp_dir}${os.path_separator}MANIFEST.tmp'
	lpath := '${tmp_dir}${os.path_separator}lsm.lock'
	defer {
		for tid in 1 .. 40 {
			sp := sst_path_owned(tmp_dir, u64(tid))
			idx_remove_file(sp)
			unsafe { sp.free() }
		}
		idx_remove_file(mtmp)
		idx_remove_file(mpath)
		idx_remove_file(lpath)
		unsafe {
			mtmp.free()
			mpath.free()
			lpath.free()
		}
		os.rmdir(tmp_dir) or { errors.destroy_error(err) }
		unsafe { tmp_dir.free() }
	}

	// First write LSST v1 runs (bloom_policy: .disabled) to verify backward-compatible v1 reopen!
	v1_cfg := LsmConfig{
		memtable_max_entries: 16
		memtable_max_bytes:   8192
		max_key_bytes:        64
		max_value_bytes:      64
		max_levels:           4
		max_snapshots:        8
		durability:           .fsync_data
		checksum:             .crc32c
		bloom_policy:         .disabled
	}
	mut lsm_v1 := open_lsm_dir(tmp_dir, v1_cfg)!
	for i in 0 .. 20 {
		kb := numbered_key(i)
		vb := numbered_val(i)
		lsm_v1.put(kb, vb)!
		unsafe {
			kb.free()
			vb.free()
		}
	}
	_ = lsm_v1.flush_memtable()!
	lsm_v1.close()!
	lsm_v1.destroy()

	// Reopen same directory with LSST v2 Blocked Bloom enabled: v1 runs must still read with 0 FN!
	v2_cfg := LsmConfig{
		memtable_max_entries: 16
		memtable_max_bytes:   8192
		max_key_bytes:        64
		max_value_bytes:      64
		max_levels:           4
		max_snapshots:        8
		durability:           .fsync_data
		checksum:             .crc32c
		bloom_policy:         .blocked_64b
		bloom_bits_per_key:   10
	}
	mut lsm_v2 := open_lsm_dir(tmp_dir, v2_cfg)!
	defer {
		lsm_v2.destroy()
	}
	mut snap_before := lsm_v2.snapshot()!
	for i in 0 .. 20 {
		kb := numbered_key(i)
		mut lr := lsm_v2.get(kb)!
		assert lr.is_found()
		lr.destroy()
		unsafe { kb.free() }
	}
	// Delete even keys and overwrite odd keys in new v2 runs, flush so tombstones live in Bloom-indexed runs!
	for i in 0 .. 20 {
		kb := numbered_key(i)
		if i % 2 == 0 {
			lsm_v2.delete(kb)!
		} else {
			vb := numbered_val(i + 50)
			lsm_v2.put(kb, vb)!
			unsafe { vb.free() }
		}
		unsafe { kb.free() }
	}
	_ = lsm_v2.flush_memtable()!
	assert lsm_v2.stats().bloom_bytes > 0

	// Verify 0 FN on tombstones (even keys absent live, present at snap_before) and overwrites.
	for i in 0 .. 20 {
		kb := numbered_key(i)
		mut lr := lsm_v2.get(kb)!
		if i % 2 == 0 {
			assert !lr.is_found()
		} else {
			exp_v := numbered_val(i + 50)
			assert lr.is_found() && pages.equal_bytes(lr.value_view(), exp_v)
			unsafe { exp_v.free() }
		}
		lr.destroy()
		mut sr := lsm_v2.get_at(snap_before, kb)!
		exp_old := numbered_val(i)
		assert sr.is_found() && pages.equal_bytes(sr.value_view(), exp_old)
		unsafe { exp_old.free() }
		sr.destroy()
		unsafe { kb.free() }
	}
	// Query absent keys to confirm Bloom rejects majority of misses (FPR bound).
	mut miss_kb := [u8(`k`), `0`, `5`, `_`, `m`, `0`, `0`, `0`, `0`]
	defer {
		unsafe { miss_kb.free() }
	}
	for i in 0 .. 500 {
		miss_kb[5] = u8(`0` + ((i / 1000) % 10))
		miss_kb[6] = u8(`0` + ((i / 100) % 10))
		miss_kb[7] = u8(`0` + ((i / 10) % 10))
		miss_kb[8] = u8(`0` + (i % 10))
		mut lr := lsm_v2.get(miss_kb)!
		assert !lr.is_found()
		lr.destroy()
	}
	st := lsm_v2.stats()
	assert st.bloom_rejects > 400
	lsm_v2.release_snapshot(mut snap_before)!
	_ = lsm_v2.compact(resources.unlimited_limit())!
	lsm_v2.close()!
	lsm_v2.destroy()

	// Reopen compacted v2 directory and confirm persisted Bloom filter works after reopen.
	mut lsm_re := open_lsm_dir(tmp_dir, v2_cfg)!
	defer {
		lsm_re.destroy()
	}
	assert lsm_re.stats().bloom_bytes > 0
	for i in 0 .. 20 {
		kb := numbered_key(i)
		mut lr := lsm_re.get(kb)!
		assert lr.is_found() == (i % 2 == 1)
		lr.destroy()
		unsafe { kb.free() }
	}
	lsm_re.close()!

	// 3. Corrupt LSST v2 Bloom section must fail closed (even under .none_checksum!).
	mut synth := []LsmEntry{cap: 4}
	defer {
		for i in 0 .. synth.len {
			synth[i].destroy()
		}
		unsafe { synth.free() }
	}
	for i in 0 .. 4 {
		kb := numbered_key(i)
		synth << LsmEntry{
			key:     kb
			seq:     u64(i + 1)
			deleted: false
			val:     numbered_val(i)
		}
	}
	mut bl := build_lsm_bloom(synth, v2_cfg)!
	defer {
		bl.destroy()
	}
	raw_nocrc := encode_lsst_bytes_with_bloom(7, 0, synth, &bl, .none_checksum)!
	defer {
		unsafe { raw_nocrc.free() }
	}
	mut ok_run := decode_lsst_bytes(raw_nocrc, .none_checksum)!
	assert ok_run.bloom.num_blocks == bl.num_blocks
	ok_run.destroy()

	// Flip 1 bit inside Bloom words -> dedicated bloom_crc32c catches corruption fail-closed!
	mut bad_word := clone_bytes(raw_nocrc)
	defer {
		unsafe { bad_word.free() }
	}
	bad_word[bad_word.len - 16] ^= 0x01
	if mut bad_r := decode_lsst_bytes(bad_word, .none_checksum) {
		bad_r.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}
	// Truncate Bloom section -> err_corrupt_index.
	mut trunc := clone_bytes(raw_nocrc[..raw_nocrc.len - 8])
	defer {
		unsafe { trunc.free() }
	}
	if mut bad_r2 := decode_lsst_bytes(trunc, .none_checksum) {
		bad_r2.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}

	// CRC-valid LSST v2 whose Bloom words are all zeros (omits stored keys) must fail closed!
	mut bad_sem := clone_bytes(raw_nocrc)
	defer {
		unsafe { bad_sem.free() }
	}
	bloom_crc_pos := bad_sem.len - 8
	bloom_words_bytes := bl.num_blocks * 64
	bloom_start := bloom_crc_pos - (8 + bloom_words_bytes)
	for bi in (bloom_start + 8) .. bloom_crc_pos {
		bad_sem[bi] = 0
	}
	re_crc := pages.crc32c(bad_sem[bloom_start..bloom_crc_pos])
	bad_sem[bloom_crc_pos] = u8(re_crc & 0xff)
	bad_sem[bloom_crc_pos + 1] = u8((re_crc >> 8) & 0xff)
	bad_sem[bloom_crc_pos + 2] = u8((re_crc >> 16) & 0xff)
	bad_sem[bloom_crc_pos + 3] = u8((re_crc >> 24) & 0xff)
	if mut bad_r3 := decode_lsst_bytes(bad_sem, .none_checksum) {
		bad_r3.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}

	// LSST v2 without lsm_flag_bloom must fail closed!
	raw_v1_nocrc := encode_lsst_bytes(7, 0, synth, .none_checksum)!
	defer {
		unsafe { raw_v1_nocrc.free() }
	}
	mut bad_v2_flag := clone_bytes(raw_v1_nocrc)
	defer {
		unsafe { bad_v2_flag.free() }
	}
	bad_v2_flag[4] = u8(sstable_format_version_v2 & 0xff)
	bad_v2_flag[5] = u8((sstable_format_version_v2 >> 8) & 0xff)
	if mut bad_r4 := decode_lsst_bytes(bad_v2_flag, .none_checksum) {
		bad_r4.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}
}

fn test_btree_prefix_v2_roundtrip_v1_compat_and_corruption() ! {
	mut pg := make_mem_pager(4096, 128)!
	defer {
		pg.destroy()
	}

	// 1. Config validation fail-closed checks.
	bad_bt_cfgs := [
		BPlusTreeConfig{
			max_key_bytes:   64
			max_value_bytes: 64
			max_entries:     64
			leaf_encoding:   .unset
		},
		BPlusTreeConfig{
			max_key_bytes:         64
			max_value_bytes:       64
			max_entries:           64
			leaf_encoding:         .plain_v1
			leaf_restart_interval: 8
		},
		BPlusTreeConfig{
			max_key_bytes:         64
			max_value_bytes:       64
			max_entries:           64
			leaf_encoding:         .prefix_v2
			leaf_restart_interval: 0
		},
		BPlusTreeConfig{
			max_key_bytes:         64
			max_value_bytes:       64
			max_entries:           64
			leaf_encoding:         .prefix_v2
			leaf_restart_interval: 70000
		},
	]
	defer {
		unsafe { bad_bt_cfgs.free() }
	}
	for c in bad_bt_cfgs {
		if _ := c.validate() {
			assert false
		} else {
			assert errors.code_of(err) == err_invalid_config
			errors.destroy_error(err)
		}
	}

	// 2. Space reduction & round-trip parity vs v1 across URL keys + v1<->v2 reopen compat.
	mut pg_v1 := make_mem_pager(4096, 256)!
	defer {
		pg_v1.destroy()
	}
	mut pg_v2 := make_mem_pager(4096, 256)!
	defer {
		pg_v2.destroy()
	}
	v1_cfg := BPlusTreeConfig{
		max_key_bytes:   128
		max_value_bytes: 64
		max_entries:     512
		leaf_encoding:   .plain_v1
	}
	v2_cfg := BPlusTreeConfig{
		max_key_bytes:         128
		max_value_bytes:       64
		max_entries:           512
		leaf_encoding:         .prefix_v2
		leaf_restart_interval: 8
	}
	mut bt1 := create_bplus_tree(mut pg_v1, v1_cfg)!
	defer {
		bt1.destroy()
	}
	mut bt2 := create_bplus_tree(mut pg_v2, v2_cfg)!
	defer {
		bt2.destroy()
	}
	for i in 0 .. 400 {
		idx := (i * 37) % 400
		kb := make_url_test_key(idx)
		vb := numbered_val(idx)
		bt1.put(mut pg_v1, kb, vb)!
		bt2.put(mut pg_v2, kb, vb)!
		unsafe {
			kb.free()
			vb.free()
		}
	}
	// Prefix v2 must use significantly fewer pages (> 50% reduction) on shared-prefix URLs!
	assert pg_v2.stats().allocated_pages * 2 < pg_v1.stats().allocated_pages

	// Point lookup & range parity + miss checks.
	for i in 0 .. 400 {
		kb := make_url_test_key(i)
		mut r1 := bt1.get(mut pg_v1, kb)!
		mut r2 := bt2.get(mut pg_v2, kb)!
		assert r1.is_found() && r2.is_found()
		assert pages.equal_bytes(r1.value_view(), r2.value_view())
		r1.destroy()
		r2.destroy()
		unsafe { kb.free() }
	}
	miss_lo := bytes_of('000_before_all')
	miss_hi := bytes_of('zzz_after_all')
	defer {
		unsafe {
			miss_lo.free()
			miss_hi.free()
		}
	}
	mut mr1 := bt2.get(mut pg_v2, miss_lo)!
	assert !mr1.is_found()
	mr1.destroy()
	mut mr2 := bt2.get(mut pg_v2, miss_hi)!
	assert !mr2.is_found()
	mr2.destroy()

	// Reopen v1 tree with v2 config -> reads existing v1 leaves & writes v2 leaves cleanly.
	mut bt1_as_v2 := open_bplus_tree(mut pg_v1, bt1.meta_page_id(), v2_cfg)!
	defer {
		bt1_as_v2.destroy()
	}
	k_check := make_url_test_key(42)
	mut rc1 := bt1_as_v2.get(mut pg_v1, k_check)!
	assert rc1.is_found()
	rc1.destroy()
	k_extra := make_url_test_key(300)
	v_extra := numbered_val(300)
	bt1_as_v2.put(mut pg_v1, k_extra, v_extra)!
	mut rc2 := bt1_as_v2.get(mut pg_v1, k_extra)!
	assert rc2.is_found() && pages.equal_bytes(rc2.value_view(), v_extra)
	rc2.destroy()
	unsafe {
		k_check.free()
		k_extra.free()
		v_extra.free()
	}

	// Reopen v2 tree with v1 config -> reads existing v2 leaves via get/range and removes cleanly!
	mut bt2_as_v1 := open_bplus_tree(mut pg_v2, bt2.meta_page_id(), v1_cfg)!
	defer {
		bt2_as_v1.destroy()
	}
	k_rm := make_url_test_key(0)
	rem := bt2_as_v1.remove(mut pg_v2, k_rm)!
	assert rem.removed
	mut after_rm := bt2_as_v1.get(mut pg_v2, k_rm)!
	assert !after_rm.is_found()
	after_rm.destroy()
	unsafe { k_rm.free() }

	// 3. Corrupt BTL2 payload fail-closed checks (0 leaks under LSan!).
	mut entries := []LeafEntry{cap: 4}
	defer {
		for i in 0 .. entries.len {
			entries[i].destroy()
		}
		unsafe { entries.free() }
	}
	for i in 0 .. 4 {
		entries << LeafEntry{
			key: make_url_test_key(i)
			val: numbered_val(i)
		}
	}
	good_v2 := encode_leaf_v2_payload(entries, 2)!
	defer {
		unsafe { good_v2.free() }
	}
	// Verify valid decode & lookup first.
	mut dec_ok := decode_leaf_v2_payload(good_v2)!
	assert dec_ok.entries.len == 4
	dec_ok.destroy()

	// (a) Corrupt shared prefix > prev_key.len on entry 1.
	mut bad_shared := clone_bytes(good_v2)
	defer {
		unsafe { bad_shared.free() }
	}
	// Find entry 1 offset (just after entry 0: header 12 + 3 varints(0, k0.len, v0.len) + k0 + v0).
	e1_off := 12 + 1 + uvarint_u32_len(u32(entries[0].key.len)) +
		uvarint_u32_len(u32(entries[0].val.len)) + entries[0].key.len + entries[0].val.len
	bad_shared[e1_off] = 127 // shared_len = 127 > entries[0].key.len (~52)
	if mut dn := decode_leaf_v2_payload(bad_shared) {
		dn.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}
	if mut lr := lookup_leaf_v2_payload(bad_shared, entries[1].key) {
		lr.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}

	// (b) Non-zero shared prefix at restart point 0.
	mut bad_r0 := clone_bytes(good_v2)
	defer {
		unsafe { bad_r0.free() }
	}
	bad_r0[12] = 1
	if mut dn := decode_leaf_v2_payload(bad_r0) {
		dn.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}
	if mut lr := lookup_leaf_v2_payload(bad_r0, entries[0].key) {
		lr.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}

	// (c) Out-of-order restart offsets in trailer (off[1] = off[0] = 12).
	mut bad_roffs := clone_bytes(good_v2)
	defer {
		unsafe { bad_roffs.free() }
	}
	bad_roffs[bad_roffs.len - 4] = 12
	bad_roffs[bad_roffs.len - 3] = 0
	bad_roffs[bad_roffs.len - 2] = 0
	bad_roffs[bad_roffs.len - 1] = 0
	if mut dn := decode_leaf_v2_payload(bad_roffs) {
		dn.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}
	if mut lr := lookup_leaf_v2_payload(bad_roffs, entries[2].key) {
		lr.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}

	// (d) Out-of-order keys across restart blocks ("z" then "a") rejected on EVERY query
	//     (stored keys, interior miss, exterior < first, exterior > last).
	mut ooo_entries := []LeafEntry{cap: 2}
	ooo_entries << LeafEntry{
		key: bytes_of('z_key')
		val: bytes_of('v1')
	}
	ooo_entries << LeafEntry{
		key: bytes_of('a_key')
		val: bytes_of('v2')
	}
	defer {
		for i in 0 .. ooo_entries.len {
			ooo_entries[i].destroy()
		}
		unsafe { ooo_entries.free() }
	}
	bad_ooo := encode_leaf_v2_payload(ooo_entries, 1)!
	defer {
		unsafe { bad_ooo.free() }
	}
	if mut dn := decode_leaf_v2_payload(bad_ooo) {
		dn.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}
	ooo_probes := [bytes_of('a_key'), bytes_of('z_key'), bytes_of('m_key'), bytes_of('000'),
		bytes_of('zzz')]
	defer {
		for i in 0 .. ooo_probes.len {
			unsafe { ooo_probes[i].free() }
		}
		unsafe { ooo_probes.free() }
	}
	for i in 0 .. ooo_probes.len {
		if mut lr := lookup_leaf_v2_payload(bad_ooo, ooo_probes[i]) {
			lr.destroy()
			assert false
		} else {
			assert errors.code_of(err) == err_corrupt_index
			errors.destroy_error(err)
		}
	}

	// (e) 33-bit varint overflow rejected fail-closed.
	overflow_buf := [u8(`B`), `T`, `L`, `2`, 1, 0, 1, 0, 1, 0, 0, 0, 0x80, 0x80, 0x80, 0x80, 0x10,
		12, 0, 0, 0]
	defer {
		unsafe { overflow_buf.free() }
	}
	if mut dn := decode_leaf_v2_payload(overflow_buf) {
		dn.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}

	// 4. Non-monotonic prefix_v2 split regression (512B page, restart_interval=2) AND
	//    v2 dense tree reopened with plain_v1 config -> put() must succeed cleanly!
	mut pg_nm := make_mem_pager(512, 64)!
	defer {
		pg_nm.destroy()
	}
	mut bt_nm := create_bplus_tree(mut pg_nm, BPlusTreeConfig{
		max_key_bytes:         256
		max_value_bytes:       128
		max_entries:           64
		leaf_encoding:         .prefix_v2
		leaf_restart_interval: 2
	})!
	defer {
		bt_nm.destroy()
	}
	mut kc1 := []u8{len: 221, cap: 221, init: `c`}
	kc1[220] = `B`
	mut kc2 := []u8{len: 221, cap: 221, init: `c`}
	kc2[220] = `C`
	mut vc2 := []u8{len: 100, cap: 100, init: `x`}
	mut kd1 := []u8{len: 61, cap: 61, init: `d`}
	kd1[60] = `D`
	mut kd2 := []u8{len: 61, cap: 61, init: `d`}
	kd2[60] = `E`
	mut vd := []u8{len: 20, cap: 20, init: `y`}
	ka_s := bytes_of('a')
	defer {
		unsafe {
			kc1.free()
			kc2.free()
			vc2.free()
			kd1.free()
			kd2.free()
			vd.free()
			ka_s.free()
		}
	}
	bt_nm.put(mut pg_nm, kc1, []u8{})!
	bt_nm.put(mut pg_nm, kc2, vc2)!
	bt_nm.put(mut pg_nm, kd1, vd)!
	bt_nm.put(mut pg_nm, kd2, vd)!
	bt_nm.put(mut pg_nm, ka_s, []u8{})!
	assert bt_nm.len() == 5
	mut ga_s := bt_nm.get(mut pg_nm, ka_s)!
	assert ga_s.is_found()
	ga_s.destroy()
	mut gc2 := bt_nm.get(mut pg_nm, kc2)!
	assert gc2.is_found() && pages.equal_bytes(gc2.value_view(), vc2)
	gc2.destroy()

	// Reopen dense v2 tree under plain_v1 config and insert a new key -> must succeed via fallback!
	mut pg_dv := make_mem_pager(512, 64)!
	defer {
		pg_dv.destroy()
	}
	mut bt_dv := create_bplus_tree(mut pg_dv, BPlusTreeConfig{
		max_key_bytes:         128
		max_value_bytes:       32
		max_entries:           128
		leaf_encoding:         .prefix_v2
		leaf_restart_interval: 16
	})!
	defer {
		bt_dv.destroy()
	}
	for i in 0 .. 40 {
		kb := make_url_test_key(i)
		bt_dv.put(mut pg_dv, kb, []u8{})!
		unsafe { kb.free() }
	}
	mut bt_dv_as_v1 := open_bplus_tree(mut pg_dv, bt_dv.meta_page_id(), BPlusTreeConfig{
		max_key_bytes:   128
		max_value_bytes: 32
		max_entries:     128
		leaf_encoding:   .plain_v1
	})!
	defer {
		bt_dv_as_v1.destroy()
	}
	k41 := make_url_test_key(41)
	defer {
		unsafe { k41.free() }
	}
	bt_dv_as_v1.put(mut pg_dv, k41, []u8{})!
	assert bt_dv_as_v1.len() == 41
	mut g41 := bt_dv_as_v1.get(mut pg_dv, k41)!
	assert g41.is_found()
	g41.destroy()
}

fn assert_file_absent(p string) {
	exists := idx_file_exists(p) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert !exists
}

fn test_lsm_leveled_compaction_tombstones_overlap_and_crash_recovery() ! {
	// 1. Fail-closed leveled config validation.
	bad_lev := [
		LsmConfig{
			memtable_max_entries: 8
			memtable_max_bytes:   1024
			max_key_bytes:        64
			max_value_bytes:      64
			max_levels:           4
			max_snapshots:        4
			durability:           .memory_only
			checksum:             .crc32c
			compaction_policy:    .unset
		},
		LsmConfig{
			memtable_max_entries:  8
			memtable_max_bytes:    1024
			max_key_bytes:         64
			max_value_bytes:       64
			max_levels:            4
			max_snapshots:         4
			durability:            .memory_only
			checksum:              .crc32c
			compaction_policy:     .full_merge
			l0_compaction_trigger: 4
		},
		LsmConfig{
			memtable_max_entries:  8
			memtable_max_bytes:    1024
			max_key_bytes:         64
			max_value_bytes:       64
			max_levels:            1
			max_snapshots:         4
			durability:            .memory_only
			checksum:              .crc32c
			compaction_policy:     .leveled
			l0_compaction_trigger: 2
			level_base_bytes:      512
			level_size_multiplier: 2
			target_run_bytes:      256
		},
		LsmConfig{
			memtable_max_entries:  8
			memtable_max_bytes:    1024
			max_key_bytes:         64
			max_value_bytes:       64
			max_levels:            3
			max_snapshots:         4
			durability:            .memory_only
			checksum:              .crc32c
			compaction_policy:     .leveled
			l0_compaction_trigger: 2
			level_base_bytes:      512
			level_size_multiplier: 2
			target_run_bytes:      1024
		},
		LsmConfig{
			memtable_max_entries: 8
			memtable_max_bytes:   1024
			max_key_bytes:        64
			max_value_bytes:      64
			max_levels:           257
			max_snapshots:        4
			durability:           .memory_only
			checksum:             .crc32c
		},
	]
	defer {
		unsafe { bad_lev.free() }
	}
	for c in bad_lev {
		if _ := open_lsm_memory(c) {
			assert false
		} else {
			assert errors.code_of(err) == err_invalid_config
			errors.destroy_error(err)
		}
	}

	// 2. Directory-backed leveled compaction: tombstone safety vs uncompacted deeper runs,
	//    bounded budget, and crash recovery at output-SST and Manifest cut points.
	base_tmp := os.temp_dir()
	tmp_dir := '${base_tmp}${os.path_separator}radoxv_storage_leveled_${os.getpid()}'
	unsafe { base_tmp.free() }
	idx_ensure_dir(tmp_dir) or {
		unsafe { tmp_dir.free() }
		return err
	}
	mpath := '${tmp_dir}${os.path_separator}MANIFEST'
	mtmp := '${tmp_dir}${os.path_separator}MANIFEST.tmp'
	lpath := '${tmp_dir}${os.path_separator}lsm.lock'
	defer {
		for tid in 1 .. 120 {
			sp := sst_path_owned(tmp_dir, u64(tid))
			idx_remove_file(sp)
			unsafe { sp.free() }
		}
		idx_remove_file(mtmp)
		idx_remove_file(mpath)
		idx_remove_file(lpath)
		unsafe {
			mtmp.free()
			mpath.free()
			lpath.free()
		}
		os.rmdir(tmp_dir) or { errors.destroy_error(err) }
		unsafe { tmp_dir.free() }
	}

	lev_cfg := LsmConfig{
		memtable_max_entries:  8
		memtable_max_bytes:    4096
		max_key_bytes:         64
		max_value_bytes:       64
		max_levels:            3
		max_snapshots:         8
		durability:            .fsync_data
		checksum:              .crc32c
		bloom_policy:          .blocked_64b
		bloom_bits_per_key:    10
		compaction_policy:     .leveled
		l0_compaction_trigger: 2
		level_base_bytes:      600
		level_size_multiplier: 4
		target_run_bytes:      300
	}
	mut lsm := open_lsm_dir(tmp_dir, lev_cfg)!

	// Seed 24 keys (k00..k23) and compact down so runs populate L2!
	for i in 0 .. 24 {
		kb := numbered_key(i)
		vb := numbered_val(i)
		lsm.put(kb, vb)!
		unsafe {
			kb.free()
			vb.free()
		}
	}
	_ = lsm.flush_memtable()!
	for {
		rep := lsm.compact(resources.unlimited_limit())!
		if rep.runs_merged == 0 {
			break
		}
	}
	assert lsm.level_run_count(2) >= 1

	// Pick a key currently stored in L2 and delete it in L0, then compact ONLY L0 -> L1!
	// Tombstone MUST be preserved against the uncompacted L2 run (ZERO key resurrection!).
	mut target_k := []u8{}
	for i in 0 .. lsm.runs.len {
		if lsm.runs[i].level == 2 && lsm.runs[i].entries.len > 0 {
			target_k = clone_bytes(lsm.runs[i].entries[0].key)
			break
		}
	}
	assert target_k.len > 0
	defer {
		unsafe { target_k.free() }
	}
	lsm.delete(target_k)!
	_ = lsm.flush_memtable()!
	// Flush a second disjoint run at L0 so l0_compaction_trigger=2 fires L0->L1.
	k_hi := numbered_key(99)
	v_hi := numbered_val(99)
	lsm.put(k_hi, v_hi)!
	unsafe {
		k_hi.free()
		v_hi.free()
	}
	_ = lsm.flush_memtable()!

	// First test finite budget too small -> rejected atomically without mutating runs.
	runs_before_fail := lsm.run_count()
	if _ := lsm.compact(resources.finite_limit(1)) {
		assert false
	} else {
		assert errors.code_of(err) == err_budget_exceeded
		errors.destroy_error(err)
	}
	assert lsm.run_count() == runs_before_fail

	// Inject write fault during leveled compaction -> rejected atomically.
	lsm.set_fault(pages.FaultSpec{
		kind:      .io_write_error
		lifetime:  .one_shot
		after_ops: 1
	})!
	if _ := lsm.compact(resources.unlimited_limit()) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	lsm.clear_fault()
	assert lsm.run_count() == runs_before_fail

	// Inject manifest torn_write during leveled compaction -> old runs & manifest survive intact.
	lsm.manifest.set_fault(pages.FaultSpec{
		kind:       .torn_write
		lifetime:   .one_shot
		after_ops:  1
		torn_bytes: 12
	})!
	if _ := lsm.compact(resources.unlimited_limit()) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	lsm.clear_fault()
	assert lsm.run_count() == runs_before_fail

	// Now execute leveled compaction cleanly until L0 drains into L1:
	// tombstone for target_k MUST be preserved against uncompacted L2!
	mut preserved_total := u64(0)
	for {
		rep_l0 := lsm.compact(resources.unlimited_limit())!
		preserved_total += rep_l0.tombstones_preserved
		if rep_l0.runs_merged == 0 {
			break
		}
	}
	assert preserved_total >= 1
	assert lsm.level_run_count(2) >= 1
	mut got_del := lsm.get(target_k)!
	assert !got_del.is_found()
	got_del.destroy()
	lsm.close()!
	lsm.destroy()

	// Reopen from disk and confirm target_k did NOT resurrect from uncompacted L2 run!
	mut lsm2 := open_lsm_dir(tmp_dir, lev_cfg)!
	defer {
		lsm2.destroy()
	}
	mut got_re := lsm2.get(target_k)!
	assert !got_re.is_found()
	got_re.destroy()
	// Full compact_all down to bottommost level with 0 snapshots drops the tombstone cleanly.
	rep_all := lsm2.compact_all(resources.unlimited_limit())!
	assert rep_all.tombstones_dropped >= 1
	mut got_final := lsm2.get(target_k)!
	assert !got_final.is_found()
	got_final.destroy()
	next_tid_after := lsm2.next_table_id
	lsm2.close()!
	lsm2.destroy()

	// Plant an orphan SST at next_table_id + stale MANIFEST.tmp (simulating hard crash before rename);
	// open_lsm_dir must sweep both so subsequent flushes and multi-chunk leveled compactions succeed!
	orphan_p := sst_path_owned(tmp_dir, next_tid_after)
	defer {
		unsafe { orphan_p.free() }
	}
	junk := [u8(`j`), `u`, `n`, `k`]
	defer {
		unsafe { junk.free() }
	}
	idx_write_file_sync(orphan_p, junk, .buffered_write)!
	idx_write_file_sync(mtmp, junk, .buffered_write)!
	mut lsm3 := open_lsm_dir(tmp_dir, lev_cfg)!
	defer {
		lsm3.destroy()
	}
	assert_file_absent(orphan_p)
	assert_file_absent(mtmp)
	k_post := numbered_key(77)
	v_post := numbered_val(77)
	defer {
		unsafe {
			k_post.free()
			v_post.free()
		}
	}
	lsm3.put(k_post, v_post)!
	_ = lsm3.flush_memtable()!
	mut gp := lsm3.get(k_post)!
	assert gp.is_found() && pages.equal_bytes(gp.value_view(), v_post)
	gp.destroy()
	lsm3.close()!
}

fn test_btree_rejects_forged_meta_height_self_ref_and_internal_cycles() ! {
	cfg := BPlusTreeConfig{
		max_key_bytes:   64
		max_value_bytes: 128
		max_entries:     128
	}
	mut pg := pages.open_memory(pages.PagerConfig{
		page_size:    512
		max_pages:    16
		durability:   .memory_only
		checksum:     .crc32c
		zero_on_free: true
	})!
	defer {
		pg.destroy()
	}
	p1 := pg.allocate_page(.meta_page)!
	p2 := pg.allocate_page(.meta_page)!
	p3 := pg.allocate_page(.index_internal)!

	// 1. Forged meta with absurd height (100000) must fail closed on open_bplus_tree.
	bad_h := BTreeMeta{
		root_id:         p3
		alt_meta_id:     p2
		primary_meta_id: p1
		entry_count:     1
		generation:      2
		height:          100000
	}
	write_meta_page(mut pg, p1, bad_h)!
	write_meta_page(mut pg, p2, bad_h)!
	if mut bt := open_bplus_tree(mut pg, p1, cfg) {
		bt.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}

	// 2. Forged meta with root_id == primary_meta_id must fail closed on open_bplus_tree.
	bad_root := BTreeMeta{
		root_id:         p1
		alt_meta_id:     p2
		primary_meta_id: p1
		entry_count:     1
		generation:      3
		height:          1
	}
	write_meta_page(mut pg, p1, bad_root)!
	write_meta_page(mut pg, p2, bad_root)!
	if mut bt := open_bplus_tree(mut pg, p1, cfg) {
		bt.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}

	// 3. Forged meta with alt_meta_id == primary_meta_id must fail closed.
	bad_alt := BTreeMeta{
		root_id:         pages.PageId{}
		alt_meta_id:     p1
		primary_meta_id: p1
		entry_count:     0
		generation:      4
		height:          0
	}
	write_meta_page(mut pg, p1, bad_alt)!
	write_meta_page(mut pg, p2, bad_alt)!
	if mut bt := open_bplus_tree(mut pg, p1, cfg) {
		bt.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}

	// 4. Forged internal node pointing to itself on right branch ([p4, p3]) with height = 2:
	// open_bplus_tree opens via valid left spine, while get(right), range, and destroy_pages
	// must all fail closed with err_corrupt_index without freeing any page!
	p4 := pg.allocate_page(.index_leaf)!
	k_low := [u8(`a`)]
	k_hi := [u8(`z`)]
	defer {
		unsafe {
			k_low.free()
			k_hi.free()
		}
	}
	mut l_seed := [LeafEntry{
		key: clone_bytes(k_low)
		val: clone_bytes(k_low)
	}]
	defer {
		l_seed[0].destroy()
		unsafe { l_seed.free() }
	}
	l_seed_pay := encode_leaf_payload(l_seed)!
	defer {
		unsafe { l_seed_pay.free() }
	}
	mut lpg_seed := pages.new_page(p4, .index_leaf, 512)!
	defer {
		lpg_seed.destroy()
	}
	lpg_seed.set_payload(l_seed_pay, 5)!
	pg.write_page(&lpg_seed)!

	mut cyc_children := [p4, p3]
	mut sep := [u8(`m`)]
	mut cyc_keys := [SepKey{
		data: sep
	}]
	defer {
		unsafe {
			cyc_children.free()
			cyc_keys.free()
			sep.free()
		}
	}
	ipay := encode_internal_payload(cyc_children, cyc_keys)!
	defer {
		unsafe { ipay.free() }
	}
	mut ipg := pages.new_page(p3, .index_internal, 512)!
	defer {
		ipg.destroy()
	}
	ipg.set_payload(ipay, 5)!
	pg.write_page(&ipg)!

	cyc_meta := BTreeMeta{
		root_id:         p3
		alt_meta_id:     p2
		primary_meta_id: p1
		entry_count:     2
		generation:      5
		height:          2
	}
	write_meta_page(mut pg, p1, cyc_meta)!
	write_meta_page(mut pg, p2, cyc_meta)!
	mut bt_cyc := open_bplus_tree(mut pg, p1, cfg)!
	defer {
		bt_cyc.destroy()
	}
	if mut res := bt_cyc.get(mut pg, k_hi) {
		res.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}
	if mut cur := bt_cyc.range(mut pg, inclusive_bound(k_hi), unbounded_bound()) {
		cur.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}
	pages_before_cyc := pg.page_count()
	if _ := bt_cyc.destroy_pages(mut pg) {
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}
	// destroy_pages must fail atomically without freeing any pages on rejection.
	assert pg.page_count() == pages_before_cyc

	// 5. Duplicate sibling child pointer [p4, p4] in height-2 internal node:
	// destroy_pages must reject atomically with err_corrupt_index and 0 pages freed!
	mut dup_children := [p4, p4]
	defer {
		unsafe { dup_children.free() }
	}
	dup_ipay := encode_internal_payload(dup_children, cyc_keys)!
	defer {
		unsafe { dup_ipay.free() }
	}
	ipg.set_payload(dup_ipay, 6)!
	pg.write_page(&ipg)!
	mut l_entries := [LeafEntry{
		key: clone_bytes(k_low)
		val: clone_bytes(k_low)
	}]
	defer {
		l_entries[0].destroy()
		unsafe { l_entries.free() }
	}
	lpay := encode_leaf_payload(l_entries)!
	defer {
		unsafe { lpay.free() }
	}
	mut lpg := pages.new_page(p4, .index_leaf, 512)!
	defer {
		lpg.destroy()
	}
	lpg.set_payload(lpay, 6)!
	pg.write_page(&lpg)!
	dup_meta := BTreeMeta{
		root_id:         p3
		alt_meta_id:     p2
		primary_meta_id: p1
		entry_count:     2
		generation:      6
		height:          2
	}
	write_meta_page(mut pg, p1, dup_meta)!
	write_meta_page(mut pg, p2, dup_meta)!
	mut bt_dup := open_bplus_tree(mut pg, p1, cfg)!
	defer {
		bt_dup.destroy()
	}
	pages_before_dup := pg.page_count()
	if _ := bt_dup.destroy_pages(mut pg) {
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}
	assert pg.page_count() == pages_before_dup
	assert pg.is_page_allocated(p4)
	assert pg.is_page_allocated(p3)

	// 6. Implicit pager sync failure during write_meta_page under .fsync_data must NOT roll back
	// the newly allocated root leaf page that the already-written meta page points to!
	mut pg_sync := pages.open_memory(pages.PagerConfig{
		page_size:    512
		max_pages:    16
		durability:   .fsync_data
		checksum:     .crc32c
		zero_on_free: true
	})!
	defer {
		pg_sync.destroy()
	}
	mut bt_sync := create_bplus_tree(mut pg_sync, cfg)!
	defer {
		bt_sync.destroy()
	}
	// Syncs during first put():
	// 1) allocate_page -> sync, 2) write leaf -> sync, 3) explicit pre-meta pager.sync(),
	// 4) write_meta_page -> implicit sync (FAULT HERE after meta bytes written!).
	pg_sync.set_fault(pages.FaultSpec{
		kind:      .io_sync_error
		lifetime:  .one_shot
		after_ops: 4
	})!
	if _ := bt_sync.put(mut pg_sync, k_low, k_low) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	pg_sync.clear_fault()
	// Original handle MUST be fenced against stale mutations/reads after indeterminate sync!
	if mut g_fenced := bt_sync.get(mut pg_sync, k_low) {
		g_fenced.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	if _ := bt_sync.put(mut pg_sync, k_low, k_low) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	// Reopening must find the intact meta + leaf (not freed by rollback!).
	mut bt_re := open_bplus_tree(mut pg_sync, bt_sync.meta_page_id(), cfg)!
	defer {
		bt_re.destroy()
	}
	mut gr := bt_re.get(mut pg_sync, k_low)!
	assert gr.is_found() && pages.equal_bytes(gr.value_view(), k_low)
	gr.destroy()

	// 7. Write fault on mirroring the inactive meta slot must return error and fence handle
	// so callers (like Store.checkpoint) never publish an un-mirrored tree.
	mut pg_mir := pages.open_memory(pages.PagerConfig{
		page_size:    512
		max_pages:    16
		durability:   .memory_only
		checksum:     .crc32c
		zero_on_free: true
	})!
	defer {
		pg_mir.destroy()
	}
	mut bt_mir := create_bplus_tree(mut pg_mir, cfg)!
	defer {
		bt_mir.destroy()
	}
	// Writes during first put(): 1) allocate_page, 2) write leaf, 3) write target_meta, 4) mirror other_meta (FAULT!).
	pg_mir.set_fault(pages.FaultSpec{
		kind:      .io_write_error
		lifetime:  .one_shot
		after_ops: 4
	})!
	if _ := bt_mir.put(mut pg_mir, k_low, k_low) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	pg_mir.clear_fault()
	if _ := bt_mir.put(mut pg_mir, k_low, k_low) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}

	// 8. Late torn_write (torn_bytes: 84 = 32B header + 52B meta payload onto already-zero-padded slot)
	// leaves a valid checksummed new meta page on disk; error handler MUST detect publication,
	// fence the handle, and preserve the referenced leaf so reopen recovers intact!
	mut pg_torn := pages.open_memory(pages.PagerConfig{
		page_size:    512
		max_pages:    16
		durability:   .memory_only
		checksum:     .crc32c
		zero_on_free: true
	})!
	defer {
		pg_torn.destroy()
	}
	mut bt_torn := create_bplus_tree(mut pg_torn, cfg)!
	defer {
		bt_torn.destroy()
	}
	// Writes during first put(): 1) allocate leaf, 2) write leaf, 3) write target_meta (TORN 84B!).
	pg_torn.set_fault(pages.FaultSpec{
		kind:       .torn_write
		lifetime:   .one_shot
		after_ops:  3
		torn_bytes: 84
	})!
	if _ := bt_torn.put(mut pg_torn, k_low, k_low) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	pg_torn.clear_fault()
	// Handle must be fenced, and fresh reopen must recover k_low intact (leaf NOT freed!).
	if _ := bt_torn.put(mut pg_torn, k_low, k_low) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	mut bt_torn_re := open_bplus_tree(mut pg_torn, bt_torn.meta_page_id(), cfg)!
	defer {
		bt_torn_re.destroy()
	}
	mut gt := bt_torn_re.get(mut pg_torn, k_low)!
	assert gt.is_found() && pages.equal_bytes(gt.value_view(), k_low)
	gt.destroy()

	// 9. Under .none_checksum, torn_write of 72 bytes (updates page_lsn + root_id but leaves
	// payload generation at 2) MUST be rejected by page_lsn != generation consistency check
	// so reopen falls back to intact gen-2 alt slot instead of dereferencing rolled-back root!
	mut pg_nc := pages.open_memory(pages.PagerConfig{
		page_size:    512
		max_pages:    16
		durability:   .memory_only
		checksum:     .none_checksum
		zero_on_free: true
	})!
	defer {
		pg_nc.destroy()
	}
	mut bt_nc := create_bplus_tree(mut pg_nc, cfg)!
	defer {
		bt_nc.destroy()
	}
	v_init := [u8(`v`), `1`]
	v_upd := [u8(`v`), `2`]
	defer {
		unsafe {
			v_init.free()
			v_upd.free()
		}
	}
	bt_nc.put(mut pg_nc, k_low, v_init)!
	// Writes during second put (gen 3 -> primary slot): 1) alloc leaf, 2) write leaf, 3) write primary meta (TORN 72B!).
	pg_nc.set_fault(pages.FaultSpec{
		kind:       .torn_write
		lifetime:   .one_shot
		after_ops:  3
		torn_bytes: 72
	})!
	if _ := bt_nc.put(mut pg_nc, k_low, v_upd) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	pg_nc.clear_fault()
	mut bt_nc_re := open_bplus_tree(mut pg_nc, bt_nc.meta_page_id(), cfg)!
	defer {
		bt_nc_re.destroy()
	}
	mut gnc := bt_nc_re.get(mut pg_nc, k_low)!
	assert gnc.is_found() && pages.equal_bytes(gnc.value_view(), v_init)
	gnc.destroy()

	// 10. Under .none_checksum, torn_write of 80 bytes during a height-1 -> height-2 root split
	// persists the new internal root_id + page_lsn + payload generation while leaving height == 1.
	// read_meta_slot MUST detect root kind (.index_internal) != expected (.index_leaf) so reopen
	// falls back cleanly to the intact height-1 generation!
	mut pg_sp := pages.open_memory(pages.PagerConfig{
		page_size:    512
		max_pages:    32
		durability:   .memory_only
		checksum:     .none_checksum
		zero_on_free: true
	})!
	defer {
		pg_sp.destroy()
	}
	sp_cfg := BPlusTreeConfig{
		max_key_bytes:   128
		max_value_bytes: 256
		max_entries:     64
	}
	mut bt_sp := create_bplus_tree(mut pg_sp, sp_cfg)!
	defer {
		bt_sp.destroy()
	}
	big_v := []u8{len: 200, cap: 200, init: u8(`x`)}
	k_sp1 := [u8(`a`), `1`]
	k_sp2 := [u8(`b`), `2`]
	k_sp3 := [u8(`c`), `3`]
	defer {
		unsafe {
			big_v.free()
			k_sp1.free()
			k_sp2.free()
			k_sp3.free()
		}
	}
	bt_sp.put(mut pg_sp, k_sp1, big_v)!
	bt_sp.put(mut pg_sp, k_sp2, big_v)!
	assert bt_sp.height() == 1
	// 3rd put splits leaf -> height 2: alloc+write left leaf(2), alloc+write right leaf(2),
	// alloc+write new internal root(2) = 6 writes; 7th write is write_meta_page (TORN 80B!).
	pg_sp.set_fault(pages.FaultSpec{
		kind:       .torn_write
		lifetime:   .one_shot
		after_ops:  7
		torn_bytes: 80
	})!
	if _ := bt_sp.put(mut pg_sp, k_sp3, big_v) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	pg_sp.clear_fault()
	mut bt_sp_re := open_bplus_tree(mut pg_sp, bt_sp.meta_page_id(), sp_cfg)!
	defer {
		bt_sp_re.destroy()
	}
	assert bt_sp_re.height() == 1
	mut gsp1 := bt_sp_re.get(mut pg_sp, k_sp1)!
	assert gsp1.is_found() && pages.equal_bytes(gsp1.value_view(), big_v)
	gsp1.destroy()
	mut gsp2 := bt_sp_re.get(mut pg_sp, k_sp2)!
	assert gsp2.is_found() && pages.equal_bytes(gsp2.value_view(), big_v)
	gsp2.destroy()

	// 11. Under .none_checksum, torn_write of 80 bytes during a height-2 -> height-3 root split
	// (240B keys in 512B pages) persists the new height-3 internal root while leaving height == 2.
	// Leftmost spine validation in read_meta_slot MUST detect internal node at depth 1 (leaf level)
	// so reopen falls back cleanly to the intact height-2 generation!
	mut pg_sp3 := pages.open_memory(pages.PagerConfig{
		page_size:    512
		max_pages:    32
		durability:   .memory_only
		checksum:     .none_checksum
		zero_on_free: true
	})!
	defer {
		pg_sp3.destroy()
	}
	sp3_cfg := BPlusTreeConfig{
		max_key_bytes:   300
		max_value_bytes: 32
		max_entries:     64
	}
	mut bt_sp3 := create_bplus_tree(mut pg_sp3, sp3_cfg)!
	defer {
		bt_sp3.destroy()
	}
	mut lk1 := []u8{len: 240, cap: 240, init: u8(`a`)}
	mut lk2 := []u8{len: 240, cap: 240, init: u8(`b`)}
	mut lk3 := []u8{len: 240, cap: 240, init: u8(`c`)}
	mut lk4 := []u8{len: 240, cap: 240, init: u8(`d`)}
	sv := [u8(`1`)]
	defer {
		unsafe {
			lk1.free()
			lk2.free()
			lk3.free()
			lk4.free()
			sv.free()
		}
	}
	bt_sp3.put(mut pg_sp3, lk1, sv)!
	bt_sp3.put(mut pg_sp3, lk2, sv)!
	assert bt_sp3.height() == 2
	// 3rd key splits leaf + splits height-2 internal root -> height 3:
	// alloc+write left leaf(2), right leaf(2), left internal(2), right internal(2), new root(2) = 10 writes;
	// 11th write is write_meta_page (TORN 80B!).
	pg_sp3.set_fault(pages.FaultSpec{
		kind:       .torn_write
		lifetime:   .one_shot
		after_ops:  11
		torn_bytes: 80
	})!
	if _ := bt_sp3.put(mut pg_sp3, lk3, sv) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	pg_sp3.clear_fault()
	mut bt_sp3_re := open_bplus_tree(mut pg_sp3, bt_sp3.meta_page_id(), sp3_cfg)!
	defer {
		bt_sp3_re.destroy()
	}
	assert bt_sp3_re.height() == 2
	mut glk1 := bt_sp3_re.get(mut pg_sp3, lk1)!
	assert glk1.is_found() && pages.equal_bytes(glk1.value_view(), sv)
	glk1.destroy()
	mut glk2 := bt_sp3_re.get(mut pg_sp3, lk2)!
	assert glk2.is_found() && pages.equal_bytes(glk2.value_view(), sv)
	glk2.destroy()
	// Confirm height-3 succeeds cleanly without fault.
	bt_sp3_re.put(mut pg_sp3, lk3, sv)!
	bt_sp3_re.put(mut pg_sp3, lk4, sv)!
	assert bt_sp3_re.height() == 3
}

fn test_manifest_and_lsst_reject_forged_flags_zero_ids_seq_overflow_and_next_tid_regression() ! {
	mcfg := ManifestConfig{
		durability:             .memory_only
		checksum:               .crc32c
		max_tables_per_version: 16
	}
	mcfg_nocrc := ManifestConfig{
		durability:             .memory_only
		checksum:               .none_checksum
		max_tables_per_version: 16
	}

	// 1. Manifest with unknown flag bits (0x80) must fail closed even with valid CRCs.
	mut raw_m := encode_manifest_bytes(ManifestVersion{
		version:       1
		next_table_id: 2
		tables:        []TableRef{}
	}, .crc32c)!
	defer {
		unsafe { raw_m.free() }
	}
	raw_m[6] |= u8(0x80)
	hcrc := pages.crc32c(raw_m[0..28])
	raw_m[28] = u8(hcrc & 0xff)
	raw_m[29] = u8((hcrc >> 8) & 0xff)
	raw_m[30] = u8((hcrc >> 16) & 0xff)
	raw_m[31] = u8((hcrc >> 24) & 0xff)
	pcrc := pages.crc32c(raw_m[0..raw_m.len - 4])
	raw_m[raw_m.len - 4] = u8(pcrc & 0xff)
	raw_m[raw_m.len - 3] = u8((pcrc >> 8) & 0xff)
	raw_m[raw_m.len - 2] = u8((pcrc >> 16) & 0xff)
	raw_m[raw_m.len - 1] = u8((pcrc >> 24) & 0xff)
	if mut bm := open_manifest_memory_from_bytes(raw_m, mcfg) {
		bm.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}

	// 2. Manifest with next_table_id == 0 must fail closed on decode.
	mut raw_zero_tid := encode_manifest_bytes(ManifestVersion{
		version:       1
		next_table_id: 0
		tables:        []TableRef{}
	}, .crc32c)!
	defer {
		unsafe { raw_zero_tid.free() }
	}
	if mut bm2 := open_manifest_memory_from_bytes(raw_zero_tid, mcfg) {
		bm2.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}

	// 3. Manifest with none_checksum and non-zero CRC must fail closed.
	mut raw_nocrc := encode_manifest_bytes(ManifestVersion{
		version:       1
		next_table_id: 2
		tables:        []TableRef{}
	}, .none_checksum)!
	defer {
		unsafe { raw_nocrc.free() }
	}
	raw_nocrc[28] = 0x01
	if mut bm3 := open_manifest_memory_from_bytes(raw_nocrc, mcfg_nocrc) {
		bm3.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}

	// 4. Manifest.publish regressing next_table_id must fail closed with err_invalid_manifest_ref.
	mut m := open_manifest_memory(mcfg)!
	defer {
		m.destroy()
	}
	v1 := ManifestVersion{
		version:       1
		next_table_id: 5
		tables:        []TableRef{}
	}
	m.publish(&v1, []u64{})!
	v2_reg := ManifestVersion{
		version:       2
		next_table_id: 3
		tables:        []TableRef{}
	}
	if _ := m.publish(&v2_reg, []u64{}) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_manifest_ref
		errors.destroy_error(err)
	}

	// 5. LSST with table_id == 0, ecount == 0, seq == 0, or seq == max_u64 must fail closed.
	empty_bloom := LsmBloomFilter{}
	k1 := [u8(`k`)]
	v_one := [u8(`v`)]
	defer {
		unsafe {
			k1.free()
			v_one.free()
		}
	}
	mut e_ok := [LsmEntry{
		key: k1
		seq: 1
		val: v_one
	}]
	mut e_seq0 := [LsmEntry{
		key: k1
		seq: 0
		val: v_one
	}]
	mut e_seqmax := [LsmEntry{
		key: k1
		seq: max_u64
		val: v_one
	}]
	defer {
		unsafe {
			e_ok.free()
			e_seq0.free()
			e_seqmax.free()
		}
	}

	raw_tid0 := encode_lsst_bytes_with_bloom(0, 0, e_ok, &empty_bloom, .crc32c)!
	defer {
		unsafe { raw_tid0.free() }
	}
	if mut r := decode_lsst_bytes(raw_tid0, .crc32c) {
		r.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}

	raw_empty := encode_lsst_bytes_with_bloom(1, 0, []LsmEntry{}, &empty_bloom, .crc32c)!
	defer {
		unsafe { raw_empty.free() }
	}
	if mut r := decode_lsst_bytes(raw_empty, .crc32c) {
		r.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}

	raw_s0 := encode_lsst_bytes_with_bloom(1, 0, e_seq0, &empty_bloom, .crc32c)!
	defer {
		unsafe { raw_s0.free() }
	}
	if mut r := decode_lsst_bytes(raw_s0, .crc32c) {
		r.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}

	raw_smax := encode_lsst_bytes_with_bloom(1, 0, e_seqmax, &empty_bloom, .crc32c)!
	defer {
		unsafe { raw_smax.free() }
	}
	if mut r := decode_lsst_bytes(raw_smax, .crc32c) {
		r.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}

	// 6. LsmTree sequence exhaustion must fail atomically BEFORE auto-flushing memtable.
	mut lsm_lim := open_lsm_memory(LsmConfig{
		memtable_max_entries: 1
		memtable_max_bytes:   1024
		max_key_bytes:        64
		max_value_bytes:      128
		max_levels:           4
		max_snapshots:        4
		durability:           .memory_only
		checksum:             .crc32c
	})!
	defer {
		lsm_lim.destroy()
	}
	lsm_lim.put(k1, v_one)!
	assert lsm_lim.run_count() == 0
	ver_before := lsm_lim.manifest.current_version()
	lsm_lim.next_seq = max_u64
	if _ := lsm_lim.put(k1, v_one) {
		assert false
	} else {
		assert errors.code_of(err) == err_budget_exceeded
		errors.destroy_error(err)
	}
	assert lsm_lim.run_count() == 0
	assert lsm_lim.manifest.current_version() == ver_before
}
