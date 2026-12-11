module main

import base.context as bctx
import base.errors
import drift_v
import storage
import storage.pages
import x.json2

fn bytes_from_text(s string) []u8 {
	mut out := []u8{len: s.len, cap: s.len}
	for i in 0 .. s.len {
		out[i] = s[i]
	}
	return out
}

fn text_from_bytes(b []u8) string {
	if b.len == 0 {
		return ''
	}
	mut buf := []u8{len: b.len, cap: b.len}
	for i in 0 .. b.len {
		buf[i] = b[i]
	}
	return unsafe { buf.bytestr() }
}

fn core_mem_cfg() storage.StoreConfig {
	return storage.StoreConfig{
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
		durability:            .memory_only
		checksum:              .crc32c
		recovery:              .truncate_corrupt_tail
		conflict_policy:       .first_committer_wins
		zero_on_free:          true
	}
}

fn core_rw_opts() storage.TxOptions {
	return storage.TxOptions{
		access:     .read_write
		isolation:  .snapshot_isolation
		durability: .memory_only
	}
}

fn core_ro_opts() storage.TxOptions {
	return storage.TxOptions{
		access:     .read_only
		isolation:  .snapshot_isolation
		durability: .memory_only
	}
}

fn run_core_case(mut ctx drift_v.DriftContext, case_id string) ! {
	op := ctx.when_str(case_id, 'operation')!
	mut bctx_bg := bctx.background()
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
		'store_commit_rollback' {
			mut st := storage.open_memory(core_mem_cfg())!
			defer {
				st.destroy()
			}
			k1 := bytes_from_text('k1')
			v1 := bytes_from_text('v1')
			k2 := bytes_from_text('k2')
			v2 := bytes_from_text('v2')
			defer {
				unsafe {
					k1.free()
					v1.free()
					k2.free()
					v2.free()
				}
			}

			mut tx1 := st.begin(&bctx_bg, core_rw_opts())!
			defer {
				tx1.destroy()
			}
			tx1.put(k1, v1)!
			int_out = i64(tx1.commit()!)

			mut tx2 := st.begin(&bctx_bg, core_rw_opts())!
			defer {
				tx2.destroy()
			}
			tx2.put(k2, v2)!
			tx2.rollback()!

			mut rtx := st.begin(&bctx_bg, core_ro_opts())!
			defer {
				rtx.destroy()
			}
			mut g1 := rtx.get(k1)!
			defer {
				g1.destroy()
			}
			text_out = text_from_bytes(g1.value_view())
			mut g2 := rtx.get(k2)!
			defer {
				g2.destroy()
			}
			bool_out = g2.is_found()
			rtx.rollback()!
		}
		'store_nested_savepoint' {
			mut st1 := storage.open_memory(core_mem_cfg())!
			defer {
				st1.destroy()
			}
			mut st2 := storage.open_memory(core_mem_cfg())!
			defer {
				st2.destroy()
			}
			ka := bytes_from_text('a')
			kb := bytes_from_text('b')
			kc := bytes_from_text('c')
			v1 := bytes_from_text('1')
			v2 := bytes_from_text('2')
			v3 := bytes_from_text('3')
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

			mut tx := st1.begin(&bctx_bg, core_rw_opts())!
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
			text_out = text_from_bytes(ga.value_view())
			mut gb := tx.get(kb)!
			defer {
				gb.destroy()
			}
			mut gc := tx.get(kc)!
			defer {
				gc.destroy()
			}
			bool_out = gb.is_found() || gc.is_found()

			mut tx_other := st2.begin(&bctx_bg, core_rw_opts())!
			defer {
				tx_other.destroy()
			}
			if _ := tx_other.rollback_to(sp1) {
			} else {
				bool_sec = errors.code_of(err) == storage.err_invalid_savepoint
				errors.destroy_error(err)
			}
			tx_other.rollback()!

			if _ := tx.rollback_to(sp2) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			_ = tx.commit()!
		}
		'store_read_only_write' {
			mut st := storage.open_memory(core_mem_cfg())!
			defer {
				st.destroy()
			}
			k := bytes_from_text('k')
			v := bytes_from_text('v')
			defer {
				unsafe {
					k.free()
					v.free()
				}
			}
			mut rtx := st.begin(&bctx_bg, core_ro_opts())!
			defer {
				rtx.destroy()
			}
			if _ := rtx.put(k, v) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			mut g := rtx.get(k)!
			defer {
				g.destroy()
			}
			bool_out = g.is_found()
			rtx.rollback()!
		}
		'store_write_conflict' {
			mut st := storage.open_memory(core_mem_cfg())!
			defer {
				st.destroy()
			}
			k := bytes_from_text('k')
			k2 := bytes_from_text('k2')
			w1 := bytes_from_text('w1')
			w2 := bytes_from_text('w2')
			ghost := bytes_from_text('ghost')
			defer {
				unsafe {
					k.free()
					k2.free()
					w1.free()
					w2.free()
					ghost.free()
				}
			}

			mut tx1 := st.begin(&bctx_bg, core_rw_opts())!
			defer {
				tx1.destroy()
			}
			mut tx2 := st.begin(&bctx_bg, core_rw_opts())!
			defer {
				tx2.destroy()
			}
			tx1.put(k, w1)!
			_ = tx1.commit()!

			tx2.put(k2, ghost)!
			tx2.put(k, w2)!
			if _ := tx2.commit() {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}

			mut p_img := []u8{len: 64 * 512, cap: 64 * 512}
			mut w_img := []u8{len: 65536, cap: 65536}
			defer {
				unsafe {
					p_img.free()
					w_img.free()
				}
			}
			plen, wlen := st.export_images_into(mut p_img, mut w_img)!
			mut st2 := storage.open_memory_from_images(p_img[0..plen], w_img[0..wlen], core_mem_cfg())!
			defer {
				st2.destroy()
			}
			mut rtx := st2.begin(&bctx_bg, core_ro_opts())!
			defer {
				rtx.destroy()
			}
			mut g1 := rtx.get(k)!
			defer {
				g1.destroy()
			}
			text_out = text_from_bytes(g1.value_view())
			mut g2 := rtx.get(k2)!
			defer {
				g2.destroy()
			}
			bool_out = g2.is_found()
			rtx.rollback()!
		}
		'store_disk_full_atomic' {
			mut st := storage.open_memory(core_mem_cfg())!
			defer {
				st.destroy()
			}
			k0 := bytes_from_text('k0')
			seed := bytes_from_text('seed')
			k1 := bytes_from_text('k1')
			nope := bytes_from_text('nope')
			defer {
				unsafe {
					k0.free()
					seed.free()
					k1.free()
					nope.free()
				}
			}

			mut tx1 := st.begin(&bctx_bg, core_rw_opts())!
			defer {
				tx1.destroy()
			}
			tx1.put(k0, seed)!
			_ = tx1.commit()!

			st.set_wal_fault(pages.FaultSpec{
				kind:      .disk_full
				lifetime:  .one_shot
				after_ops: 1
			})!
			mut tx2 := st.begin(&bctx_bg, core_rw_opts())!
			defer {
				tx2.destroy()
			}
			tx2.put(k1, nope)!
			if _ := tx2.commit() {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			st.clear_faults()

			mut rtx := st.begin(&bctx_bg, core_ro_opts())!
			defer {
				rtx.destroy()
			}
			mut g0 := rtx.get(k0)!
			defer {
				g0.destroy()
			}
			text_out = text_from_bytes(g0.value_view())
			mut g1 := rtx.get(k1)!
			defer {
				g1.destroy()
			}
			bool_out = g1.is_found()
			rtx.rollback()!
		}
		'store_cursor_order_and_err' {
			mut st := storage.open_memory(core_mem_cfg())!
			defer {
				st.destroy()
			}
			ka := bytes_from_text('a')
			kb := bytes_from_text('b')
			kc := bytes_from_text('c')
			v1 := bytes_from_text('1')
			v2 := bytes_from_text('2')
			v3 := bytes_from_text('3')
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

			mut tx := st.begin(&bctx_bg, core_rw_opts())!
			defer {
				tx.destroy()
			}
			tx.put(kc, v3)!
			tx.put(ka, v1)!
			tx.put(kb, v2)!
			_ = tx.commit()!

			mut rtx := st.begin(&bctx_bg, core_ro_opts())!
			defer {
				rtx.destroy()
			}
			mut cur1 := rtx.scan(storage.unbounded_bound(), storage.unbounded_bound())!
			defer {
				cur1.destroy()
			}
			items_out = []json2.Any{cap: 3}
			for {
				mut row, has_next := cur1.next()!
				if !has_next {
					bool_out = true
					break
				}
				ks := text_from_bytes(row.key_view())
				vs := text_from_bytes(row.value_view())
				entry_s := '${ks}=${vs}'
				items_out << json2.Any(entry_s)
				unsafe {
					ks.free()
					vs.free()
				}
				row.destroy()
			}

			mut cur2 := rtx.scan(storage.unbounded_bound(), storage.unbounded_bound())!
			defer {
				cur2.destroy()
			}
			mut row1, has1 := cur2.next()!
			assert has1
			row1.destroy()
			st.close()!
			if mut row2, _ := cur2.next() {
				row2.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'store_crash_reopen' {
			mut st := storage.open_memory(core_mem_cfg())!
			defer {
				st.destroy()
			}
			k1 := bytes_from_text('k1')
			v1 := bytes_from_text('committed_val')
			k2 := bytes_from_text('k2')
			v2 := bytes_from_text('uncommitted_val')
			k3 := bytes_from_text('k3')
			v3 := bytes_from_text('post_reopen')
			defer {
				unsafe {
					k1.free()
					v1.free()
					k2.free()
					v2.free()
					k3.free()
					v3.free()
				}
			}

			mut tx1 := st.begin(&bctx_bg, core_rw_opts())!
			defer {
				tx1.destroy()
			}
			tx1.put(k1, v1)!
			ts1 := tx1.commit()!
			_ = st.checkpoint(&bctx_bg)!

			mut tx2 := st.begin(&bctx_bg, core_rw_opts())!
			defer {
				tx2.destroy()
			}
			tx2.put(k2, v2)!

			mut p_img := []u8{len: 64 * 512, cap: 64 * 512}
			mut w_img := []u8{len: 65536, cap: 65536}
			defer {
				unsafe {
					p_img.free()
					w_img.free()
				}
			}
			plen, mut wlen := st.export_images_into(mut p_img, mut w_img)!
			// Append a 12-byte torn WAL tail
			for i in 0 .. 12 {
				w_img[wlen + i] = u8(0xaa)
			}
			wlen += 12

			mut st2 := storage.open_memory_from_images(p_img[0..plen], w_img[0..wlen], core_mem_cfg())!
			defer {
				st2.destroy()
			}
			mut tx3 := st2.begin(&bctx_bg, core_rw_opts())!
			defer {
				tx3.destroy()
			}
			mut g1 := tx3.get(k1)!
			defer {
				g1.destroy()
			}
			text_out = text_from_bytes(g1.value_view())
			mut g2 := tx3.get(k2)!
			defer {
				g2.destroy()
			}
			bool_out = g2.is_found()
			tx3.put(k3, v3)!
			ts3 := tx3.commit()!
			bool_sec = ts3 > ts1

			mut rtx := st2.begin(&bctx_bg, core_ro_opts())!
			defer {
				rtx.destroy()
			}
			mut cur := rtx.scan(storage.unbounded_bound(), storage.unbounded_bound())!
			defer {
				cur.destroy()
			}
			items_out = []json2.Any{cap: 2}
			for {
				mut row, has_next := cur.next()!
				if !has_next {
					break
				}
				ks := text_from_bytes(row.key_view())
				vs := text_from_bytes(row.value_view())
				entry_s := '${ks}=${vs}'
				items_out << json2.Any(entry_s)
				unsafe {
					ks.free()
					vs.free()
				}
				row.destroy()
			}
			rtx.rollback()!
		}
		'store_canceled_ctx' {
			mut st := storage.open_memory(core_mem_cfg())!
			defer {
				st.destroy()
			}
			mut cctx, mut cancel := bctx.with_cancel(mut bctx_bg, bctx.ContextOptions{
				max_callbacks: 4
				max_children:  4
			})!
			defer {
				cancel.close()
				cctx.destroy()
			}
			cancel.cancel()
			if mut tx := st.begin(&cctx, core_rw_opts()) {
				tx.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'store_closed_with_tx' {
			mut st := storage.open_memory(core_mem_cfg())!
			defer {
				st.destroy()
			}
			mut tx := st.begin(&bctx_bg, core_rw_opts())!
			defer {
				tx.destroy()
			}
			st.close()!
			if _ := tx.commit() {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'store_zero_value' {
			bad_cfg := storage.StoreConfig{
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
			if mut s := storage.open_memory(bad_cfg) {
				s.destroy()
			} else {
				int_out = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
			mut zs := storage.Store{}
			defer {
				zs.destroy()
			}
			if mut tx := zs.begin(&bctx_bg, core_rw_opts()) {
				tx.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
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

fn test_storage_core_contract() ! {
	cases := [
		'store-tx-commit-and-rollback-atomic',
		'store-nested-savepoint-rollback-and-scope',
		'store-read-only-tx-rejects-write-atomically',
		'store-write-conflict-atomic-zero-wal-commit',
		'store-disk-full-commit-atomic',
		'store-fallible-cursor-clean-eof-and-mid-scan-error',
		'store-checkpoint-crash-reopen-and-monotonic-ts',
		'store-canceled-context-rejected',
		'store-closed-store-rejects-tx-safely',
		'store-zero-value-and-unset-policy-rejected',
	]
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'storage-core'
		test:     'tools.drift.tests.storage_core_drift_test#test_storage_core_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			run_core_case(mut ctx, cid)!
		}
	})!
	assert outcome == 'passed'
}
