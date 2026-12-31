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

	$if !windows {
		link_path := join_path_owned(tmp_dir, 'MANIFEST.link')
		defer {
			idx_remove_file(link_path)
			unsafe { link_path.free() }
		}
		os.symlink('MANIFEST', link_path)!
		if _ := idx_write_file_sync(link_path, []u8{}, .buffered_write) {
			assert false
		} else {
			assert errors.code_of(err) == err_io_failed
			errors.destroy_error(err)
		}
		if mut linked := open_manifest_file(link_path, fcfg) {
			linked.destroy()
			assert false
		} else {
			assert errors.code_of(err) == err_io_failed
			errors.destroy_error(err)
		}
		mut original := open_manifest_file(mpath, fcfg)!
		defer {
			original.destroy()
		}
		assert original.current_version() == 1
	}
}

fn test_manifest_fsync_full_publish_through_symlinked_directory() ! {
	$if !windows {
		dir := '.build/test_manifest_fsync_full_${os.getpid()}'
		link := '${dir}/linked'
		path := '${link}/MANIFEST'
		idx_ensure_dir(dir)!
		defer {
			idx_remove_file(path)
			idx_remove_file(link)
			os.rmdir(dir) or { errors.destroy_error(err) }
			unsafe {
				path.free()
				link.free()
				dir.free()
			}
		}
		os.symlink('.', link)!
		cfg := ManifestConfig{
			durability:             .fsync_full
			checksum:               .crc32c
			max_tables_per_version: 4
		}
		{
			mut manifest := open_manifest_file(path, cfg)!
			defer {
				manifest.destroy()
			}
			ver := ManifestVersion{
				version:       1
				next_table_id: 2
			}
			manifest.publish(&ver, []u64{})!
		}
		mut reopened := open_manifest_file(path, cfg)!
		defer {
			reopened.destroy()
		}
		assert reopened.current_version() == 1
	}
}

fn test_manifest_failed_replace_cleans_staged_file() ! {
	path := '.build/test_manifest_failed_replace'
	idx_ensure_dir(path)!
	defer {
		os.rmdir(path) or { panic(err) }
	}
	raw := bytes_of('staged')
	defer {
		unsafe { raw.free() }
	}
	mut outcome := AtomicReplaceState{}
	if _ := write_and_replace_manifest(path, raw, .fsync_full, mut outcome) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	assert !outcome.post_rename
	assert_file_absent('.build/test_manifest_failed_replace.tmp')
}

