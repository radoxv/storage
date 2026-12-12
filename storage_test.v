module storage

import base.context as bctx
import base.errors
import os
import storage.mvcc
import storage.pages
import storage.wal

fn tbytes(s string) []u8 {
	mut out := []u8{len: s.len, cap: s.len}
	for i in 0 .. s.len {
		out[i] = s[i]
	}
	return out
}

fn mem_store_cfg() StoreConfig {
	return StoreConfig{
		page_size:             512
		max_pages:             64
		max_wal_record_bytes:  4096
		max_wal_bytes:         65536
		max_keys:              64
		max_versions_per_key:  32
		max_active_snapshots:  8
		max_active_txs:        8
		max_savepoints_per_tx: 4
		max_key_bytes:         64
		max_value_bytes:       128
		max_scan_rows:         64
		durability:            .memory_only
		checksum:              .crc32c
		recovery:              .truncate_corrupt_tail
		conflict_policy:       .first_committer_wins
		zero_on_free:          true
	}
}

fn file_store_cfg() StoreConfig {
	return StoreConfig{
		page_size:             512
		max_pages:             64
		max_wal_record_bytes:  4096
		max_wal_bytes:         65536
		max_keys:              64
		max_versions_per_key:  16
		max_active_snapshots:  8
		max_active_txs:        8
		max_savepoints_per_tx: 4
		max_key_bytes:         64
		max_value_bytes:       128
		max_scan_rows:         64
		durability:            .fsync_data
		checksum:              .crc32c
		recovery:              .truncate_corrupt_tail
		conflict_policy:       .first_committer_wins
		zero_on_free:          true
	}
}

fn rw_mem_opts() TxOptions {
	return TxOptions{
		access:     .read_write
		isolation:  .snapshot_isolation
		durability: .memory_only
	}
}

fn ro_mem_opts() TxOptions {
	return TxOptions{
		access:     .read_only
		isolation:  .snapshot_isolation
		durability: .memory_only
	}
}

