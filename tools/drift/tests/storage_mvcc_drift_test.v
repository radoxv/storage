module main

import drift_v
import storage.mvcc
import base.errors
import x.json2

fn default_mvcc_cfg() mvcc.MvccConfig {
	return mvcc.MvccConfig{
		max_keys:             32
		max_versions_per_key: 16
		max_active_snapshots: 8
		max_active_txs:       8
		conflict_policy:      .first_committer_wins
	}
}

fn bytes_to_str(b []u8) string {
	if b.len == 0 {
		return ''
	}
	mut buf := []u8{len: b.len, cap: b.len}
	unsafe {
		vmemcpy(buf.data, b.data, b.len)
	}
	return buf.bytestr()
}

fn run_mvcc_case(mut ctx drift_v.DriftContext, case_id string) ! {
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
		'version_visibility' {
			val := [u8(`v`)]
			defer {
				unsafe { val.free() }
			}
			mut v_uncomm := mvcc.new_version(1, 1, false, .uncommitted, val)!
			defer {
				v_uncomm.destroy()
			}
			mut v_abort := mvcc.new_version(1, 1, false, .aborted, val)!
			defer {
				v_abort.destroy()
			}
			mut v_future := mvcc.new_version(1, 5, false, .committed, val)!
			defer {
				v_future.destroy()
			}
			mut v_vis := mvcc.new_version(1, 2, false, .committed, val)!
			defer {
				v_vis.destroy()
			}
			mut s := mvcc.new_mvcc_store(default_mvcc_cfg())!
			defer {
				s.destroy()
			}
			k := [u8(`k`)]
			defer {
				unsafe { k.free() }
			}
			s.restore_committed(k, val, 3, false)!
			mut snap := s.snapshot()!
			defer {
				s.close_snapshot(mut snap) or {}
			}
			c1 := v_uncomm.visible_at(snap)
			c2 := v_abort.visible_at(snap)
			c3 := v_future.visible_at(snap)
			c4 := v_vis.visible_at(snap)
			bool_sec = c1 || c2 || c3
			bool_out = c4
			mut checked := i64(0)
			if !c1 {
				checked++
			}
			if !c2 {
				checked++
			}
			if !c3 {
				checked++
			}
			if c4 {
				checked++
			}
			int_out = checked
		}
		'mvcc_snapshot_vs_rc' {
			arg1 := ctx.when_str(case_id, 'text_arg')!
			arg2 := ctx.when_str(case_id, 'text_extra')!
			b1 := arg1.bytes()
			b2 := arg2.bytes()
			k := [u8(`k`)]
			defer {
				unsafe {
					b1.free()
					b2.free()
					k.free()
				}
			}
			mut s := mvcc.new_mvcc_store(default_mvcc_cfg())!
			defer {
				s.destroy()
			}
			mut t0 := s.begin(.snapshot_isolation)!
			defer {
				t0.destroy()
			}
			s.tx_put(mut t0, k, b1)!
			s.commit(mut t0)!

			mut si_tx := s.begin(.snapshot_isolation)!
			defer {
				si_tx.destroy()
			}
			mut rc_tx := s.begin(.read_committed)!
			defer {
				rc_tx.destroy()
			}

			mut t3 := s.begin(.snapshot_isolation)!
			defer {
				t3.destroy()
			}
			s.tx_put(mut t3, k, b2)!
			s.commit(mut t3)!

			mut r_si := s.tx_get(mut si_tx, k)!
			defer {
				r_si.destroy()
			}
			mut r_rc := s.tx_get(mut rc_tx, k)!
			defer {
				r_rc.destroy()
			}
			s_si := bytes_to_str(r_si.value_view())
			s_rc := bytes_to_str(r_rc.value_view())
			text_out = '${s_si}|${s_rc}'
			unsafe {
				s_si.free()
				s_rc.free()
			}
			bool_out = r_si.is_found() && r_rc.is_found()
		}
		'mvcc_write_conflict' {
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
			mut s := mvcc.new_mvcc_store(default_mvcc_cfg())!
			defer {
				s.destroy()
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
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			s.rollback(mut tx2)!

			mut snap := s.snapshot()!
			mut rk1 := s.get_at(snap, k1)!
			defer {
				rk1.destroy()
			}
			text_out = bytes_to_str(rk1.value_view())
			mut rk3 := s.get_at(snap, k3)!
			defer {
				rk3.destroy()
			}
			bool_out = rk3.is_found()
			s.close_snapshot(mut snap)!

			// Also verify insert/delete/reinsert conflict is caught.
			mut td1 := s.begin(.snapshot_isolation)!
			defer {
				td1.destroy()
			}
			mut td2 := s.begin(.snapshot_isolation)!
			defer {
				td2.destroy()
			}
			s.tx_delete(mut td1, k1)!
			s.commit(mut td1)!
			s.tx_put(mut td2, k1, vx)!
			if _ := s.commit(mut td2) {
				bool_sec = false
			} else {
				bool_sec = errors.code_of(err) == mvcc.err_write_conflict
				errors.destroy_error(err)
			}
		}
		'mvcc_disjoint_commits' {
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
			mut s := mvcc.new_mvcc_store(default_mvcc_cfg())!
			defer {
				s.destroy()
			}
			mut tx1 := s.begin(.snapshot_isolation)!
			defer {
				tx1.destroy()
			}
			mut tx2 := s.begin(.snapshot_isolation)!
			defer {
				tx2.destroy()
			}
			s.tx_put(mut tx1, k1, v1)!
			s.tx_put(mut tx2, k2, v2)!
			int_out = i64(s.commit(mut tx1)!)
			int_sec = i64(s.commit(mut tx2)!)

			mut snap := s.snapshot()!
			mut r1 := s.get_at(snap, k1)!
			defer {
				r1.destroy()
			}
			mut r2 := s.get_at(snap, k2)!
			defer {
				r2.destroy()
			}
			items_out = []json2.Any{cap: 2}
			items_out << json2.Any(bytes_to_str(r1.value_view()))
			items_out << json2.Any(bytes_to_str(r2.value_view()))
			s.close_snapshot(mut snap)!
		}
		'mvcc_two_phase' {
			k := [u8(`k`)]
			v_ab := [u8(`a`), `b`, `o`, `r`, `t`]
			v_pub := [u8(`p`), `u`, `b`, `l`, `i`, `s`, `h`, `e`, `d`]
			defer {
				unsafe {
					k.free()
					v_ab.free()
					v_pub.free()
				}
			}
			mut s := mvcc.new_mvcc_store(default_mvcc_cfg())!
			defer {
				s.destroy()
			}
			mut tx1 := s.begin(.snapshot_isolation)!
			defer {
				tx1.destroy()
			}
			s.tx_put(mut tx1, k, v_ab)!
			mut prep1 := s.prepare_commit(mut tx1)!
			defer {
				prep1.destroy()
			}
			s.abort_prepared(mut prep1)!

			mut snap1 := s.snapshot()!
			mut r1 := s.get_at(snap1, k)!
			defer {
				r1.destroy()
			}
			bool_out = r1.is_found()
			s.close_snapshot(mut snap1)!

			mut tx2 := s.begin(.snapshot_isolation)!
			defer {
				tx2.destroy()
			}
			s.tx_put(mut tx2, k, v_pub)!
			mut prep2 := s.prepare_commit(mut tx2)!
			defer {
				prep2.destroy()
			}
			_ = s.publish_prepared(mut prep2)!

			mut snap2 := s.snapshot()!
			mut r2 := s.get_at(snap2, k)!
			defer {
				r2.destroy()
			}
			bool_sec = r2.is_found()
			text_out = bytes_to_str(r2.value_view())
			s.close_snapshot(mut snap2)!
		}
		'mvcc_destroy_unpins' {
			cfg := mvcc.MvccConfig{
				max_keys:             16
				max_versions_per_key: 4
				max_active_snapshots: 4
				max_active_txs:       1
				conflict_policy:      .first_committer_wins
			}
			mut s := mvcc.new_mvcc_store(cfg)!
			defer {
				s.destroy()
			}
			mut tx1 := s.begin(.snapshot_isolation)!
			tx1.destroy()
			int_out = i64(s.active_pin_count())
			mut tx2 := s.begin(.snapshot_isolation)!
			bool_out = tx2.is_active()
			tx2.destroy()
		}
		'mvcc_vacuum_three_pos' {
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
			mut s := mvcc.new_mvcc_store(default_mvcc_cfg())!
			defer {
				s.destroy()
			}
			mut snap_zero := s.snapshot()!
			int_out = i64(s.oldest_active_pin() or { u64(999) })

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

			_ = s.vacuum(3)!

			mut rb := s.get_at(snap_before, k1)!
			defer {
				rb.destroy()
			}
			text_out = bytes_to_str(rb.value_view())

			mut ra := s.get_at(snap_at, k1)!
			defer {
				ra.destroy()
			}
			bool_out = ra.is_found()

			mut raf := s.get_at(snap_after, k1)!
			defer {
				raf.destroy()
			}
			bool_sec = raf.is_found()

			s.close_snapshot(mut snap_zero)!
			s.close_snapshot(mut snap_before)!
			s.close_snapshot(mut snap_at)!
			s.close_snapshot(mut snap_after)!
		}
		'mvcc_vacuum_reclaims' {
			k := [u8(`k`)]
			v1 := [u8(`v`), `1`]
			v2 := [u8(`v`), `2`]
			v3 := [u8(`v`), `3`]
			defer {
				unsafe {
					k.free()
					v1.free()
					v2.free()
					v3.free()
				}
			}
			mut s := mvcc.new_mvcc_store(default_mvcc_cfg())!
			defer {
				s.destroy()
			}
			mut t1 := s.begin(.snapshot_isolation)!
			defer {
				t1.destroy()
			}
			s.tx_put(mut t1, k, v1)!
			s.commit(mut t1)!
			mut snap1 := s.snapshot()!

			mut t2 := s.begin(.snapshot_isolation)!
			defer {
				t2.destroy()
			}
			s.tx_put(mut t2, k, v2)!
			s.commit(mut t2)!

			mut t3 := s.begin(.snapshot_isolation)!
			defer {
				t3.destroy()
			}
			s.tx_put(mut t3, k, v3)!
			s.commit(mut t3)!

			s.close_snapshot(mut snap1)!
			rep := s.vacuum(3)!
			int_out = i64(rep.reclaimed_versions)
			int_sec = i64(rep.remaining_versions)

			mut snap2 := s.snapshot()!
			mut r := s.get_at(snap2, k)!
			defer {
				r.destroy()
			}
			text_out = bytes_to_str(r.value_view())
			s.close_snapshot(mut snap2)!
		}
		'mvcc_bad_snapshot' {
			k := [u8(`k`)]
			defer {
				unsafe { k.free() }
			}
			mut s1 := mvcc.new_mvcc_store(default_mvcc_cfg())!
			defer {
				s1.destroy()
			}
			mut s2 := mvcc.new_mvcc_store(default_mvcc_cfg())!
			defer {
				s2.destroy()
			}
			mut snap2 := s2.snapshot()!
			if mut r := s1.get_at(snap2, k) {
				r.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			s2.close_snapshot(mut snap2)!
			if mut r2 := s2.get_at(snap2, k) {
				r2.destroy()
			} else {
				bool_out = errors.code_of(err) == mvcc.err_invalid_snapshot
				errors.destroy_error(err)
			}
		}
		'mvcc_zero_value' {
			mut zs := mvcc.MvccStore{}
			if _ := zs.snapshot() {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			zs.destroy()

			bad_cfg := mvcc.MvccConfig{
				max_keys:             8
				max_versions_per_key: 4
				max_active_snapshots: 4
				max_active_txs:       4
				conflict_policy:      .unset
			}
			if mut s := mvcc.new_mvcc_store(bad_cfg) {
				s.destroy()
			} else {
				int_out = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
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

fn test_storage_mvcc_contract() ! {
	cases := [
		'version-visibility-predicate-strict',
		'mvcc-snapshot-isolation-vs-read-committed',
		'mvcc-first-committer-wins-write-conflict-atomic',
		'mvcc-disjoint-concurrent-writes-both-commit-and-visible',
		'mvcc-two-phase-prepare-abort-and-publish',
		'mvcc-destroy-only-tx-unpins-slot-and-horizon',
		'mvcc-vacuum-three-positions-around-delete',
		'mvcc-vacuum-reclaims-after-snapshot-close',
		'mvcc-cross-store-and-closed-snapshot-rejected',
		'mvcc-zero-value-and-unset-policy-rejected',
	]
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'storage-mvcc'
		test:     'tools.drift.tests.storage_mvcc_drift_test#test_storage_mvcc_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			run_mvcc_case(mut ctx, cid)!
		}
	})!
	assert outcome == 'passed'
}
