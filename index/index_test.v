module index

import base.errors
import base.resources
import collections.hash
import os
import storage.pages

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