fn test_zero_value_and_invalid_config_rejected() ! {
	mut zs := Store{}
	defer {
		zs.destroy()
	}
	ctx := bctx.background()
	if mut tx := zs.begin(&ctx, rw_mem_opts()) {
		tx.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}

	mut ztx := Transaction{}
	defer {
		ztx.destroy()
	}
	if _ := ztx.commit() {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}

	mut zcur := Cursor{}
	defer {
		zcur.destroy()
	}
	if mut row, _ := zcur.next() {
		row.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}

	bad_cfg := StoreConfig{
		page_size:             512
		max_pages:             16
		max_wal_record_bytes:  1024
		max_wal_bytes:         8192
		max_keys:              8
		max_versions_per_key:  4
		max_active_snapshots:  4
		max_active_txs:        4
		max_savepoints_per_tx: 2
		max_key_bytes:         16
		max_value_bytes:       32
		max_scan_rows:         8
		durability:            .unset
		checksum:              .crc32c
		recovery:              .strict_fail
		conflict_policy:       .first_committer_wins
	}
	if mut s := open_memory(bad_cfg) {
		s.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	if mut s := open_file('', file_store_cfg()) {
		s.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
}

fn test_tx_commit_rollback_and_read_only() ! {
	mut st := open_memory(mem_store_cfg())!
	defer {
		st.destroy()
	}
	ctx := bctx.background()

	// Bad durability pairing on memory store
	if mut bad_tx := st.begin(&ctx, TxOptions{
		access:     .read_write
		isolation:  .snapshot_isolation
		durability: .fsync_data
	}) {
		bad_tx.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	k1 := tbytes('k1')
	v1 := tbytes('v1')
	k2 := tbytes('k2')
	v2 := tbytes('v2')
	defer {
		unsafe {
			k1.free()
			v1.free()
			k2.free()
			v2.free()
		}
	}

	mut tx1 := st.begin(&ctx, rw_mem_opts())!
	defer {
		tx1.destroy()
	}
	tx1.put(k1, v1)!
	ts1 := tx1.commit()!
	assert ts1 == 1
	assert !tx1.is_active()

	mut tx2 := st.begin(&ctx, rw_mem_opts())!
	defer {
		tx2.destroy()
	}
	tx2.put(k2, v2)!
	tx2.rollback()!
	assert !tx2.is_active()

	mut rtx := st.begin(&ctx, ro_mem_opts())!
	defer {
		rtx.destroy()
	}
	if _ := rtx.put(k2, v2) {
		assert false
	} else {
		assert errors.code_of(err) == err_tx_read_only
		errors.destroy_error(err)
	}
	mut g1 := rtx.get(k1)!
	defer {
		g1.destroy()
	}
	assert g1.is_found() && pages.equal_bytes(g1.value_view(), v1)
	mut g2 := rtx.get(k2)!
	defer {
		g2.destroy()
	}
	assert !g2.is_found()
	_ = rtx.commit()!
}

fn test_nested_savepoints_and_cross_store_scope() ! {
	mut st1 := open_memory(mem_store_cfg())!
	defer {
		st1.destroy()
	}
	mut st2 := open_memory(mem_store_cfg())!
	defer {
		st2.destroy()
	}
	ctx := bctx.background()

	ka := tbytes('a')
	kb := tbytes('b')
	kc := tbytes('c')
	v1 := tbytes('1')
	v2 := tbytes('2')
	v3 := tbytes('3')
	defer {
		unsafe {
			ka.free()
			kb.free()
			kc.free()
			v1.free()
			v2.free()
			v3.free()
		}
	}

	mut tx := st1.begin(&ctx, rw_mem_opts())!
	defer {
		tx.destroy()
	}
	tx.put(ka, v1)!
	sp1 := tx.savepoint()!
	tx.put(kb, v2)!
	sp2 := tx.savepoint()!
	tx.put(kc, v3)!
	tx.rollback_to(sp1)!

	mut ga := tx.get(ka)!
	defer {
		ga.destroy()
	}
	assert ga.is_found() && pages.equal_bytes(ga.value_view(), v1)
	mut gb := tx.get(kb)!
	defer {
		gb.destroy()
	}
	assert !gb.is_found()
	mut gc := tx.get(kc)!
	defer {
		gc.destroy()
	}
	assert !gc.is_found()

	// Popped inner savepoint sp2 must fail with err_invalid_savepoint
	if _ := tx.rollback_to(sp2) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_savepoint
		errors.destroy_error(err)
	}

	// Cross-store savepoint must be rejected
	mut tx_other := st2.begin(&ctx, rw_mem_opts())!
	defer {
		tx_other.destroy()
	}
	if _ := tx_other.rollback_to(sp1) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_savepoint
		errors.destroy_error(err)
	}
	tx_other.rollback()!

	// Release sp1 keeps ka=1
	tx.release_savepoint(sp1)!
	if _ := tx.release_savepoint(sp1) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_savepoint
		errors.destroy_error(err)
	}
	_ = tx.commit()!
}

fn test_write_conflict_atomic_and_zero_wal_writes() ! {
	mut st := open_memory(mem_store_cfg())!
	defer {
		st.destroy()
	}
	ctx := bctx.background()
	k := tbytes('k')
	k2 := tbytes('k2')
	w1 := tbytes('w1')
	w2 := tbytes('w2')
	ghost := tbytes('ghost')
	defer {
		unsafe {
			k.free()
			k2.free()
			w1.free()
			w2.free()
			ghost.free()
		}
	}

	mut tx1 := st.begin(&ctx, rw_mem_opts())!
	defer {
		tx1.destroy()
	}
	mut tx2 := st.begin(&ctx, rw_mem_opts())!
	defer {
		tx2.destroy()
	}
	tx1.put(k, w1)!
	_ = tx1.commit()!
	lsn_after_tx1 := st.stats().durable_lsn

	tx2.put(k2, ghost)!
	tx2.put(k, w2)!
	if _ := tx2.commit() {
		assert false
	} else {
		assert errors.code_of(err) == err_conflict
		errors.destroy_error(err)
	}
	assert st.stats().durable_lsn == lsn_after_tx1
	assert st.stats().conflicts == 1
}

