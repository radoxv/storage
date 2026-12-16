module mvcc

import base.errors

fn test_version_and_chain_basics() ! {
	bad_val := [u8(`a`)]
	defer {
		unsafe { bad_val.free() }
	}
	if _ := new_version(0, 1, false, .committed, bad_val) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	if _ := new_version(1, 1, false, .unset, bad_val) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	if _ := new_version(1, 0, false, .committed, bad_val) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	val_a := [u8(`a`), `b`]
	defer {
		unsafe { val_a.free() }
	}
	mut v_uncomm := new_version(1, 1, false, .uncommitted, val_a)!
	defer {
		v_uncomm.destroy()
	}
	mut v_abort := new_version(1, 1, false, .aborted, val_a)!
	defer {
		v_abort.destroy()
	}
	mut v_comm_2 := new_version(1, 2, false, .committed, val_a)!
	defer {
		v_comm_2.destroy()
	}
	mut v_comm_5 := new_version(2, 5, false, .committed, val_a)!
	defer {
		v_comm_5.destroy()
	}

	snap := Snapshot{
		sid:     1
		snap_id: 1
		ts:      3
		valid:   true
	}
	assert !v_uncomm.visible_at(snap)
	assert !v_abort.visible_at(snap)
	assert v_comm_2.visible_at(snap)
	assert !v_comm_5.visible_at(snap)
	assert !v_comm_2.visible_at(Snapshot{})

	mut chain := new_version_chain(2)!
	defer {
		chain.destroy()
	}
	assert chain.len() == 0
	assert chain.latest_commit_ts() == 0
	assert chain.read(1) == none

	v1 := [u8(`v`), `1`]
	v2 := [u8(`v`), `2`]
	defer {
		unsafe {
			v1.free()
			v2.free()
		}
	}
	chain.prepend_committed(1, 2, false, v1)!
	if _ := chain.prepend_committed(2, 2, false, v2) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	chain.prepend_committed(2, 5, true, []u8{})!
	if _ := chain.prepend_committed(3, 6, false, v2) {
		assert false
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}
	assert chain.len() == 2
	assert chain.latest_commit_ts() == 5
	assert chain.read(1) == none
	r2 := chain.read(2) or {
		assert false
		[]u8{}
	}
	assert r2 == v1
	assert chain.read(5) == none
	meta5 := chain.read_version(5) or {
		assert false
		VersionMeta{}
	}
	assert meta5.deleted
	assert meta5.create_ts == 5
	chain.destroy()
	chain.destroy()
}

fn default_cfg() MvccConfig {
	return MvccConfig{
		max_keys:             32
		max_versions_per_key: 8
		max_active_snapshots: 8
		max_active_txs:       8
		conflict_policy:      .first_committer_wins
	}
}

