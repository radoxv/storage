module mvcc

import base.errors

struct OracleVersion {
	key_id  int
	ts      u64
	deleted bool
	val     u8
}

struct OracleStaged {
	key_id      int
	deleted     bool
	val         u8
	baseline_ts u64
}

struct OracleTx {
mut:
	active bool
	iso    IsolationLevel
	rts    u64
	staged []OracleStaged
}

struct OracleSnap {
mut:
	active bool
	ts     u64
}

fn oracle_read_committed(history []OracleVersion, key_id int, at_ts u64) (bool, u8) {
	if at_ts == 0 {
		return false, 0
	}
	mut best_ts := u64(0)
	mut found := false
	mut deleted := false
	mut val := u8(0)
	for v in history {
		if v.key_id == key_id && v.ts <= at_ts && v.ts > best_ts {
			best_ts = v.ts
			found = true
			deleted = v.deleted
			val = v.val
		}
	}
	if !found || deleted {
		return false, 0
	}
	return true, val
}

fn oracle_latest_ts(history []OracleVersion, key_id int) u64 {
	mut best_ts := u64(0)
	for v in history {
		if v.key_id == key_id && v.ts > best_ts {
			best_ts = v.ts
		}
	}
	return best_ts
}

fn lcg_next(rng u64) u64 {
	return rng * u64(6364136223846793005) + u64(1442695040888963407)
}