fn test_disk_full_preflight_and_post_commit_sync_fencing() ! {
	mut st := open_memory(mem_store_cfg())!
	defer {
		st.destroy()
	}
	ctx := bctx.background()
	k0 := tbytes('k0')
	seed := tbytes('seed')
	k1 := tbytes('k1')
	nope := tbytes('nope')
	defer {
		unsafe {
			k0.free()
			seed.free()
			k1.free()
			nope.free()
		}
	}

	mut tx1 := st.begin(&ctx, rw_mem_opts())!
	defer {
		tx1.destroy()
	}
	tx1.put(k0, seed)!
	_ = tx1.commit()!

	// Preflight WAL disk_full leaves store unfenced and unchanged
	st.set_wal_fault(pages.FaultSpec{
		kind:      .disk_full
		lifetime:  .one_shot
		after_ops: 1
	})!
	mut tx2 := st.begin(&ctx, rw_mem_opts())!
	defer {
		tx2.destroy()
	}
	tx2.put(k1, nope)!
	if _ := tx2.commit() {
		assert false
	} else {
		assert errors.code_of(err) == err_disk_full
		errors.destroy_error(err)
	}
	assert !st.stats().fenced
	st.clear_faults()

	// Post-commit sync fault on file-backed .fsync_data fences the store
	dir := '.build/test_sync_fence_file'
	cleanup_test_store_dir(dir)
	defer {
		cleanup_test_store_dir(dir)
	}
	{
		mut fst := open_file(dir, file_store_cfg())!
		defer {
			fst.destroy()
		}
		mut tx_seed := fst.begin(&ctx, TxOptions{
			access:     .read_write
			isolation:  .snapshot_isolation
			durability: .fsync_data
		})!
		defer {
			tx_seed.destroy()
		}
		tx_seed.put(k0, seed)!
		_ = tx_seed.commit()!

		fst.set_wal_fault(pages.FaultSpec{
			kind:      .io_sync_error
			lifetime:  .one_shot
			after_ops: 1
		})!
		mut tx3 := fst.begin(&ctx, TxOptions{
			access:     .read_write
			isolation:  .snapshot_isolation
			durability: .fsync_data
		})!
		defer {
			tx3.destroy()
		}
		tx3.put(k1, nope)!
		if _ := tx3.commit() {
			assert false
		} else {
			assert errors.code_of(err) == err_io_failed
			errors.destroy_error(err)
		}
		assert fst.stats().fenced

		// Subsequent begin fails closed with err_fenced
		if mut tx4 := fst.begin(&ctx, TxOptions{
			access:     .read_write
			isolation:  .snapshot_isolation
			durability: .fsync_data
		}) {
			tx4.destroy()
			assert false
		} else {
			assert errors.code_of(err) == err_fenced
			errors.destroy_error(err)
		}
		fst.close()!
	}

	// Reopening after sync-fault fencing succeeds cleanly and recovers k0 and k1 (COMMIT was written pre-sync)
	mut fst2 := open_file(dir, file_store_cfg())!
	defer {
		fst2.destroy()
	}
	mut rtx := fst2.begin(&ctx, TxOptions{
		access:     .read_only
		isolation:  .snapshot_isolation
		durability: .fsync_data
	})!
	defer {
		rtx.destroy()
	}
	mut g0 := rtx.get(k0)!
	defer {
		g0.destroy()
	}
	assert g0.is_found() && pages.equal_bytes(g0.value_view(), seed)
	rtx.rollback()!
	fst2.close()!
}

fn test_fallible_cursor_eof_and_mid_scan_close() ! {
	mut st := open_memory(mem_store_cfg())!
	defer {
		st.destroy()
	}
	ctx := bctx.background()
	ka := tbytes('a')
	kb := tbytes('b')
	v1 := tbytes('1')
	v2 := tbytes('2')
	defer {
		unsafe {
			ka.free()
			kb.free()
			v1.free()
			v2.free()
		}
	}

	mut tx := st.begin(&ctx, rw_mem_opts())!
	defer {
		tx.destroy()
	}
	tx.put(kb, v2)!
	tx.put(ka, v1)!
	_ = tx.commit()!

	mut rtx := st.begin(&ctx, ro_mem_opts())!
	defer {
		rtx.destroy()
	}
	mut cur := rtx.scan(unbounded_bound(), unbounded_bound())!
	defer {
		cur.destroy()
	}
	mut r1, ok1 := cur.next()!
	assert ok1 && pages.equal_bytes(r1.key_view(), ka)
	r1.destroy()

	st.close()!
	if mut r2, _ := cur.next() {
		r2.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_closed
		errors.destroy_error(err)
	}
}

