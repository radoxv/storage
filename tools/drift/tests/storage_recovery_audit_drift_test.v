module main

import base.context as bctx
import base.errors
import drift_v
import storage
import storage.journal
import storage.pages
import storage.wal
import x.json2

struct AuditObservation {
	error_code     string
	text_output    string
	bool_output    bool
	bool_secondary bool
	int_output     u64
	int_secondary  u64
	int_tertiary   u64
	items          []u32
}

fn audit_store() !storage.Store {
	return storage.open_memory(storage.StoreConfig{
		page_size:             512
		max_pages:             32
		max_wal_record_bytes:  2048
		max_wal_bytes:         65536
		max_keys:              32
		max_versions_per_key:  8
		max_active_snapshots:  4
		max_active_txs:        4
		max_savepoints_per_tx: 4
		max_key_bytes:         32
		max_value_bytes:       64
		max_scan_rows:         32
		durability:            .memory_only
		checksum:              .crc32c
		recovery:              .strict_fail
		conflict_policy:       .first_committer_wins
	})
}

fn audit_rw() storage.TxOptions {
	return storage.TxOptions{
		access:     .read_write
		isolation:  .snapshot_isolation
		durability: .memory_only
	}
}

fn audit_epoch_case(before string, after string) !AuditObservation {
	ctx := bctx.background()
	mut st := audit_store()!
	defer { st.destroy() }
	key := [u8(`k`)]
	old_value := before.bytes()
	new_value := after.bytes()
	defer {
		unsafe {
			key.free()
			old_value.free()
			new_value.free()
		}
	}
	mut first := st.begin(&ctx, audit_rw())!
	defer { first.destroy() }
	first.put(key, old_value)!
	ts := first.commit()!
	pin := st.pin_recovery_epoch(ts)!
	mut second := st.begin(&ctx, audit_rw())!
	defer { second.destroy() }
	second.delete(key)!
	deleted_at := second.commit()!
	mut third := st.begin(&ctx, audit_rw())!
	defer { third.destroy() }
	third.put(key, new_value)!
	latest := third.commit()!
	rep := st.vacuum(&ctx, latest)!
	mut historical := st.get_at(key, ts)!
	defer { historical.destroy() }
	mut deleted := st.get_at(key, deleted_at)!
	defer { deleted.destroy() }
	st.unpin_recovery_epoch(pin)!
	st.vacuum(&ctx, latest)!
	mut code := 0
	if mut old := st.get_at(key, ts) {
		old.destroy()
	} else {
		code = errors.code_of(err)
		errors.destroy_error(err)
	}
	return AuditObservation{
		text_output:   historical.value_view().bytestr()
		bool_output:   deleted.is_found()
		int_output:    rep.effective_horizon
		int_secondary: u64(code)
	}
}

fn audit_wal_case(floor u64) !AuditObservation {
	ctx := bctx.background()
	cfg := wal.WalConfig{
		durability:       .memory_only
		checksum:         .crc32c
		recovery:         .strict_fail
		max_record_bytes: 2048
		max_wal_bytes:    65536
	}
	mut log := wal.open_memory(cfg)!
	defer { log.destroy() }
	mut pager := pages.open_memory(pages.PagerConfig{
		page_size:  512
		max_pages:  8
		durability: .memory_only
		checksum:   .crc32c
	})!
	defer { pager.destroy() }
	log.append_begin(1)!
	last := log.append_commit(1)!
	log.flush_to(last)!
	pin := log.pin_inspection_lsn()!
	mut image := []u8{len: int(log.size_bytes())}
	mut after := []u8{len: image.len}
	defer {
		unsafe {
			image.free()
			after.free()
		}
	}
	frozen := log.freeze_snapshot_into(mut image)!
	retain := wal.new_lsn(floor)!
	mut code := ''
	log.checkpoint(&ctx, mut pager, retain, 0) or {
		code = '${errors.code_of(err)}'
		errors.destroy_error(err)
	}
	again := log.freeze_snapshot_into(mut after)!
	log.unpin_inspection(pin)!
	checkpoint := log.checkpoint(&ctx, mut pager, retain, 0)!
	mut replay := wal.open_memory_from_bytes(image, log.id(), cfg)!
	defer { replay.destroy() }
	return AuditObservation{
		error_code:     code
		bool_output:    frozen.byte_len == image.len && frozen.crc32c == pages.crc32c(image)
			&& replay.last_lsn() == frozen.last_lsn
		bool_secondary: again.byte_len == frozen.byte_len && after == image
			&& checkpoint.truncated_recs == 1
		int_output:     frozen.last_lsn.raw()
	}
}