fn test_law_stateful_si_rc_and_vacuum_oracle() ! {
	seed := u64(0x5eed_cafe_1234_5678)
	mut rng := seed

	cfg := MvccConfig{
		max_keys:             16
		max_versions_per_key: 256
		max_active_snapshots: 8
		max_active_txs:       8
		conflict_policy:      .first_committer_wins
	}
	mut store := new_mvcc_store(cfg)!
	defer {
		store.destroy()
	}

	// Pre-allocated key and value buffers (zero loop allocations).
	k0 := [u8(`k`), `0`]
	k1 := [u8(`k`), `1`]
	k2 := [u8(`k`), `2`]
	k3 := [u8(`k`), `3`]
	k4 := [u8(`k`), `4`]
	k5 := [u8(`k`), `5`]
	defer {
		unsafe {
			k0.free()
			k1.free()
			k2.free()
			k3.free()
			k4.free()
			k5.free()
		}
	}
	keys := [k0, k1, k2, k3, k4, k5]
	defer {
		unsafe { keys.free() }
	}
	mut val_buf := [u8(0)]
	defer {
		unsafe { val_buf.free() }
	}

	mut history := []OracleVersion{cap: 256}
	defer {
		unsafe { history.free() }
	}
	mut oracle_ts := u64(0)

	mut sut_txs := []MvccTx{len: 4}
	mut ora_txs := []OracleTx{len: 4}
	for i in 0 .. 4 {
		ora_txs[i] = OracleTx{
			staged: []OracleStaged{cap: 8}
		}
	}
	defer {
		for i in 0 .. 4 {
			sut_txs[i].destroy()
			if ora_txs[i].staged.cap > 0 {
				unsafe { ora_txs[i].staged.free() }
			}
		}
		unsafe {
			sut_txs.free()
			ora_txs.free()
		}
	}

	mut sut_snaps := []Snapshot{len: 4}
	mut ora_snaps := []OracleSnap{len: 4}
	defer {
		unsafe {
			sut_snaps.free()
			ora_snaps.free()
		}
	}

	for step in 0 .. 180 {
		rng = lcg_next(rng)
		op := int(rng % 8)
		rng = lcg_next(rng)
		slot := int(rng % 4)
		rng = lcg_next(rng)
		key_id := int(rng % 6)
		rng = lcg_next(rng)
		val_byte := u8((rng % 200) + 1)

		match op {
			0 {
				// Begin SI or RC tx
				if !ora_txs[slot].active {
					rng = lcg_next(rng)
					iso := if rng % 2 == 0 {
						IsolationLevel.snapshot_isolation
					} else {
						IsolationLevel.read_committed
					}
					sut_txs[slot].destroy()
					sut_txs[slot] = store.begin(iso)!
					ora_txs[slot].active = true
					ora_txs[slot].iso = iso
					ora_txs[slot].rts = oracle_ts
					ora_txs[slot].staged.trim(0)
				}
			}
			1 {
				// tx_put
				if ora_txs[slot].active {
					val_buf[0] = val_byte
					store.tx_put(mut sut_txs[slot], keys[key_id], val_buf)!
					mut found_idx := -1
					for j in 0 .. ora_txs[slot].staged.len {
						if ora_txs[slot].staged[j].key_id == key_id {
							found_idx = j
							break
						}
					}
					if found_idx >= 0 {
						ora_txs[slot].staged[found_idx] = OracleStaged{
							key_id:      key_id
							deleted:     false
							val:         val_byte
							baseline_ts: ora_txs[slot].staged[found_idx].baseline_ts
						}
					} else {
						base := if ora_txs[slot].iso == .read_committed {
							oracle_ts
						} else {
							ora_txs[slot].rts
						}
						ora_txs[slot].staged << OracleStaged{
							key_id:      key_id
							deleted:     false
							val:         val_byte
							baseline_ts: base
						}
					}
				}
			}
			2 {
				// tx_delete
				if ora_txs[slot].active {
					store.tx_delete(mut sut_txs[slot], keys[key_id])!
					mut found_idx := -1
					for j in 0 .. ora_txs[slot].staged.len {
						if ora_txs[slot].staged[j].key_id == key_id {
							found_idx = j
							break
						}
					}
					if found_idx >= 0 {
						ora_txs[slot].staged[found_idx] = OracleStaged{
							key_id:      key_id
							deleted:     true
							val:         0
							baseline_ts: ora_txs[slot].staged[found_idx].baseline_ts
						}
					} else {
						base := if ora_txs[slot].iso == .read_committed {
							oracle_ts
						} else {
							ora_txs[slot].rts
						}
						ora_txs[slot].staged << OracleStaged{
							key_id:      key_id
							deleted:     true
							val:         0
							baseline_ts: base
						}
					}
				}
			}
			3 {
				// tx_get vs oracle
				if ora_txs[slot].active {
					mut res := store.tx_get(mut sut_txs[slot], keys[key_id])!
					mut staged_hit := false
					mut exp_found := false
					mut exp_val := u8(0)
					for j in 0 .. ora_txs[slot].staged.len {
						if ora_txs[slot].staged[j].key_id == key_id {
							staged_hit = true
							exp_found = !ora_txs[slot].staged[j].deleted
							exp_val = ora_txs[slot].staged[j].val
							break
						}
					}
					if !staged_hit {
						rts := if ora_txs[slot].iso == .read_committed {
							oracle_ts
						} else {
							ora_txs[slot].rts
						}
						exp_found, exp_val = oracle_read_committed(history, key_id, rts)
					}
					assert res.is_found() == exp_found, 'seed=${seed} step=${step} tx_get found mismatch'
					if exp_found {
						assert res.value_view().len == 1 && res.value_view()[0] == exp_val, 'seed=${seed} step=${step} tx_get val mismatch'
					}
					res.destroy()
				}
			}
			4 {
				// commit vs oracle FCW
				if ora_txs[slot].active {
					mut conflict := false
					for stg in ora_txs[slot].staged {
						if oracle_latest_ts(history, stg.key_id) > stg.baseline_ts {
							conflict = true
							break
						}
					}
					if conflict {
						if _ := store.commit(mut sut_txs[slot]) {
							assert false, 'seed=${seed} step=${step} expected conflict'
						} else {
							assert errors.code_of(err) == err_write_conflict
							errors.destroy_error(err)
						}
						store.rollback(mut sut_txs[slot])!
					} else {
						cts := store.commit(mut sut_txs[slot])!
						oracle_ts++
						assert cts == oracle_ts
						for stg in ora_txs[slot].staged {
							history << OracleVersion{
								key_id:  stg.key_id
								ts:      oracle_ts
								deleted: stg.deleted
								val:     stg.val
							}
						}
					}
					ora_txs[slot].active = false
					ora_txs[slot].staged.trim(0)
				}
			}
			5 {
				// snapshot / get_at / close_snapshot
				if !ora_snaps[slot].active {
					sut_snaps[slot] = store.snapshot()!
					ora_snaps[slot] = OracleSnap{
						active: true
						ts:     oracle_ts
					}
				} else {
					mut res := store.get_at(sut_snaps[slot], keys[key_id])!
					exp_found, exp_val := oracle_read_committed(history, key_id, ora_snaps[slot].ts)
					assert res.is_found() == exp_found, 'seed=${seed} step=${step} snap get_at found mismatch'
					if exp_found {
						assert res.value_view().len == 1 && res.value_view()[0] == exp_val
					}
					res.destroy()
					store.close_snapshot(mut sut_snaps[slot])!
					ora_snaps[slot].active = false
				}
			}
			6 {
				// vacuum at current oracle_ts
				if oracle_ts > 0 {
					_ = store.vacuum(oracle_ts)!
				}
			}
			else {
				// rollback
				if ora_txs[slot].active {
					store.rollback(mut sut_txs[slot])!
					ora_txs[slot].active = false
					ora_txs[slot].staged.trim(0)
				}
			}
		}
	}

	for i in 0 .. 4 {
		if ora_snaps[i].active {
			mut res := store.get_at(sut_snaps[i], keys[0])!
			exp_found, exp_val := oracle_read_committed(history, 0, ora_snaps[i].ts)
			assert res.is_found() == exp_found
			if exp_found {
				assert res.value_view()[0] == exp_val
			}
			res.destroy()
			store.close_snapshot(mut sut_snaps[i])!
		}
	}
}