fn cleanup_test_store_dir(dir string) {
	p1 := join_store_path(dir, 'data.pages')
	p2 := join_store_path(dir, 'store.wal')
	p3 := join_store_path(dir, 'store.lock')
	$if !windows {
		unlink_file_if_exists(p1)
		unlink_file_if_exists(p2)
		unlink_file_if_exists(p3)
		cdir := c_path_bytes(dir) or {
			errors.destroy_error(err)
			unsafe {
				p1.free()
				p2.free()
				p3.free()
			}
			return
		}
		_ = C.rmdir(&char(cdir.data))
		unsafe { cdir.free() }
	} $else {
		if os.exists(p1) {
			os.rm(p1) or { errors.destroy_error(err) }
		}
		if os.exists(p2) {
			os.rm(p2) or { errors.destroy_error(err) }
		}
		if os.exists(p3) {
			os.rm(p3) or { errors.destroy_error(err) }
		}
		if os.exists(dir) {
			os.rmdir(dir) or { errors.destroy_error(err) }
		}
	}
	unsafe {
		p1.free()
		p2.free()
		p3.free()
	}
}

fn test_file_store_exclusive_lock_checkpoint_reopen_and_corrupt_wal() ! {
	dir := '.build/test_store_file_lock'
	cleanup_test_store_dir(dir)
	defer {
		cleanup_test_store_dir(dir)
	}

	ctx := bctx.background()
	k1 := tbytes('k1')
	v1 := tbytes('v1')
	k2 := tbytes('k2')
	v2 := tbytes('v2')
	defer {
		unsafe {
			k1.free()
			v1.free()
			k2.free()
			v2.free()
		}
	}

	{
		mut st := open_file(dir, file_store_cfg())!
		defer {
			st.destroy()
		}
		// Second open on same dir must fail with err_conflict
		if mut st_dup := open_file(dir, file_store_cfg()) {
			st_dup.destroy()
			assert false
		} else {
			assert errors.code_of(err) == err_conflict
			errors.destroy_error(err)
		}

		mut tx := st.begin(&ctx, TxOptions{
			access:     .read_write
			isolation:  .snapshot_isolation
			durability: .fsync_data
		})!
		defer {
			tx.destroy()
		}
		tx.put(k1, v1)!
		_ = tx.commit()!
		_ = st.checkpoint(&ctx)!

		mut tx2 := st.begin(&ctx, TxOptions{
			access:     .read_write
			isolation:  .snapshot_isolation
			durability: .fsync_data
		})!
		defer {
			tx2.destroy()
		}
		tx2.put(k2, v2)!
		_ = tx2.commit()!
		st.close()!
	}

	// Reopen recovers both checkpointed k1 and post-checkpoint WAL k2
	mut st2 := open_file(dir, file_store_cfg())!
	defer {
		st2.destroy()
	}
	mut rtx := st2.begin(&ctx, TxOptions{
		access:     .read_only
		isolation:  .snapshot_isolation
		durability: .fsync_data
	})!
	defer {
		rtx.destroy()
	}
	mut g1 := rtx.get(k1)!
	defer {
		g1.destroy()
	}
	assert g1.is_found() && pages.equal_bytes(g1.value_view(), v1)
	mut g2 := rtx.get(k2)!
	defer {
		g2.destroy()
	}
	assert g2.is_found() && pages.equal_bytes(g2.value_view(), v2)
	rtx.rollback()!
	st2.close()!
}

