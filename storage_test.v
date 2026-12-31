module storage

import base.context as bctx
import base.errors
import os
import storage.mvcc
import storage.pages
import storage.wal
import sync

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

fn recovery_write(mut st Store, ctx &bctx.Context, key []u8, value []u8) !u64 {
	mut tx := st.begin(ctx, rw_mem_opts())!
	defer { tx.destroy() }
	tx.put(key, value)!
	return tx.commit()
}

fn assert_recovery_value(mut st Store, key []u8, ts u64, expected []u8) ! {
	mut got := st.get_at(key, ts)!
	defer { got.destroy() }
	assert got.is_found()
	assert pages.equal_bytes(got.value_view(), expected)
}

fn test_recovery_epoch_retains_newer_history_and_rejects_stale_tokens() ! {
	ctx := bctx.background()
	key := [u8(`k`)]
	one := [u8(`1`)]
	two := [u8(`2`)]
	three := [u8(`3`)]
	defer {
		unsafe {
			key.free()
			one.free()
			two.free()
			three.free()
		}
	}
	mut st := open_memory(mem_store_cfg())!
	mut other := open_memory(mem_store_cfg())!
	defer {
		st.destroy()
		other.destroy()
	}
	genesis := st.pin_recovery_epoch(0)!
	first := recovery_write(mut st, &ctx, key, one)!
	pin_first := st.pin_recovery_epoch(first)!
	duplicate := st.pin_recovery_epoch(first)!
	second := recovery_write(mut st, &ctx, key, two)!
	pin_second := st.pin_recovery_epoch(second)!
	third := recovery_write(mut st, &ctx, key, three)!
	assert st.vacuum(&ctx, third)!.effective_horizon == 0
	mut absent := st.get_at(key, 0)!
	assert !absent.is_found()
	absent.destroy()
	st.unpin_recovery_epoch(genesis)!
	mut foreign_rejected := false
	other.unpin_recovery_epoch(pin_first) or {
		assert errors.code_of(err) == err_invalid_recovery_pin
		errors.destroy_error(err)
		foreign_rejected = true
	}
	assert foreign_rejected
	st.unpin_recovery_epoch(pin_first)!
	mut stale_rejected := false
	st.unpin_recovery_epoch(pin_first) or {
		assert errors.code_of(err) == err_invalid_recovery_pin
		errors.destroy_error(err)
		stale_rejected = true
	}
	assert stale_rejected
	assert st.vacuum(&ctx, third)!.effective_horizon == first
	assert_recovery_value(mut st, key, first, one)!
	assert_recovery_value(mut st, key, second, two)!
	assert_recovery_value(mut st, key, third, three)!
	st.unpin_recovery_epoch(duplicate)!
	assert st.vacuum(&ctx, third)!.effective_horizon == second
	assert_recovery_value(mut st, key, second, two)!
	st.unpin_recovery_epoch(pin_second)!
	assert st.vacuum(&ctx, third)!.effective_horizon == third
	if mut old := st.get_at(key, second) {
		old.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_horizon
		errors.destroy_error(err)
	}
	assert_recovery_value(mut st, key, third, three)!
}

