module main

import base.context as bctx
import base.errors
import os
import storage
import storage.pages
import storage.wal

const store_cfg = storage.StoreConfig{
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
	durability:            .fsync_full
	checksum:              .crc32c
	recovery:              .strict_fail
	conflict_policy:       .first_committer_wins
	zero_on_free:          true
}

const pager_cfg = pages.PagerConfig{
	page_size:    512
	max_pages:    8
	durability:   .fsync_full
	checksum:     .crc32c
	zero_on_free: true
}

const wal_cfg = wal.WalConfig{
	durability:       .fsync_full
	checksum:         .crc32c
	recovery:         .strict_fail
	max_record_bytes: 2048
	max_wal_bytes:    32768
}

fn crash_cut() IError {
	println('READY')
	flush_stdout()
	_ = os.get_line()
	return error('crash cut returned without SIGKILL')
}

fn write_wal_loser(wal_path string, pager_path string, committed []u8, dirty []u8) ! {
	mut log := wal.open_file(wal_path, 1, wal_cfg)!
	defer {
		log.destroy()
	}
	mut pager := pages.open_file(pager_path, pager_cfg)!
	defer {
		pager.destroy()
	}
	id := pager.allocate_page(.data_page)!
	assert id.raw() == 1
	mut page := pages.new_page(id, .data_page, pager_cfg.page_size)!
	defer {
		page.destroy()
	}

	_ = log.append_begin(1)!
	saved := log.append_page_write(1, wal.PageWriteDesc{
		page_id:     id
		page_kind:   .data_page
		after_image: committed
	})!
	commit := log.append_commit(1)!
	log.flush_to(commit)!
	page.set_payload(committed, saved.raw())!
	pager.write_page_checked(&page, log.durable_lsn().raw())!

	// Force an uncommitted update onto disk, respecting WAL-before-page ordering.
	_ = log.append_begin(2)!
	loser := log.append_page_write(2, wal.PageWriteDesc{
		page_id:        id
		page_kind:      .data_page
		before_existed: true
		before_image:   committed
		after_image:    dirty
	})!
	log.flush_to(loser)!
	page.set_payload(dirty, loser.raw())!
	pager.write_page_checked(&page, log.durable_lsn().raw())!
	pager.sync()!
	return crash_cut()
}

fn check_wal(wal_path string, pager_path string, ctx &bctx.Context, committed []u8, dirty []u8, first bool) ! {
	mut log := wal.open_file(wal_path, 1, wal_cfg)!
	defer {
		log.destroy()
	}
	mut pager := pages.open_file(pager_path, pager_cfg)!
	defer {
		pager.destroy()
	}
	id := pages.new_page_id(1)!
	mut before := pager.read_page(id)!
	defer {
		before.destroy()
	}
	assert pages.equal_bytes(before.payload_view(), if first { dirty } else { committed })
	report := wal.recover(ctx, mut log, mut pager)!
	assert report.committed_txs == 1
	assert log.active_tx_count() == 0
	if first {
		assert report.aborted_txs == 1 && report.undo_applied == 1 && report.clrs_written == 1
	} else {
		assert report.aborted_txs == 0 && report.undo_applied == 0 && report.clrs_written == 0
		assert report.redo_applied == 0
	}
	mut after := pager.read_page(id)!
	defer {
		after.destroy()
	}
	assert pages.equal_bytes(after.payload_view(), committed)
	if first {
		return crash_cut()
	}
}

fn run() ! {
	phase := os.args[1]
	dir := os.args[2]
	store_path := '${dir}/kv'
	wal_path := '${dir}/probe.wal'
	pager_path := '${dir}/probe.pages'
	mut ctx := bctx.background()
	key := 'key'.bytes()
	uncommitted_key := 'uncommitted'.bytes()
	committed := 'committed value'.bytes()
	dirty := 'uncommitted value'.bytes()
	defer {
		ctx.destroy()
		unsafe {
			store_path.free()
			wal_path.free()
			pager_path.free()
			key.free()
			uncommitted_key.free()
			committed.free()
			dirty.free()
		}
	}
	mut store := storage.open_file(store_path, store_cfg)!
	defer {
		store.destroy()
	}
	opts := storage.TxOptions{
		access:     .read_write
		isolation:  .snapshot_isolation
		durability: .fsync_full
	}
	if phase == 'write' {
		mut tx := store.begin(&ctx, opts)!
		defer {
			tx.destroy()
		}
		tx.put(key, committed)!
		_ = tx.commit()!
		mut pending := store.begin(&ctx, opts)!
		defer {
			pending.destroy()
		}
		pending.put(key, dirty)!
		pending.put(uncommitted_key, dirty)!
		write_wal_loser(wal_path, pager_path, committed, dirty)!
		return
	}
	assert phase == 'recover' || phase == 'verify'
	mut reader := store.begin(&ctx, storage.TxOptions{ ...opts, access: .read_only })!
	defer {
		reader.destroy()
	}
	mut saved := reader.get(key)!
	defer {
		saved.destroy()
	}
	assert saved.is_found() && pages.equal_bytes(saved.value_view(), committed)
	mut missing := reader.get(uncommitted_key)!
	defer {
		missing.destroy()
	}
	assert !missing.is_found()
	reader.rollback()!
	check_wal(wal_path, pager_path, &ctx, committed, dirty, phase == 'recover')!
	store.close()!
}

fn main() {
	run() or {
		eprintln(err.msg())
		errors.destroy_error(err)
		exit(1)
	}
}