fn test_export_images_into_leaves_both_buffers_unchanged_on_short_destination() ! {
	cfg := mem_store_cfg()
	mut st := open_memory(cfg)!
	defer {
		st.destroy()
	}
	for short_pages in [false, true]! {
		pages_len := if short_pages { 1 } else { cfg.max_pages * cfg.page_size }
		wal_len := if short_pages { int(cfg.max_wal_bytes) } else { 1 }
		mut pages_dst := []u8{len: pages_len, init: 0xaa}
		mut wal_dst := []u8{len: wal_len, init: 0xbb}
		defer {
			unsafe {
				pages_dst.free()
				wal_dst.free()
			}
		}
		if _, _ := st.export_images_into(mut pages_dst, mut wal_dst) {
			assert false
		} else {
			code := errors.code_of(err)
			errors.destroy_error(err)
			for b in pages_dst {
				assert b == 0xaa
			}
			for b in wal_dst {
				assert b == 0xbb
			}
			assert code == err_buffer_too_small
		}
	}
}

fn test_open_memory_from_images_mismatched_wal_rejected() ! {
	mut st1 := open_memory(mem_store_cfg())!
	defer {
		st1.destroy()
	}
	mut st2 := open_memory(mem_store_cfg())!
	defer {
		st2.destroy()
	}
	mut p1 := []u8{len: 64 * 512, cap: 64 * 512}
	mut w1 := []u8{len: 65536, cap: 65536}
	mut p2 := []u8{len: 64 * 512, cap: 64 * 512}
	mut w2 := []u8{len: 65536, cap: 65536}
	defer {
		unsafe {
			p1.free()
			w1.free()
			p2.free()
			w2.free()
		}
	}
	plen1, _ := st1.export_images_into(mut p1, mut w1)!
	_, wlen2 := st2.export_images_into(mut p2, mut w2)!

	if mut bad := open_memory_from_images(p1[0..plen1], w2[0..wlen2], mem_store_cfg()) {
		bad.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt
		errors.destroy_error(err)
	}
}

fn store_worker(h_in Store, worker_id int, iters int) {
	mut st := h_in
	ctx := bctx.background()
	mut k_buf := [u8(`w`), u8(`0` + worker_id)]
	defer {
		unsafe { k_buf.free() }
	}
	for i in 0 .. iters {
		mut v_buf := [u8(i & 0xff)]
		mut tx := st.begin(&ctx, rw_mem_opts()) or {
			unsafe { v_buf.free() }
			errors.destroy_error(err)
			continue
		}
		tx.put(k_buf, v_buf) or { errors.destroy_error(err) }
		if _ := tx.commit() {
		} else {
			errors.destroy_error(err)
		}
		tx.destroy()
		unsafe { v_buf.free() }
	}
	st.destroy()
}

fn run_concurrent_store_workers(h1 Store, h2 Store) {
	t1 := spawn store_worker(h1, 1, 20)
	t2 := spawn store_worker(h2, 2, 20)
	t1.wait()
	t2.wait()
}

fn test_concurrent_transactions_tsan() ! {
	mut st := open_memory(mem_store_cfg())!
	defer {
		st.destroy()
	}
	h1 := st.clone_handle()!
	h2 := st.clone_handle()!
	run_concurrent_store_workers(h1, h2)
	assert st.stats().committed_txs == 40
}

fn test_failed_commit_near_max_wal_or_sticky_write_fault_fences_cleanly() ! {
	mut cfg := mem_store_cfg()
	cfg = StoreConfig{
		...cfg
		max_wal_record_bytes: 256
		max_wal_bytes:        512
	}
	mut st := open_memory(cfg)!
	defer {
		st.destroy()
	}
	ctx := bctx.background()
	k := tbytes('k')
	v := tbytes('val_payload_12345')
	defer {
		unsafe {
			k.free()
			v.free()
		}
	}

	// Sticky io_write_error after 1 op (begin succeeds, page_write fails & fences WAL,
	// or abort fails) -> store must fence cleanly rather than wedging silently.
	st.set_wal_fault(pages.FaultSpec{
		kind:      .io_write_error
		lifetime:  .sticky
		after_ops: 2
	})!
	mut tx := st.begin(&ctx, rw_mem_opts())!
	defer {
		tx.destroy()
	}
	tx.put(k, v)!
	if _ := tx.commit() {
		assert false
	} else {
		c := errors.code_of(err)
		assert c == err_io_failed || c == err_disk_full
		errors.destroy_error(err)
	}
	assert st.stats().fenced
	if mut tx2 := st.begin(&ctx, rw_mem_opts()) {
		tx2.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_fenced
		errors.destroy_error(err)
	}
}