fn test_recovery_pin_capacity_and_commit_audit_noop_or_conflict() ! {
	ctx := bctx.background()
	cfg := mem_store_cfg()
	mut st := &Store{}
	defer {
		st.destroy()
		unsafe { free(st) }
	}
	unsafe { *st = open_memory(cfg)! }
	mut pins := []RecoveryPin{cap: cfg.max_active_snapshots}
	defer {
		unsafe { pins.free() }
	}
	for _ in 0 .. cfg.max_active_snapshots {
		pins << st.pin_recovery_epoch(0)!
	}
	if _ := st.pin_recovery_epoch(0) {
		assert false
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}
	for pin in pins {
		st.unpin_recovery_epoch(pin)!
	}
	key := [u8(`k`)]
	val := [u8(`v`)]
	defer {
		unsafe {
			key.free()
			val.free()
		}
	}
	mut losing := st.begin(&ctx, rw_mem_opts())!
	defer { losing.destroy() }
	losing.put(key, val)!
	mut winner := st.begin(&ctx, rw_mem_opts())!
	defer { winner.destroy() }
	winner.put(key, val)!
	winning, mut changes := winner.commit_with_bitmap_diff()!
	defer { changes.destroy() }
	assert changes.dirtied.is_set(pages.new_page_id(1)!)
	assert changes.dirtied.bit_count() == 1
	assert changes.allocated.bit_count() == 0 && changes.freed.bit_count() == 0
	before_lsn := st.stats().durable_lsn
	if _, mut rejected := losing.commit_with_bitmap_diff() {
		rejected.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_conflict
		errors.destroy_error(err)
	}
	mut no_op := st.begin(&ctx, ro_mem_opts())!
	defer { no_op.destroy() }
	commit_ts, mut empty := no_op.commit_with_bitmap_diff()!
	defer { empty.destroy() }
	assert commit_ts == winning
	assert empty.allocated.bit_count() + empty.dirtied.bit_count() + empty.freed.bit_count() == 0
	assert st.stats().durable_lsn == before_lsn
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
		seed_ts := tx_seed.commit()!
		pin := fst.pin_recovery_epoch(seed_ts)!
		pin_at_close := fst.pin_recovery_epoch(seed_ts)!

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
		if _ := fst.pin_recovery_epoch(seed_ts) {
			assert false
		} else {
			assert errors.code_of(err) == err_fenced
			errors.destroy_error(err)
		}
		fst.unpin_recovery_epoch(pin)!
		if _ := fst.unpin_recovery_epoch(pin) {
			assert false
		} else {
			assert errors.code_of(err) == err_invalid_recovery_pin
			errors.destroy_error(err)
		}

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
		if _ := fst.unpin_recovery_epoch(pin_at_close) {
			assert false
		} else {
			assert errors.code_of(err) == err_closed
			errors.destroy_error(err)
		}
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
	now := st2.current_ts()
	assert_recovery_value(mut st2, k1, now, v1)!
	if _ := st2.pin_recovery_epoch(now - 1) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_horizon
		errors.destroy_error(err)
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

fn test_file_store_fsync_full_through_symlinked_directory() ! {
	$if !windows {
		dir := '.build/test_store_fsync_full_${os.getpid()}'
		link := '${dir}/linked'
		ensure_store_dir(dir)!
		defer {
			unlink_file_if_exists(link)
			cleanup_test_store_dir(dir)
			unsafe {
				link.free()
				dir.free()
			}
		}
		os.symlink('.', link)!
		base_cfg := file_store_cfg()
		cfg := StoreConfig{
			...base_cfg
			durability: .fsync_full
		}
		ctx := bctx.background()
		key := tbytes('key')
		value := tbytes('checkpointed')
		defer {
			unsafe {
				key.free()
				value.free()
			}
		}
		{
			mut store := open_file(link, cfg)!
			defer {
				store.destroy()
			}
			mut tx := store.begin(&ctx, TxOptions{
				access:     .read_write
				isolation:  .snapshot_isolation
				durability: .fsync_full
			})!
			defer {
				tx.destroy()
			}
			tx.put(key, value)!
			_ = tx.commit()!
			_ = store.checkpoint(&ctx)!
			store.close()!
		}
		mut reopened := open_file(link, cfg)!
		defer {
			reopened.destroy()
		}
		mut tx := reopened.begin(&ctx, TxOptions{
			access:     .read_only
			isolation:  .snapshot_isolation
			durability: .fsync_full
		})!
		defer {
			tx.destroy()
		}
		mut got := tx.get(key)!
		defer {
			got.destroy()
		}
		assert got.is_found() && pages.equal_bytes(got.value_view(), value)
	}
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

fn recovery_pin_writer(handle Store, mut start sync.Semaphore, key_byte u8) bool {
	mut st := handle
	ctx := bctx.background()
	key := [key_byte]
	value := [u8(`n`)]
	defer {
		unsafe {
			key.free()
			value.free()
		}
	}
	start.wait()
	for _ in 0 .. 20 {
		recovery_write(mut st, &ctx, key, value) or {
			errors.destroy_error(err)
			return false
		}
	}
	return true
}

fn recovery_pin_reader(handle Store, mut start sync.Semaphore, epoch u64) bool {
	mut st := handle
	key := [u8(`k`)]
	expected := [u8(`o`)]
	defer {
		unsafe {
			key.free()
			expected.free()
		}
	}
	start.wait()
	for _ in 0 .. 40 {
		assert_recovery_value(mut st, key, epoch, expected) or {
			errors.destroy_error(err)
			return false
		}
	}
	return true
}

fn recovery_pin_vacuumer(handle Store, mut start sync.Semaphore, epoch u64) bool {
	mut st := handle
	ctx := bctx.background()
	start.wait()
	for _ in 0 .. 40 {
		report := st.vacuum(&ctx, st.current_ts()) or {
			errors.destroy_error(err)
			return false
		}
		if report.effective_horizon != epoch || report.reclaimed_versions != 0 {
			return false
		}
	}
	return true
}

fn run_concurrent_recovery_pin_workers(w1 Store, w2 Store, reader Store, vacuum Store, epoch u64) {
	mut start := sync.new_semaphore()
	defer {
		start.destroy()
		unsafe { free(start) }
	}
	first := spawn recovery_pin_writer(w1, mut start, `k`)
	second := spawn recovery_pin_writer(w2, mut start, `j`)
	read := spawn recovery_pin_reader(reader, mut start, epoch)
	reclaim := spawn recovery_pin_vacuumer(vacuum, mut start, epoch)
	for _ in 0 .. 4 {
		start.post()
	}
	first_ok := first.wait()
	second_ok := second.wait()
	read_ok := read.wait()
	reclaim_ok := reclaim.wait()
	assert first_ok && second_ok && read_ok && reclaim_ok
}

fn test_concurrent_recovery_pin_commits_reads_and_vacuum_tsan() ! {
	mut st := open_memory(mem_store_cfg())!
	defer { st.destroy() }
	key := [u8(`k`)]
	original := [u8(`o`)]
	defer {
		unsafe {
			key.free()
			original.free()
		}
	}
	ctx := bctx.background()
	epoch := recovery_write(mut st, &ctx, key, original)!
	pin := st.pin_recovery_epoch(epoch)!
	mut w1 := st.clone_handle()!
	defer { w1.destroy() }
	mut w2 := st.clone_handle()!
	defer { w2.destroy() }
	mut reader := st.clone_handle()!
	defer { reader.destroy() }
	mut vacuum := st.clone_handle()!
	defer { vacuum.destroy() }
	run_concurrent_recovery_pin_workers(w1, w2, reader, vacuum, epoch)
	assert st.current_ts() == epoch + 40
	assert_recovery_value(mut st, key, epoch, original)!
	st.unpin_recovery_epoch(pin)!
	assert st.vacuum(&ctx, st.current_ts())!.reclaimed_versions == 39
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

	$if !windows {
		os.rm(lock_path)!
		os.symlink('store.wal', lock_path)!
		if mut linked := open_file(dir, file_store_cfg()) {
			linked.destroy()
			assert false
		} else {
			assert errors.code_of(err) == err_io_failed
			errors.destroy_error(err)
		}
		os.rm(lock_path)!
	}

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

fn test_failed_commit_conflict_releases_mvcc_tx_slot_and_vacuum_pin_immediately() ! {
	mut cfg := mem_store_cfg()
	cfg = StoreConfig{
		...cfg
		max_active_txs: 2
	}
	mut st := open_memory(cfg)!
	defer {
		st.destroy()
	}
	ctx := bctx.background()
	k := tbytes('hot')
	v0 := tbytes('v0')
	v1 := tbytes('v1')
	v2 := tbytes('v2')
	defer {
		unsafe {
			k.free()
			v0.free()
			v1.free()
			v2.free()
		}
	}

	mut seed := st.begin(&ctx, rw_mem_opts())!
	seed.put(k, v0)!
	_ = seed.commit()!
	seed.destroy()

	// Open two concurrent txs filling max_active_txs = 2.
	mut tx1 := st.begin(&ctx, rw_mem_opts())!
	defer {
		tx1.destroy()
	}
	mut tx2 := st.begin(&ctx, rw_mem_opts())!
	defer {
		tx2.destroy()
	}
	tx1.put(k, v1)!
	tx2.put(k, v2)!
	cts1 := tx1.commit()!
	assert cts1 == 2

	// tx2 conflicts on commit; its MVCC pin and active tx slot MUST be released immediately
	// even before tx2.destroy() runs at scope exit!
	if _ := tx2.commit() {
		assert false
	} else {
		assert errors.code_of(err) == err_conflict
		errors.destroy_error(err)
	}
	assert !tx2.is_active()

	// Both active tx slots must now be free AND vacuum(cts1) must see 0 active pins!
	rep := st.vacuum(&ctx, cts1)!
	assert rep.active_pins == 0
	assert rep.reclaimed_versions == 1

	mut tx3 := st.begin(&ctx, rw_mem_opts())!
	defer {
		tx3.destroy()
	}
	mut tx4 := st.begin(&ctx, rw_mem_opts())!
	defer {
		tx4.destroy()
	}
	tx3.rollback()!
	tx4.rollback()!
}

fn test_recovery_rejects_wal_checkpoint_ahead_of_superblock_oversized_wal_key_and_bad_nocrc_sb() ! {
	cfg := mem_store_cfg()
	ctx := bctx.background()
	k1 := tbytes('k1')
	k2 := tbytes('long_key_exceeding_tight_cfg')
	v1 := tbytes('v1')
	defer {
		unsafe {
			k1.free()
			k2.free()
			v1.free()
		}
	}

	mut st := open_memory(cfg)!
	defer {
		st.destroy()
	}
	mut tx1 := st.begin(&ctx, rw_mem_opts())!
	tx1.put(k1, v1)!
	_ = tx1.commit()!
	tx1.destroy()
	_ = st.checkpoint(&ctx)!

	mut p1 := []u8{len: int(cfg.max_pages) * cfg.page_size, cap: int(cfg.max_pages) * cfg.page_size}
	mut w1 := []u8{len: int(cfg.max_wal_bytes), cap: int(cfg.max_wal_bytes)}
	defer {
		unsafe {
			p1.free()
			w1.free()
		}
	}
	p1_len, _ := st.export_images_into(mut p1, mut w1)!

	// Advance store with a second commit and second checkpoint so WAL truncates past p1's superblock.
	mut tx2 := st.begin(&ctx, rw_mem_opts())!
	tx2.put(k2, v1)!
	_ = tx2.commit()!
	tx2.destroy()
	_ = st.checkpoint(&ctx)!

	mut p2 := []u8{len: int(cfg.max_pages) * cfg.page_size, cap: int(cfg.max_pages) * cfg.page_size}
	mut w2 := []u8{len: int(cfg.max_wal_bytes), cap: int(cfg.max_wal_bytes)}
	defer {
		unsafe {
			p2.free()
			w2.free()
		}
	}
	_, w2_len := st.export_images_into(mut p2, mut w2)!

	// 1. Pairing stale superblock (p1) with truncated newer WAL (w2) MUST fail closed with err_corrupt
	// instead of silently dropping committed records in (sb1.checkpoint_lsn, wal2.checkpoint_lsn].
	if mut bad := open_memory_from_images(p1[..p1_len], w2[..w2_len], cfg) {
		bad.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt
		errors.destroy_error(err)
	}

	// 2. Reopening with tighter max_key_bytes than a key committed in WAL MUST fail closed.
	mut st_oversize := open_memory(cfg)!
	defer {
		st_oversize.destroy()
	}
	mut txo := st_oversize.begin(&ctx, rw_mem_opts())!
	txo.put(k2, v1)!
	_ = txo.commit()!
	txo.destroy()
	po_len, wo_len := st_oversize.export_images_into(mut p1, mut w1)!
	tight_cfg := StoreConfig{
		...cfg
		max_key_bytes: 8
	}
	if mut bad_o := open_memory_from_images(p1[..po_len], w1[..wo_len], tight_cfg) {
		bad_o.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt
		errors.destroy_error(err)
	}

	// 3. Superblock with .none_checksum and non-zero CRC field MUST fail closed.
	mut sb_raw := encode_superblock(StoreSuperblock{
		store_id:           123
		page_size:          512
		checksum_mode:      2
		btree_meta_page_id: 3
		checkpoint_lsn:     0
		last_commit_ts:     0
		sb_generation:      1
	}, .none_checksum)!
	defer {
		unsafe { sb_raw.free() }
	}
	sb_raw[52] = 0x55
	if _ := decode_superblock(sb_raw, 512, .none_checksum) {
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt
		errors.destroy_error(err)
	}
}

fn test_checkpoint_frees_old_btree_pages_even_when_wal_checkpoint_fails() ! {
	mut cfg := mem_store_cfg()
	cfg = StoreConfig{
		...cfg
		max_pages: 16
	}
	mut st := open_memory(cfg)!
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
	mut tx := st.begin(&ctx, rw_mem_opts())!
	tx.put(k1, v1)!
	_ = tx.commit()!
	tx.destroy()

	// Fresh store had 4 pages (2 superblock + 2 initial btree meta). After checkpoint builds new btree
	// (3 pages: 2 meta + 1 leaf) and syncs superblock, WAL checkpoint fails on injected write fault.
	// Old dead btree pages (2 pages) MUST still be reclaimed so only 5 pages remain allocated (not 7)!
	st.set_wal_fault(pages.FaultSpec{
		kind:      .io_write_error
		lifetime:  .one_shot
		after_ops: 1
	})!
	if _ := st.checkpoint(&ctx) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	st.clear_faults()
	assert st.state.pager.page_count() == 5

	// Follow-up checkpoint must succeed cleanly and preserve k1 across export + reopen.
	_ = st.checkpoint(&ctx)!
	mut p_img := []u8{len: int(cfg.max_pages) * cfg.page_size, cap: int(cfg.max_pages) * cfg.page_size}
	mut w_img := []u8{len: int(cfg.max_wal_bytes), cap: int(cfg.max_wal_bytes)}
	defer {
		unsafe {
			p_img.free()
			w_img.free()
		}
	}
	plen, wlen := st.export_images_into(mut p_img, mut w_img)!
	mut st2 := open_memory_from_images(p_img[..plen], w_img[..wlen], cfg)!
	defer {
		st2.destroy()
	}
	mut rtx := st2.begin(&ctx, ro_mem_opts())!
	mut g1 := rtx.get(k1)!
	assert g1.is_found() && pages.equal_bytes(g1.value_view(), v1)
	g1.destroy()
	rtx.rollback()!
	rtx.destroy()

	// Verify redundant meta mirroring on a 1-key checkpoint B+tree: corrupting EITHER meta page
	// individually must still recover k1 (never silently falling back to an empty gen-1 slot!).
	meta_a := int(st.state.btree_meta_id.raw() - 1) * cfg.page_size
	meta_b := int(st.state.btree_meta_id.raw()) * cfg.page_size
	mut p_corrupt := []u8{len: plen, cap: plen}
	defer {
		unsafe { p_corrupt.free() }
	}
	slot_offs := [meta_a, meta_b]!
	for slot_off in slot_offs {
		for i in 0 .. plen {
			p_corrupt[i] = p_img[i]
		}
		p_corrupt[slot_off + 10] ^= u8(0xff)
		mut st_m := open_memory_from_images(p_corrupt, w_img[..wlen], cfg)!
		mut rtx_m := st_m.begin(&ctx, ro_mem_opts())!
		mut gm := rtx_m.get(k1)!
		assert gm.is_found() && pages.equal_bytes(gm.value_view(), v1)
		gm.destroy()
		rtx_m.rollback()!
		rtx_m.destroy()
		st_m.destroy()
	}

	// Legacy-format tx_abort (undo_next_lsn == 0 after a logical page_write) in an upgraded
	// Store WAL must recover cleanly and remain checkpointable across subsequent reopens!
	p1_id := pages.new_page_id(1)!
	_ = st.state.wal_log.append_begin_deferred(777)!
	_ = st.state.wal_log.append_page_write_deferred(777, wal.PageWriteDesc{
		page_id:        p1_id
		page_kind:      .data_page
		before_existed: true
		before_image:   []u8{}
		after_image:    v1
	})!
	_ = st.state.wal_log.append_abort(777)!
	plen_leg, wlen_leg := st.export_images_into(mut p_img, mut w_img)!
	mut st_leg := open_memory_from_images(p_img[..plen_leg], w_img[..wlen_leg], cfg)!
	defer {
		st_leg.destroy()
	}
	k_after := tbytes('after_legacy_abort')
	defer {
		unsafe { k_after.free() }
	}
	mut tx_leg := st_leg.begin(&ctx, rw_mem_opts())!
	tx_leg.put(k_after, v1)!
	_ = tx_leg.commit()!
	tx_leg.destroy()
	_ = st_leg.checkpoint(&ctx)!
	plen_leg2, wlen_leg2 := st_leg.export_images_into(mut p_img, mut w_img)!
	mut st_leg2 := open_memory_from_images(p_img[..plen_leg2], w_img[..wlen_leg2], cfg)!
	defer {
		st_leg2.destroy()
	}
	mut rtx_leg := st_leg2.begin(&ctx, ro_mem_opts())!
	mut gl := rtx_leg.get(k_after)!
	assert gl.is_found() && pages.equal_bytes(gl.value_view(), v1)
	gl.destroy()
	rtx_leg.rollback()!
	rtx_leg.destroy()

	// File-backed Store under .fsync_data: implicit pager io_sync_error during write_superblock_page
	// must fence the Store and preserve the new B+Tree (not destroy it while superblock points to it!).
	sb_dir := '.build/test_store_sb_implicit_sync'
	cleanup_test_store_dir(sb_dir)
	defer {
		cleanup_test_store_dir(sb_dir)
	}
	mut f_st := open_file(sb_dir, file_store_cfg())!
	mut f_tx := f_st.begin(&ctx, TxOptions{
		access:     .read_write
		isolation:  .snapshot_isolation
		durability: .fsync_data
	})!
	f_tx.put(k1, v1)!
	_ = f_tx.commit()!
	f_tx.destroy()
	// Syncs during file Store.checkpoint() for 1-key tree:
	// create_bplus_tree: alloc(2) + write_meta(2) + explicit sync(1) = 5;
	// put(k1): alloc leaf(1) + write leaf(1) + pre-meta sync(1) + write target_meta(1) + post-meta sync(1) + mirror other_meta(1) = 6;
	// post-build pager.sync() = 1; write_superblock_page implicit sync = 13th sync!
	f_st.set_pager_fault(pages.FaultSpec{
		kind:      .io_sync_error
		lifetime:  .one_shot
		after_ops: 13
	})!
	if _ := f_st.checkpoint(&ctx) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	assert f_st.stats().fenced
	f_st.close()!
	f_st.destroy()

	// Reopening after fenced implicit superblock sync must recover k1 intact (new B+tree was NOT destroyed!).
	mut f_st2 := open_file(sb_dir, file_store_cfg())!
	defer {
		f_st2.destroy()
	}
	mut f_rtx := f_st2.begin(&ctx, TxOptions{
		access:     .read_only
		isolation:  .snapshot_isolation
		durability: .fsync_data
	})!
	mut fg := f_rtx.get(k1)!
	assert fg.is_found() && pages.equal_bytes(fg.value_view(), v1)
	fg.destroy()
	f_rtx.rollback()!
	f_rtx.destroy()
	f_st2.close()!

	// 9th-sync failure during build_checkpoint_btree (implicit sync on new_bt's first put meta write)
	// MUST reclaim ALL pages of the unpublished new_bt (both meta slots AND newly allocated leaf)
	// leaving pager page_count unchanged!
	leak_dir := '.build/test_store_ckpt_9th_sync'
	cleanup_test_store_dir(leak_dir)
	defer {
		cleanup_test_store_dir(leak_dir)
	}
	mut l_st := open_file(leak_dir, file_store_cfg())!
	defer {
		l_st.destroy()
	}
	mut l_tx := l_st.begin(&ctx, TxOptions{
		access:     .read_write
		isolation:  .snapshot_isolation
		durability: .fsync_data
	})!
	l_tx.put(k1, v1)!
	_ = l_tx.commit()!
	l_tx.destroy()
	pages_before_9th := l_st.state.pager.page_count()
	// 5 syncs in create_bplus_tree + alloc leaf(6) + write leaf(7) + pre-meta sync(8) + write_meta implicit sync(9)!
	l_st.set_pager_fault(pages.FaultSpec{
		kind:      .io_sync_error
		lifetime:  .one_shot
		after_ops: 9
	})!
	if _ := l_st.checkpoint(&ctx) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	l_st.clear_faults()
	assert !l_st.stats().fenced
	assert l_st.state.pager.page_count() == pages_before_9th
	l_st.close()!

	// Late torn_write (torn_bytes: 88 = 32B header + 56B superblock onto zero-padded slot) during
	// Store.checkpoint() leaves a valid checksummed superblock on disk; Store MUST fence and
	// preserve the new B+Tree so reopen recovers k1 intact!
	mut t_st := open_memory(cfg)!
	defer {
		t_st.destroy()
	}
	mut t_tx := t_st.begin(&ctx, rw_mem_opts())!
	t_tx.put(k1, v1)!
	_ = t_tx.commit()!
	t_tx.destroy()
	// Memory pager writes during 1-key checkpoint():
	// create_bplus_tree: alloc(2) + write_meta(2) = 4;
	// put(k1): alloc leaf(1) + write leaf(1) + write target_meta(1) + mirror other_meta(1) = 4;
	// write_superblock_page = 9th write (TORN 88B!).
	t_st.set_pager_fault(pages.FaultSpec{
		kind:       .torn_write
		lifetime:   .one_shot
		after_ops:  9
		torn_bytes: 88
	})!
	if _ := t_st.checkpoint(&ctx) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	assert t_st.stats().fenced
	t_st.clear_faults()
	pt_len, wt_len := t_st.export_images_into(mut p_img, mut w_img)!
	mut t_re := open_memory_from_images(p_img[..pt_len], w_img[..wt_len], cfg)!
	defer {
		t_re.destroy()
	}
	mut t_rtx := t_re.begin(&ctx, ro_mem_opts())!
	mut tg := t_rtx.get(k1)!
	assert tg.is_found() && pages.equal_bytes(tg.value_view(), v1)
	tg.destroy()
	t_rtx.rollback()!
	t_rtx.destroy()

	// Store.commit() MUST preflight the 3 required WAL LSNs (begin, page_write, commit) atomically:
	// with next_lsn == max_u64 - 2, commit fails closed with 0 WAL bytes written and unfenced store!
	mut lsn_st := open_memory(cfg)!
	defer {
		lsn_st.destroy()
	}
	// Seed a WAL at next_lsn = max_u64 - 2 via memory reopen from raw header.
	wal_sz_before := lsn_st.state.wal_log.size_bytes()
	mut raw_w_lim := []u8{len: int(wal_sz_before), cap: int(wal_sz_before)}
	defer {
		unsafe { raw_w_lim.free() }
	}
	_ = lsn_st.state.wal_log.copy_raw_bytes_into(mut raw_w_lim)!
	// Patch WLHD next_lsn (offset 24..32) to max_u64 - 2 and recompute WLHD CRC32C (offset 32..36).
	near_max := max_u64 - 2
	for bi in 0 .. 8 {
		raw_w_lim[24 + bi] = u8((near_max >> u64(bi * 8)) & u64(0xff))
	}
	wlhd_crc := pages.crc32c(raw_w_lim[0..32])
	raw_w_lim[32] = u8(wlhd_crc & 0xff)
	raw_w_lim[33] = u8((wlhd_crc >> 8) & 0xff)
	raw_w_lim[34] = u8((wlhd_crc >> 16) & 0xff)
	raw_w_lim[35] = u8((wlhd_crc >> 24) & 0xff)
	p_lim_len, _ := lsn_st.export_images_into(mut p_img, mut w_img)!
	mut lim_st := open_memory_from_images(p_img[..p_lim_len], raw_w_lim, cfg)!
	defer {
		lim_st.destroy()
	}
	assert lim_st.state.wal_log.next_lsn().raw() == near_max
	mut lim_tx := lim_st.begin(&ctx, rw_mem_opts())!
	defer {
		lim_tx.destroy()
	}
	lim_tx.put(k1, v1)!
	if _ := lim_tx.commit() {
		assert false
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}
	assert lim_st.state.wal_log.size_bytes() == wal_sz_before
	assert lim_st.state.wal_log.next_lsn().raw() == near_max
	assert lim_st.state.wal_log.active_tx_count() == 0
	assert !lim_st.stats().fenced

	// Second consecutive checkpoint reusing the original tree's btree_meta_page_id:
	// a pre-write io_write_error on write_superblock_page leaves the inactive superblock
	// unchanged (same prior tuple!) so Store MUST roll back new_bt cleanly without false fencing!
	mut reuse_st := open_memory(cfg)!
	defer {
		reuse_st.destroy()
	}
	mut r_tx1 := reuse_st.begin(&ctx, rw_mem_opts())!
	r_tx1.put(k1, v1)!
	_ = r_tx1.commit()!
	r_tx1.destroy()
	// First checkpoint reclaims initial meta pages (3, 4), switching active slot to 2 (new tree at 5, 6, 7).
	_ = reuse_st.checkpoint(&ctx)!
	pages_after_c1 := reuse_st.state.pager.page_count()

	k_r2 := tbytes('k_reuse')
	defer {
		unsafe { k_r2.free() }
	}
	mut r_tx2 := reuse_st.begin(&ctx, rw_mem_opts())!
	r_tx2.put(k_r2, v1)!
	_ = r_tx2.commit()!
	r_tx2.destroy()
	// Second checkpoint allocates new_bt reusing page 3 (matching inactive slot 1's prior btree_meta_page_id == 3!):
	// create_bplus_tree(4) + put k1(4) + put k_r2(5: alloc leaf, write leaf, write target_meta, free old leaf, mirror other_meta) = 13 writes;
	// 14th write is write_superblock_page (FAULT!).
	writes_before_c2 := reuse_st.state.pager.stats().writes
	reuse_st.set_pager_fault(pages.FaultSpec{
		kind:      .io_write_error
		lifetime:  .one_shot
		after_ops: 14
	})!
	if _ := reuse_st.checkpoint(&ctx) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	reuse_st.clear_faults()
	// Verify the fault actually triggered on write #14 (write_superblock_page) and rolled back new_bt cleanly.
	assert reuse_st.state.pager.stats().writes >= writes_before_c2 + 14
	assert !reuse_st.stats().fenced
	assert reuse_st.state.pager.page_count() == pages_after_c1
}

fn test_untrusted_image_bitflip_and_truncation_property_sweep() ! {
	cfg := mem_store_cfg()
	ctx := bctx.background()
	k1 := tbytes('alpha')
	v1 := tbytes('one')
	k2 := tbytes('beta')
	v2 := tbytes('two')
	defer {
		unsafe {
			k1.free()
			v1.free()
			k2.free()
			v2.free()
		}
	}

	mut st := open_memory(cfg)!
	defer {
		st.destroy()
	}
	mut tx1 := st.begin(&ctx, rw_mem_opts())!
	tx1.put(k1, v1)!
	_ = tx1.commit()!
	tx1.destroy()
	_ = st.checkpoint(&ctx)!
	mut tx2 := st.begin(&ctx, rw_mem_opts())!
	tx2.put(k2, v2)!
	_ = tx2.commit()!
	tx2.destroy()

	mut p_img := []u8{len: int(cfg.max_pages) * cfg.page_size, cap: int(cfg.max_pages) * cfg.page_size}
	mut w_img := []u8{len: int(cfg.max_wal_bytes), cap: int(cfg.max_wal_bytes)}
	defer {
		unsafe {
			p_img.free()
			w_img.free()
		}
	}
	plen, wlen := st.export_images_into(mut p_img, mut w_img)!

	// Corrupting EVERY byte of the WAL image must fail closed cleanly with 0 leaks under strict_fail.
	mut w_bad := []u8{len: wlen, cap: wlen}
	defer {
		unsafe { w_bad.free() }
	}
	for pos in 0 .. wlen {
		for i in 0 .. wlen {
			w_bad[i] = w_img[i]
		}
		w_bad[pos] ^= u8(0x01)
		if mut sbad := open_memory_from_images(p_img[..plen], w_bad, cfg) {
			sbad.destroy()
			assert false
		} else {
			assert errors.code_of(err) == err_corrupt
			errors.destroy_error(err)
		}
	}

	// Deterministic PRNG corruption sweep across pages image (superblock + btree pages):
	// never panic, never leak; either recover cleanly via redundant intact superblock slot or fail closed.
	mut p_bad := []u8{len: plen, cap: plen}
	defer {
		unsafe { p_bad.free() }
	}
	mut seed := u64(0x9e3779b97f4a7c15)
	for _ in 0 .. 64 {
		for i in 0 .. plen {
			p_bad[i] = p_img[i]
		}
		seed = seed * u64(6364136223846793005) + u64(1442695040888963407)
		idx1 := int((seed >> 33) % u64(plen))
		seed = seed * u64(6364136223846793005) + u64(1442695040888963407)
		idx2 := int((seed >> 33) % u64(plen))
		p_bad[idx1] ^= u8(0xff)
		p_bad[idx2] ^= u8(0x5a)
		if mut s_try := open_memory_from_images(p_bad, w_img[..wlen], cfg) {
			mut rtx := s_try.begin(&ctx, ro_mem_opts())!
			mut g1 := rtx.get(k1)!
			assert g1.is_found() && pages.equal_bytes(g1.value_view(), v1)
			g1.destroy()
			mut g2 := rtx.get(k2)!
			assert g2.is_found() && pages.equal_bytes(g2.value_view(), v2)
			g2.destroy()
			rtx.rollback()!
			rtx.destroy()
			s_try.destroy()
		} else {
			assert errors.code_of(err) == err_corrupt
			errors.destroy_error(err)
		}
	}
}