fn test_zero_value_and_config_validation() ! {
	bad_cfg := MvccConfig{
		max_keys:             32
		max_versions_per_key: 8
		max_active_snapshots: 8
		max_active_txs:       8
		conflict_policy:      .unset
	}
	if _ := new_mvcc_store(bad_cfg) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	mut zero_store := MvccStore{}
	if _ := zero_store.snapshot() {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	if _ := zero_store.begin(.snapshot_isolation) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	zero_store.destroy()

	mut s := new_mvcc_store(default_cfg())!
	defer {
		s.destroy()
	}
	if _ := s.begin(.unset) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	assert s.oldest_active_pin() == none
	assert s.active_pin_count() == 0
}

fn test_si_vs_rc_and_ryow() ! {
	mut s := new_mvcc_store(default_cfg())!
	defer {
		s.destroy()
	}
	k1 := [u8(`k`), `1`]
	v1 := [u8(`v`), `1`]
	v2 := [u8(`v`), `2`]
	v3 := [u8(`v`), `3`]
	defer {
		unsafe {
			k1.free()
			v1.free()
			v2.free()
			v3.free()
		}
	}

	mut t0 := s.begin(.snapshot_isolation)!
	defer {
		t0.destroy()
	}
	s.tx_put(mut t0, k1, v1)!
	ts1 := s.commit(mut t0)!
	assert ts1 == 1

	mut si_tx := s.begin(.snapshot_isolation)!
	defer {
		si_tx.destroy()
	}
	mut rc_tx := s.begin(.read_committed)!
	defer {
		rc_tx.destroy()
	}

	mut t_upd := s.begin(.snapshot_isolation)!
	defer {
		t_upd.destroy()
	}
	s.tx_put(mut t_upd, k1, v2)!
	s.commit(mut t_upd)!

	mut r_si := s.tx_get(mut si_tx, k1)!
	defer {
		r_si.destroy()
	}
	assert r_si.is_found() && r_si.value_view() == v1

	mut r_rc := s.tx_get(mut rc_tx, k1)!
	defer {
		r_rc.destroy()
	}
	assert r_rc.is_found() && r_rc.value_view() == v2

	// RYOW + tx_clear_staged
	s.tx_put(mut rc_tx, k1, v3)!
	mut r_ryow := s.tx_get(mut rc_tx, k1)!
	defer {
		r_ryow.destroy()
	}
	assert r_ryow.is_found() && r_ryow.value_view() == v3

	s.tx_clear_staged(mut rc_tx)!
	mut r_after_clear := s.tx_get(mut rc_tx, k1)!
	defer {
		r_after_clear.destroy()
	}
	assert r_after_clear.is_found() && r_after_clear.value_view() == v2
}

fn test_fcw_conflicts_and_two_phase_prepare() ! {
	mut s := new_mvcc_store(default_cfg())!
	defer {
		s.destroy()
	}
	k1 := [u8(`k`), `1`]
	k2 := [u8(`k`), `2`]
	k3 := [u8(`k`), `3`]
	va := [u8(`a`)]
	vb := [u8(`b`)]
	vc := [u8(`c`)]
	vx := [u8(`x`)]
	defer {
		unsafe {
			k1.free()
			k2.free()
			k3.free()
			va.free()
			vb.free()
			vc.free()
			vx.free()
		}
	}

	mut tx1 := s.begin(.snapshot_isolation)!
	defer {
		tx1.destroy()
	}
	mut tx2 := s.begin(.snapshot_isolation)!
	defer {
		tx2.destroy()
	}
	s.tx_put(mut tx1, k1, va)!
	s.tx_put(mut tx1, k2, vb)!
	s.commit(mut tx1)!

	s.tx_put(mut tx2, k3, vc)!
	s.tx_put(mut tx2, k1, vx)!
	if _ := s.commit(mut tx2) {
		assert false
	} else {
		assert errors.code_of(err) == err_write_conflict
		errors.destroy_error(err)
	}
	s.rollback(mut tx2)!

	// Verify atomicity: k3 must not exist.
	mut snap := s.snapshot()!
	mut rk3 := s.get_at(snap, k3)!
	defer {
		rk3.destroy()
	}
	assert !rk3.is_found()
	s.close_snapshot(mut snap)!

	// Two-phase prepare lock blocks concurrent commit, abort_prepared releases it.
	mut tx3 := s.begin(.snapshot_isolation)!
	defer {
		tx3.destroy()
	}
	s.tx_put(mut tx3, k3, vc)!
	mut prep3 := s.prepare_commit(mut tx3)!
	defer {
		prep3.destroy()
	}
	assert prep3.is_active()

	mut tx4 := s.begin(.snapshot_isolation)!
	defer {
		tx4.destroy()
	}
	s.tx_put(mut tx4, k3, vx)!
	if _ := s.prepare_commit(mut tx4) {
		assert false
	} else {
		assert errors.code_of(err) == err_write_conflict
		errors.destroy_error(err)
	}
	s.abort_prepared(mut prep3)!
	assert !prep3.is_active()

	// Now tx4 can prepare & publish!
	mut prep4 := s.prepare_commit(mut tx4)!
	defer {
		prep4.destroy()
	}
	cts := s.publish_prepared(mut prep4)!
	assert cts > 0

	mut snap2 := s.snapshot()!
	mut rk3_2 := s.get_at(snap2, k3)!
	defer {
		rk3_2.destroy()
	}
	assert rk3_2.is_found() && rk3_2.value_view() == vx
	s.close_snapshot(mut snap2)!
}

fn test_destroy_only_unpin_and_close_order() ! {
	cfg := MvccConfig{
		max_keys:             16
		max_versions_per_key: 4
		max_active_snapshots: 4
		max_active_txs:       1
		conflict_policy:      .first_committer_wins
	}
	mut s := new_mvcc_store(cfg)!
	mut tx1 := s.begin(.snapshot_isolation)!
	assert s.active_pin_count() == 1
	if _ := s.begin(.snapshot_isolation) {
		assert false
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}
	tx1.destroy()
	tx1.destroy()
	assert s.active_pin_count() == 0

	mut tx2 := s.begin(.snapshot_isolation)!
	s.close()!
	s.destroy()
	// Destroying tx2 after store closed & destroyed must safely release state without UAF/leak.
	tx2.destroy()
}

fn test_vacuum_three_positions_and_reclaim() ! {
	mut s := new_mvcc_store(default_cfg())!
	defer {
		s.destroy()
	}
	k1 := [u8(`k`), `1`]
	k2 := [u8(`k`), `2`]
	v1 := [u8(`v`), `1`]
	v2 := [u8(`v`), `2`]
	defer {
		unsafe {
			k1.free()
			k2.free()
			v1.free()
			v2.free()
		}
	}

	mut snap_zero := s.snapshot()!
	p0 := s.oldest_active_pin() or {
		assert false
		u64(999)
	}
	assert p0 == 0

	mut t1 := s.begin(.snapshot_isolation)!
	defer {
		t1.destroy()
	}
	s.tx_put(mut t1, k1, v1)!
	s.commit(mut t1)!
	mut snap_before := s.snapshot()!

	mut t2 := s.begin(.snapshot_isolation)!
	defer {
		t2.destroy()
	}
	s.tx_delete(mut t2, k1)!
	s.commit(mut t2)!
	mut snap_at := s.snapshot()!

	mut t3 := s.begin(.snapshot_isolation)!
	defer {
		t3.destroy()
	}
	s.tx_put(mut t3, k2, v2)!
	s.commit(mut t3)!
	mut snap_after := s.snapshot()!

	rep1 := s.vacuum(3)!
	assert rep1.effective_horizon == 0

	mut r_before := s.get_at(snap_before, k1)!
	defer {
		r_before.destroy()
	}
	assert r_before.is_found() && r_before.value_view() == v1

	mut r_at := s.get_at(snap_at, k1)!
	defer {
		r_at.destroy()
	}
	assert !r_at.is_found()

	mut r_after := s.get_at(snap_after, k1)!
	defer {
		r_after.destroy()
	}
	assert !r_after.is_found()

	s.close_snapshot(mut snap_zero)!
	s.close_snapshot(mut snap_before)!
	s.close_snapshot(mut snap_at)!
	s.close_snapshot(mut snap_after)!

	// Now all pins are closed: vacuum(3) reclaims both tombstone and v1 of k1.
	rep2 := s.vacuum(3)!
	assert rep2.reclaimed_versions == 2
	assert rep2.remaining_versions == 1

	if _ := s.vacuum(0) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_horizon
		errors.destroy_error(err)
	}
	if _ := s.vacuum(4) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_horizon
		errors.destroy_error(err)
	}
}