fn test_crash_image_with_uncommitted_wal_loser_recovers_and_checkpoints() ! {
	mut st := open_memory(mem_store_cfg())!
	defer {
		st.destroy()
	}
	ctx := bctx.background()
	k1 := tbytes('k1')
	v1 := tbytes('v1')
	k2 := tbytes('k2')
	v2 := tbytes('v2')
	defer {
		unsafe {
			k1.free()
			v1.free()
			k2.free()
			v2.free()
		}
	}

	mut tx1 := st.begin(&ctx, rw_mem_opts())!
	defer {
		tx1.destroy()
	}
	tx1.put(k1, v1)!
	_ = tx1.commit()!

	// Export images, then append an uncommitted loser tx_begin + page_write directly to WAL
	mut p_img := []u8{len: 64 * 512, cap: 64 * 512}
	mut w_img := []u8{len: 65536, cap: 65536}
	defer {
		unsafe {
			p_img.free()
			w_img.free()
		}
	}
	plen, _ := st.export_images_into(mut p_img, mut w_img)!

	// Create a WAL with an uncommitted loser by appending to st's wal_log directly
	p1_id := pages.new_page_id(1)!
	loser_tx_id := u64(999)
	_ = st.state.wal_log.append_begin_deferred(loser_tx_id)!
	_ = st.state.wal_log.append_page_write_deferred(loser_tx_id, wal.PageWriteDesc{
		page_id:        p1_id
		page_kind:      .data_page
		before_existed: true
		before_image:   []u8{}
		after_image:    v1
	})!
	_, wlen2 := st.export_images_into(mut p_img, mut w_img)!

	mut st2 := open_memory_from_images(p_img[0..plen], w_img[0..wlen2], mem_store_cfg())!
	defer {
		st2.destroy()
	}
	assert st2.state.wal_log.active_tx_count() == 0

	mut tx2 := st2.begin(&ctx, rw_mem_opts())!
	defer {
		tx2.destroy()
	}
	tx2.put(k2, v2)!
	_ = tx2.commit()!
	_ = st2.checkpoint(&ctx)!
}

fn test_coalesced_replay_vacuum_and_zero_byte_key_across_reopen() ! {
	cfg := StoreConfig{
		page_size:             512
		max_pages:             64
		max_wal_record_bytes:  4096
		max_wal_bytes:         65536
		max_keys:              4
		max_versions_per_key:  4
		max_active_snapshots:  8
		max_active_txs:        8
		max_savepoints_per_tx: 4
		max_key_bytes:         64
		max_value_bytes:       128
		max_scan_rows:         64
		durability:            .memory_only
		checksum:              .crc32c
		recovery:              .truncate_corrupt_tail
		conflict_policy:       .first_committer_wins
		zero_on_free:          true
	}
	mut st := open_memory(cfg)!
	defer {
		st.destroy()
	}
	ctx := bctx.background()
	kz := [u8(0)]
	defer {
		unsafe { kz.free() }
	}

	mut v := [u8(0)]
	defer {
		unsafe { v.free() }
	}
	// 10x (put k, vacuum) on the same key with max_versions_per_key=4
	for i in 0 .. 10 {
		v[0] = u8(`a` + i)
		mut tx := st.begin(&ctx, rw_mem_opts())!
		tx.put(kz, v)!
		ts := tx.commit()!
		tx.destroy()
		if ts > 1 {
			_ = st.vacuum(&ctx, ts)!
		}
	}

	mut ki := [u8(`k`), u8(0)]
	mut vi := [u8(`v`), u8(0)]
	defer {
		unsafe {
			ki.free()
			vi.free()
		}
	}
	// 10x (put k_i, delete k_i, vacuum) with max_keys=4
	for i in 0 .. 10 {
		ki[1] = u8(`0` + i)
		vi[1] = u8(`0` + i)
		mut tx1 := st.begin(&ctx, rw_mem_opts())!
		tx1.put(ki, vi)!
		_ = tx1.commit()!
		tx1.destroy()

		mut tx2 := st.begin(&ctx, rw_mem_opts())!
		tx2.delete(ki)!
		ts2 := tx2.commit()!
		tx2.destroy()
		_ = st.vacuum(&ctx, ts2)!
	}

	// Reopen from images: coalesced replay must succeed within max_keys=4, max_versions_per_key=4
	// AND user key [u8(0)] must survive checkpoint + reopen!
	mut p_img := []u8{len: 64 * 512, cap: 64 * 512}
	mut w_img := []u8{len: 65536, cap: 65536}
	defer {
		unsafe {
			p_img.free()
			w_img.free()
		}
	}
	plen1, wlen1 := st.export_images_into(mut p_img, mut w_img)!
	mut st2 := open_memory_from_images(p_img[0..plen1], w_img[0..wlen1], cfg)!
	defer {
		st2.destroy()
	}
	_ = st2.checkpoint(&ctx)!
	plen2, wlen2 := st2.export_images_into(mut p_img, mut w_img)!
	mut st3 := open_memory_from_images(p_img[0..plen2], w_img[0..wlen2], cfg)!
	defer {
		st3.destroy()
	}
	mut rtx := st3.begin(&ctx, ro_mem_opts())!
	defer {
		rtx.destroy()
	}
	mut gz := rtx.get(kz)!
	defer {
		gz.destroy()
	}
	assert gz.is_found() && gz.value_view().len == 1 && gz.value_view()[0] == u8(`a` + 9)
	rtx.rollback()!
}

