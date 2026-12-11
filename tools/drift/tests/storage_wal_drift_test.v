module main

import base.context as bctx
import base.errors
import collections.hash
import drift_v
import storage.pages
import storage.wal
import x.json2

fn wal_bytes_from_text(s string) []u8 {
	mut out := []u8{len: s.len, cap: s.len}
	for i in 0 .. s.len {
		out[i] = s[i]
	}
	return out
}

fn wal_text_from_bytes(b []u8) string {
	if b.len == 0 {
		return ''
	}
	mut buf := []u8{len: b.len, cap: b.len}
	for i in 0 .. b.len {
		buf[i] = b[i]
	}
	return unsafe { buf.bytestr() }
}

fn wal_mem_cfg(rec_pol wal.WalRecoveryPolicy) wal.WalConfig {
	return wal.WalConfig{
		durability:       .buffered_write
		checksum:         .crc32c
		recovery:         rec_pol
		max_record_bytes: 2048
		max_wal_bytes:    32768
	}
}

fn wal_pager_cfg() pages.PagerConfig {
	return pages.PagerConfig{
		page_size:    512
		max_pages:    8
		durability:   .memory_only
		checksum:     .crc32c
		zero_on_free: true
	}
}

fn run_wal_case(mut ctx drift_v.DriftContext, case_id string) ! {
	op := ctx.when_str(case_id, 'operation')!
	mut ok := true
	mut err_code := ''
	mut category := ''
	mut int_out := i64(0)
	mut int_sec := i64(0)
	mut int_ter := i64(0)
	mut bool_out := false
	mut bool_sec := false
	mut text_out := ''
	mut items_out := []json2.Any{}

	bg := bctx.background()

	match op {
		'wal_lsn_watermark' {
			mut w := wal.open_memory(wal_mem_cfg(.strict_fail))!
			defer {
				w.destroy()
			}
			_ = w.append_begin(1)!
			p1 := pages.new_page_id(1)!
			b1 := wal_bytes_from_text('v1')
			defer {
				unsafe { b1.free() }
			}
			_ = w.append_page_write(1, wal.PageWriteDesc{
				page_id:        p1
				page_kind:      .data_page
				before_existed: false
				before_image:   []u8{}
				after_image:    b1
			})!
			l3 := w.append_commit(1)!
			int_out = i64(w.last_lsn().raw())
			int_sec = i64(w.durable_lsn().raw())
			w.flush_to(l3)!
			int_ter = i64(w.durable_lsn().raw())
		}
		'wal_before_page' {
			mut w := wal.open_memory(wal_mem_cfg(.strict_fail))!
			defer {
				w.destroy()
			}
			p1 := pages.new_page_id(1)!
			b1 := wal_bytes_from_text('v1')
			defer {
				unsafe { b1.free() }
			}
			b2 := wal_bytes_from_text('v2')
			defer {
				unsafe { b2.free() }
			}
			l1 := w.append_begin(1)!
			w.flush_to(l1)!
			_ = w.append_page_write(1, wal.PageWriteDesc{
				page_id:        p1
				page_kind:      .data_page
				before_existed: true
				before_image:   []u8{}
				after_image:    b1
			})!
			_ = w.append_begin(2)!
			if _ := w.append_page_write(2, wal.PageWriteDesc{
				page_id:        p1
				page_kind:      .data_page
				before_existed: true
				before_image:   b1
				after_image:    b2
			}) {
			} else {
				int_out = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
			l3 := w.append_commit(1)!
			if _ := w.verify_page_flush_allowed(l3) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			w.flush_to(l3)!
			w.verify_page_flush_allowed(l3)!
			bool_out = true
		}
		'wal_redo_undo' {
			txt_after1 := ctx.when_str(case_id, 'text_arg')!
			txt_before2 := ctx.when_str(case_id, 'text_extra')!
			mut pg := pages.open_memory(wal_pager_cfg())!
			defer {
				pg.destroy()
			}
			p1 := pg.allocate_page(.data_page)!
			p2 := pg.allocate_page(.data_page)!
			b_after1 := wal_bytes_from_text(txt_after1)
			defer {
				unsafe { b_after1.free() }
			}
			b_before2 := wal_bytes_from_text(txt_before2)
			defer {
				unsafe { b_before2.free() }
			}
			b_loser2 := wal_bytes_from_text('loser2')
			defer {
				unsafe { b_loser2.free() }
			}
			mut pg2_init := pages.new_page(p2, .data_page, 512)!
			defer {
				pg2_init.destroy()
			}
			pg2_init.set_payload(b_before2, 0)!
			pg.write_page(&pg2_init)!

			mut w := wal.open_memory(wal_mem_cfg(.strict_fail))!
			defer {
				w.destroy()
			}
			_ = w.append_begin(1)!
			l2 := w.append_page_write(1, wal.PageWriteDesc{
				page_id:        p1
				page_kind:      .data_page
				before_existed: true
				before_image:   []u8{}
				after_image:    b_after1
			})!
			c1 := w.append_commit(1)!
			w.flush_to(c1)!

			_ = w.append_begin(2)!
			l5 := w.append_page_write(2, wal.PageWriteDesc{
				page_id:        p2
				page_kind:      .data_page
				before_existed: true
				before_image:   b_before2
				after_image:    b_loser2
			})!
			w.flush_to(l5)!
			pg2_init.set_payload(b_loser2, l5.raw())!
			pg.write_page(&pg2_init)!

			stats := wal.recover(&bg, mut w, mut pg)!
			int_out = i64(stats.committed_txs)
			int_sec = i64(stats.aborted_txs)
			bool_sec = stats.clrs_written == 1

			mut r1 := pg.read_page(p1)!
			defer {
				r1.destroy()
			}
			mut r2 := pg.read_page(p2)!
			defer {
				r2.destroy()
			}
			bool_out = r1.lsn() == l2.raw() && r2.lsn() > l5.raw()
			items_out = []json2.Any{cap: 2}
			items_out << json2.Any(wal_text_from_bytes(r1.payload_view()))
			items_out << json2.Any(wal_text_from_bytes(r2.payload_view()))
		}
		'wal_recovery_idempotent' {
			mut pg := pages.open_memory(wal_pager_cfg())!
			defer {
				pg.destroy()
			}
			p1 := pg.allocate_page(.data_page)!
			p2 := pg.allocate_page(.data_page)!
			b_after1 := wal_bytes_from_text('after1')
			defer {
				unsafe { b_after1.free() }
			}
			b_before2 := wal_bytes_from_text('before2')
			defer {
				unsafe { b_before2.free() }
			}
			b_loser2 := wal_bytes_from_text('loser2')
			defer {
				unsafe { b_loser2.free() }
			}
			mut pg2_init := pages.new_page(p2, .data_page, 512)!
			defer {
				pg2_init.destroy()
			}
			pg2_init.set_payload(b_before2, 0)!
			pg.write_page(&pg2_init)!

			mut w := wal.open_memory(wal_mem_cfg(.strict_fail))!
			defer {
				w.destroy()
			}
			_ = w.append_begin(1)!
			_ = w.append_page_write(1, wal.PageWriteDesc{
				page_id:        p1
				page_kind:      .data_page
				before_existed: true
				before_image:   []u8{}
				after_image:    b_after1
			})!
			c1 := w.append_commit(1)!
			w.flush_to(c1)!
			_ = w.append_begin(2)!
			l5 := w.append_page_write(2, wal.PageWriteDesc{
				page_id:        p2
				page_kind:      .data_page
				before_existed: true
				before_image:   b_before2
				after_image:    b_loser2
			})!
			w.flush_to(l5)!

			_ = wal.recover(&bg, mut w, mut pg)!
			s2 := wal.recover(&bg, mut w, mut pg)!
			int_out = i64(s2.redo_applied)
			int_sec = i64(s2.undo_applied)
			bool_out = s2.clrs_written == 0 && s2.aborted_txs == 0

			mut r1 := pg.read_page(p1)!
			defer {
				r1.destroy()
			}
			mut r2 := pg.read_page(p2)!
			defer {
				r2.destroy()
			}
			items_out = []json2.Any{cap: 2}
			items_out << json2.Any(wal_text_from_bytes(r1.payload_view()))
			items_out << json2.Any(wal_text_from_bytes(r2.payload_view()))
		}
		'wal_torn_and_mid_corrupt' {
			mut w := wal.open_memory(wal_mem_cfg(.truncate_corrupt_tail))!
			defer {
				w.destroy()
			}
			_ = w.append_begin(1)!
			c1 := w.append_commit(1)!
			w.flush_to(c1)!

			w.set_fault(pages.FaultSpec{
				kind:       .torn_write
				lifetime:   .one_shot
				after_ops:  1
				torn_bytes: 16
			})!
			if _ := w.append_begin(2) {
			} else {
				errors.destroy_error(err)
			}
			raw_len := int(w.size_bytes())
			mut raw := []u8{len: raw_len, cap: raw_len}
			defer {
				unsafe { raw.free() }
			}
			_ = w.copy_raw_bytes_into(mut raw)!

			mut wr := wal.open_memory_from_bytes(raw, w.id(), wal_mem_cfg(.truncate_corrupt_tail))!
			defer {
				wr.destroy()
			}
			bool_out = wr.last_lsn().raw() == 2

			// Mid-log header corruption must fail closed even under .truncate_corrupt_tail.
			raw[wal.wal_file_header_bytes + 8] ^= 0x01
			if mut wbad := wal.open_memory_from_bytes(raw, w.id(), wal_mem_cfg(.truncate_corrupt_tail)) {
				wbad.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'wal_checkpoint_unsafe' {
			mut pg := pages.open_memory(wal_pager_cfg())!
			defer {
				pg.destroy()
			}
			mut w := wal.open_memory(wal_mem_cfg(.strict_fail))!
			defer {
				w.destroy()
			}
			p1 := pg.allocate_page(.data_page)!
			b1 := wal_bytes_from_text('v1')
			defer {
				unsafe { b1.free() }
			}
			_ = w.append_begin(1)!
			c1 := w.append_commit(1)!
			w.flush_to(c1)!

			l3 := w.append_begin(2)!
			l4 := w.append_page_write(2, wal.PageWriteDesc{
				page_id:        p1
				page_kind:      .data_page
				before_existed: true
				before_image:   []u8{}
				after_image:    b1
			})!
			w.flush_to(l4)!

			// Active tx2 starting at LSN 3 rejects checkpoint at target=4.
			if _ := w.checkpoint(&bg, mut pg, l4, 0) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			_ = l3
			c2 := w.append_commit(2)!
			w.flush_to(c2)!

			// Dirty page with min_dirty_page_lsn = 2 rejects checkpoint at target = 3.
			mut bp := pages.new_buffer_pool(&pg, pages.BufferPoolConfig{
				pool_capacity:      4
				dirty_flush_policy: .write_back
				hash_seed:          hash.HashSeed{
					k0: 5
					k1: 6
				}
			})!
			defer {
				bp.destroy()
			}
			t3 := wal.new_lsn(3)!
			if _ := w.checkpoint(&bg, mut pg, t3, 2) {
			} else {
				int_out = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
			int_sec = i64(w.checkpoint_lsn().raw())
		}
		'wal_checkpoint_safe' {
			mut pg := pages.open_memory(wal_pager_cfg())!
			defer {
				pg.destroy()
			}
			p1 := pg.allocate_page(.data_page)!
			mut w := wal.open_memory(wal_mem_cfg(.strict_fail))!
			defer {
				w.destroy()
			}
			b1 := wal_bytes_from_text('after1')
			defer {
				unsafe { b1.free() }
			}
			_ = w.append_begin(1)!
			l2 := w.append_page_write(1, wal.PageWriteDesc{
				page_id:        p1
				page_kind:      .data_page
				before_existed: true
				before_image:   []u8{}
				after_image:    b1
			})!
			c1 := w.append_commit(1)!
			w.flush_to(c1)!
			_ = wal.recover(&bg, mut w, mut pg)!

			cr := w.checkpoint(&bg, mut pg, l2, 0)!
			bool_out = cr.checkpoint_lsn.raw() == l2.raw()
			l_next := w.append_begin(2)!
			bool_sec = l_next.raw() == cr.next_lsn.raw() && l_next.raw() > c1.raw()
			_ = w.append_abort(2)!

			raw_len := int(w.size_bytes())
			mut raw := []u8{len: raw_len, cap: raw_len}
			defer {
				unsafe { raw.free() }
			}
			_ = w.copy_raw_bytes_into(mut raw)!
			mut w2 := wal.open_memory_from_bytes(raw, w.id(), wal_mem_cfg(.strict_fail))!
			defer {
				w2.destroy()
			}
			mut pg2 := pages.open_memory(wal_pager_cfg())!
			defer {
				pg2.destroy()
			}
			_ = wal.recover(&bg, mut w2, mut pg2)!
			mut r1 := pg2.read_page(p1)!
			defer {
				r1.destroy()
			}
			text_out = wal_text_from_bytes(r1.payload_view())
		}
		'wal_commit_group_batch' {
			lim := int(ctx.when_int(case_id, 'int_limit')!)
			mut w_buf := wal.open_memory(wal_mem_cfg(.strict_fail))!
			defer {
				w_buf.destroy()
			}
			if mut bad_g := wal.new_commit_group(&w_buf, wal.CommitGroupConfig{
				max_batch_size:      lim
				required_durability: .fsync_data
			}) {
				bad_g.destroy()
			} else {
				int_sec = i64(errors.code_of(err))
				errors.destroy_error(err)
			}

			mut w := wal.open_memory(wal.WalConfig{
				durability:       .fsync_data
				checksum:         .crc32c
				recovery:         .strict_fail
				max_record_bytes: 2048
				max_wal_bytes:    32768
			})!
			defer {
				w.destroy()
			}
			mut g := wal.new_commit_group(&w, wal.CommitGroupConfig{
				max_batch_size:      lim
				required_durability: .fsync_data
			})!
			defer {
				g.destroy()
			}
			mut tickets := []wal.CommitTicket{cap: lim}
			defer {
				unsafe { tickets.free() }
			}
			for i in 0 .. lim {
				tx_id := u64(i + 1)
				_ = w.append_begin(tx_id)!
				tickets << g.enqueue(tx_id)!
			}
			rep := g.flush(&bg, mut w)!
			mut dur_cnt := 0
			for t in tickets {
				if g.is_ticket_durable(t) {
					dur_cnt++
				}
			}
			int_out = i64(dur_cnt)
			bool_out = rep.durable && dur_cnt == lim
		}
		'wal_commit_group_sync_fault' {
			lim := int(ctx.when_int(case_id, 'int_limit')!)
			mut w := wal.open_memory(wal.WalConfig{
				durability:       .fsync_data
				checksum:         .crc32c
				recovery:         .strict_fail
				max_record_bytes: 2048
				max_wal_bytes:    32768
			})!
			defer {
				w.destroy()
			}
			mut g := wal.new_commit_group(&w, wal.CommitGroupConfig{
				max_batch_size:      lim
				required_durability: .fsync_data
			})!
			defer {
				g.destroy()
			}
			mut tickets := []wal.CommitTicket{cap: lim}
			defer {
				unsafe { tickets.free() }
			}
			for i in 0 .. lim {
				tx_id := u64(i + 1)
				_ = w.append_begin(tx_id)!
				tickets << g.enqueue(tx_id)!
			}
			w.set_fault(pages.FaultSpec{
				kind:      .io_sync_error
				lifetime:  .one_shot
				after_ops: 1
			})!
			if _ := g.flush(&bg, mut w) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			mut dur_cnt := 0
			mut unc_cnt := 0
			for t in tickets {
				if g.is_ticket_durable(t) {
					dur_cnt++
				}
				out := g.ticket_status(t)!
				if out.status == .uncertain {
					unc_cnt++
				}
			}
			int_out = i64(dur_cnt)
			bool_out = unc_cnt == lim
		}
		'wal_zero_value' {
			mut zw := wal.Wal{}
			defer {
				zw.destroy()
			}
			if _ := zw.append_begin(1) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			if mut bad_w := wal.open_memory(wal_mem_cfg(.unset)) {
				bad_w.destroy()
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
	obs_map['int_tertiary'] = json2.Any(int_ter)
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

fn test_storage_wal_contract() ! {
	cases := [
		'wal-lsn-monotonic-and-durable-watermark',
		'wal-before-page-flush-and-page-lock-enforced',
		'wal-recovery-aries-redo-committed-undo-loser-with-clr',
		'wal-recovery-idempotent-on-repeat',
		'wal-recovery-torn-tail-truncate-and-mid-corrupt-fail',
		'wal-checkpoint-unsafe-active-tx-and-dirty-page-rejected',
		'wal-checkpoint-safe-preserves-next-lsn-and-recovery',
		'wal-commit-group-batch-durable-and-tier-mismatch',
		'wal-commit-group-sync-fault-marks-uncertain-not-durable',
		'wal-zero-value-and-unset-policy-rejected',
	]
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'storage-wal'
		test:     'tools.drift.tests.storage_wal_drift_test#test_storage_wal_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			run_wal_case(mut ctx, cid)!
		}
	})!
	assert outcome == 'passed'
}