fn test_scan_and_restore_committed() ! {
	mut s := new_mvcc_store(default_cfg())!
	defer {
		s.destroy()
	}
	ka := [u8(`a`)]
	kb := [u8(`b`), 0x00]
	kc := [u8(`c`)]
	v1 := [u8(`1`)]
	v2 := [u8(`2`)]
	v3 := [u8(`3`)]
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

	s.restore_committed(kc, v3, 3, false)!
	s.restore_committed(ka, v1, 1, false)!
	s.restore_committed(kb, v2, 2, false)!
	assert s.current_ts() == 3

	mut snap := s.snapshot()!
	mut sr := s.scan_at(snap, .inclusive, ka, .exclusive, kc, 10)!
	defer {
		sr.destroy()
	}
	assert sr.len() == 2
	assert sr.at(0)!.key_view() == ka
	assert sr.at(1)!.key_view() == kb
	s.close_snapshot(mut snap)!

	mut tx := s.begin(.snapshot_isolation)!
	defer {
		tx.destroy()
	}
	s.tx_delete(mut tx, kb)!
	mut tsr := s.tx_scan(mut tx, .unbounded, []u8{}, .unbounded, []u8{}, 10)!
	defer {
		tsr.destroy()
	}
	assert tsr.len() == 2
	assert tsr.at(0)!.key_view() == ka
	assert tsr.at(1)!.key_view() == kc
}