fn audit_journal_case(floor u64) !AuditObservation {
	cfg := journal.JournalConfig{
		durability:       .memory_only
		checksum:         .crc32c
		recovery:         .strict_fail
		max_record_bytes: 2048
		max_total_bytes:  65536
	}
	mut log := journal.open_memory(cfg)!
	defer { log.destroy() }
	event := [u8(`x`)]
	defer {
		unsafe { event.free() }
	}
	log.append(event)!
	log.append(event)!
	mut state := log.snapshot(event)!
	defer { state.destroy() }
	pin := log.pin_inspection()!
	mut image := []u8{len: int(log.size_bytes())}
	mut after := []u8{len: image.len}
	defer {
		unsafe {
			image.free()
			after.free()
		}
	}
	frozen := log.freeze_snapshot_into(mut image)!
	mut code := ''
	log.compact_before(floor) or {
		code = '${errors.code_of(err)}'
		errors.destroy_error(err)
	}
	again := log.freeze_snapshot_into(mut after)!
	log.unpin_inspection(pin)!
	log.compact_before(floor)!
	mut replay := journal.open_memory_from_bytes(image, cfg)!
	defer { replay.destroy() }
	mut first := replay.read_seq(1)!
	defer { first.destroy() }
	return AuditObservation{
		error_code:     code
		bool_output:    frozen.byte_len == image.len && frozen.crc32c == pages.crc32c(image)
			&& replay.last_seq() == frozen.last_seq && first.payload_view() == event
		bool_secondary: again.byte_len == frozen.byte_len && after == image
			&& log.first_seq() == floor
		int_output:     frozen.last_seq
	}
}

struct ReplayPageTargets {
mut:
	count int
	last  u64
}

fn audit_replay_page_target(_ u64, _ u64, id pages.PageId, _ []u8, data voidptr) ! {
	mut targets := unsafe { &ReplayPageTargets(data) }
	targets.count++
	targets.last = id.raw()
}

fn audit_matches_wal(st &storage.Store, ids []u32) !bool {
	mut pages_image := []u8{len: 32 * 512}
	mut wal_image := []u8{len: 65536}
	mut targets := &ReplayPageTargets{}
	defer {
		unsafe {
			pages_image.free()
			wal_image.free()
			free(targets)
		}
	}
	_, len := st.export_images_into(mut pages_image, mut wal_image)!
	mut replay := wal.open_memory_from_bytes(wal_image[..len], 0, wal.WalConfig{
		durability:       .memory_only
		checksum:         .crc32c
		recovery:         .strict_fail
		max_record_bytes: 2048
		max_wal_bytes:    65536
	})!
	defer { replay.destroy() }
	replay.replay_committed(0, audit_replay_page_target, targets)!
	return targets.count == 1 && ids.len == targets.count && ids[0] == targets.last
}

fn audit_commit_case(live string, rolled_back string) !AuditObservation {
	ctx := bctx.background()
	mut st := audit_store()!
	defer { st.destroy() }
	mut tx := st.begin(&ctx, audit_rw())!
	defer { tx.destroy() }
	key := live.bytes()
	discard := rolled_back.bytes()
	defer {
		unsafe {
			key.free()
			discard.free()
		}
	}
	tx.put(key, key)!
	sp := tx.savepoint()!
	tx.put(discard, discard)!
	tx.rollback_to(sp)!
	ts, mut diff := tx.commit_with_bitmap_diff()!
	defer { diff.destroy() }
	mut discarded := st.get_at(discard, ts)!
	defer { discarded.destroy() }
	mut page_ids := []u32{len: diff.dirtied.bit_count()}
	mut done := false
	defer {
		if !done {
			unsafe { page_ids.free() }
		}
	}
	diff.dirtied.touched_page_ids_into(mut page_ids)!
	matches_wal := audit_matches_wal(&st, page_ids)!
	done = true
	return AuditObservation{
		int_output:     ts
		int_secondary:  u64(diff.allocated.bit_count())
		int_tertiary:   u64(diff.freed.bit_count())
		items:          page_ids
		bool_output:    discarded.is_found()
		bool_secondary: matches_wal
	}
}

fn test_storage_recovery_audit_contract() ! {
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'storage-recovery-audit'
		test:     'tools.drift.tests.storage_recovery_audit_drift_test#test_storage_recovery_audit_contract'
		cases:    [
			'recovery-pin-preserves-preimage',
			'wal-inspection-preserves-raw-image',
			'journal-inspection-preserves-raw-image',
			'transaction-commit-audits-wal-page-targets',
		]
	}, fn (mut ctx drift_v.DriftContext) ! {
		for case_id in ctx.cases {
			op := ctx.when_str(case_id, 'operation')!
			result := match op {
				'vacuum_pinned_epoch' {
					audit_epoch_case(ctx.when_str(case_id, 'text_arg')!, ctx.when_str(case_id, 'text_extra')!)!
				}
				'checkpoint_pinned_wal' {
					audit_wal_case(u64(ctx.when_int(case_id, 'int_arg')!))!
				}
				'compact_pinned_journal' {
					audit_journal_case(u64(ctx.when_int(case_id, 'int_arg')!))!
				}
				'commit_and_audit' {
					audit_commit_case(ctx.when_str(case_id, 'text_arg')!, ctx.when_str(case_id, 'text_extra')!)!
				}
				else {
					return error('unexpected recovery audit case')
				}
			}
			obs := json2.encode(result)
			defer {
				unsafe {
					result.items.free()
					result.text_output.free()
					result.error_code.free()
					obs.free()
				}
			}
			ctx.check_projection(case_id, obs)!
			if !ctx.in_mutation {
				ctx.record_observation_with_writes(case_id, json2.decode[json2.Any](obs)!, []string{})
			}
		}
	})!
	assert outcome == 'passed'
}