fn law_concurrent_worker(store_in MvccStore, tid int, iters int) {
	mut store := store_in
	k_own := [u8(`c`), u8(`0` + tid)]
	k_hot := [u8(`h`), `o`, `t`]
	defer {
		unsafe {
			k_own.free()
			k_hot.free()
		}
	}
	mut v := [u8(0)]
	defer {
		unsafe { v.free() }
	}
	for i in 0 .. iters {
		v[0] = u8(i & 0xff)
		mut tx := store.begin(.snapshot_isolation) or {
			errors.destroy_error(err)
			continue
		}
		if _ := store.tx_put(mut tx, k_own, v) {
		} else {
			errors.destroy_error(err)
		}
		if i % 3 == 0 {
			if _ := store.tx_delete(mut tx, k_hot) {
			} else {
				errors.destroy_error(err)
			}
		} else {
			if _ := store.tx_put(mut tx, k_hot, v) {
			} else {
				errors.destroy_error(err)
			}
		}
		if _ := store.commit(mut tx) {
		} else {
			errors.destroy_error(err)
		}
		tx.destroy()
	}
	store.destroy()
}

fn run_law_concurrent_workers(h1 MvccStore, h2 MvccStore, h3 MvccStore) {
	t1 := spawn law_concurrent_worker(h1, 1, 30)
	t2 := spawn law_concurrent_worker(h2, 2, 30)
	t3 := spawn law_concurrent_worker(h3, 3, 30)
	t1.wait()
	t2.wait()
	t3.wait()
}

fn test_law_concurrent_conflict_and_vacuum_tsan() ! {
	cfg := MvccConfig{
		max_keys:             32
		max_versions_per_key: 256
		max_active_snapshots: 16
		max_active_txs:       16
		conflict_policy:      .first_committer_wins
	}
	mut store := new_mvcc_store(cfg)!
	defer {
		store.destroy()
	}
	h1 := store.clone_handle()!
	h2 := store.clone_handle()!
	h3 := store.clone_handle()!
	run_law_concurrent_workers(h1, h2, h3)

	assert store.active_pin_count() == 0
	cur := store.current_ts()
	assert cur > 0
	rep := store.vacuum(cur)!
	assert rep.active_pins == 0
}