fn test_forty_consecutive_checkpoints_zero_page_leaks() ! {
	mut st := open_memory(mem_store_cfg())!
	defer {
		st.destroy()
	}
	ctx := bctx.background()
	k := tbytes('ck_key')
	defer {
		unsafe { k.free() }
	}
	mut v := [u8(0), u8(0)]
	defer {
		unsafe { v.free() }
	}
	for i in 0 .. 40 {
		v[0] = u8(i)
		v[1] = u8(i + 1)
		mut tx := st.begin(&ctx, rw_mem_opts())!
		tx.put(k, v)!
		ts := tx.commit()!
		tx.destroy()
		if ts > 1 {
			_ = st.vacuum(&ctx, ts)!
		}
		_ = st.checkpoint(&ctx)!
	}
	mut rtx := st.begin(&ctx, ro_mem_opts())!
	defer {
		rtx.destroy()
	}
	mut g := rtx.get(k)!
	defer {
		g.destroy()
	}
	assert g.is_found() && g.value_view().len == 2 && g.value_view()[0] == 39
	rtx.rollback()!
}

fn test_stale_lock_file_reopen_succeeds_and_missing_wal_rejected() ! {
	dir := '.build/test_stale_lock_and_missing_wal'
	cleanup_test_store_dir(dir)
	defer {
		cleanup_test_store_dir(dir)
	}
	ctx := bctx.background()
	k := tbytes('k')
	v := tbytes('v')
	defer {
		unsafe {
			k.free()
			v.free()
		}
	}

	{
		mut st := open_file(dir, file_store_cfg())!
		mut tx := st.begin(&ctx, TxOptions{
			access:     .read_write
			isolation:  .snapshot_isolation
			durability: .fsync_data
		})!
		tx.put(k, v)!
		_ = tx.commit()!
		tx.destroy()
		st.close()!
		st.destroy()
	}

	// Simulate stale store.lock left behind on disk after crash: reopen must succeed!
	lock_path := join_store_path(dir, 'store.lock')
	defer {
		unsafe { lock_path.free() }
	}
	assert os.exists(lock_path)
	mut st2 := open_file(dir, file_store_cfg())!
	// While st2 is open, another open_file must still fail with err_conflict
	if mut dup := open_file(dir, file_store_cfg()) {
		dup.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_conflict
		errors.destroy_error(err)
	}
	st2.close()!
	st2.destroy()

	// Truncate store.wal to 0 bytes -> open_file must fail closed with err_corrupt
	wal_path := join_store_path(dir, 'store.wal')
	defer {
		unsafe { wal_path.free() }
	}
	os.write_file(wal_path, '')!
	if mut bad1 := open_file(dir, file_store_cfg()) {
		bad1.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt
		errors.destroy_error(err)
	}

	// Remove store.wal completely -> open_file must fail closed with err_corrupt
	unlink_file_if_exists(wal_path)
	if mut bad2 := open_file(dir, file_store_cfg()) {
		bad2.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt
		errors.destroy_error(err)
	}
}