fn writer_worker(store_in MvccStore, worker_id int, iters int) {
	mut store := store_in
	k := [u8(`w`), u8(`0` + worker_id)]
	k_shared := [u8(`s`), `h`]
	defer {
		unsafe {
			k.free()
			k_shared.free()
		}
	}
	for i in 0 .. iters {
		v := [u8(`v`), u8(i & 0xff)]
		mut tx := store.begin(.snapshot_isolation) or {
			errors.destroy_error(err)
			continue
		}
		if _ := store.tx_put(mut tx, k, v) {
		} else {
			errors.destroy_error(err)
		}
		if _ := store.tx_put(mut tx, k_shared, v) {
		} else {
			errors.destroy_error(err)
		}
		if _ := store.commit(mut tx) {
		} else {
			errors.destroy_error(err)
		}
		tx.destroy()
		unsafe { v.free() }
	}
	store.destroy()
}

fn reader_vacuum_worker(store_in MvccStore, iters int) {
	mut store := store_in
	k_shared := [u8(`s`), `h`]
	defer {
		unsafe { k_shared.free() }
	}
	for _ in 0 .. iters {
		mut snap := store.snapshot() or {
			errors.destroy_error(err)
			continue
		}
		if mut res := store.get_at(snap, k_shared) {
			res.destroy()
		} else {
			errors.destroy_error(err)
		}
		if mut sr := store.scan_at(snap, .unbounded, []u8{}, .unbounded, []u8{}, 32) {
			sr.destroy()
		} else {
			errors.destroy_error(err)
		}
		if _ := store.close_snapshot(mut snap) {
		} else {
			errors.destroy_error(err)
		}
		cur := store.current_ts()
		if cur > 0 {
			if _ := store.vacuum(cur) {
			} else {
				errors.destroy_error(err)
			}
		}
	}
	store.destroy()
}

fn run_concurrent_stress(h1 MvccStore, h2 MvccStore, h3 MvccStore) {
	t1 := spawn writer_worker(h1, 1, 25)
	t2 := spawn writer_worker(h2, 2, 25)
	t3 := spawn reader_vacuum_worker(h3, 25)
	t1.wait()
	t2.wait()
	t3.wait()
}

fn test_concurrent_readers_writers_vacuum() ! {
	cfg := MvccConfig{
		max_keys:             64
		max_versions_per_key: 128
		max_active_snapshots: 16
		max_active_txs:       16
		conflict_policy:      .first_committer_wins
	}
	mut s := new_mvcc_store(cfg)!
	defer {
		s.destroy()
	}

	h1 := s.clone_handle()!
	h2 := s.clone_handle()!
	h3 := s.clone_handle()!
	run_concurrent_stress(h1, h2, h3)

	assert s.active_pin_count() == 0
	assert s.current_ts() > 0
}