fn test_lsm_fsync_reopen_sweeps_orphans_only_after_validating_live_tables() ! {
	parent := '.build/test_lsm_full_recovery'
	dir := '.build/test_lsm_full_recovery/nested'
	live := '.build/test_lsm_full_recovery/nested/sst_1.lsst'
	orphan := '.build/test_lsm_full_recovery/nested/sst_2.lsst'
	staged := '.build/test_lsm_full_recovery/nested/MANIFEST.tmp'
	lookalikes := [
		'.build/test_lsm_full_recovery/nested/sst_x.lsst',
		'.build/test_lsm_full_recovery/nested/sst_2.lsst.bak',
		'.build/test_lsm_full_recovery/nested/sst_18446744073709551616.lsst',
	]!
	defer {
		for path in lookalikes {
			idx_remove_file(path)
		}
		idx_remove_file(live)
		idx_remove_file(orphan)
		idx_remove_file(staged)
		idx_remove_file('.build/test_lsm_full_recovery/nested/MANIFEST')
		idx_remove_file('.build/test_lsm_full_recovery/nested/lsm.lock')
		os.rmdir(dir) or { errors.destroy_error(err) }
		os.rmdir(parent) or { errors.destroy_error(err) }
	}
	cfg := LsmConfig{ ...make_dir_lsm_cfg(8, 4096, 2), durability: .fsync_full }
	key := bytes_of('key')
	val := bytes_of('value')
	defer {
		unsafe {
			key.free()
			val.free()
		}
	}
	{
		mut tree := open_lsm_dir(dir, cfg)!
		defer {
			tree.destroy()
		}
		tree.put(key, val)!
		assert tree.flush_memtable()! == 1
		tree.close()!
	}
	raw := idx_read_entire_file(live)!
	defer {
		unsafe { raw.free() }
	}
	idx_write_new_file_sync(orphan, raw, .fsync_full)!
	idx_write_new_file_sync(staged, val, .fsync_full)!
	for path in lookalikes {
		idx_write_new_file_sync(path, val, .fsync_full)!
	}
	idx_write_file_sync(live, raw[..raw.len - 1], .fsync_full)!
	if mut rejected := open_lsm_dir(dir, cfg) {
		rejected.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}
	assert os.exists(orphan) && os.exists(staged)

	idx_write_file_sync(live, raw, .fsync_full)!
	mut reopened := open_lsm_dir(dir, cfg)!
	defer {
		reopened.destroy()
	}
	assert_file_absent(orphan)
	assert_file_absent(staged)
	for path in lookalikes {
		assert os.exists(path)
	}
	mut result := reopened.get(key)!
	defer {
		result.destroy()
	}
	assert result.is_found() && result.value_view() == val
	assert os.exists(live)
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
	// Duplicate sibling leaf pointer [p4, p4] must also fail closed during RangeCursor scan!
	mut cur_dup := bt_dup.range(mut pg, unbounded_bound(), unbounded_bound())!
	defer {
		cur_dup.destroy()
	}
	mut edup0, okdup0 := cur_dup.next(mut pg)!
	assert okdup0
	edup0.destroy()
	if mut edup1, _ := cur_dup.next(mut pg) {
		edup1.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}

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

fn make_seq_key4(i int) []u8 {
	mut k := []u8{len: 4, cap: 4}
	k[0] = `k`
	k[1] = u8(`0` + ((i / 100) % 10))
	k[2] = u8(`0` + ((i / 10) % 10))
	k[3] = u8(`0` + (i % 10))
	return k
}

fn make_seq_val48(i int) []u8 {
	mut v := []u8{len: 48, cap: 48}
	for j in 0 .. 48 {
		v[j] = u8(`a` + ((i + j) % 26))
	}
	return v
}

fn test_btree_range_cursor_cached_meta_fail_closed_and_read_amortization() ! {
	cfg := BPlusTreeConfig{
		max_key_bytes:   64
		max_value_bytes: 128
		max_entries:     500
	}

	// 1. Read amortization on height >= 3 tree (200 keys with 48B values on 512B pages):
	//    must yield all keys in exact order with O(1) amortized reads (strictly < N).
	mut pg := make_mem_pager(512, 256)!
	defer {
		pg.destroy()
	}
	mut bt := create_bplus_tree(mut pg, cfg)!
	defer {
		bt.destroy()
	}
	n := 200
	for i in 0 .. n {
		k := make_seq_key4(i)
		v := make_seq_val48(i)
		bt.insert(mut pg, k, v)!
		unsafe {
			k.free()
			v.free()
		}
	}
	assert bt.height() >= 3

	reads_before := pg.stats().reads
	mut cur := bt.range(mut pg, unbounded_bound(), unbounded_bound())!
	mut seen := 0
	for {
		mut e, ok := cur.next(mut pg)!
		if !ok {
			break
		}
		ek := make_seq_key4(seen)
		ev := make_seq_val48(seen)
		assert pages.equal_bytes(e.key_view(), ek)
		assert pages.equal_bytes(e.value_view(), ev)
		unsafe {
			ek.free()
			ev.free()
		}
		e.destroy()
		seen++
	}
	cur.destroy()
	reads_after := pg.stats().reads
	assert seen == n
	assert reads_after - reads_before < u64(n)

	// 2. Mid-leaf mutation via same handle AND via a second open_bplus_tree handle
	//    must fail closed IMMEDIATELY with err_cursor_invalidated (and stay invalidated on retry).
	mut cur_mut := bt.range(mut pg, unbounded_bound(), unbounded_bound())!
	defer {
		cur_mut.destroy()
	}
	mut e0, ok0 := cur_mut.next(mut pg)!
	assert ok0
	e0.destroy()

	mut bt_other := open_bplus_tree(mut pg, bt.meta_page_id(), cfg)!
	defer {
		bt_other.destroy()
	}
	k_mut := bytes_of('k999')
	v_mut := bytes_of('mutated_via_other_handle')
	defer {
		unsafe {
			k_mut.free()
			v_mut.free()
		}
	}
	bt_other.put(mut pg, k_mut, v_mut)!

	if mut bad_e, _ := cur_mut.next(mut pg) {
		bad_e.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_cursor_invalidated
		errors.destroy_error(err)
	}
	// Retry after failure must remain fail-closed (never cache failed check).
	if mut bad_e2, _ := cur_mut.next(mut pg) {
		bad_e2.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_cursor_invalidated
		errors.destroy_error(err)
	}

	// 3. Sibling BPlusTree mutation on shared Pager invalidates cache, re-verifies full spine,
	//    re-arms cache, and finishes scanning bt1 cleanly with exact parity.
	mut bt_sib := create_bplus_tree(mut pg, cfg)!
	defer {
		bt_sib.destroy()
	}
	mut bt_sync_cur := open_bplus_tree(mut pg, bt.meta_page_id(), cfg)!
	defer {
		bt_sync_cur.destroy()
	}
	mut cur_sib := bt_sync_cur.range(mut pg, unbounded_bound(), unbounded_bound())!
	defer {
		cur_sib.destroy()
	}
	mut e_sib0, ok_sib0 := cur_sib.next(mut pg)!
	assert ok_sib0
	e_sib0.destroy()
	bt_sib.insert(mut pg, k_mut, v_mut)!
	mut sib_rem := 0
	for {
		mut e_rem, ok_rem := cur_sib.next(mut pg)!
		if !ok_rem {
			break
		}
		e_rem.destroy()
		sib_rem++
	}
	assert sib_rem == n

	// 4. Mid-leaf Pager.set_fault(.io_read_error and sticky .corrupt_byte) triggers immediately.
	mut cur_flt := bt_sync_cur.range(mut pg, unbounded_bound(), unbounded_bound())!
	defer {
		cur_flt.destroy()
	}
	mut ef0, okf0 := cur_flt.next(mut pg)!
	assert okf0
	ef0.destroy()

	pg.set_fault(pages.FaultSpec{
		kind:      .io_read_error
		lifetime:  .one_shot
		after_ops: 1
	})!
	if mut ef1, _ := cur_flt.next(mut pg) {
		ef1.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	pg.clear_fault()

	pg.set_fault(pages.FaultSpec{
		kind:           .corrupt_byte
		lifetime:       .sticky
		after_ops:      1
		corrupt_offset: 32
		corrupt_mask:   0xff
	})!
	if mut ef2, _ := cur_flt.next(mut pg) {
		ef2.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}
	pg.clear_fault()
	// After clearing transient read fault, cursor can still make forward progress.
	mut ef3, okf3 := cur_flt.next(mut pg)!
	assert okf3
	ef3.destroy()

	// 5. Mid-leaf destroy_pages AND ABA reallocation (same meta_id/alt_meta_id + same generation).
	mut pg_aba := make_mem_pager(512, 32)!
	defer {
		pg_aba.destroy()
	}
	mut bt_a := create_bplus_tree(mut pg_aba, cfg)!
	ka1 := bytes_of('a1')
	ka2 := bytes_of('a2')
	kb1 := bytes_of('b1')
	kb2 := bytes_of('b2')
	va := bytes_of('val_a')
	vb := bytes_of('val_b')
	defer {
		unsafe {
			ka1.free()
			ka2.free()
			kb1.free()
			kb2.free()
			va.free()
			vb.free()
		}
	}
	bt_a.insert(mut pg_aba, ka1, va)!
	bt_a.insert(mut pg_aba, ka2, va)!
	orig_meta := bt_a.meta_page_id()
	orig_gen := bt_a.generation()

	mut cur_des := bt_a.range(mut pg_aba, unbounded_bound(), unbounded_bound())!
	defer {
		cur_des.destroy()
	}
	mut ed0, okd0 := cur_des.next(mut pg_aba)!
	assert okd0
	ed0.destroy()

	mut cur_aba := bt_a.range(mut pg_aba, unbounded_bound(), unbounded_bound())!
	defer {
		cur_aba.destroy()
	}
	mut ea0, oka0 := cur_aba.next(mut pg_aba)!
	assert oka0
	ea0.destroy()

	bt_a.destroy_pages(mut pg_aba)!
	// Freed meta pages -> err_corrupt_index.
	if mut ed1, _ := cur_des.next(mut pg_aba) {
		ed1.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}

	// Reallocate identical meta slots and advance to identical generation -> ABA caught via alloc_gen!
	mut bt_b := create_bplus_tree(mut pg_aba, cfg)!
	defer {
		bt_b.destroy()
	}
	bt_b.insert(mut pg_aba, kb1, vb)!
	bt_b.insert(mut pg_aba, kb2, vb)!
	assert bt_b.meta_page_id() == orig_meta
	assert bt_b.generation() == orig_gen
	if mut ea1, _ := cur_aba.next(mut pg_aba) {
		ea1.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_cursor_invalidated
		errors.destroy_error(err)
	}

	// 6. Mid-leaf direct Pager.write_page forgery (same generation, altered entry_count)
	//    and mid-leaf Pager.close() fail closed immediately.
	mut cur_fg := bt_b.range(mut pg_aba, unbounded_bound(), unbounded_bound())!
	defer {
		cur_fg.destroy()
	}
	mut efg0, okfg0 := cur_fg.next(mut pg_aba)!
	assert okfg0
	efg0.destroy()

	forged := BTreeMeta{
		root_id:         bt_b.root_page_id()
		alt_meta_id:     bt_b.alt_meta_id
		primary_meta_id: bt_b.meta_id
		entry_count:     bt_b.len() + 1
		generation:      bt_b.generation()
		height:          bt_b.height()
	}
	write_meta_page(mut pg_aba, bt_b.meta_id, forged)!
	write_meta_page(mut pg_aba, bt_b.alt_meta_id, forged)!
	if mut efg1, _ := cur_fg.next(mut pg_aba) {
		efg1.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}

	mut pg_cl := make_mem_pager(512, 16)!
	defer {
		pg_cl.destroy()
	}
	mut bt_cl := create_bplus_tree(mut pg_cl, cfg)!
	defer {
		bt_cl.destroy()
	}
	bt_cl.insert(mut pg_cl, ka1, va)!
	bt_cl.insert(mut pg_cl, ka2, va)!
	mut cur_cl := bt_cl.range(mut pg_cl, unbounded_bound(), unbounded_bound())!
	defer {
		cur_cl.destroy()
	}
	mut ecl0, okcl0 := cur_cl.next(mut pg_cl)!
	assert okcl0
	ecl0.destroy()
	pg_cl.close()!
	if mut ecl1, _ := cur_cl.next(mut pg_cl) {
		ecl1.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_closed
		errors.destroy_error(err)
	}

	// 7. Mid-scan .none_checksum torn-split 80B (rejected -> fallback intact) and 84B (published -> invalidated).
	mut pg_ts := pages.open_memory(pages.PagerConfig{
		page_size:    512
		max_pages:    32
		durability:   .memory_only
		checksum:     .none_checksum
		zero_on_free: true
	})!
	defer {
		pg_ts.destroy()
	}
	ts_cfg := BPlusTreeConfig{
		max_key_bytes:   300
		max_value_bytes: 32
		max_entries:     64
	}
	mut bt_ts := create_bplus_tree(mut pg_ts, ts_cfg)!
	defer {
		bt_ts.destroy()
	}
	mut tk1 := []u8{len: 240, cap: 240, init: u8(`a`)}
	mut tk2 := []u8{len: 240, cap: 240, init: u8(`b`)}
	mut tk3 := []u8{len: 240, cap: 240, init: u8(`c`)}
	tsv := [u8(`1`)]
	defer {
		unsafe {
			tk1.free()
			tk2.free()
			tk3.free()
			tsv.free()
		}
	}
	bt_ts.put(mut pg_ts, tk1, tsv)!
	bt_ts.put(mut pg_ts, tk2, tsv)!
	assert bt_ts.height() == 2

	mut cur_ts80 := bt_ts.range(mut pg_ts, unbounded_bound(), unbounded_bound())!
	defer {
		cur_ts80.destroy()
	}
	mut ets0, okts0 := cur_ts80.next(mut pg_ts)!
	assert okts0 && pages.equal_bytes(ets0.key_view(), tk1)
	ets0.destroy()

	// 80B torn write during height-2 -> height-3 root split leaves torn slot; cursor must reject
	// torn slot via spine check, fall back to intact gen, and yield tk2 cleanly.
	pg_ts.set_fault(pages.FaultSpec{
		kind:       .torn_write
		lifetime:   .one_shot
		after_ops:  11
		torn_bytes: 80
	})!
	if _ := bt_ts.put(mut pg_ts, tk3, tsv) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	pg_ts.clear_fault()
	mut ets1, okts1 := cur_ts80.next(mut pg_ts)!
	assert okts1 && pages.equal_bytes(ets1.key_view(), tk2)
	ets1.destroy()
	mut ets2, okts2 := cur_ts80.next(mut pg_ts)!
	assert !okts2
	ets2.destroy()

	// 84B late torn write publishes new gen validly and fences bt_ts; active cursor MUST see err_cursor_invalidated!
	mut cur_ts84 := bt_ts.range(mut pg_ts, unbounded_bound(), unbounded_bound())!
	defer {
		cur_ts84.destroy()
	}
	mut e84_0, ok84_0 := cur_ts84.next(mut pg_ts)!
	assert ok84_0
	e84_0.destroy()
	pg_ts.set_fault(pages.FaultSpec{
		kind:       .torn_write
		lifetime:   .one_shot
		after_ops:  11
		torn_bytes: 84
	})!
	if _ := bt_ts.put(mut pg_ts, tk3, tsv) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	pg_ts.clear_fault()
	if mut e84_1, _ := cur_ts84.next(mut pg_ts) {
		e84_1.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_cursor_invalidated
		errors.destroy_error(err)
	}

	// 8. File-backed Pager: clean amortized read bound, exact first-leaf-boundary detection of
	//    external CoW publication (including pages outside local free_map), external meta
	//    corruption, and broken-spine newer slot fallback.
	tmp_dir := '.build/test_idx_cur_file_${os.getpid()}'
	idx_ensure_dir(tmp_dir)!
	fpath := join_path_owned(tmp_dir, 'btree.pages')
	defer {
		idx_remove_file(fpath)
		unsafe { fpath.free() }
		os.rmdir(tmp_dir) or { errors.destroy_error(err) }
		unsafe { tmp_dir.free() }
	}
	fcfg := pages.PagerConfig{
		page_size:    512
		max_pages:    128
		durability:   .buffered_write
		checksum:     .crc32c
		zero_on_free: true
	}
	mut fpg := pages.open_file(fpath, fcfg)!
	defer {
		fpg.destroy()
	}
	mut fbt := create_bplus_tree(mut fpg, cfg)!
	defer {
		fbt.destroy()
	}
	fn_count := 40
	for i in 0 .. fn_count {
		k := make_seq_key4(i)
		v := make_seq_val48(i)
		fbt.insert(mut fpg, k, v)!
		unsafe {
			k.free()
			v.free()
		}
	}
	assert fbt.height() >= 2

	// 8a-0. Clean file-backed full ordered scan: assert amortized read bound (< 3 * N).
	f_reads_before := fpg.stats().reads
	mut fcur_clean := fbt.range(mut fpg, unbounded_bound(), unbounded_bound())!
	mut f_seen := 0
	for {
		mut fe, okfe := fcur_clean.next(mut fpg)!
		if !okfe {
			break
		}
		ek := make_seq_key4(f_seen)
		ev := make_seq_val48(f_seen)
		assert pages.equal_bytes(fe.key_view(), ek)
		assert pages.equal_bytes(fe.value_view(), ev)
		unsafe {
			ek.free()
			ev.free()
		}
		fe.destroy()
		f_seen++
	}
	fcur_clean.destroy()
	f_reads_after := fpg.stats().reads
	assert f_seen == fn_count
	assert f_reads_after - f_reads_before < u64(fn_count * 3)

	// 8a-1. File-backed broken-spine newer alt slot on disk (height=1 pointing to internal root):
	//       cursor rejects broken slot and finishes full ordered scan on certified primary slot.
	mut fcur_torn_alt := fbt.range(mut fpg, unbounded_bound(), unbounded_bound())!
	defer {
		fcur_torn_alt.destroy()
	}
	mut fta0, okfta0 := fcur_torn_alt.next(mut fpg)!
	assert okfta0
	fta0.destroy()

	mut fpg_torn_alt := pages.open_file(fpath, fcfg)!
	broken_alt := BTreeMeta{
		root_id:         fbt.root_page_id()
		alt_meta_id:     fbt.alt_meta_id
		primary_meta_id: fbt.meta_id
		entry_count:     fbt.len() + 1
		generation:      fbt.generation() + 1
		height:          1
	}
	write_meta_page(mut fpg_torn_alt, fbt.alt_meta_id, broken_alt)!
	fpg_torn_alt.close()!
	fpg_torn_alt.destroy()

	mut fta_rem := 0
	for {
		mut fe, okfe := fcur_torn_alt.next(mut fpg)!
		if !okfe {
			break
		}
		fe.destroy()
		fta_rem++
	}
	assert fta_rem == fn_count - 1

	// Restore alt_meta_id mirror cleanly before next subcase.
	mut fpg_heal := pages.open_file(fpath, fcfg)!
	orig_fmeta := BTreeMeta{
		root_id:         fbt.root_page_id()
		alt_meta_id:     fbt.alt_meta_id
		primary_meta_id: fbt.meta_id
		entry_count:     fbt.len()
		generation:      fbt.generation()
		height:          fbt.height()
	}
	write_meta_page(mut fpg_heal, fbt.alt_meta_id, orig_fmeta)!
	fpg_heal.close()!
	fpg_heal.destroy()

	// 8a-2. External real CoW publication via a second Pager (allocating NEW CoW pages outside
	//       fpg's local free_map, updating ONLY alt_meta_id while primary still matches cert) ->
	//       MUST fail closed at the EXACT first leaf transition with err_cursor_invalidated!
	mut fcur_ext := fbt.range(mut fpg, unbounded_bound(), unbounded_bound())!
	defer {
		fcur_ext.destroy()
	}
	leaf0_len := fcur_ext.leaf_entries.len
	assert leaf0_len >= 2
	mut fe0, okfe0 := fcur_ext.next(mut fpg)!
	assert okfe0
	fe0.destroy()

	mut fpg_ext := pages.open_file(fpath, fcfg)!
	mut fbt_ext := open_bplus_tree(mut fpg_ext, fbt.meta_page_id(), cfg)!
	fbt_ext.put(mut fpg_ext, k_mut, v_mut)!
	// Restore primary slot to old certified meta so ONLY alt slot carries the unallocated new root!
	write_meta_page(mut fpg_ext, fbt.meta_id, orig_fmeta)!
	fbt_ext.destroy()
	fpg_ext.close()!
	fpg_ext.destroy()

	// Drain remaining in-leaf entries of leaf 0 (exact count: leaf0_len - 1).
	for _ in 1 .. leaf0_len {
		mut fe, okfe := fcur_ext.next(mut fpg)!
		assert okfe
		fe.destroy()
	}
	// Very first leaf transition MUST fail closed immediately with err_cursor_invalidated!
	if mut fe_bad, _ := fcur_ext.next(mut fpg) {
		fe_bad.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_cursor_invalidated
		errors.destroy_error(err)
	}

	// 8a-3. Same external unallocated single-slot CoW publication with an in-process epoch bump
	//       (pg.clear_fault()) right before the leaf boundary -> slow path MUST ALSO fail closed
	//       with err_cursor_invalidated instead of skipping fail_on_unallocated_newer!
	mut fpg_m1 := pages.open_file(fpath, fcfg)!
	defer {
		fpg_m1.destroy()
	}
	// Restore file cleanly to fbt's committed state first by copying from fbt_ext's current tree.
	mut fbt_m1 := open_bplus_tree(mut fpg_m1, fbt.meta_page_id(), cfg)!
	defer {
		fbt_m1.destroy()
	}
	orig_m1_meta := BTreeMeta{
		root_id:         fbt_m1.root_page_id()
		alt_meta_id:     fbt_m1.alt_meta_id
		primary_meta_id: fbt_m1.meta_id
		entry_count:     fbt_m1.len()
		generation:      fbt_m1.generation()
		height:          fbt_m1.height()
	}
	write_meta_page(mut fpg_m1, fbt_m1.meta_id, orig_m1_meta)!
	write_meta_page(mut fpg_m1, fbt_m1.alt_meta_id, orig_m1_meta)!
	mut fcur_m1 := fbt_m1.range(mut fpg_m1, unbounded_bound(), unbounded_bound())!
	defer {
		fcur_m1.destroy()
	}
	m1_leaf0_len := fcur_m1.leaf_entries.len
	assert m1_leaf0_len >= 2
	for _ in 0 .. m1_leaf0_len {
		mut fm, okfm := fcur_m1.next(mut fpg_m1)!
		assert okfm
		fm.destroy()
	}
	k_m1_ext := bytes_of('zzzz')
	defer {
		unsafe { k_m1_ext.free() }
	}
	mut fpg_m1_ext := pages.open_file(fpath, fcfg)!
	mut fbt_m1_ext := open_bplus_tree(mut fpg_m1_ext, fbt_m1.meta_page_id(), cfg)!
	fbt_m1_ext.put(mut fpg_m1_ext, k_m1_ext, v_mut)!
	write_meta_page(mut fpg_m1_ext, fbt_m1.meta_id, orig_m1_meta)!
	fbt_m1_ext.destroy()
	fpg_m1_ext.close()!
	fpg_m1_ext.destroy()
	// Bump write_epoch on fpg_m1 so next() takes the slow path right at the leaf boundary!
	fpg_m1.clear_fault()
	if mut fm_bad, _ := fcur_m1.next(mut fpg_m1) {
		fm_bad.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_cursor_invalidated
		errors.destroy_error(err)
	}

	// 8a-4 (H1 symmetric + L1 certified path): External unallocated CoW root in PRIMARY slot A
	//       while alt slot B retains old certified meta:
	//       (a) WITHOUT epoch bump (certified slot-B path at first leaf transition) MUST fail
	//           closed with err_cursor_invalidated!
	//       (b) WITH epoch bump (non-certified slot-B slow path) MUST ALSO fail closed!
	mut fpg_h1c := pages.open_file(fpath, fcfg)!
	defer {
		fpg_h1c.destroy()
	}
	mut fbt_h1c := open_bplus_tree(mut fpg_h1c, fbt.meta_page_id(), cfg)!
	defer {
		fbt_h1c.destroy()
	}
	orig_h1c_meta := BTreeMeta{
		root_id:         fbt_h1c.root_page_id()
		alt_meta_id:     fbt_h1c.alt_meta_id
		primary_meta_id: fbt_h1c.meta_id
		entry_count:     fbt_h1c.len()
		generation:      fbt_h1c.generation()
		height:          fbt_h1c.height()
	}
	write_meta_page(mut fpg_h1c, fbt_h1c.meta_id, orig_h1c_meta)!
	write_meta_page(mut fpg_h1c, fbt_h1c.alt_meta_id, orig_h1c_meta)!
	mut fcur_h1c := fbt_h1c.range(mut fpg_h1c, unbounded_bound(), unbounded_bound())!
	defer {
		fcur_h1c.destroy()
	}
	h1c_leaf0_len := fcur_h1c.leaf_entries.len
	assert h1c_leaf0_len >= 2
	for _ in 0 .. h1c_leaf0_len {
		mut fh, okfh := fcur_h1c.next(mut fpg_h1c)!
		assert okfh
		fh.destroy()
	}
	k_h1c_ext := bytes_of('zzzx')
	defer {
		unsafe { k_h1c_ext.free() }
	}
	mut fpg_h1c_ext := pages.open_file(fpath, fcfg)!
	mut fbt_h1c_ext := open_bplus_tree(mut fpg_h1c_ext, fbt_h1c.meta_page_id(), cfg)!
	fbt_h1c_ext.put(mut fpg_h1c_ext, k_h1c_ext, v_mut)!
	write_meta_page(mut fpg_h1c_ext, fbt_h1c.alt_meta_id, orig_h1c_meta)!
	fbt_h1c_ext.destroy()
	fpg_h1c_ext.close()!
	fpg_h1c_ext.destroy()
	// No epoch bump on fpg_h1c -> hits certified slot B guard at leaf boundary!
	if mut fh1c_bad, _ := fcur_h1c.next(mut fpg_h1c) {
		fh1c_bad.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_cursor_invalidated
		errors.destroy_error(err)
	}

	// 8a-4b: Same scenario WITH epoch bump -> hits non-certified slow-path slot B guard!
	mut fpg_h1 := pages.open_file(fpath, fcfg)!
	defer {
		fpg_h1.destroy()
	}
	mut fbt_h1 := open_bplus_tree(mut fpg_h1, fbt.meta_page_id(), cfg)!
	defer {
		fbt_h1.destroy()
	}
	orig_h1_meta := BTreeMeta{
		root_id:         fbt_h1.root_page_id()
		alt_meta_id:     fbt_h1.alt_meta_id
		primary_meta_id: fbt_h1.meta_id
		entry_count:     fbt_h1.len()
		generation:      fbt_h1.generation()
		height:          fbt_h1.height()
	}
	write_meta_page(mut fpg_h1, fbt_h1.meta_id, orig_h1_meta)!
	write_meta_page(mut fpg_h1, fbt_h1.alt_meta_id, orig_h1_meta)!
	mut fcur_h1 := fbt_h1.range(mut fpg_h1, unbounded_bound(), unbounded_bound())!
	defer {
		fcur_h1.destroy()
	}
	mut fh1_0, okfh1_0 := fcur_h1.next(mut fpg_h1)!
	assert okfh1_0
	fh1_0.destroy()

	k_h1_ext := bytes_of('zzzy')
	defer {
		unsafe { k_h1_ext.free() }
	}
	mut fpg_h1_ext := pages.open_file(fpath, fcfg)!
	mut fbt_h1_ext := open_bplus_tree(mut fpg_h1_ext, fbt_h1.meta_page_id(), cfg)!
	fbt_h1_ext.put(mut fpg_h1_ext, k_h1_ext, v_mut)!
	// Keep newer unallocated root ONLY in primary slot A; restore alt slot B to old meta!
	write_meta_page(mut fpg_h1_ext, fbt_h1.alt_meta_id, orig_h1_meta)!
	fbt_h1_ext.destroy()
	fpg_h1_ext.close()!
	fpg_h1_ext.destroy()

	fpg_h1.clear_fault()
	if mut fh1_bad, _ := fcur_h1.next(mut fpg_h1) {
		fh1_bad.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_cursor_invalidated
		errors.destroy_error(err)
	}

	// 8a-5 (H2 & H4): Calling bt.range() OR open_bplus_tree() on stale fpg_h1 AFTER external
	//       single-slot publication outside local bitmap MUST fail closed with err_cursor_invalidated!
	if mut fcur_h2 := fbt_h1.range(mut fpg_h1, unbounded_bound(), unbounded_bound()) {
		fcur_h2.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_cursor_invalidated
		errors.destroy_error(err)
	}
	if mut fbt_h4 := open_bplus_tree(mut fpg_h1, fbt_h1.meta_page_id(), cfg) {
		fbt_h4.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_cursor_invalidated
		errors.destroy_error(err)
	}

	// 8a-6 (Rev M1): Crash-recovered .buffered_write file image with one slot holding dead gen G+1
	//       whose CoW spine pages never reached disk (zeroed/unallocated) -> open_bplus_tree
	//       recovers at G AND read-only range() + full next() scan MUST succeed at G!
	fpath_crash := join_path_owned(tmp_dir, 'btree_crash.pages')
	defer {
		idx_remove_file(fpath_crash)
		unsafe { fpath_crash.free() }
	}
	mut fpg_c0 := pages.open_file(fpath_crash, fcfg)!
	mut fbt_c0 := create_bplus_tree(mut fpg_c0, cfg)!
	for i in 0 .. 20 {
		k := make_seq_key4(i)
		v := make_seq_val48(i)
		fbt_c0.insert(mut fpg_c0, k, v)!
		unsafe {
			k.free()
			v.free()
		}
	}
	c0_meta_id := fbt_c0.meta_page_id()
	c0_alt_id := fbt_c0.alt_meta_id
	c0_gen := fbt_c0.generation()
	// Write a crash-dead G+1 meta in alt_meta_id pointing at an unallocated PageId (e.g. 99).
	dead_unalloc_pid := pages.new_page_id(99)!
	dead_meta := BTreeMeta{
		root_id:         dead_unalloc_pid
		alt_meta_id:     c0_alt_id
		primary_meta_id: c0_meta_id
		entry_count:     21
		generation:      c0_gen + 1
		height:          fbt_c0.height()
	}
	write_meta_page(mut fpg_c0, c0_alt_id, dead_meta)!
	fbt_c0.destroy()
	fpg_c0.close()!
	fpg_c0.destroy()

	mut fpg_cr := pages.open_file(fpath_crash, fcfg)!
	defer {
		fpg_cr.destroy()
	}
	mut fbt_cr := open_bplus_tree(mut fpg_cr, c0_meta_id, cfg)!
	defer {
		fbt_cr.destroy()
	}
	assert fbt_cr.generation() == c0_gen
	mut fcur_cr := fbt_cr.range(mut fpg_cr, unbounded_bound(), unbounded_bound())!
	defer {
		fcur_cr.destroy()
	}
	mut cr_seen := 0
	for {
		mut e, ok := fcur_cr.next(mut fpg_cr)!
		if !ok {
			break
		}
		e.destroy()
		cr_seen++
	}
	assert cr_seen == 20

	// 8b. External meta page corruption on disk -> detected at the EXACT first leaf switch
	//     with err_corrupt_index.
	mut fpg2 := pages.open_file(fpath, fcfg)!
	defer {
		fpg2.destroy()
	}
	mut fbt2 := open_bplus_tree(mut fpg2, fbt.meta_page_id(), cfg)!
	defer {
		fbt2.destroy()
	}
	mut fcur_cor := fbt2.range(mut fpg2, unbounded_bound(), unbounded_bound())!
	defer {
		fcur_cor.destroy()
	}
	cor_leaf0_len := fcur_cor.leaf_entries.len
	assert cor_leaf0_len >= 2
	mut fc0, okfc0 := fcur_cor.next(mut fpg2)!
	assert okfc0
	fc0.destroy()

	mut disk_raw := idx_read_entire_file(fpath)!
	m1_off := int(fbt2.meta_id.raw() - 1) * 512 + 32
	m2_off := int(fbt2.alt_meta_id.raw() - 1) * 512 + 32
	disk_raw[m1_off] ^= 0xff
	disk_raw[m2_off] ^= 0xff
	idx_write_file_sync(fpath, disk_raw, .buffered_write)!
	unsafe { disk_raw.free() }

	for _ in 1 .. cor_leaf0_len {
		mut fc, okfc := fcur_cor.next(mut fpg2)!
		assert okfc
		fc.destroy()
	}
	if mut fc_bad, _ := fcur_cor.next(mut fpg2) {
		fc_bad.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}
}

fn test_btree_torn_meta_scrub_and_cursor_hardening_regressions() ! {
	cfg := BPlusTreeConfig{
		max_key_bytes:   64
		max_value_bytes: 128
		max_entries:     256
	}

	// R1 (BLOCKER): Under .none_checksum, 80B torn_write during height-1 -> height-2 split
	//     followed by rollback + sibling BPlusTree allocating a leaf reusing the freed page ID
	//     MUST NOT resurrect the torn generation or expose sibling entries!
	mut pg_r1 := pages.open_memory(pages.PagerConfig{
		page_size:    512
		max_pages:    32
		durability:   .memory_only
		checksum:     .none_checksum
		zero_on_free: true
	})!
	defer {
		pg_r1.destroy()
	}
	sp_cfg := BPlusTreeConfig{
		max_key_bytes:   128
		max_value_bytes: 256
		max_entries:     64
	}
	mut bt_r1 := create_bplus_tree(mut pg_r1, sp_cfg)!
	defer {
		bt_r1.destroy()
	}
	big_v := []u8{len: 200, cap: 200, init: u8(`x`)}
	k1 := bytes_of('a1')
	k2 := bytes_of('b2')
	k3 := bytes_of('c3')
	k_sib := bytes_of('sibling_key')
	v_sib := bytes_of('sibling_val')
	defer {
		unsafe {
			big_v.free()
			k1.free()
			k2.free()
			k3.free()
			k_sib.free()
			v_sib.free()
		}
	}
	bt_r1.put(mut pg_r1, k1, big_v)!
	bt_r1.put(mut pg_r1, k2, big_v)!
	assert bt_r1.height() == 1
	gen_r1_before := bt_r1.generation()

	// 7th write during 3rd put is write_meta_page (80B torn write under .none_checksum).
	pg_r1.set_fault(pages.FaultSpec{
		kind:       .torn_write
		lifetime:   .one_shot
		after_ops:  7
		torn_bytes: 80
	})!
	if _ := bt_r1.put(mut pg_r1, k3, big_v) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	pg_r1.clear_fault()

	// Create sibling tree and allocate leaves reusing any rolled-back page IDs.
	mut bt_sib_r1 := create_bplus_tree(mut pg_r1, sp_cfg)!
	defer {
		bt_sib_r1.destroy()
	}
	bt_sib_r1.put(mut pg_r1, k_sib, v_sib)!

	mut bt_r1_re := open_bplus_tree(mut pg_r1, bt_r1.meta_page_id(), sp_cfg)!
	defer {
		bt_r1_re.destroy()
	}
	assert bt_r1_re.generation() == gen_r1_before
	assert bt_r1_re.height() == 1
	mut gr1_sib := bt_r1_re.get(mut pg_r1, k_sib)!
	assert !gr1_sib.is_found()
	gr1_sib.destroy()
	mut gr1_k1 := bt_r1_re.get(mut pg_r1, k1)!
	assert gr1_k1.is_found() && pages.equal_bytes(gr1_k1.value_view(), big_v)
	gr1_k1.destroy()

	// Sticky 80B torn_write (scrubbing also fails): must fence bt and preserve newly_alloc so
	// sibling tree cannot reuse torn root PageId; reopen still recovers original height-1 tree!
	mut pg_r1s := pages.open_memory(pages.PagerConfig{
		page_size:    512
		max_pages:    32
		durability:   .memory_only
		checksum:     .none_checksum
		zero_on_free: true
	})!
	defer {
		pg_r1s.destroy()
	}
	mut bt_r1s := create_bplus_tree(mut pg_r1s, sp_cfg)!
	defer {
		bt_r1s.destroy()
	}
	bt_r1s.put(mut pg_r1s, k1, big_v)!
	bt_r1s.put(mut pg_r1s, k2, big_v)!
	gen_r1s_before := bt_r1s.generation()
	pg_r1s.set_fault(pages.FaultSpec{
		kind:       .torn_write
		lifetime:   .sticky
		after_ops:  7
		torn_bytes: 80
	})!
	if _ := bt_r1s.put(mut pg_r1s, k3, big_v) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	pg_r1s.clear_fault()
	// Handle must be fenced because scrubbing failed.
	if _ := bt_r1s.put(mut pg_r1s, k3, big_v) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	mut bt_sib_r1s := create_bplus_tree(mut pg_r1s, sp_cfg)!
	defer {
		bt_sib_r1s.destroy()
	}
	bt_sib_r1s.put(mut pg_r1s, k_sib, v_sib)!
	mut bt_r1s_re := open_bplus_tree(mut pg_r1s, bt_r1s.meta_page_id(), sp_cfg)!
	defer {
		bt_r1s_re.destroy()
	}
	assert bt_r1s_re.generation() == gen_r1s_before
	assert bt_r1s_re.height() == 1
	mut gr1s_sib := bt_r1s_re.get(mut pg_r1s, k_sib)!
	assert !gr1s_sib.is_found()
	gr1s_sib.destroy()
	// M1 regression: fenced destroy_pages() MUST reclaim original tree, meta slots, AND orphaned
	// split pages retained in fenced_allocs (zero permanently leaked pages on pg_r1s!).
	bt_sib_r1s.destroy_pages(mut pg_r1s)!
	bt_r1s.destroy_pages(mut pg_r1s)!
	assert pg_r1s.page_count() == 0

	// R2 (HIGH #1): Consumed one-shot .corrupt_byte on newer primary slot MUST NOT certify stale
	//     alt-slot epoch; subsequent fault-free next() MUST fail with err_cursor_invalidated!
	mut pg_r2 := make_mem_pager(512, 32)!
	defer {
		pg_r2.destroy()
	}
	mut bt_r2 := create_bplus_tree(mut pg_r2, cfg)!
	defer {
		bt_r2.destroy()
	}
	for i in 0 .. 5 {
		k := make_seq_key4(i)
		v := make_seq_val48(i)
		bt_r2.insert(mut pg_r2, k, v)!
		unsafe {
			k.free()
			v.free()
		}
	}
	// Ensure next mutation writes to primary meta_id (odd next_gen -> meta_id).
	if bt_r2.generation() % 2 != 0 {
		kx := bytes_of('k099')
		bt_r2.insert(mut pg_r2, kx, v_sib)!
		unsafe { kx.free() }
	}
	assert bt_r2.generation() % 2 == 0
	mut cur_r2 := bt_r2.range(mut pg_r2, unbounded_bound(), unbounded_bound())!
	defer {
		cur_r2.destroy()
	}
	mut er2_0, okr2_0 := cur_r2.next(mut pg_r2)!
	assert okr2_0
	er2_0.destroy()

	// 84B late torn write publishes odd next_gen to primary meta_id while alt_meta_id stays at old gen!
	pg_r2.set_fault(pages.FaultSpec{
		kind:       .torn_write
		lifetime:   .one_shot
		after_ops:  3
		torn_bytes: 84
	})!
	k_r2_new := bytes_of('k500')
	defer {
		unsafe { k_r2_new.free() }
	}
	if _ := bt_r2.put(mut pg_r2, k_r2_new, v_sib) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	pg_r2.clear_fault()

	// Inject one-shot corrupt_byte on read #1 (primary meta slot): verify_cursor_meta detects the
	// consumed fault, retries cleanly, and immediately fails closed with err_cursor_invalidated
	// (0 stale rows yielded, and cache remains disarmed!).
	pg_r2.set_fault(pages.FaultSpec{
		kind:           .corrupt_byte
		lifetime:       .one_shot
		after_ops:      1
		corrupt_offset: 32
		corrupt_mask:   0xff
	})!
	if mut er2_1, _ := cur_r2.next(mut pg_r2) {
		er2_1.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_cursor_invalidated
		errors.destroy_error(err)
	}
	assert !pg_r2.has_active_fault()
	assert cur_r2.verified_pager_epoch == 0
	assert !cur_r2.spine_certified
	// Subsequent call remains fail-closed.
	if mut er2_2, _ := cur_r2.next(mut pg_r2) {
		er2_2.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_cursor_invalidated
		errors.destroy_error(err)
	}

	// R3 (HIGH #2): Incomplete spine verification (leftmost leaf CRC corruption) MUST NOT set
	//     spine_certified or arm verified_pager_epoch!
	mut pg_r3 := make_mem_pager(512, 64)!
	defer {
		pg_r3.destroy()
	}
	mut bt_r3 := create_bplus_tree(mut pg_r3, cfg)!
	defer {
		bt_r3.destroy()
	}
	for i in 0 .. 25 {
		k := make_seq_key4(i)
		v := make_seq_val48(i)
		bt_r3.insert(mut pg_r3, k, v)!
		unsafe {
			k.free()
			v.free()
		}
	}
	assert bt_r3.height() >= 2
	// Locate leftmost leaf page ID.
	mut pbuf3 := []u8{len: 512, cap: 512}
	defer {
		unsafe { pbuf3.free() }
	}
	mut left_pid := bt_r3.root_page_id()
	for _ in 0 .. int(bt_r3.height()) - 1 {
		rk3, rlen3 := read_page_payload_into(mut pg_r3, left_pid, mut pbuf3)!
		mut rn3 := decode_internal_payload(rk3, pbuf3[..rlen3])!
		left_pid = rn3.children[0]
		rn3.destroy()
	}
	raw3_sz := int(pg_r3.raw_size_bytes())
	mut raw3 := []u8{len: raw3_sz, cap: raw3_sz}
	defer {
		unsafe { raw3.free() }
	}
	_ = pg_r3.copy_raw_bytes_into(mut raw3)!
	raw3[int(left_pid.raw() - 1) * 512 + pages.page_header_bytes + 2] ^= 0xff

	mut pg_r3_bad := pages.open_memory_from_bytes(raw3, pages.PagerConfig{
		page_size:    512
		max_pages:    64
		durability:   .memory_only
		checksum:     .crc32c
		zero_on_free: true
	})!
	defer {
		pg_r3_bad.destroy()
	}
	mut bt_r3_bad := open_bplus_tree(mut pg_r3_bad, bt_r3.meta_page_id(), cfg)!
	defer {
		bt_r3_bad.destroy()
	}
	k_right := make_seq_key4(20)
	defer {
		unsafe { k_right.free() }
	}
	mut cur_r3 := bt_r3_bad.range(mut pg_r3_bad, inclusive_bound(k_right), unbounded_bound())!
	defer {
		cur_r3.destroy()
	}
	assert !cur_r3.spine_certified
	assert cur_r3.verified_pager_epoch == 0

	// R4 (HIGH #3): Direct free + reallocation of buffered leaf (height-1) AND retained internal
	//     frame (height-2) under identical PageId with meta slots unchanged -> MUST fail closed
	//     with err_cursor_invalidated!
	mut pg_r4 := make_mem_pager(512, 32)!
	defer {
		pg_r4.destroy()
	}
	mut bt_r4 := create_bplus_tree(mut pg_r4, cfg)!
	defer {
		bt_r4.destroy()
	}
	bt_r4.insert(mut pg_r4, k1, v_sib)!
	bt_r4.insert(mut pg_r4, k2, v_sib)!
	assert bt_r4.height() == 1
	leaf_pid4 := bt_r4.root_page_id()

	mut cur_r4 := bt_r4.range(mut pg_r4, unbounded_bound(), unbounded_bound())!
	defer {
		cur_r4.destroy()
	}
	mut er4_0, okr4_0 := cur_r4.next(mut pg_r4)!
	assert okr4_0
	er4_0.destroy()

	// Free and reallocate the exact leaf PageId as a fresh valid .index_leaf without touching meta pages!
	pg_r4.free_page(leaf_pid4)!
	pg_r4.ensure_allocated(leaf_pid4, .index_leaf)!
	mut repl_entries := [LeafEntry{
		key: clone_bytes(k_sib)
		val: clone_bytes(v_sib)
	}]
	defer {
		repl_entries[0].destroy()
		unsafe { repl_entries.free() }
	}
	repl_pay := encode_leaf_payload(repl_entries)!
	defer {
		unsafe { repl_pay.free() }
	}
	mut repl_pg := pages.new_page(leaf_pid4, .index_leaf, 512)!
	defer {
		repl_pg.destroy()
	}
	repl_pg.set_payload(repl_pay, bt_r4.generation())!
	pg_r4.write_page(&repl_pg)!

	if mut er4_1, _ := cur_r4.next(mut pg_r4) {
		er4_1.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_cursor_invalidated
		errors.destroy_error(err)
	}

	// Also verify retained internal frame free + reallocation under same PageId fails closed.
	mut pg_r4b := make_mem_pager(512, 64)!
	defer {
		pg_r4b.destroy()
	}
	mut bt_r4b := create_bplus_tree(mut pg_r4b, cfg)!
	defer {
		bt_r4b.destroy()
	}
	for i in 0 .. 20 {
		k := make_seq_key4(i)
		v := make_seq_val48(i)
		bt_r4b.insert(mut pg_r4b, k, v)!
		unsafe {
			k.free()
			v.free()
		}
	}
	assert bt_r4b.height() >= 2
	mut cur_r4b := bt_r4b.range(mut pg_r4b, unbounded_bound(), unbounded_bound())!
	defer {
		cur_r4b.destroy()
	}
	mut er4b_0, okr4b_0 := cur_r4b.next(mut pg_r4b)!
	assert okr4b_0
	er4b_0.destroy()
	frame_pid4 := cur_r4b.frames[0].page_id
	mut frame_copy := pg_r4b.read_page(frame_pid4)!
	defer {
		frame_copy.destroy()
	}
	pg_r4b.free_page(frame_pid4)!
	pg_r4b.ensure_allocated(frame_pid4, .index_internal)!
	pg_r4b.write_page(&frame_copy)!
	if mut er4b_1, _ := cur_r4b.next(mut pg_r4b) {
		er4b_1.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_cursor_invalidated
		errors.destroy_error(err)
	}

	// R5 (HIGH #4) & R6 (HIGH #5): Atomic advance_to_next_leaf on transient io_read_error retry
	//     (zero skipped keys!) AND bounds-safe rejection when internal node shrinks children!
	mut pg_r5 := make_mem_pager(512, 64)!
	defer {
		pg_r5.destroy()
	}
	mut bt_r5 := create_bplus_tree(mut pg_r5, cfg)!
	defer {
		bt_r5.destroy()
	}
	r5_n := 30
	for i in 0 .. r5_n {
		k := make_seq_key4(i)
		v := make_seq_val48(i)
		bt_r5.insert(mut pg_r5, k, v)!
		unsafe {
			k.free()
			v.free()
		}
	}
	assert bt_r5.height() >= 2

	mut cur_r5 := bt_r5.range(mut pg_r5, unbounded_bound(), unbounded_bound())!
	defer {
		cur_r5.destroy()
	}
	r5_leaf0_len := cur_r5.leaf_entries.len
	for i in 0 .. r5_leaf0_len {
		mut e, ok := cur_r5.next(mut pg_r5)!
		assert ok
		ek := make_seq_key4(i)
		assert pages.equal_bytes(e.key_view(), ek)
		unsafe { ek.free() }
		e.destroy()
	}
	// Trigger transient io_read_error right on the leaf advance (after_ops: 5 fires during
	// advance_to_next_leaf after verify_cursor_meta reads meta + spine on height 2).
	// Even simpler: compute exact reads during verify_cursor_meta (1 meta A + 2 spine + 1 meta B = 4),
	// so after_ops: 5 hits read_page_payload_into inside advance_to_next_leaf!
	pg_r5.set_fault(pages.FaultSpec{
		kind:      .io_read_error
		lifetime:  .one_shot
		after_ops: 5
	})!
	if mut e_fail, _ := cur_r5.next(mut pg_r5) {
		e_fail.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	pg_r5.clear_fault()
	// Retry MUST yield key r5_leaf0_len through r5_n - 1 with ZERO skipped entries!
	for i in r5_leaf0_len .. r5_n {
		mut e, ok := cur_r5.next(mut pg_r5)!
		assert ok
		ek := make_seq_key4(i)
		assert pages.equal_bytes(e.key_view(), ek)
		unsafe { ek.free() }
		e.destroy()
	}
	mut e_eof5, ok_eof5 := cur_r5.next(mut pg_r5)!
	assert !ok_eof5
	e_eof5.destroy()

	// R6 (HIGH #5): Validly encoded internal page rewritten with fewer children than cached
	//     frame key_count MUST return err_corrupt_index instead of out-of-bounds panic!
	mut cur_r6 := bt_r5.range(mut pg_r5, unbounded_bound(), unbounded_bound())!
	defer {
		cur_r6.destroy()
	}
	r6_leaf0_len := cur_r6.leaf_entries.len
	for _ in 0 .. r6_leaf0_len {
		mut e, ok := cur_r6.next(mut pg_r5)!
		assert ok
		e.destroy()
	}
	// Replace deepest internal frame page with a valid 1-child (0-key) internal node.
	parent_pid6 := cur_r6.frames[cur_r6.frames.len - 1].page_id
	mut shrunk_children := [cur_r6.leaf_page_id]
	defer {
		unsafe { shrunk_children.free() }
	}
	shrunk_pay := encode_internal_payload(shrunk_children, []SepKey{})!
	defer {
		unsafe { shrunk_pay.free() }
	}
	mut shrunk_pg := pages.new_page(parent_pid6, .index_internal, 512)!
	defer {
		shrunk_pg.destroy()
	}
	shrunk_pg.set_payload(shrunk_pay, bt_r5.generation())!
	pg_r5.write_page(&shrunk_pg)!
	if mut e_r6, _ := cur_r6.next(mut pg_r5) {
		e_r6.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}

	// R7 (HIGH #6 & MEDIUM #1): Reciprocal alt_meta_id check AND asymmetric equal-generation conflict.
	mut pg_r7 := make_mem_pager(512, 32)!
	defer {
		pg_r7.destroy()
	}
	mut bt_r7 := create_bplus_tree(mut pg_r7, cfg)!
	defer {
		bt_r7.destroy()
	}
	bt_r7.insert(mut pg_r7, k1, v_sib)!
	bt_r7.insert(mut pg_r7, k2, v_sib)!
	unrelated_pg := pg_r7.allocate_page(.meta_page)!

	// 7a. Forged alt slot with wrong alt_meta_id != cand_alt and higher generation must be ignored!
	bad_alt_id := BTreeMeta{
		root_id:         bt_r7.root_page_id()
		alt_meta_id:     unrelated_pg
		primary_meta_id: bt_r7.meta_id
		entry_count:     bt_r7.len()
		generation:      bt_r7.generation() + 5
		height:          bt_r7.height()
	}
	write_meta_page(mut pg_r7, bt_r7.alt_meta_id, bad_alt_id)!
	mut bt_r7_re := open_bplus_tree(mut pg_r7, bt_r7.meta_page_id(), cfg)!
	defer {
		bt_r7_re.destroy()
	}
	assert bt_r7_re.generation() == bt_r7.generation()
	assert bt_r7_re.alt_meta_id == bt_r7.alt_meta_id

	// 7b. Asymmetric equal-generation conflict (slot B has same generation as slot A, valid spine,
	//     different entry_count, valid reciprocal IDs) -> MUST fail closed with err_corrupt_index!
	asym_conflict := BTreeMeta{
		root_id:         bt_r7.root_page_id()
		alt_meta_id:     bt_r7.alt_meta_id
		primary_meta_id: bt_r7.meta_id
		entry_count:     bt_r7.len() + 1
		generation:      bt_r7.generation()
		height:          bt_r7.height()
	}
	write_meta_page(mut pg_r7, bt_r7.alt_meta_id, asym_conflict)!
	if mut bt_bad_eq := open_bplus_tree(mut pg_r7, bt_r7.meta_page_id(), cfg) {
		bt_bad_eq.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}

	// 7c (H1 regression): Odd-generation height-1 -> height-2 commit under .none_checksum where
	//     primary meta write succeeds (gen 5, height 2) and mirror alt write hits 80B torn_write
	//     (gen 5, stale height 1) -> reopen MUST fall back to intact primary slot (NOT brick with
	//     equal-generation conflict) and recover all committed keys!
	mut pg_mir_torn := pages.open_memory(pages.PagerConfig{
		page_size:    512
		max_pages:    32
		durability:   .memory_only
		checksum:     .none_checksum
		zero_on_free: true
	})!
	defer {
		pg_mir_torn.destroy()
	}
	mut bt_mt := create_bplus_tree(mut pg_mir_torn, sp_cfg)!
	defer {
		bt_mt.destroy()
	}
	// Advance to even generation 4 with 2 keys in height-1 leaf so 3rd key commits odd gen 5
	// (primary target, alt mirror) while splitting height 1 -> 2!
	bt_mt.put(mut pg_mir_torn, k1, big_v)!
	bt_mt.put(mut pg_mir_torn, k1, big_v)!
	bt_mt.put(mut pg_mir_torn, k2, big_v)!
	assert bt_mt.generation() == 4
	assert bt_mt.height() == 1
	// Writes during 3rd key split: 2*(left leaf + right leaf + new root) = 6,
	// 7th = target_meta (primary, succeeds!), 8th = free old leaf, 9th = mirror other_meta (TORN 80B!).
	pg_mir_torn.set_fault(pages.FaultSpec{
		kind:       .torn_write
		lifetime:   .one_shot
		after_ops:  9
		torn_bytes: 80
	})!
	if _ := bt_mt.put(mut pg_mir_torn, k3, big_v) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	pg_mir_torn.clear_fault()
	mut bt_mt_re := open_bplus_tree(mut pg_mir_torn, bt_mt.meta_page_id(), sp_cfg)!
	defer {
		bt_mt_re.destroy()
	}
	assert bt_mt_re.generation() == 5
	assert bt_mt_re.height() == 2
	assert bt_mt_re.len() == 3
	mut gmt3 := bt_mt_re.get(mut pg_mir_torn, k3)!
	assert gmt3.is_found() && pages.equal_bytes(gmt3.value_view(), big_v)
	gmt3.destroy()

	// 7d (H3 regression): Forged primary slot A of Tree 1 naming Tree 2's meta page OR leaf page
	//     as alt_meta_id MUST fail closed with err_corrupt_index so Tree 1 can never adopt,
	//     overwrite, or free Tree 2's pages!
	mut pg_h3 := make_mem_pager(512, 32)!
	defer {
		pg_h3.destroy()
	}
	mut bt_t1 := create_bplus_tree(mut pg_h3, cfg)!
	defer {
		bt_t1.destroy()
	}
	bt_t1.insert(mut pg_h3, k1, v_sib)!
	mut bt_t2 := create_bplus_tree(mut pg_h3, cfg)!
	defer {
		bt_t2.destroy()
	}
	bt_t2.insert(mut pg_h3, k2, v_sib)!

	// 7d-1: Tree 1 primary claims Tree 2's primary meta page as alt_meta_id.
	forged_foreign_meta := BTreeMeta{
		root_id:         bt_t1.root_page_id()
		alt_meta_id:     bt_t2.meta_page_id()
		primary_meta_id: bt_t1.meta_id
		entry_count:     bt_t1.len()
		generation:      bt_t1.generation()
		height:          bt_t1.height()
	}
	write_meta_page(mut pg_h3, bt_t1.meta_id, forged_foreign_meta)!
	if mut bt_bad_f1 := open_bplus_tree(mut pg_h3, bt_t1.meta_page_id(), cfg) {
		bt_bad_f1.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}

	// 7d-2: Tree 1 primary claims Tree 2's leaf page as alt_meta_id.
	forged_foreign_leaf := BTreeMeta{
		root_id:         bt_t1.root_page_id()
		alt_meta_id:     bt_t2.root_page_id()
		primary_meta_id: bt_t1.meta_id
		entry_count:     bt_t1.len()
		generation:      bt_t1.generation()
		height:          bt_t1.height()
	}
	write_meta_page(mut pg_h3, bt_t1.meta_id, forged_foreign_leaf)!
	if mut bt_bad_f2 := open_bplus_tree(mut pg_h3, bt_t1.meta_page_id(), cfg) {
		bt_bad_f2.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}
	// Tree 2 remains completely intact.
	mut bt_t2_ok := open_bplus_tree(mut pg_h3, bt_t2.meta_page_id(), cfg)!
	defer {
		bt_t2_ok.destroy()
	}
	mut gt2 := bt_t2_ok.get(mut pg_h3, k2)!
	assert gt2.is_found() && pages.equal_bytes(gt2.value_view(), v_sib)
	gt2.destroy()

	// R8 (MEDIUM #4): Active-cursor 72B .none_checksum tear, empty/exhausted cursors, and
	//     exclusive start bound past last key of starting leaf.
	mut pg_r8 := pages.open_memory(pages.PagerConfig{
		page_size:    512
		max_pages:    32
		durability:   .memory_only
		checksum:     .none_checksum
		zero_on_free: true
	})!
	defer {
		pg_r8.destroy()
	}
	mut bt_r8 := create_bplus_tree(mut pg_r8, cfg)!
	defer {
		bt_r8.destroy()
	}
	// Empty tree cursor stays clean EOF across repeated calls.
	mut cur_empty := bt_r8.range(mut pg_r8, unbounded_bound(), unbounded_bound())!
	defer {
		cur_empty.destroy()
	}
	for _ in 0 .. 2 {
		mut ee, okee := cur_empty.next(mut pg_r8)!
		assert !okee
		ee.destroy()
	}

	bt_r8.put(mut pg_r8, k1, v_sib)!
	bt_r8.put(mut pg_r8, k2, v_sib)!
	mut cur_72 := bt_r8.range(mut pg_r8, unbounded_bound(), unbounded_bound())!
	defer {
		cur_72.destroy()
	}
	mut e72_0, ok72_0 := cur_72.next(mut pg_r8)!
	assert ok72_0 && pages.equal_bytes(e72_0.key_view(), k1)
	e72_0.destroy()

	pg_r8.set_fault(pages.FaultSpec{
		kind:       .torn_write
		lifetime:   .one_shot
		after_ops:  3
		torn_bytes: 72
	})!
	if _ := bt_r8.put(mut pg_r8, k3, v_sib) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	pg_r8.clear_fault()
	mut e72_1, ok72_1 := cur_72.next(mut pg_r8)!
	assert ok72_1 && pages.equal_bytes(e72_1.key_view(), k2)
	e72_1.destroy()
	mut e72_eof, ok72_eof := cur_72.next(mut pg_r8)!
	assert !ok72_eof
	e72_eof.destroy()
	// Repeated call on exhausted cursor remains clean EOF.
	mut e72_eof2, ok72_eof2 := cur_72.next(mut pg_r8)!
	assert !ok72_eof2
	e72_eof2.destroy()

	// Exclusive start bound on the last key of leaf 0 starts with leaf_pos == leaf_entries.len
	// and must cleanly advance to leaf 1 on the very first next() call.
	mut pg_r8b := make_mem_pager(512, 64)!
	defer {
		pg_r8b.destroy()
	}
	mut bt_r8b := create_bplus_tree(mut pg_r8b, cfg)!
	defer {
		bt_r8b.destroy()
	}
	for i in 0 .. 20 {
		k := make_seq_key4(i)
		v := make_seq_val48(i)
		bt_r8b.insert(mut pg_r8b, k, v)!
		unsafe {
			k.free()
			v.free()
		}
	}
	mut cur_probe := bt_r8b.range(mut pg_r8b, unbounded_bound(), unbounded_bound())!
	last_idx_leaf0 := cur_probe.leaf_entries.len - 1
	cur_probe.destroy()
	k_last0 := make_seq_key4(last_idx_leaf0)
	defer {
		unsafe { k_last0.free() }
	}
	mut cur_past := bt_r8b.range(mut pg_r8b, exclusive_bound(k_last0), unbounded_bound())!
	defer {
		cur_past.destroy()
	}
	assert cur_past.leaf_pos == cur_past.leaf_entries.len
	mut ep0, okep0 := cur_past.next(mut pg_r8b)!
	assert okep0
	k_exp_next := make_seq_key4(last_idx_leaf0 + 1)
	assert pages.equal_bytes(ep0.key_view(), k_exp_next)
	unsafe { k_exp_next.free() }
	ep0.destroy()

	// R9 (Round 4 B1, B2, H1, H2, M1 regressions):
	// 9a (B1): Interrupted destroy_pages() on fenced tree with fenced_allocs -> sibling allocates
	//          freed PageId -> retry destroy_pages() MUST NOT free the sibling's reallocated page!
	mut pg_b1 := pages.open_memory(pages.PagerConfig{
		page_size:    512
		max_pages:    32
		durability:   .memory_only
		checksum:     .none_checksum
		zero_on_free: true
	})!
	defer {
		pg_b1.destroy()
	}
	mut bt_b1 := create_bplus_tree(mut pg_b1, sp_cfg)!
	defer {
		bt_b1.destroy()
	}
	bt_b1.put(mut pg_b1, k1, big_v)!
	bt_b1.put(mut pg_b1, k2, big_v)!
	pg_b1.set_fault(pages.FaultSpec{
		kind:       .torn_write
		lifetime:   .sticky
		after_ops:  7
		torn_bytes: 80
	})!
	if _ := bt_b1.put(mut pg_b1, k3, big_v) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	pg_b1.clear_fault()
	assert bt_b1.fenced
	assert bt_b1.fenced_allocs.len >= 2
	// Interrupt destroy_pages() on the 2nd free_page write so the 1st freed fenced_alloc is
	// returned to the free bitmap and immediately reused by a sibling page!
	pg_b1.set_fault(pages.FaultSpec{
		kind:      .io_write_error
		lifetime:  .one_shot
		after_ops: 2
	})!
	if _ := bt_b1.destroy_pages(mut pg_b1) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	pg_b1.clear_fault()
	sib_pid := pg_b1.allocate_page(.data_page)!
	mut sib_pg := pages.new_page(sib_pid, .data_page, 512)!
	defer {
		sib_pg.destroy()
	}
	sib_pg.set_payload(v_sib, 77)!
	pg_b1.write_page(&sib_pg)!
	// Retry destroy_pages() MUST succeed while leaving sib_pid allocated and intact!
	bt_b1.destroy_pages(mut pg_b1)!
	assert pg_b1.is_page_allocated(sib_pid)
	assert pg_b1.page_count() == 1
	mut sib_read := pg_b1.read_page(sib_pid)!
	defer {
		sib_read.destroy()
	}
	assert pages.equal_bytes(sib_read.payload_view(), v_sib)

	// 9b (B2): Unallocated alt_meta_id MUST be rejected by open_bplus_tree (cannot silently adopt
	//          an unallocated slot that would be overwritten by the first root leaf allocation).
	mut pg_b2 := make_mem_pager(512, 16)!
	defer {
		pg_b2.destroy()
	}
	mut bt_b2 := create_bplus_tree(mut pg_b2, cfg)!
	b2_meta_id := bt_b2.meta_page_id()
	b2_alt_id := bt_b2.alt_meta_id
	bt_b2.destroy()
	pg_b2.free_page(b2_alt_id)!
	if mut bt_b2_re := open_bplus_tree(mut pg_b2, b2_meta_id, cfg) {
		bt_b2_re.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}

	// 9c (H1): Noncontiguous meta slots (primary A = page 1, unrelated page = 2, alt B = page 3)
	//          + even-generation height 1 -> 2 split with 80B torn primary mirror write under
	//          .none_checksum -> fresh open_bplus_tree recovers committed alt B intact!
	mut pg_nc_alt := pages.open_memory(pages.PagerConfig{
		page_size:    512
		max_pages:    32
		durability:   .memory_only
		checksum:     .none_checksum
		zero_on_free: true
	})!
	defer {
		pg_nc_alt.destroy()
	}
	p_a := pg_nc_alt.allocate_page(.meta_page)!
	_ = pg_nc_alt.allocate_page(.data_page)!
	p_b := pg_nc_alt.allocate_page(.meta_page)!
	assert p_b.raw() == p_a.raw() + 2
	init_a := BTreeMeta{
		root_id:         pages.PageId{}
		alt_meta_id:     p_b
		primary_meta_id: p_a
		entry_count:     0
		generation:      1
		height:          0
	}
	init_b := BTreeMeta{
		root_id:         pages.PageId{}
		alt_meta_id:     p_b
		primary_meta_id: p_a
		entry_count:     0
		generation:      0
		height:          0
	}
	write_meta_page(mut pg_nc_alt, p_a, init_a)!
	write_meta_page(mut pg_nc_alt, p_b, init_b)!
	mut bt_nc_alt := open_bplus_tree(mut pg_nc_alt, p_a, sp_cfg)!
	defer {
		bt_nc_alt.destroy()
	}
	// Put 2 keys -> gen 3 (odd) in height-1 leaf; 3rd key commits even gen 4 (target = alt B,
	// mirror = primary A) while splitting height 1 -> 2!
	bt_nc_alt.put(mut pg_nc_alt, k1, big_v)!
	bt_nc_alt.put(mut pg_nc_alt, k2, big_v)!
	assert bt_nc_alt.generation() == 3
	assert bt_nc_alt.height() == 1
	// Writes: 6 (split pages) + 1 (target alt B) + 1 (free old leaf) + 1 (mirror primary A -> TORN 80B!).
	pg_nc_alt.set_fault(pages.FaultSpec{
		kind:       .torn_write
		lifetime:   .one_shot
		after_ops:  9
		torn_bytes: 80
	})!
	if _ := bt_nc_alt.put(mut pg_nc_alt, k3, big_v) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	pg_nc_alt.clear_fault()
	mut bt_nc_alt_re := open_bplus_tree(mut pg_nc_alt, p_a, sp_cfg)!
	defer {
		bt_nc_alt_re.destroy()
	}
	assert bt_nc_alt_re.generation() == 4
	assert bt_nc_alt_re.height() == 2
	assert bt_nc_alt_re.alt_meta_id == p_b
	mut g_nca := bt_nc_alt_re.get(mut pg_nc_alt, k3)!
	assert g_nca.is_found() && pages.equal_bytes(g_nca.value_view(), big_v)
	g_nca.destroy()

	// 9d (H2): Foreign metadata page with MISMATCHED page_lsn targeted as alt_meta_id MUST
	//          still be rejected with err_corrupt_index!
	mut pg_h2f := make_mem_pager(512, 32)!
	defer {
		pg_h2f.destroy()
	}
	mut bt_h2a := create_bplus_tree(mut pg_h2f, cfg)!
	defer {
		bt_h2a.destroy()
	}
	bt_h2a.insert(mut pg_h2f, k1, v_sib)!
	mut bt_h2b := create_bplus_tree(mut pg_h2f, cfg)!
	defer {
		bt_h2b.destroy()
	}
	// Overwrite bt_h2b's primary meta page with mismatched page_lsn (lsn = 999 != generation).
	foreign_meta_pay := encode_meta_payload(BTreeMeta{
		root_id:         pages.PageId{}
		alt_meta_id:     bt_h2b.alt_meta_id
		primary_meta_id: bt_h2b.meta_id
		entry_count:     0
		generation:      1
		height:          0
	})!
	defer {
		unsafe { foreign_meta_pay.free() }
	}
	mut foreign_pg := pages.new_page(bt_h2b.meta_id, .meta_page, 512)!
	defer {
		foreign_pg.destroy()
	}
	foreign_pg.set_payload(foreign_meta_pay, 999)!
	pg_h2f.write_page(&foreign_pg)!
	// Forge bt_h2a primary to name bt_h2b.meta_id as its alt_meta_id.
	forged_h2a := BTreeMeta{
		root_id:         bt_h2a.root_page_id()
		alt_meta_id:     bt_h2b.meta_id
		primary_meta_id: bt_h2a.meta_id
		entry_count:     bt_h2a.len()
		generation:      bt_h2a.generation()
		height:          bt_h2a.height()
	}
	write_meta_page(mut pg_h2f, bt_h2a.meta_id, forged_h2a)!
	if mut bt_h2_bad := open_bplus_tree(mut pg_h2f, bt_h2a.meta_page_id(), cfg) {
		bt_h2_bad.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}

	// 9e (M1): Failed rollback during put() (sticky io_write_error on write 3 of empty tree's
	//          first put -> meta write fails AND rollback free_page fails) retains failed
	//          allocation so clearing fault + destroy_pages() reclaims ALL pages (page_count == 0)!
	mut pg_m1r := make_mem_pager(512, 16)!
	defer {
		pg_m1r.destroy()
	}
	mut bt_m1r := create_bplus_tree(mut pg_m1r, cfg)!
	defer {
		bt_m1r.destroy()
	}
	pg_m1r.set_fault(pages.FaultSpec{
		kind:      .io_write_error
		lifetime:  .sticky
		after_ops: 3
	})!
	if _ := bt_m1r.put(mut pg_m1r, k1, v_sib) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	pg_m1r.clear_fault()
	assert bt_m1r.fenced_allocs.len == 1
	bt_m1r.destroy_pages(mut pg_m1r)!
	assert pg_m1r.page_count() == 0

	// 9f (Rev H1 + Adv B1): Interrupted destroy_pages() on a REACHABLE tree page (and on a
	//     fenced-published leaf) -> sibling allocates freed PageId as its own valid .index_leaf
	//     -> retry destroy_pages() MUST succeed WITHOUT freeing sibling's reallocated leaf!
	mut pg_r9f := make_mem_pager(512, 64)!
	defer {
		pg_r9f.destroy()
	}
	mut bt_a9f := create_bplus_tree(mut pg_r9f, cfg)!
	defer {
		bt_a9f.destroy()
	}
	for i in 0 .. 20 {
		k := make_seq_key4(i)
		v := make_seq_val48(i)
		bt_a9f.insert(mut pg_r9f, k, v)!
		unsafe {
			k.free()
			v.free()
		}
	}
	assert bt_a9f.height() >= 2
	mut bt_b9f := create_bplus_tree(mut pg_r9f, cfg)!
	defer {
		bt_b9f.destroy()
	}
	// Fail destroy_pages() on 2nd free_page write (after freeing one reachable leaf of bt_a9f).
	pg_r9f.set_fault(pages.FaultSpec{
		kind:      .io_write_error
		lifetime:  .one_shot
		after_ops: 2
	})!
	if _ := bt_a9f.destroy_pages(mut pg_r9f) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	pg_r9f.clear_fault()
	// Sibling bt_b9f allocates its root .index_leaf right at the freed PageId!
	bt_b9f.put(mut pg_r9f, k_sib, v_sib)!
	// Retrying bt_a9f.destroy_pages() MUST finish cleanly while leaving bt_b9f 100% intact!
	bt_a9f.destroy_pages(mut pg_r9f)!
	mut g_b9f := bt_b9f.get(mut pg_r9f, k_sib)!
	assert g_b9f.is_found() && pages.equal_bytes(g_b9f.value_view(), v_sib)
	g_b9f.destroy()

	// Fenced-published reachable leaf case (Adv B1 exact scenario):
	mut pg_f9f := make_mem_pager(512, 32)!
	defer {
		pg_f9f.destroy()
	}
	mut bt_f9a := create_bplus_tree(mut pg_f9f, cfg)!
	defer {
		bt_f9a.destroy()
	}
	mut bt_f9b := create_bplus_tree(mut pg_f9f, cfg)!
	defer {
		bt_f9b.destroy()
	}
	// Fence empty bt_f9a with 84B late torn write (publishes valid leaf on alt meta slot).
	pg_f9f.set_fault(pages.FaultSpec{
		kind:       .torn_write
		lifetime:   .one_shot
		after_ops:  3
		torn_bytes: 84
	})!
	if _ := bt_f9a.put(mut pg_f9f, k1, v_sib) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	pg_f9f.clear_fault()
	assert bt_f9a.fenced
	// Interrupt destroy_pages() on 2nd free (after freeing the published leaf, before meta slots).
	pg_f9f.set_fault(pages.FaultSpec{
		kind:      .io_write_error
		lifetime:  .one_shot
		after_ops: 2
	})!
	if _ := bt_f9a.destroy_pages(mut pg_f9f) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	pg_f9f.clear_fault()
	bt_f9b.put(mut pg_f9f, k_sib, v_sib)!
	bt_f9a.destroy_pages(mut pg_f9f)!
	mut g_f9b := bt_f9b.get(mut pg_f9f, k_sib)!
	assert g_f9b.is_found() && pages.equal_bytes(g_f9b.value_view(), v_sib)
	g_f9b.destroy()

	// 9g (Adv B2): Crash-dead gen-2 slot referencing unallocated leaf on empty gen-1 tree ->
	//     open_bplus_tree scrubs the dead slot -> sibling later allocates that exact PageId as
	//     .index_leaf -> BOTH range() on recovered handle AND fresh open_bplus_tree stay empty!
	mut pg_b2c := make_mem_pager(512, 32)!
	defer {
		pg_b2c.destroy()
	}
	mut bt_b2c := create_bplus_tree(mut pg_b2c, cfg)!
	b2c_meta := bt_b2c.meta_page_id()
	b2c_alt := bt_b2c.alt_meta_id
	bt_b2c.destroy()
	dead_leaf_pid := pages.new_page_id(5)!
	dead_gen2 := BTreeMeta{
		root_id:         dead_leaf_pid
		alt_meta_id:     b2c_alt
		primary_meta_id: b2c_meta
		entry_count:     1
		generation:      2
		height:          1
	}
	write_meta_page(mut pg_b2c, b2c_alt, dead_gen2)!
	mut bt_b2c_rec := open_bplus_tree(mut pg_b2c, b2c_meta, cfg)!
	defer {
		bt_b2c_rec.destroy()
	}
	assert bt_b2c_rec.generation() == 1
	assert bt_b2c_rec.len() == 0
	// Sibling allocates meta pages 3, 4 and root leaf at PageId 5 (the exact old dead root)!
	mut bt_b2c_sib := create_bplus_tree(mut pg_b2c, cfg)!
	defer {
		bt_b2c_sib.destroy()
	}
	bt_b2c_sib.put(mut pg_b2c, k_sib, v_sib)!
	assert bt_b2c_sib.root_page_id() == dead_leaf_pid
	// Neither range() on recovered handle nor a fresh reopen may expose sibling entries!
	mut cur_b2c := bt_b2c_rec.range(mut pg_b2c, unbounded_bound(), unbounded_bound())!
	defer {
		cur_b2c.destroy()
	}
	mut eb2c, okb2c := cur_b2c.next(mut pg_b2c)!
	assert !okb2c
	eb2c.destroy()
	mut bt_b2c_re2 := open_bplus_tree(mut pg_b2c, b2c_meta, cfg)!
	defer {
		bt_b2c_re2.destroy()
	}
	assert bt_b2c_re2.generation() == 1
	assert bt_b2c_re2.len() == 0

	// 9h (Adv H1): Live handle put() after alt_meta_id is freed MUST fail closed immediately
	//     with err_corrupt_index instead of allocating root into alt_meta_id and overwriting it!
	mut pg_h1l := make_mem_pager(512, 16)!
	defer {
		pg_h1l.destroy()
	}
	mut bt_h1l := create_bplus_tree(mut pg_h1l, cfg)!
	defer {
		bt_h1l.destroy()
	}
	pg_h1l.free_page(bt_h1l.alt_meta_id)!
	if _ := bt_h1l.put(mut pg_h1l, k1, v_sib) {
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}

	// 9i (Adv H2): Primary slot overwritten with valid .data_page while adjacent alt slot is
	//     intact MUST fail closed on open_bplus_tree (never fall back and adopt .data_page)!
	mut pg_h2p := make_mem_pager(512, 16)!
	defer {
		pg_h2p.destroy()
	}
	mut bt_h2p := create_bplus_tree(mut pg_h2p, cfg)!
	h2p_meta := bt_h2p.meta_page_id()
	bt_h2p.destroy()
	mut data_pg := pages.new_page(h2p_meta, .data_page, 512)!
	defer {
		data_pg.destroy()
	}
	data_pg.set_payload(v_sib, 1)!
	pg_h2p.write_page(&data_pg)!
	if mut bt_h2p_bad := open_bplus_tree(mut pg_h2p, h2p_meta, cfg) {
		bt_h2p_bad.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}

	// 9j (Adv H3): Noncontiguous meta slots (A=1, unrelated=2, B=3) + EMPTY-TO-NONEMPTY
	//     first put() hitting 80B torn primary mirror write under .none_checksum -> fresh
	//     open_bplus_tree MUST still extract alt_meta_id hint and recover committed gen 2 from B!
	mut pg_h3e := pages.open_memory(pages.PagerConfig{
		page_size:    512
		max_pages:    32
		durability:   .memory_only
		checksum:     .none_checksum
		zero_on_free: true
	})!
	defer {
		pg_h3e.destroy()
	}
	pa3 := pg_h3e.allocate_page(.meta_page)!
	_ = pg_h3e.allocate_page(.data_page)!
	pb3 := pg_h3e.allocate_page(.meta_page)!
	assert pb3.raw() == pa3.raw() + 2
	write_meta_page(mut pg_h3e, pa3, BTreeMeta{
		root_id:         pages.PageId{}
		alt_meta_id:     pb3
		primary_meta_id: pa3
		entry_count:     0
		generation:      1
		height:          0
	})!
	write_meta_page(mut pg_h3e, pb3, BTreeMeta{
		root_id:         pages.PageId{}
		alt_meta_id:     pb3
		primary_meta_id: pa3
		entry_count:     0
		generation:      0
		height:          0
	})!
	mut bt_h3e := open_bplus_tree(mut pg_h3e, pa3, cfg)!
	defer {
		bt_h3e.destroy()
	}
	// First put (gen 1 -> gen 2, target = alt B, mirror = primary A):
	// Writes: 1) alloc leaf, 2) write leaf, 3) write alt B (succeeds!), 4) mirror primary A (TORN 80B!).
	pg_h3e.set_fault(pages.FaultSpec{
		kind:       .torn_write
		lifetime:   .one_shot
		after_ops:  4
		torn_bytes: 80
	})!
	if _ := bt_h3e.put(mut pg_h3e, k1, v_sib) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	pg_h3e.clear_fault()
	mut bt_h3e_re := open_bplus_tree(mut pg_h3e, pa3, cfg)!
	defer {
		bt_h3e_re.destroy()
	}
	assert bt_h3e_re.generation() == 2
	assert bt_h3e_re.alt_meta_id == pb3
	mut gh3e := bt_h3e_re.get(mut pg_h3e, k1)!
	assert gh3e.is_found() && pages.equal_bytes(gh3e.value_view(), v_sib)
	gh3e.destroy()

	// 9k (Adv M1): Failed post-commit free_superseded_pages (one-shot io_write_error on old-leaf
	//     free during height-1 update) retains old leaf in fenced_allocs so destroy_pages()
	//     reclaims ALL pages (page_count == 0)!
	mut pg_m1s := make_mem_pager(512, 16)!
	defer {
		pg_m1s.destroy()
	}
	mut bt_m1s := create_bplus_tree(mut pg_m1s, cfg)!
	defer {
		bt_m1s.destroy()
	}
	bt_m1s.put(mut pg_m1s, k1, v_sib)!
	// Writes on height-1 update: 1) alloc new leaf, 2) write new leaf, 3) write target_meta,
	// 4) free_superseded_pages(old leaf -> FAULT!), 5) mirror other_meta (succeeds!).
	pg_m1s.set_fault(pages.FaultSpec{
		kind:      .io_write_error
		lifetime:  .one_shot
		after_ops: 4
	})!
	bt_m1s.put(mut pg_m1s, k2, v_sib)!
	assert bt_m1s.fenced_allocs.len == 1
	bt_m1s.destroy_pages(mut pg_m1s)!
	assert pg_m1s.page_count() == 0

	// 9l (Adv L1): Two DISTINCT leaf PageIds with descending/equal boundary keys ->
	//     RangeCursor.next() fails closed with err_corrupt_index and preserves position on retry!
	mut pg_ord := make_mem_pager(512, 16)!
	defer {
		pg_ord.destroy()
	}
	om1 := pg_ord.allocate_page(.meta_page)!
	om2 := pg_ord.allocate_page(.meta_page)!
	oroot := pg_ord.allocate_page(.index_internal)!
	ol1 := pg_ord.allocate_page(.index_leaf)!
	ol2 := pg_ord.allocate_page(.index_leaf)!
	mut l1_ents := [LeafEntry{
		key: clone_bytes(k2)
		val: clone_bytes(v_sib)
	}]
	defer {
		l1_ents[0].destroy()
		unsafe { l1_ents.free() }
	}
	mut l2_ents := [LeafEntry{
		key: clone_bytes(k1)
		val: clone_bytes(v_sib)
	}]
	defer {
		l2_ents[0].destroy()
		unsafe { l2_ents.free() }
	}
	l1_pay := encode_leaf_payload(l1_ents)!
	l2_pay := encode_leaf_payload(l2_ents)!
	defer {
		unsafe {
			l1_pay.free()
			l2_pay.free()
		}
	}
	mut ol1_pg := pages.new_page(ol1, .index_leaf, 512)!
	mut ol2_pg := pages.new_page(ol2, .index_leaf, 512)!
	defer {
		ol1_pg.destroy()
		ol2_pg.destroy()
	}
	ol1_pg.set_payload(l1_pay, 2)!
	ol2_pg.set_payload(l2_pay, 2)!
	pg_ord.write_page(&ol1_pg)!
	pg_ord.write_page(&ol2_pg)!
	mut ord_children := [ol1, ol2]
	mut ord_sep := clone_bytes(k2)
	mut ord_keys := [SepKey{
		data: ord_sep
	}]
	defer {
		unsafe {
			ord_children.free()
			ord_keys.free()
			ord_sep.free()
		}
	}
	ord_ipay := encode_internal_payload(ord_children, ord_keys)!
	defer {
		unsafe { ord_ipay.free() }
	}
	mut oroot_pg := pages.new_page(oroot, .index_internal, 512)!
	defer {
		oroot_pg.destroy()
	}
	oroot_pg.set_payload(ord_ipay, 2)!
	pg_ord.write_page(&oroot_pg)!
	ord_meta := BTreeMeta{
		root_id:         oroot
		alt_meta_id:     om2
		primary_meta_id: om1
		entry_count:     2
		generation:      2
		height:          2
	}
	write_meta_page(mut pg_ord, om1, ord_meta)!
	write_meta_page(mut pg_ord, om2, ord_meta)!
	mut bt_ord := open_bplus_tree(mut pg_ord, om1, cfg)!
	defer {
		bt_ord.destroy()
	}
	mut cur_ord := bt_ord.range(mut pg_ord, unbounded_bound(), unbounded_bound())!
	defer {
		cur_ord.destroy()
	}
	mut eo0, okeo0 := cur_ord.next(mut pg_ord)!
	assert okeo0 && pages.equal_bytes(eo0.key_view(), k2)
	eo0.destroy()
	// Advancing to distinct leaf ol2 (key 'a1' < 'b2') must fail closed and stay at same position on retry!
	for _ in 0 .. 2 {
		if mut eo1, _ := cur_ord.next(mut pg_ord) {
			eo1.destroy()
			assert false
		} else {
			assert errors.code_of(err) == err_corrupt_index
			errors.destroy_error(err)
		}
	}

	// R10 (Final Astra regressions):
	// 10a (B1): Under .none_checksum, after committed gen 2 in alt B and failed mirror write on
	//      primary A (still gen 1), a one-shot .corrupt_byte flipping alt B's root_id into an
	//      unallocated ID during open_bplus_tree() MUST NOT scrub/destroy committed gen 2!
	mut pg_10a := pages.open_memory(pages.PagerConfig{
		page_size:    512
		max_pages:    32
		durability:   .memory_only
		checksum:     .none_checksum
		zero_on_free: true
	})!
	defer {
		pg_10a.destroy()
	}
	mut bt_10a := create_bplus_tree(mut pg_10a, cfg)!
	defer {
		bt_10a.destroy()
	}
	// Writes on first put (gen 2 -> alt B): 1) alloc leaf, 2) write leaf, 3) write alt B, 4) mirror primary A (FAULT!).
	pg_10a.set_fault(pages.FaultSpec{
		kind:      .io_write_error
		lifetime:  .one_shot
		after_ops: 4
	})!
	if _ := bt_10a.put(mut pg_10a, k1, v_sib) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	pg_10a.clear_fault()
	// Arm one-shot corrupt_byte on read #2 (alt B) flipping root_id byte (offset 32+8 = 40) to an unallocated id!
	pg_10a.set_fault(pages.FaultSpec{
		kind:           .corrupt_byte
		lifetime:       .one_shot
		after_ops:      2
		corrupt_offset: 40
		corrupt_mask:   0x10
	})!
	mut bt_10a_re := open_bplus_tree(mut pg_10a, bt_10a.meta_page_id(), cfg)!
	defer {
		bt_10a_re.destroy()
	}
	pg_10a.clear_fault()
	// Committed gen 2 MUST survive (NOT scrubbed back to empty gen 1)!
	assert bt_10a_re.generation() == 2
	assert bt_10a_re.len() == 1
	mut g10a := bt_10a_re.get(mut pg_10a, k1)!
	assert g10a.is_found() && pages.equal_bytes(g10a.value_view(), v_sib)
	g10a.destroy()

	// 10a-2 (M1): Same one-shot .corrupt_byte hitting BTM0 magic (offset 32) under .crc32c after
	//       failed mirror write MUST ALSO retry cleanly and recover committed gen 2!
	mut pg_10ac := make_mem_pager(512, 32)!
	defer {
		pg_10ac.destroy()
	}
	mut bt_10ac := create_bplus_tree(mut pg_10ac, cfg)!
	defer {
		bt_10ac.destroy()
	}
	pg_10ac.set_fault(pages.FaultSpec{
		kind:      .io_write_error
		lifetime:  .one_shot
		after_ops: 4
	})!
	if _ := bt_10ac.put(mut pg_10ac, k1, v_sib) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	pg_10ac.clear_fault()
	pg_10ac.set_fault(pages.FaultSpec{
		kind:           .corrupt_byte
		lifetime:       .one_shot
		after_ops:      2
		corrupt_offset: 32
		corrupt_mask:   0xff
	})!
	mut bt_10ac_re := open_bplus_tree(mut pg_10ac, bt_10ac.meta_page_id(), cfg)!
	defer {
		bt_10ac_re.destroy()
	}
	pg_10ac.clear_fault()
	assert bt_10ac_re.generation() == 2
	assert bt_10ac_re.len() == 1

	// 10b (B2): Pre-planning ABA destroy_pages — two handles opened on Tree 1; Handle 2 destroys
	//      Tree 1; Tree 2 reuses the exact same meta & root slots; stale Handle 1 calls
	//      destroy_pages() -> MUST fail closed BEFORE collecting/freeing Tree 2's root!
	mut pg_10b := make_mem_pager(512, 32)!
	defer {
		pg_10b.destroy()
	}
	mut bt_10b_1 := create_bplus_tree(mut pg_10b, cfg)!
	defer {
		bt_10b_1.destroy()
	}
	bt_10b_1.put(mut pg_10b, k1, v_sib)!
	mut bt_10b_2 := open_bplus_tree(mut pg_10b, bt_10b_1.meta_page_id(), cfg)!
	bt_10b_2.destroy_pages(mut pg_10b)!
	assert pg_10b.page_count() == 0
	mut bt_10b_new := create_bplus_tree(mut pg_10b, cfg)!
	defer {
		bt_10b_new.destroy()
	}
	bt_10b_new.put(mut pg_10b, k2, v_sib)!
	assert bt_10b_new.meta_page_id() == bt_10b_1.meta_page_id()
	assert bt_10b_new.root_page_id() == bt_10b_1.root_page_id()
	if _ := bt_10b_1.destroy_pages(mut pg_10b) {
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_index
		errors.destroy_error(err)
	}
	// Tree 2's meta and root MUST remain 100% intact!
	mut g10b := bt_10b_new.get(mut pg_10b, k2)!
	assert g10b.is_found() && pages.equal_bytes(g10b.value_view(), v_sib)
	g10b.destroy()

	// 10c (H3): Two handles opened on the same empty tree; Handle 1 inserts k1 (gen 2);
	//      stale Handle 2 attempting insert(k2) MUST fail closed with err_cursor_invalidated
	//      instead of silently overwriting Handle 1's committed root!
	mut pg_10c := make_mem_pager(512, 32)!
	defer {
		pg_10c.destroy()
	}
	mut bt_10c_1 := create_bplus_tree(mut pg_10c, cfg)!
	defer {
		bt_10c_1.destroy()
	}
	mut bt_10c_2 := open_bplus_tree(mut pg_10c, bt_10c_1.meta_page_id(), cfg)!
	defer {
		bt_10c_2.destroy()
	}
	bt_10c_1.insert(mut pg_10c, k1, v_sib)!
	if _ := bt_10c_2.insert(mut pg_10c, k2, v_sib) {
		assert false
	} else {
		assert errors.code_of(err) == err_cursor_invalidated
		errors.destroy_error(err)
	}
	if _ := bt_10c_2.destroy_pages(mut pg_10c) {
		assert false
	} else {
		assert errors.code_of(err) == err_cursor_invalidated
		errors.destroy_error(err)
	}
	mut g10c := bt_10c_1.get(mut pg_10c, k1)!
	assert g10c.is_found() && pages.equal_bytes(g10c.value_view(), v_sib)
	g10c.destroy()

	// 10d (H4): Noncontiguous alt-slot recovery under .crc32c! Primary A=1, unrelated=2, Alt B=3;
	//      first put commits gen 2 to Alt B, then primary A mirror suffers 40B torn write (CRC fail)
	//      -> fresh open_bplus_tree locates reciprocal Alt B via cold scan and recovers gen 2!
	mut pg_10d := make_mem_pager(512, 32)!
	defer {
		pg_10d.destroy()
	}
	pa_d := pg_10d.allocate_page(.meta_page)!
	_ = pg_10d.allocate_page(.data_page)!
	pb_d := pg_10d.allocate_page(.meta_page)!
	assert pb_d.raw() == pa_d.raw() + 2
	write_meta_page(mut pg_10d, pa_d, BTreeMeta{
		root_id:         pages.PageId{}
		alt_meta_id:     pb_d
		primary_meta_id: pa_d
		entry_count:     0
		generation:      1
		height:          0
	})!
	write_meta_page(mut pg_10d, pb_d, BTreeMeta{
		root_id:         pages.PageId{}
		alt_meta_id:     pb_d
		primary_meta_id: pa_d
		entry_count:     0
		generation:      0
		height:          0
	})!
	mut bt_10d := open_bplus_tree(mut pg_10d, pa_d, cfg)!
	defer {
		bt_10d.destroy()
	}
	pg_10d.set_fault(pages.FaultSpec{
		kind:       .torn_write
		lifetime:   .one_shot
		after_ops:  4
		torn_bytes: 40
	})!
	if _ := bt_10d.put(mut pg_10d, k1, v_sib) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	pg_10d.clear_fault()
	mut bt_10d_re := open_bplus_tree(mut pg_10d, pa_d, cfg)!
	defer {
		bt_10d_re.destroy()
	}
	assert bt_10d_re.generation() == 2
	assert bt_10d_re.alt_meta_id == pb_d
	mut g10d := bt_10d_re.get(mut pg_10d, k1)!
	assert g10d.is_found() && pages.equal_bytes(g10d.value_view(), v_sib)
	g10d.destroy()

	// 10e (M5): Closed pager MUST return err_closed on normal BPlusTree ops AND on interrupted
	//      destroy_pages() retry (preserving destroy_plan instead of silently returning ok)!
	mut pg_10e := make_mem_pager(512, 32)!
	defer {
		pg_10e.destroy()
	}
	mut bt_10e := create_bplus_tree(mut pg_10e, cfg)!
	defer {
		bt_10e.destroy()
	}
	bt_10e.put(mut pg_10e, k1, v_sib)!
	// Normal op on closed pager returns err_closed (not err_corrupt_index).
	mut pg_10e2 := make_mem_pager(512, 16)!
	defer {
		pg_10e2.destroy()
	}
	mut bt_10e2 := create_bplus_tree(mut pg_10e2, cfg)!
	defer {
		bt_10e2.destroy()
	}
	pg_10e2.close()!
	if _ := bt_10e2.put(mut pg_10e2, k1, v_sib) {
		assert false
	} else {
		assert errors.code_of(err) == err_closed
		errors.destroy_error(err)
	}
	// Interrupted destroy_pages followed by close() MUST return err_closed and keep destroy_plan!
	pg_10e.set_fault(pages.FaultSpec{
		kind:      .io_write_error
		lifetime:  .one_shot
		after_ops: 2
	})!
	if _ := bt_10e.destroy_pages(mut pg_10e) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	pg_10e.clear_fault()
	plan_len_before_close := bt_10e.destroy_plan.len
	assert plan_len_before_close > 0
	pg_10e.close()!
	if _ := bt_10e.destroy_pages(mut pg_10e) {
		assert false
	} else {
		assert errors.code_of(err) == err_closed
		errors.destroy_error(err)
	}
	assert bt_10e.destroy_plan.len == plan_len_before_close

	// 10f: Stale handle get(), stale fenced destroy_pages(), consumed one-shot fault in range(),
	//      and sticky-fault refusal on dead-slot open_bplus_tree().
	// 10f-1: Stale handle get() fails closed with err_cursor_invalidated even if sibling reuses old root.
	mut pg_10f := make_mem_pager(512, 32)!
	defer {
		pg_10f.destroy()
	}
	mut bt_10f_1 := create_bplus_tree(mut pg_10f, cfg)!
	defer {
		bt_10f_1.destroy()
	}
	bt_10f_1.put(mut pg_10f, k1, v_sib)!
	mut bt_10f_stale := open_bplus_tree(mut pg_10f, bt_10f_1.meta_page_id(), cfg)!
	defer {
		bt_10f_stale.destroy()
	}
	bt_10f_1.put(mut pg_10f, k2, v_sib)!
	mut bt_10f_sib := create_bplus_tree(mut pg_10f, cfg)!
	defer {
		bt_10f_sib.destroy()
	}
	bt_10f_sib.put(mut pg_10f, k_sib, v_sib)!
	if mut g_st := bt_10f_stale.get(mut pg_10f, k1) {
		g_st.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_cursor_invalidated
		errors.destroy_error(err)
	}

	// 10f-2: Stale fenced handle destroy_pages() fails closed after reopened handle supersedes root
	//        and sibling reuses the old root PageId (sibling remains intact!).
	mut pg_10f2 := make_mem_pager(512, 32)!
	defer {
		pg_10f2.destroy()
	}
	mut bt_f2 := create_bplus_tree(mut pg_10f2, cfg)!
	defer {
		bt_f2.destroy()
	}
	bt_f2.put(mut pg_10f2, k1, v_sib)!
	// Fence bt_f2 on 2nd put via 84B late torn write (leaves old root in bt_f2.root_id).
	pg_10f2.set_fault(pages.FaultSpec{
		kind:       .torn_write
		lifetime:   .one_shot
		after_ops:  3
		torn_bytes: 84
	})!
	if _ := bt_f2.put(mut pg_10f2, k2, v_sib) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	pg_10f2.clear_fault()
	assert bt_f2.fenced
	// Reopen, mutate twice (freeing superseded root + advancing generation > bt_f2.generation + 1).
	mut bt_f2_live := open_bplus_tree(mut pg_10f2, bt_f2.meta_page_id(), cfg)!
	defer {
		bt_f2_live.destroy()
	}
	bt_f2_live.put(mut pg_10f2, k3, v_sib)!
	mut bt_f2_sib := create_bplus_tree(mut pg_10f2, cfg)!
	defer {
		bt_f2_sib.destroy()
	}
	bt_f2_sib.put(mut pg_10f2, k_sib, v_sib)!
	if _ := bt_f2.destroy_pages(mut pg_10f2) {
		assert false
	} else {
		assert errors.code_of(err) == err_cursor_invalidated
		errors.destroy_error(err)
	}
	mut gf2_sib := bt_f2_sib.get(mut pg_10f2, k_sib)!
	assert gf2_sib.is_found() && pages.equal_bytes(gf2_sib.value_view(), v_sib)
	gf2_sib.destroy()

	// 10f-3: Consumed one-shot .corrupt_byte in range() hiding committed non-empty alt slot MUST
	//        retry cleanly instead of constructing a false empty done=true cursor!
	mut pg_10f3 := make_mem_pager(512, 32)!
	defer {
		pg_10f3.destroy()
	}
	mut bt_10f3 := create_bplus_tree(mut pg_10f3, cfg)!
	defer {
		bt_10f3.destroy()
	}
	mut bt_10f3_h2 := open_bplus_tree(mut pg_10f3, bt_10f3.meta_page_id(), cfg)!
	defer {
		bt_10f3_h2.destroy()
	}
	// Commit gen 2 to alt B, fail primary A mirror -> primary A is empty gen 1, alt B is gen 2 (1 key).
	pg_10f3.set_fault(pages.FaultSpec{
		kind:      .io_write_error
		lifetime:  .one_shot
		after_ops: 4
	})!
	if _ := bt_10f3.put(mut pg_10f3, k1, v_sib) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	pg_10f3.clear_fault()
	// Arm one-shot corrupt_byte on read #2 (alt B) before calling range() on handle 2!
	pg_10f3.set_fault(pages.FaultSpec{
		kind:           .corrupt_byte
		lifetime:       .one_shot
		after_ops:      2
		corrupt_offset: 32
		corrupt_mask:   0xff
	})!
	mut cur_10f3 := bt_10f3_h2.range(mut pg_10f3, unbounded_bound(), unbounded_bound())!
	defer {
		cur_10f3.destroy()
	}
	pg_10f3.clear_fault()
	mut e10f3, ok10f3 := cur_10f3.next(mut pg_10f3)!
	assert ok10f3 && pages.equal_bytes(e10f3.key_view(), k1)
	e10f3.destroy()

	// 10f-4: Sticky read fault on genuine crash-dead slot refuses open_bplus_tree (fail-closed)
	//        instead of returning a handle with an unscrubbed dead slot!
	mut pg_10f4 := make_mem_pager(512, 32)!
	defer {
		pg_10f4.destroy()
	}
	mut bt_10f4 := create_bplus_tree(mut pg_10f4, cfg)!
	m10f4 := bt_10f4.meta_page_id()
	a10f4 := bt_10f4.alt_meta_id
	bt_10f4.destroy()
	write_meta_page(mut pg_10f4, a10f4, BTreeMeta{
		root_id:         pages.new_page_id(9)!
		alt_meta_id:     a10f4
		primary_meta_id: m10f4
		entry_count:     1
		generation:      2
		height:          1
	})!
	pg_10f4.set_fault(pages.FaultSpec{
		kind:           .corrupt_byte
		lifetime:       .sticky
		after_ops:      99
		corrupt_offset: 32
		corrupt_mask:   0x01
	})!
	if mut bt_10f4_bad := open_bplus_tree(mut pg_10f4, m10f4, cfg) {
		bt_10f4_bad.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	pg_10f4.clear_fault()

	// 10g-1 (Rev M-1 + Astra B2): Remove-last-entry commits empty gen G then mirror write fails
	//        (fencing handle with has_fenced_pending == false); reopened handle inserts k2 at G+1;
	//        stale fenced handle's destroy_pages() MUST reject with err_cursor_invalidated!
	mut pg_10g1 := make_mem_pager(512, 32)!
	defer {
		pg_10g1.destroy()
	}
	mut bt_10g1 := create_bplus_tree(mut pg_10g1, cfg)!
	defer {
		bt_10g1.destroy()
	}
	bt_10g1.put(mut pg_10g1, k1, v_sib)!
	// Writes during remove of sole key: 1) write target_meta, 2) free old leaf, 3) mirror other_meta (FAULT!).
	pg_10g1.set_fault(pages.FaultSpec{
		kind:      .io_write_error
		lifetime:  .one_shot
		after_ops: 3
	})!
	if _ := bt_10g1.remove(mut pg_10g1, k1) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	pg_10g1.clear_fault()
	assert bt_10g1.fenced
	mut bt_10g1_re := open_bplus_tree(mut pg_10g1, bt_10g1.meta_page_id(), cfg)!
	defer {
		bt_10g1_re.destroy()
	}
	bt_10g1_re.put(mut pg_10g1, k2, v_sib)!
	if _ := bt_10g1.destroy_pages(mut pg_10g1) {
		assert false
	} else {
		assert errors.code_of(err) == err_cursor_invalidated
		errors.destroy_error(err)
	}
	mut g10g1 := bt_10g1_re.get(mut pg_10g1, k2)!
	assert g10g1.is_found() && pages.equal_bytes(g10g1.value_view(), v_sib)
	g10g1.destroy()

	// 10g-2 (Astra H3): Sticky .corrupt_byte hiding committed non-empty alt slot while primary
	//        stays at old empty gen 1 MUST fail closed with err_io_failed on open_bplus_tree()
	//        and range() (never silently accept stale empty gen 1)!
	mut pg_10g2 := make_mem_pager(512, 32)!
	defer {
		pg_10g2.destroy()
	}
	mut bt_10g2 := create_bplus_tree(mut pg_10g2, cfg)!
	defer {
		bt_10g2.destroy()
	}
	mut bt_10g2_h2 := open_bplus_tree(mut pg_10g2, bt_10g2.meta_page_id(), cfg)!
	defer {
		bt_10g2_h2.destroy()
	}
	pg_10g2.set_fault(pages.FaultSpec{
		kind:      .io_write_error
		lifetime:  .one_shot
		after_ops: 4
	})!
	if _ := bt_10g2.put(mut pg_10g2, k1, v_sib) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	pg_10g2.clear_fault()
	assert bt_10g2.fenced
	assert bt_10g2.generation() == 2
	pg_10g2.set_fault(pages.FaultSpec{
		kind:           .corrupt_byte
		lifetime:       .sticky
		after_ops:      2
		corrupt_offset: 32
		corrupt_mask:   0xff
	})!
	if mut bt_bad_s := open_bplus_tree(mut pg_10g2, bt_10g2.meta_page_id(), cfg) {
		bt_bad_s.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	pg_10g2.set_fault(pages.FaultSpec{
		kind:           .corrupt_byte
		lifetime:       .sticky
		after_ops:      2
		corrupt_offset: 32
		corrupt_mask:   0xff
	})!
	if mut cur_bad_s := bt_10g2_h2.range(mut pg_10g2, unbounded_bound(), unbounded_bound()) {
		cur_bad_s.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	pg_10g2.clear_fault()

	// 10g-3 (Astra H4): Freeing and reallocating a height-1 root page as a replacement leaf
	//        without changing meta generation MUST be rejected by range() with err_cursor_invalidated!
	mut pg_10g3 := make_mem_pager(512, 32)!
	defer {
		pg_10g3.destroy()
	}
	mut bt_10g3 := create_bplus_tree(mut pg_10g3, cfg)!
	defer {
		bt_10g3.destroy()
	}
	bt_10g3.put(mut pg_10g3, k1, v_sib)!
	old_r3 := bt_10g3.root_page_id()
	pg_10g3.free_page(old_r3)!
	pg_10g3.ensure_allocated(old_r3, .index_leaf)!
	mut r3_ents := [LeafEntry{
		key: clone_bytes(k_sib)
		val: clone_bytes(v_sib)
	}]
	defer {
		r3_ents[0].destroy()
		unsafe { r3_ents.free() }
	}
	r3_pay := encode_leaf_payload(r3_ents)!
	defer {
		unsafe { r3_pay.free() }
	}
	mut r3_pg := pages.new_page(old_r3, .index_leaf, 512)!
	defer {
		r3_pg.destroy()
	}
	r3_pg.set_payload(r3_pay, bt_10g3.generation())!
	pg_10g3.write_page(&r3_pg)!
	if mut cur_r3_bad := bt_10g3.range(mut pg_10g3, unbounded_bound(), unbounded_bound()) {
		cur_r3_bad.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_cursor_invalidated
		errors.destroy_error(err)
	}

	// 10g-4 (Rev M-1 + Astra MEDIUM): Height-2 remove that collapses root (promoting existing
	//        child leaf without new allocation) fences on post-meta sync failure under .fsync_data
	//        -> fenced destroy_pages() MUST accept promoted child in seen and reclaim all pages!
	mut pg_10g4 := pages.open_memory(pages.PagerConfig{
		page_size:    512
		max_pages:    32
		durability:   .fsync_data
		checksum:     .crc32c
		zero_on_free: true
	})!
	defer {
		pg_10g4.destroy()
	}
	mut bt_10g4 := create_bplus_tree(mut pg_10g4, sp_cfg)!
	defer {
		bt_10g4.destroy()
	}
	bt_10g4.put(mut pg_10g4, k1, big_v)!
	bt_10g4.put(mut pg_10g4, k2, big_v)!
	bt_10g4.put(mut pg_10g4, k3, big_v)!
	assert bt_10g4.height() == 2
	// Left leaf holds sole key k1; removing k1 empties left leaf and collapses height-2 root
	// directly to the existing right leaf (newly_alloc is empty, so sync #1 is the implicit sync
	// inside write_meta_page!).
	pg_10g4.set_fault(pages.FaultSpec{
		kind:      .io_sync_error
		lifetime:  .one_shot
		after_ops: 1
	})!
	if _ := bt_10g4.remove(mut pg_10g4, k1) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	pg_10g4.clear_fault()
	assert bt_10g4.fenced
	assert bt_10g4.has_fenced_pending
	bt_10g4.destroy_pages(mut pg_10g4)!
	assert pg_10g4.page_count() == 0

	// 10g-5 (Astra HIGH + Rev L-2): Active RangeCursor with sticky .corrupt_byte hiding newer
	//        published alt slot (while primary A and its gen-3 leaf remain intact) MUST fail
	//        closed with err_io_failed instead of falling back to stale gen-3 cached leaf!
	mut pg_10g5 := make_mem_pager(512, 32)!
	defer {
		pg_10g5.destroy()
	}
	mut bt_10g5 := create_bplus_tree(mut pg_10g5, cfg)!
	defer {
		bt_10g5.destroy()
	}
	bt_10g5.put(mut pg_10g5, k1, v_sib)!
	bt_10g5.put(mut pg_10g5, k2, v_sib)!
	assert bt_10g5.generation() == 3
	mut cur_10g5 := bt_10g5.range(mut pg_10g5, unbounded_bound(), unbounded_bound())!
	defer {
		cur_10g5.destroy()
	}
	mut e10g5_0, ok10g5_0 := cur_10g5.next(mut pg_10g5)!
	assert ok10g5_0
	e10g5_0.destroy()
	// Publish gen 4 to alt B while keeping primary A and its gen-3 leaf intact (e.g. crash before
	// old-leaf reclaim & mirror write).
	write_meta_page(mut pg_10g5, bt_10g5.alt_meta_id, BTreeMeta{
		root_id:         bt_10g5.root_page_id()
		alt_meta_id:     bt_10g5.alt_meta_id
		primary_meta_id: bt_10g5.meta_id
		entry_count:     bt_10g5.len() + 1
		generation:      4
		height:          bt_10g5.height()
	})!
	// Read #1 = primary A, read #2 = gen-3 leaf spine, read #3 = alt B (corrupted by sticky fault!).
	pg_10g5.set_fault(pages.FaultSpec{
		kind:           .corrupt_byte
		lifetime:       .sticky
		after_ops:      3
		corrupt_offset: 32
		corrupt_mask:   0xff
	})!
	if mut e10g5_1, _ := cur_10g5.next(mut pg_10g5) {
		e10g5_1.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	pg_10g5.clear_fault()
}