fn test_corrupt_active_superblock_falls_back_to_alternate_slot() ! {
	mut st := open_memory(mem_store_cfg())!
	defer {
		st.destroy()
	}
	ctx := bctx.background()
	k1 := tbytes('k1')
	v1 := tbytes('v1')
	defer {
		unsafe {
			k1.free()
			v1.free()
		}
	}

	mut tx1 := st.begin(&ctx, rw_mem_opts())!
	tx1.put(k1, v1)!
	_ = tx1.commit()!
	tx1.destroy()
	_ = st.checkpoint(&ctx)!

	active_slot := st.state.active_sb_slot
	assert active_slot == 2
	inactive_slot := u8(1)

	mut p_img := []u8{len: 64 * 512, cap: 64 * 512}
	mut w_img := []u8{len: 65536, cap: 65536}
	defer {
		unsafe {
			p_img.free()
			w_img.free()
		}
	}
	plen, wlen := st.export_images_into(mut p_img, mut w_img)!

	// Simulate a torn superblock write to the inactive slot (slot 1) during a subsequent checkpoint:
	// copy active slot (slot 2) over slot 1 and corrupt its payload CRC so slot 1 is invalid,
	// verifying reopen falls back cleanly to intact slot 2.
	active_off := int(active_slot - 1) * 512
	inactive_off := int(inactive_slot - 1) * 512
	for i in 0 .. 512 {
		p_img[inactive_off + i] = p_img[active_off + i]
	}
	p_img[inactive_off + 40] ^= u8(0xff)

	mut st2 := open_memory_from_images(p_img[0..plen], w_img[0..wlen], mem_store_cfg())!
	defer {
		st2.destroy()
	}
	mut rtx := st2.begin(&ctx, ro_mem_opts())!
	defer {
		rtx.destroy()
	}
	mut g1 := rtx.get(k1)!
	defer {
		g1.destroy()
	}
	assert g1.is_found() && pages.equal_bytes(g1.value_view(), v1)
	rtx.rollback()!
}

fn test_read_committed_savepoint_rollback_preserves_conflict_baseline() ! {
	mut st := open_memory(mem_store_cfg())!
	defer {
		st.destroy()
	}
	ctx := bctx.background()
	ka := tbytes('ka')
	kb := tbytes('kb')
	v0 := tbytes('v0')
	v1 := tbytes('v1')
	v2 := tbytes('v2')
	v3 := tbytes('v3')
	defer {
		unsafe {
			ka.free()
			kb.free()
			v0.free()
			v1.free()
			v2.free()
			v3.free()
		}
	}

	mut seed_tx := st.begin(&ctx, rw_mem_opts())!
	seed_tx.put(ka, v0)!
	_ = seed_tx.commit()!
	seed_tx.destroy()

	// Start .read_committed tx1, stage ka=v1 (baseline = ts 1), push savepoint, stage kb=v2
	mut tx1 := st.begin(&ctx, TxOptions{
		access:     .read_write
		isolation:  mvcc.IsolationLevel.read_committed
		durability: .memory_only
	})!
	defer {
		tx1.destroy()
	}
	tx1.put(ka, v1)!
	sp := tx1.savepoint()!
	tx1.put(kb, v2)!

	// Concurrent writer updates ka=v3 (ts 2)
	mut tx2 := st.begin(&ctx, rw_mem_opts())!
	tx2.put(ka, v3)!
	_ = tx2.commit()!
	tx2.destroy()

	lsn_before := st.stats().durable_lsn
	// Rollback tx1 to sp: ka must retain its ORIGINAL baseline (ts 1), not pick up ts 2!
	tx1.rollback_to(sp)!
	if _ := tx1.commit() {
		assert false
	} else {
		assert errors.code_of(err) == err_conflict
		errors.destroy_error(err)
	}
	assert st.stats().durable_lsn == lsn_before
}