fn test_out_of_order_prepared_publish_preserves_snapshot_isolation() ! {
	mut s := new_mvcc_store(default_cfg())!
	defer {
		s.destroy()
	}
	ka := [u8(`a`)]
	kb := [u8(`b`)]
	va := [u8(`1`)]
	vb := [u8(`2`)]
	defer {
		unsafe {
			ka.free()
			kb.free()
			va.free()
			vb.free()
		}
	}

	mut txa := s.begin(.snapshot_isolation)!
	defer {
		txa.destroy()
	}
	s.tx_put(mut txa, ka, va)!
	mut prepa := s.prepare_commit(mut txa)!
	defer {
		prepa.destroy()
	}
	assert prepa.commit_ts() == 1

	mut txb := s.begin(.snapshot_isolation)!
	defer {
		txb.destroy()
	}
	s.tx_put(mut txb, kb, vb)!
	mut prepb := s.prepare_commit(mut txb)!
	defer {
		prepb.destroy()
	}
	assert prepb.commit_ts() == 2

	// Publish B (ts=2) while A (ts=1) is still pending.
	_ = s.publish_prepared(mut prepb)!
	assert s.current_ts() == 0

	// Snapshot S pins visible_ts=0, so neither A nor B is visible.
	mut snap_s := s.snapshot()!
	assert snap_s.read_ts() == 0
	mut ra1 := s.get_at(snap_s, ka)!
	defer {
		ra1.destroy()
	}
	assert !ra1.is_found()
	mut rb1 := s.get_at(snap_s, kb)!
	defer {
		rb1.destroy()
	}
	assert !rb1.is_found()

	// Publish A (ts=1): visible_ts advances to 2, but SAME snapshot S MUST still not see A or B.
	_ = s.publish_prepared(mut prepa)!
	assert s.current_ts() == 2
	mut ra2 := s.get_at(snap_s, ka)!
	defer {
		ra2.destroy()
	}
	assert !ra2.is_found()
	mut rb2 := s.get_at(snap_s, kb)!
	defer {
		rb2.destroy()
	}
	assert !rb2.is_found()
	s.close_snapshot(mut snap_s)!

	// Fresh snapshot sees both A and B atomically.
	mut snap_fresh := s.snapshot()!
	assert snap_fresh.read_ts() == 2
	mut ra_f := s.get_at(snap_fresh, ka)!
	defer {
		ra_f.destroy()
	}
	assert ra_f.is_found() && ra_f.value_view() == va
	mut rb_f := s.get_at(snap_fresh, kb)!
	defer {
		rb_f.destroy()
	}
	assert rb_f.is_found() && rb_f.value_view() == vb
	s.close_snapshot(mut snap_fresh)!
}

fn test_advance_ts_without_dummy_key() ! {
	mut s := new_mvcc_store(default_cfg())!
	defer {
		s.destroy()
	}
	s.advance_ts(10)!
	assert s.current_ts() == 10

	mut snap := s.snapshot()!
	assert snap.read_ts() == 10
	mut sr := s.scan_at(snap, .unbounded, []u8{}, .unbounded, []u8{}, 10)!
	defer {
		sr.destroy()
	}
	assert sr.len() == 0

	dummy := [u8(0)]
	defer {
		unsafe { dummy.free() }
	}
	mut r_dummy := s.get_at(snap, dummy)!
	defer {
		r_dummy.destroy()
	}
	assert !r_dummy.is_found()
	s.close_snapshot(mut snap)!

	k1 := [u8(`k`), `1`]
	v1 := [u8(`v`), `1`]
	defer {
		unsafe {
			k1.free()
			v1.free()
		}
	}
	mut tx := s.begin(.snapshot_isolation)!
	defer {
		tx.destroy()
	}
	s.tx_put(mut tx, k1, v1)!
	cts := s.commit(mut tx)!
	assert cts == 11
	assert s.current_ts() == 11
}

fn test_savepoint_baseline_preservation_under_read_committed() ! {
	mut s := new_mvcc_store(default_cfg())!
	defer {
		s.destroy()
	}
	k1 := [u8(`k`), `1`]
	v1 := [u8(`v`), `1`]
	v2 := [u8(`v`), `2`]
	v3 := [u8(`v`), `3`]
	defer {
		unsafe {
			k1.free()
			v1.free()
			v2.free()
			v3.free()
		}
	}

	mut t0 := s.begin(.snapshot_isolation)!
	defer {
		t0.destroy()
	}
	s.tx_put(mut t0, k1, v1)!
	assert s.commit(mut t0)! == 1

	mut rc_tx := s.begin(.read_committed)!
	defer {
		rc_tx.destroy()
	}
	s.tx_put(mut rc_tx, k1, v2)!
	orig_base := s.tx_write_baseline(&rc_tx, k1) or {
		assert false
		u64(0)
	}
	assert orig_base == 1

	// Concurrent writer updates k1 at ts=2.
	mut t_conc := s.begin(.snapshot_isolation)!
	defer {
		t_conc.destroy()
	}
	s.tx_put(mut t_conc, k1, v3)!
	assert s.commit(mut t_conc)! == 2

	// Simulate savepoint rollback & replay preserving original RC baseline.
	s.tx_clear_staged(mut rc_tx)!
	assert s.tx_write_baseline(&rc_tx, k1) == none
	s.tx_restore_staged(mut rc_tx, k1, v2, false, orig_base)!
	restored_base := s.tx_write_baseline(&rc_tx, k1) or {
		assert false
		u64(0)
	}
	assert restored_base == 1

	if _ := s.commit(mut rc_tx) {
		assert false
	} else {
		assert errors.code_of(err) == err_write_conflict
		errors.destroy_error(err)
	}
	s.rollback(mut rc_tx)!
}

fn test_two_phase_out_of_order_publish_hides_timestamp_hole_and_enforces_fcw_atomicity() ! {
	mut s := new_mvcc_store(default_cfg())!
	defer {
		s.destroy()
	}
	ka := [u8(`a`)]
	kb := [u8(`b`)]
	va := [u8(`1`)]
	vb := [u8(`2`)]
	vc := [u8(`3`)]
	defer {
		unsafe {
			ka.free()
			kb.free()
			va.free()
			vb.free()
			vc.free()
		}
	}

	// Prepare two concurrent disjoint commits: P1 gets cts=1 (key a), P2 gets cts=2 (key b).
	mut tx1 := s.begin(.snapshot_isolation)!
	defer {
		tx1.destroy()
	}
	mut tx2 := s.begin(.snapshot_isolation)!
	defer {
		tx2.destroy()
	}
	s.tx_put(mut tx1, ka, va)!
	s.tx_put(mut tx2, kb, vb)!

	mut p1 := s.prepare_commit(mut tx1)!
	defer {
		p1.destroy()
	}
	mut p2 := s.prepare_commit(mut tx2)!
	defer {
		p2.destroy()
	}
	assert p1.commit_ts() == 1
	assert p2.commit_ts() == 2

	// Publish P2 (cts=2) BEFORE P1 (cts=1): visible_ts MUST stay at 0 so no snapshot sees a hole!
	assert s.publish_prepared(mut p2)! == 2
	assert s.current_ts() == 0

	mut snap_mid := s.snapshot()!
	assert snap_mid.read_ts() == 0
	mut rb_mid := s.get_at(snap_mid, kb)!
	assert !rb_mid.is_found()
	rb_mid.destroy()
	s.close_snapshot(mut snap_mid)!

	// Concurrent writer starting at visible_ts=0 trying to write key b MUST conflict with P2 (cts=2).
	mut tx3 := s.begin(.snapshot_isolation)!
	defer {
		tx3.destroy()
	}
	s.tx_put(mut tx3, kb, vc)!
	if _ := s.commit(mut tx3) {
		assert false
	} else {
		assert errors.code_of(err) == err_write_conflict
		errors.destroy_error(err)
	}
	s.rollback(mut tx3)!

	// Concurrent writer touching P1's locked key a MUST also conflict while P1 is prepared.
	mut tx4 := s.begin(.snapshot_isolation)!
	defer {
		tx4.destroy()
	}
	s.tx_put(mut tx4, ka, vc)!
	if _ := s.commit(mut tx4) {
		assert false
	} else {
		assert errors.code_of(err) == err_write_conflict
		errors.destroy_error(err)
	}
	s.rollback(mut tx4)!

	// Aborting P1 advances visible_ts to 2 (P2 becomes visible, P1's key a remains absent).
	s.abort_prepared(mut p1)!
	assert s.current_ts() == 2
	mut snap_end := s.snapshot()!
	mut ra_end := s.get_at(snap_end, ka)!
	mut rb_end := s.get_at(snap_end, kb)!
	assert !ra_end.is_found()
	assert rb_end.is_found() && bytes_equal(rb_end.value_view(), vb)
	ra_end.destroy()
	rb_end.destroy()
	s.close_snapshot(mut snap_end)!
}
