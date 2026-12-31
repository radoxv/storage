module wal

import base.context as bctx
import base.errors
import collections.hash
import os
import storage.pages

fn mem_wal_cfg(rec_bytes u64, total_bytes u64, rec_pol WalRecoveryPolicy) WalConfig {
	return WalConfig{
		durability:       .buffered_write
		checksum:         .crc32c
		recovery:         rec_pol
		max_record_bytes: rec_bytes
		max_wal_bytes:    total_bytes
	}
}

fn mem_pager_cfg(page_size int, max_pages u64) pages.PagerConfig {
	return pages.PagerConfig{
		page_size:    page_size
		max_pages:    max_pages
		durability:   .memory_only
		checksum:     .crc32c
		zero_on_free: true
	}
}

fn bytes_from_str(s string) []u8 {
	mut out := []u8{len: s.len, cap: s.len}
	for i in 0 .. s.len {
		out[i] = s[i]
	}
	return out
}

fn test_inspection_freeze_file_and_reject_stale_token() ! {
	ctx := bctx.background()
	path := '.build/test_wal_inspection_${os.getpid()}.wal'
	defer {
		os.rm(path) or { errors.destroy_error(err) }
		unsafe { path.free() }
	}
	cfg := mem_wal_cfg(2048, 32768, .strict_fail)
	mut log := open_file(path, 0, cfg)!
	mut pg := pages.open_memory(mem_pager_cfg(512, 8))!
	defer {
		log.destroy()
		pg.destroy()
	}
	first := log.append_begin(1)!
	last := log.append_commit(1)!
	log.flush_to(last)!
	pin := log.pin_inspection_lsn()!
	assert pin.retain_from_lsn() == first
	if _ := log.pin_inspection_lsn() {
		assert false
	} else {
		assert errors.code_of(err) == err_inspection_pinned
		errors.destroy_error(err)
	}
	checkpoint := log.checkpoint(&ctx, mut pg, first, 0)!
	assert checkpoint.truncated_recs == 0
	mut bytes := []u8{len: int(log.size_bytes()) + 1, init: 0xee}
	defer {
		unsafe { bytes.free() }
	}
	mut short := unsafe { bytes[..1] }
	if _ := log.freeze_snapshot_into(mut short) {
		assert false
	} else {
		assert errors.code_of(err) == err_buffer_too_small
		errors.destroy_error(err)
	}
	assert bytes[0] == 0xee
	// Force a short underlying read after a successful size preflight.
	log.file_len++
	mut read_rejected := false
	log.freeze_snapshot_into(mut bytes) or {
		assert errors.code_of(err) == err_corrupt_record
		errors.destroy_error(err)
		read_rejected = true
	}
	log.file_len--
	assert read_rejected
	for byte in bytes {
		assert byte == 0xee
	}
	frozen := log.freeze_snapshot_into(mut bytes)!
	assert frozen.last_lsn == log.last_lsn()
	assert frozen.byte_len + 1 == bytes.len
	assert frozen.crc32c == pages.crc32c(bytes[..frozen.byte_len])
	assert bytes[frozen.byte_len] == 0xee
	log.unpin_inspection(pin)!
	next_pin := log.pin_inspection_lsn()!
	mut rejected := false
	log.unpin_inspection(pin) or {
		assert errors.code_of(err) == err_invalid_inspection_pin
		errors.destroy_error(err)
		rejected = true
	}
	assert rejected
	log.unpin_inspection(next_pin)!
}

fn test_wal_config_and_zero_value_fail_closed() ! {
	bad_cfg := WalConfig{
		durability:       .unset
		checksum:         .crc32c
		recovery:         .strict_fail
		max_record_bytes: 1024
		max_wal_bytes:    4096
	}
	if _ := open_memory(bad_cfg) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	tiny_cfg := WalConfig{
		durability:       .memory_only
		checksum:         .crc32c
		recovery:         .strict_fail
		max_record_bytes: 1024
		max_wal_bytes:    512
	}
	if _ := open_memory(tiny_cfg) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	if _ := new_lsn(0) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	mut zw := Wal{}
	defer {
		zw.destroy()
	}
	if _ := zw.append_begin(1) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}

	mut zg := CommitGroup{}
	defer {
		zg.destroy()
	}
	if _ := zg.enqueue(1) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}

	mut w := open_memory(mem_wal_cfg(2048, 16384, .strict_fail))!
	defer {
		w.destroy()
	}
	if _ := w.append_begin(0) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_tx
		errors.destroy_error(err)
	}
	_ = w.append_begin(1)!
	if _ := w.append_begin(1) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_tx
		errors.destroy_error(err)
	}
	_ = w.append_commit(1)!
	if _ := w.append_abort(1) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_tx
		errors.destroy_error(err)
	}

	w.close()!
	w.close()!
	if _ := w.append_begin(2) {
		assert false
	} else {
		assert errors.code_of(err) == err_closed
		errors.destroy_error(err)
	}
}

fn test_wal_lsn_watermark_and_wal_before_page() ! {
	mut w := open_memory(mem_wal_cfg(2048, 16384, .strict_fail))!
	defer {
		w.destroy()
	}
	assert w.id() > 0
	assert w.last_lsn().raw() == 0
	assert w.next_lsn().raw() == 1
	assert w.durable_lsn().raw() == 0

	l1 := w.append_begin(1)!
	assert l1.raw() == 1
	p1 := pages.new_page_id(1)!
	after1 := bytes_from_str('hello')
	defer {
		unsafe { after1.free() }
	}
	l2 := w.append_page_write(1, PageWriteDesc{
		page_id:        p1
		page_kind:      .data_page
		before_existed: false
		before_image:   []u8{}
		after_image:    after1
	})!
	assert l2.raw() == 2
	l3 := w.append_commit(1)!
	assert l3.raw() == 3
	assert w.last_lsn().raw() == 3
	assert w.durable_lsn().raw() == 0

	if _ := w.verify_page_flush_allowed(l3) {
		assert false
	} else {
		assert errors.code_of(err) == err_wal_order_violation
		assert errors.category_of(err) == .conflict
		errors.destroy_error(err)
	}

	w.flush_to(l3)!
	assert w.durable_lsn().raw() == 3
	w.verify_page_flush_allowed(l3)!
}

fn test_wal_strict_2pl_page_lock_and_limits() ! {
	mut w := open_memory(mem_wal_cfg(64, 512, .strict_fail))!
	defer {
		w.destroy()
	}
	p1 := pages.new_page_id(1)!
	p2 := pages.new_page_id(2)!
	v1 := bytes_from_str('val1')
	defer {
		unsafe { v1.free() }
	}
	v2 := bytes_from_str('val2')
	defer {
		unsafe { v2.free() }
	}

	_ = w.append_begin(1)!
	_ = w.append_begin(2)!
	_ = w.append_page_write(1, PageWriteDesc{
		page_id:        p1
		page_kind:      .data_page
		before_existed: true
		before_image:   []u8{}
		after_image:    v1
	})!
	assert w.active_tx_count() == 2
	assert w.min_active_lsn() == 1

	// Active tx2 cannot write to page 1 locked by active tx1.
	if _ := w.append_page_write(2, PageWriteDesc{
		page_id:        p1
		page_kind:      .data_page
		before_existed: true
		before_image:   v1
		after_image:    v2
	}) {
		assert false
	} else {
		assert errors.code_of(err) == err_page_locked
		assert errors.category_of(err) == .conflict
		errors.destroy_error(err)
	}

	// Oversized record rejected atomically.
	mut big := []u8{len: 65, cap: 65}
	defer {
		unsafe { big.free() }
	}
	if _ := w.append_page_write(2, PageWriteDesc{
		page_id:        p2
		page_kind:      .data_page
		before_existed: false
		before_image:   []u8{}
		after_image:    big
	}) {
		assert false
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}

	// Once tx1 commits, lock on p1 is released so tx2 can acquire it.
	_ = w.append_commit(1)!
	_ = w.append_page_write(2, PageWriteDesc{
		page_id:        p1
		page_kind:      .data_page
		before_existed: true
		before_image:   v1
		after_image:    v2
	})!
	_ = w.append_commit(2)!
	assert w.active_tx_count() == 0
	assert w.min_active_lsn() == 0
}

fn test_wal_full_65536_byte_page_write_and_recovery() ! {
	ctx := bctx.background()
	mut w := open_memory(mem_wal_cfg(131072, 262144, .strict_fail))!
	defer {
		w.destroy()
	}
	max_payload := pages.max_page_size - pages.page_header_bytes
	mut full_img := []u8{len: max_payload, cap: max_payload}
	defer {
		unsafe { full_img.free() }
	}
	for i in 0 .. max_payload {
		full_img[i] = u8((i * 7 + 3) & 0xff)
	}
	p1 := pages.new_page_id(1)!
	_ = w.append_begin(1)!
	l2 := w.append_page_write(1, PageWriteDesc{
		page_id:        p1
		page_kind:      .data_page
		before_existed: false
		before_image:   []u8{}
		after_image:    full_img
	})!
	l3 := w.append_commit(1)!
	w.flush_to(l3)!

	mut pg := pages.open_memory(mem_pager_cfg(pages.max_page_size, 4))!
	defer {
		pg.destroy()
	}
	stats := recover(&ctx, mut w, mut pg)!
	assert stats.committed_txs == 1
	assert stats.redo_applied == 1
	mut got := pg.read_page(p1)!
	defer {
		got.destroy()
	}
	assert got.lsn() == l2.raw()
	assert pages.equal_bytes(got.payload_view(), full_img)
}

fn test_wal_aries_redo_undo_clr_and_idempotency() ! {
	ctx := bctx.background()
	mut pg := pages.open_memory(mem_pager_cfg(512, 8))!
	defer {
		pg.destroy()
	}
	p1 := pg.allocate_page(.data_page)!
	p2 := pg.allocate_page(.data_page)!
	p3 := pages.new_page_id(3)!

	orig2 := bytes_from_str('before2')
	defer {
		unsafe { orig2.free() }
	}
	mut page2 := pages.new_page(p2, .data_page, 512)!
	defer {
		page2.destroy()
	}
	page2.set_payload(orig2, 0)!
	pg.write_page(&page2)!

	mut w := open_memory(mem_wal_cfg(2048, 32768, .strict_fail))!
	defer {
		w.destroy()
	}

	after1 := bytes_from_str('after1')
	defer {
		unsafe { after1.free() }
	}
	mid2 := bytes_from_str('mid2')
	defer {
		unsafe { mid2.free() }
	}
	final2 := bytes_from_str('loser2')
	defer {
		unsafe { final2.free() }
	}
	new3 := bytes_from_str('alloc3')
	defer {
		unsafe { new3.free() }
	}

	// Committed tx1 on page 1.
	_ = w.append_begin(1)!
	_ = w.append_page_write(1, PageWriteDesc{
		page_id:        p1
		page_kind:      .data_page
		before_existed: true
		before_image:   []u8{}
		after_image:    after1
	})!
	c1 := w.append_commit(1)!
	w.flush_to(c1)!

	// Uncommitted multi-write loser tx2: A (p2: orig2->mid2), B (p3: new), C (p2: mid2->loser2).
	_ = w.append_begin(2)!
	_ = w.append_page_write(2, PageWriteDesc{
		page_id:        p2
		page_kind:      .data_page
		before_existed: true
		before_image:   orig2
		after_image:    mid2
	})!
	_ = w.append_page_write(2, PageWriteDesc{
		page_id:        p3
		page_kind:      .data_page
		before_existed: false
		before_image:   []u8{}
		after_image:    new3
	})!
	l_last := w.append_page_write(2, PageWriteDesc{
		page_id:        p2
		page_kind:      .data_page
		before_existed: true
		before_image:   mid2
		after_image:    final2
	})!
	w.flush_to(l_last)!

	// Dirty page2 on disk with loser2 before crash!
	page2.set_payload(final2, l_last.raw())!
	pg.write_page(&page2)!

	stats1 := recover(&ctx, mut w, mut pg)!
	assert stats1.committed_txs == 1
	assert stats1.aborted_txs == 1
	assert stats1.clrs_written == 3
	assert stats1.undo_applied == 3

	mut r1 := pg.read_page(p1)!
	defer {
		r1.destroy()
	}
	assert pages.equal_bytes(r1.payload_view(), after1)
	mut r2 := pg.read_page(p2)!
	defer {
		r2.destroy()
	}
	assert pages.equal_bytes(r2.payload_view(), orig2)
	assert !pg.is_page_allocated(p3)

	// Repeat recovery: strictly idempotent!
	stats2 := recover(&ctx, mut w, mut pg)!
	assert stats2.redo_applied == 0
	assert stats2.undo_applied == 0
	assert stats2.clrs_written == 0
	assert stats2.aborted_txs == 0
}

fn test_wal_torn_tail_vs_mid_corrupt_and_file_reopen() ! {
	if !os.exists('.build') {
		os.mkdir('.build') or { errors.destroy_error(err) }
	}
	path := '.build/test_wal_reopen.wal'
	if os.exists(path) {
		os.rm(path)!
	}
	defer {
		if os.exists(path) {
			os.rm(path) or { errors.destroy_error(err) }
		}
	}

	cfg := WalConfig{
		durability:       .fsync_data
		checksum:         .crc32c
		recovery:         .truncate_corrupt_tail
		max_record_bytes: 2048
		max_wal_bytes:    32768
	}
	mut w := open_file(path, 0, cfg)!
	wid := w.id()
	assert wid > 0
	_ = w.append_begin(1)!
	p1 := pages.new_page_id(1)!
	v1 := bytes_from_str('file_v1')
	defer {
		unsafe { v1.free() }
	}
	_ = w.append_page_write(1, PageWriteDesc{
		page_id:        p1
		page_kind:      .data_page
		before_existed: false
		before_image:   []u8{}
		after_image:    v1
	})!
	_ = w.append_commit(1)!

	// Inject torn_write at EOF on tx2 begin.
	w.set_fault(pages.FaultSpec{
		kind:       .torn_write
		lifetime:   .one_shot
		after_ops:  1
		torn_bytes: 20
	})!
	if _ := w.append_begin(2) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	w.close()!
	w.destroy()

	// Strict mode must fail on torn tail.
	strict_cfg := WalConfig{
		durability:       .fsync_data
		checksum:         .crc32c
		recovery:         .strict_fail
		max_record_bytes: 2048
		max_wal_bytes:    32768
	}
	if mut ws := open_file(path, wid, strict_cfg) {
		ws.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_record
		errors.destroy_error(err)
	}

	// Wrong expected_wal_id must fail.
	if mut ww := open_file(path, wid + 99, cfg) {
		ww.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_record
		errors.destroy_error(err)
	}

	// Truncate mode recovers intact prefix!
	mut wr := open_file(path, wid, cfg)!
	defer {
		wr.destroy()
	}
	assert wr.last_lsn().raw() == 3
	assert wr.had_corrupt_tail_val
	assert wr.truncated_tail_bytes_val == 20

	// Mid-log corruption ALWAYS fails closed even under .truncate_corrupt_tail.
	raw_len := int(wr.size_bytes())
	mut raw := []u8{len: raw_len, cap: raw_len}
	defer {
		unsafe { raw.free() }
	}
	_ = wr.copy_raw_bytes_into(mut raw)!
	raw[wal_file_header_bytes + 10] ^= 0x01
	if mut wbad := open_memory_from_bytes(raw, wid, cfg) {
		wbad.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_record
		errors.destroy_error(err)
	}
}

fn test_wal_checkpoint_safe_and_unsafe() ! {
	ctx := bctx.background()
	mut pg := pages.open_memory(mem_pager_cfg(512, 8))!
	defer {
		pg.destroy()
	}
	mut w := open_memory(mem_wal_cfg(2048, 32768, .strict_fail))!
	defer {
		w.destroy()
	}
	p1 := pg.allocate_page(.data_page)!
	v1 := bytes_from_str('ckpt_v1')
	defer {
		unsafe { v1.free() }
	}
	_ = w.append_begin(1)!
	l2 := w.append_page_write(1, PageWriteDesc{
		page_id:        p1
		page_kind:      .data_page
		before_existed: true
		before_image:   []u8{}
		after_image:    v1
	})!
	l3 := w.append_commit(1)!

	// Unsafe: retain_from_lsn > durable_lsn.
	if _ := w.checkpoint(&ctx, mut pg, l3, 0) {
		assert false
	} else {
		assert errors.code_of(err) == err_checkpoint_unsafe
		errors.destroy_error(err)
	}

	w.flush_to(l3)!

	// Unsafe: min_dirty_page_lsn < retain_from_lsn (integrated with BufferPool).
	mut bp := pages.new_buffer_pool(&pg, pages.BufferPoolConfig{
		pool_capacity:      4
		dirty_flush_policy: .write_back
		hash_seed:          hash.HashSeed{
			k0: 1
			k1: 2
		}
	})!
	defer {
		bp.destroy()
	}
	if _ := w.checkpoint(&ctx, mut pg, l3, l2.raw()) {
		assert false
	} else {
		assert errors.code_of(err) == err_checkpoint_unsafe
		errors.destroy_error(err)
	}

	// Unsafe: active uncommitted tx2 at LSN 4 blocks checkpoint at LSN 5.
	l4 := w.append_begin(2)!
	w.flush_to(l4)!
	if _ := w.checkpoint(&ctx, mut pg, new_lsn(5) or { l4 }, 0) {
		assert false
	} else {
		assert errors.code_of(err) == err_checkpoint_unsafe
		errors.destroy_error(err)
	}
	l5 := w.append_abort(2)!
	w.flush_to(l5)!

	// Apply page1 to pager and run safe checkpoint at l5.
	_ = recover(&ctx, mut w, mut pg)!
	cr := w.checkpoint(&ctx, mut pg, l5, 0)!
	assert cr.checkpoint_lsn.raw() == l5.raw()
	assert cr.next_lsn.raw() > l5.raw()
	assert cr.truncated_recs == 4

	// Next append receives strictly higher LSN.
	l_next := w.append_begin(3)!
	assert l_next.raw() == cr.next_lsn.raw()
}

struct GroupWorkerArgs {
	group    CommitGroup
	tx_start u64
	count    int
}

fn commit_group_worker(args GroupWorkerArgs) {
	mut g := args.group
	defer {
		g.destroy()
	}
	for i in 0 .. args.count {
		tx_id := args.tx_start + u64(i)
		t := g.enqueue(tx_id) or {
			errors.destroy_error(err)
			continue
		}
		for {
			out := g.ticket_status(t) or {
				errors.destroy_error(err)
				break
			}
			if out.status != .pending {
				break
			}
		}
	}
}

fn run_commit_group_workers(ctx &bctx.Context, mut g CommitGroup, mut w Wal) ! {
	num_threads := 2
	per_thread := 8
	for th in 0 .. num_threads {
		for i in 0 .. per_thread {
			_ = w.append_begin(u64(100 + th * 100 + i))!
		}
	}
	mut h1 := g.clone_handle()!
	mut h2 := g.clone_handle()!
	th1 := spawn commit_group_worker(GroupWorkerArgs{
		group:    h1
		tx_start: 100
		count:    per_thread
	})
	th2 := spawn commit_group_worker(GroupWorkerArgs{
		group:    h2
		tx_start: 200
		count:    per_thread
	})
	for w.active_tx_count() > 0 {
		_ = g.flush(ctx, mut w)!
	}
	th1.wait()
	th2.wait()
}

fn test_wal_commit_group_and_tsan_concurrency() ! {
	ctx := bctx.background()
	mut w := open_memory(WalConfig{
		durability:       .fsync_data
		checksum:         .crc32c
		recovery:         .strict_fail
		max_record_bytes: 2048
		max_wal_bytes:    65536
	})!
	defer {
		w.destroy()
	}

	// Tier mismatch rejected.
	mut w_buf := open_memory(mem_wal_cfg(2048, 16384, .strict_fail))!
	defer {
		w_buf.destroy()
	}
	if mut bad_g := new_commit_group(&w_buf, CommitGroupConfig{
		max_batch_size:      4
		required_durability: .fsync_data
	}) {
		bad_g.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	// Preflight failure marks batch .failed with 0 WAL writes.
	mut g := new_commit_group(&w, CommitGroupConfig{
		max_batch_size:      16
		required_durability: .fsync_data
	})!
	defer {
		g.destroy()
	}
	t_bad := g.enqueue(999)!
	sz_before := w.size_bytes()
	if _ := g.flush(&ctx, mut w) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_tx
		errors.destroy_error(err)
	}
	assert w.size_bytes() == sz_before
	out_bad := g.ticket_status(t_bad)!
	assert out_bad.status == .failed
	assert !g.is_ticket_durable(t_bad)

	// Sync fault marks tickets .uncertain.
	_ = w.append_begin(1)!
	t1 := g.enqueue(1)!
	w.set_fault(pages.FaultSpec{
		kind:      .io_sync_error
		lifetime:  .one_shot
		after_ops: 1
	})!
	if _ := g.flush(&ctx, mut w) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}
	out1 := g.ticket_status(t1)!
	assert out1.status == .uncertain
	assert !g.is_ticket_durable(t1)

	// Concurrent multi-thread enqueue + status polling while owner flushes.
	run_commit_group_workers(&ctx, mut g, mut w)!
}

fn test_wal_commit_sync_fault_fences_and_forbids_abort() ! {
	if !os.exists('.build') {
		os.mkdir('.build') or { errors.destroy_error(err) }
	}
	path := '.build/test_wal_commit_sync_fault.wal'
	if os.exists(path) {
		os.rm(path)!
	}
	defer {
		if os.exists(path) {
			os.rm(path) or { errors.destroy_error(err) }
		}
	}

	cfg := WalConfig{
		durability:       .fsync_data
		checksum:         .crc32c
		recovery:         .strict_fail
		max_record_bytes: 2048
		max_wal_bytes:    32768
	}
	mut w := open_file(path, 0, cfg)!
	defer {
		w.destroy()
	}
	wid := w.id()
	_ = w.append_begin(1)!
	p1 := pages.new_page_id(1)!
	v1 := bytes_from_str('commit_sync_fail')
	defer {
		unsafe { v1.free() }
	}
	_ = w.append_page_write(1, PageWriteDesc{
		page_id:        p1
		page_kind:      .data_page
		before_existed: false
		before_image:   []u8{}
		after_image:    v1
	})!

	// Inject io_sync_error on append_commit.
	w.set_fault(pages.FaultSpec{
		kind:      .io_sync_error
		lifetime:  .one_shot
		after_ops: 1
	})!
	if _ := w.append_commit(1) {
		assert false
	} else {
		assert errors.code_of(err) == err_io_failed
		errors.destroy_error(err)
	}

	assert w.is_fenced()
	assert w.active_tx_count() == 0

	// Subsequent append_abort must fail closed (never write ABORT after written COMMIT).
	if _ := w.append_abort(1) {
		assert false
	} else {
		errors.destroy_error(err)
	}
	w.close()!

	// Reopening confirms tx1 is committed, not aborted.
	mut w2 := open_file(path, wid, cfg)!
	defer {
		w2.destroy()
	}
	assert !w2.is_fenced()
	assert w2.active_tx_count() == 0
	assert w2.last_lsn().raw() == 3
}

fn test_wal_explicit_abort_without_clr_recovered_idempotently() ! {
	ctx := bctx.background()
	mut pg := pages.open_memory(mem_pager_cfg(512, 8))!
	defer {
		pg.destroy()
	}
	p1 := pg.allocate_page(.data_page)!
	img_a := bytes_from_str('state_A')
	defer {
		unsafe { img_a.free() }
	}
	img_b := bytes_from_str('state_B')
	defer {
		unsafe { img_b.free() }
	}
	mut page1 := pages.new_page(p1, .data_page, 512)!
	defer {
		page1.destroy()
	}
	page1.set_payload(img_a, 0)!
	pg.write_page(&page1)!

	mut w := open_memory(mem_wal_cfg(2048, 32768, .strict_fail))!
	defer {
		w.destroy()
	}
	_ = w.append_begin(1)!
	l2 := w.append_page_write(1, PageWriteDesc{
		page_id:        p1
		page_kind:      .data_page
		before_existed: true
		before_image:   img_a
		after_image:    img_b
	})!
	// Write dirty page B to pager, append explicit tx_abort, then crash BEFORE restoring page A.
	page1.set_payload(img_b, l2.raw())!
	pg.write_page(&page1)!
	l3 := w.append_abort(1)!
	w.flush_to(l3)!

	stats1 := recover(&ctx, mut w, mut pg)!
	assert stats1.clrs_written == 1
	assert stats1.undo_applied == 1
	assert stats1.aborted_txs == 0

	mut got := pg.read_page(p1)!
	defer {
		got.destroy()
	}
	assert pages.equal_bytes(got.payload_view(), img_a)

	// Repeat recover must be strictly idempotent.
	stats2 := recover(&ctx, mut w, mut pg)!
	assert stats2.redo_applied == 0
	assert stats2.undo_applied == 0
	assert stats2.clrs_written == 0
	assert stats2.aborted_txs == 0
}

fn test_wal_recover_repairs_torn_committed_page() ! {
	ctx := bctx.background()
	mut pg := pages.open_memory(mem_pager_cfg(512, 8))!
	defer {
		pg.destroy()
	}
	p1 := pg.allocate_page(.data_page)!
	mut init_p1 := pages.new_page(p1, .data_page, 512)!
	pg.write_page(&init_p1)!
	init_p1.destroy()
	v1 := bytes_from_str('committed_good_payload')
	defer {
		unsafe { v1.free() }
	}

	mut w := open_memory(mem_wal_cfg(2048, 32768, .strict_fail))!
	defer {
		w.destroy()
	}
	_ = w.append_begin(1)!
	l2 := w.append_page_write(1, PageWriteDesc{
		page_id:        p1
		page_kind:      .data_page
		before_existed: true
		before_image:   []u8{}
		after_image:    v1
	})!
	c1 := w.append_commit(1)!
	w.flush_to(c1)!

	// Corrupt page 1's raw bytes on the Pager (simulating a torn STPG write).
	pg_len := int(pg.raw_size_bytes())
	mut pg_raw := []u8{len: pg_len, cap: pg_len}
	defer {
		unsafe { pg_raw.free() }
	}
	_ = pg.copy_raw_bytes_into(mut pg_raw)!
	// Corrupt payload area of page 1 (page 1 starts at offset 0 in raw pager bytes).
	pg_raw[pages.page_header_bytes + 4] ^= 0xff
	mut pg2 := pages.open_memory_from_bytes(pg_raw, mem_pager_cfg(512, 8))!
	defer {
		pg2.destroy()
	}
	if mut bad := pg2.read_page(p1) {
		bad.destroy()
		assert false
	} else {
		assert errors.code_of(err) == pages.err_corrupt_page
		errors.destroy_error(err)
	}

	stats := recover(&ctx, mut w, mut pg2)!
	assert stats.redo_applied == 1

	mut repaired := pg2.read_page(p1)!
	defer {
		repaired.destroy()
	}
	assert repaired.lsn() == l2.raw()
	assert pages.equal_bytes(repaired.payload_view(), v1)
}

fn test_wal_recovery_headroom_reopen_near_max_wal_bytes() ! {
	ctx := bctx.background()
	mut pg := pages.open_memory(mem_pager_cfg(512, 8))!
	defer {
		pg.destroy()
	}
	p1 := pg.allocate_page(.data_page)!
	before_img := bytes_from_str('before_tight_wal')
	defer {
		unsafe { before_img.free() }
	}
	after_img := bytes_from_str('after_tight_wal')
	defer {
		unsafe { after_img.free() }
	}

	// Tight max_wal_bytes: fits header (36) + tx_begin (76) + page_write (76+33=109) = 221 bytes,
	// with no room left for CLR + tx_abort within max_wal_bytes.
	tight_cfg := mem_wal_cfg(128, 250, .strict_fail)
	mut w := open_memory(tight_cfg)!
	defer {
		w.destroy()
	}
	_ = w.append_begin(1)!
	l2 := w.append_page_write(1, PageWriteDesc{
		page_id:        p1
		page_kind:      .data_page
		before_existed: true
		before_image:   before_img
		after_image:    after_img
	})!
	w.flush_to(l2)!

	stats := recover(&ctx, mut w, mut pg)!
	assert stats.clrs_written == 1
	assert stats.aborted_txs == 1
	assert w.size_bytes() > tight_cfg.max_wal_bytes

	// Reopening the WAL whose recovery CLRs/aborts grew past max_wal_bytes must succeed.
	raw_len := int(w.size_bytes())
	mut raw := []u8{len: raw_len, cap: raw_len}
	defer {
		unsafe { raw.free() }
	}
	_ = w.copy_raw_bytes_into(mut raw)!
	mut w2 := open_memory_from_bytes(raw, w.id(), tight_cfg)!
	defer {
		w2.destroy()
	}
	assert w2.active_tx_count() == 0

	// New user appends still strictly enforce max_wal_bytes.
	if _ := w2.append_begin(2) {
		assert false
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}
}

fn test_wal_commit_group_rejects_different_instance_with_same_wal_id() ! {
	if !os.exists('.build') {
		os.mkdir('.build') or { errors.destroy_error(err) }
	}
	ctx := bctx.background()
	path := '.build/test_wal_cg_instance.wal'
	if os.exists(path) {
		os.rm(path)!
	}
	defer {
		if os.exists(path) {
			os.rm(path) or { errors.destroy_error(err) }
		}
	}

	mut w_file := open_file(path, 0, WalConfig{
		durability:       .fsync_data
		checksum:         .crc32c
		recovery:         .strict_fail
		max_record_bytes: 2048
		max_wal_bytes:    32768
	})!
	defer {
		w_file.destroy()
	}
	_ = w_file.append_begin(1)!

	mut g := new_commit_group(&w_file, CommitGroupConfig{
		max_batch_size:      8
		required_durability: .fsync_data
	})!
	defer {
		g.destroy()
	}
	_ = g.enqueue(1)!

	// Create a second Wal instance with the SAME persisted wal_id but weaker/different instance.
	raw_len := int(w_file.size_bytes())
	mut raw := []u8{len: raw_len, cap: raw_len}
	defer {
		unsafe { raw.free() }
	}
	_ = w_file.copy_raw_bytes_into(mut raw)!
	mut w_mem := open_memory_from_bytes(raw, w_file.id(), mem_wal_cfg(2048, 32768, .strict_fail))!
	defer {
		w_mem.destroy()
	}
	assert w_mem.id() == w_file.id()
	assert w_mem.instance_id() != w_file.instance_id()

	if _ := g.flush(&ctx, mut w_mem) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
}

fn test_wal_abort_all_active_releases_locks() ! {
	ctx := bctx.background()
	mut w := open_memory(mem_wal_cfg(2048, 32768, .strict_fail))!
	defer {
		w.destroy()
	}
	p1 := pages.new_page_id(1)!
	v1 := bytes_from_str('v1')
	defer {
		unsafe { v1.free() }
	}
	v2 := bytes_from_str('v2')
	defer {
		unsafe { v2.free() }
	}

	_ = w.append_begin(1)!
	_ = w.append_page_write(1, PageWriteDesc{
		page_id:        p1
		page_kind:      .data_page
		before_existed: false
		before_image:   []u8{}
		after_image:    v1
	})!
	assert w.active_tx_count() == 1

	aborted := w.abort_all_active(&ctx)!
	assert aborted == 1
	assert w.active_tx_count() == 0

	// 2PL lock on p1 must be released so tx 2 can now write p1.
	_ = w.append_begin(2)!
	_ = w.append_page_write(2, PageWriteDesc{
		page_id:        p1
		page_kind:      .data_page
		before_existed: false
		before_image:   []u8{}
		after_image:    v2
	})!
	_ = w.append_commit(2)!
}

fn test_wal_file_path_owned_after_caller_frees_path_before_checkpoint() ! {
	ctx := bctx.background()
	tmp_dir := os.temp_dir()
	defer {
		unsafe { tmp_dir.free() }
	}
	mut path := '${tmp_dir}${os.path_separator}radoxv_storage_wal_path_uaf_${os.getpid()}.wal'
	clean_path := path.clone()
	defer {
		if os.exists(clean_path) {
			os.rm(clean_path) or { errors.destroy_error(err) }
		}
		unsafe { clean_path.free() }
	}
	if os.exists(clean_path) {
		os.rm(clean_path) or { errors.destroy_error(err) }
	}

	cfg := WalConfig{
		durability:       .fsync_data
		checksum:         .crc32c
		recovery:         .strict_fail
		max_record_bytes: 2048
		max_wal_bytes:    32768
	}
	mut w := open_file(path, 0, cfg)!
	defer {
		w.destroy()
	}
	// Caller releases path under -gc none before checkpoint() performs atomic replace.
	unsafe { path.free() }

	mut pg := pages.open_memory(mem_pager_cfg(512, 8))!
	defer {
		pg.destroy()
	}
	p1 := pg.allocate_page(.data_page)!
	v1 := bytes_from_str('ok')
	defer {
		unsafe { v1.free() }
	}
	_ = w.append_begin(1)!
	_ = w.append_page_write(1, PageWriteDesc{
		page_id:        p1
		page_kind:      .data_page
		before_existed: true
		before_image:   []u8{}
		after_image:    v1
	})!
	l3 := w.append_commit(1)!

	// A stale checkpoint temp entry is replaced without opening its target.
	tmp_path := '${clean_path}.tmp'
	defer {
		unsafe { tmp_path.free() }
	}
	os.write_file(tmp_path, 'stale checkpoint')!
	cr := w.checkpoint(&ctx, mut pg, l3, 0)!
	assert cr.checkpoint_lsn.raw() == l3.raw()
	assert !os.exists(tmp_path)

	$if !windows {
		sentinel := '${clean_path}.sentinel'
		defer {
			os.rm(sentinel) or { errors.destroy_error(err) }
			unsafe { sentinel.free() }
		}
		os.write_file(sentinel, 'keep')!
		os.symlink(sentinel, tmp_path)!
		defer {
			if os.exists(tmp_path) {
				os.rm(tmp_path) or { errors.destroy_error(err) }
			}
		}
		_ = w.append_begin(2)!
		l4 := w.append_commit(2)!
		cr2 := w.checkpoint(&ctx, mut pg, l4, 0)!
		assert cr2.checkpoint_lsn.raw() == l4.raw()
		assert !os.exists(tmp_path)
		got := os.read_file(sentinel)!
		defer {
			unsafe { got.free() }
		}
		assert got == 'keep'
	}
}

fn test_wal_checkpoint_protects_aborted_unrecovered_undo_and_no_floor_regression() ! {
	ctx := bctx.background()
	mut pg := pages.open_memory(mem_pager_cfg(512, 8))!
	defer {
		pg.destroy()
	}
	mut w := open_memory(mem_wal_cfg(2048, 32768, .strict_fail))!
	defer {
		w.destroy()
	}
	p1 := pg.allocate_page(.data_page)!
	p2 := pg.allocate_page(.data_page)!
	orig1 := bytes_from_str('orig1')
	orig2 := bytes_from_str('orig2')
	dirty1 := bytes_from_str('dirty1')
	dirty2 := bytes_from_str('dirty2')
	defer {
		unsafe {
			orig1.free()
			orig2.free()
			dirty1.free()
			dirty2.free()
		}
	}
	mut page1 := pages.new_page(p1, .data_page, 512)!
	defer {
		page1.destroy()
	}
	page1.set_payload(orig1, 0)!
	pg.write_page(&page1)!
	mut page2 := pages.new_page(p2, .data_page, 512)!
	defer {
		page2.destroy()
	}
	page2.set_payload(orig2, 0)!
	pg.write_page(&page2)!

	// Tx 1 writes TWO dirty pages to pager and aborts WITHOUT running recover() yet.
	l1 := w.append_begin(1)!
	l2 := w.append_page_write(1, PageWriteDesc{
		page_id:        p1
		page_kind:      .data_page
		before_existed: true
		before_image:   orig1
		after_image:    dirty1
	})!
	l3 := w.append_page_write(1, PageWriteDesc{
		page_id:        p2
		page_kind:      .data_page
		before_existed: true
		before_image:   orig2
		after_image:    dirty2
	})!
	l4 := w.append_abort(1)!
	w.flush_to(l4)!
	page1.set_payload(dirty1, l2.raw())!
	pg.write_page(&page1)!
	page2.set_payload(dirty2, l3.raw())!
	pg.write_page(&page2)!

	// BOTH partial truncation (retain=l3) AND full truncation (retain=l4) MUST fail closed
	// with err_checkpoint_unsafe until recover() writes CLRs and restores the dirty pages!
	if _ := w.checkpoint(&ctx, mut pg, l3, 0) {
		assert false
	} else {
		assert errors.code_of(err) == err_checkpoint_unsafe
		errors.destroy_error(err)
	}
	if _ := w.checkpoint(&ctx, mut pg, l4, 0) {
		assert false
	} else {
		assert errors.code_of(err) == err_checkpoint_unsafe
		errors.destroy_error(err)
	}

	// Running recover() writes 2 CLRs and restores BOTH original pages cleanly.
	st := recover(&ctx, mut w, mut pg)!
	assert st.undo_applied == 2
	assert st.clrs_written == 2
	mut r1 := pg.read_page(p1)!
	defer {
		r1.destroy()
	}
	mut r2 := pg.read_page(p2)!
	defer {
		r2.destroy()
	}
	assert pages.equal_bytes(r1.payload_view(), orig1)
	assert pages.equal_bytes(r2.payload_view(), orig2)

	// Once fully undone (undo_next_lsn == 0), checkpoint at l4 succeeds and survives reopen.
	cr := w.checkpoint(&ctx, mut pg, l4, 0)!
	assert cr.checkpoint_lsn.raw() == l4.raw()
	raw_len := int(w.size_bytes())
	mut raw := []u8{len: raw_len, cap: raw_len}
	defer {
		unsafe { raw.free() }
	}
	_ = w.copy_raw_bytes_into(mut raw)!
	mut w_re := open_memory_from_bytes(raw, w.id(), mem_wal_cfg(2048, 32768, .strict_fail))!
	defer {
		w_re.destroy()
	}
	st_re := recover(&ctx, mut w_re, mut pg)!
	assert st_re.undo_applied == 0
	assert st_re.clrs_written == 0
	mut r1_re := pg.read_page(p1)!
	defer {
		r1_re.destroy()
	}
	mut r2_re := pg.read_page(p2)!
	defer {
		r2_re.destroy()
	}
	assert pages.equal_bytes(r1_re.payload_view(), orig1)
	assert pages.equal_bytes(r2_re.payload_view(), orig2)

	// Physical bulk abort_all_active() MUST preserve physical undo for ARIES recover().
	mut pg_bulk := pages.open_memory(mem_pager_cfg(512, 8))!
	defer {
		pg_bulk.destroy()
	}
	mut w_bulk := open_memory(mem_wal_cfg(2048, 32768, .strict_fail))!
	defer {
		w_bulk.destroy()
	}
	pb1 := pg_bulk.allocate_page(.data_page)!
	mut pgb := pages.new_page(pb1, .data_page, 512)!
	defer {
		pgb.destroy()
	}
	pgb.set_payload(orig1, 0)!
	pg_bulk.write_page(&pgb)!
	_ = w_bulk.append_begin(20)!
	lb2 := w_bulk.append_page_write(20, PageWriteDesc{
		page_id:        pb1
		page_kind:      .data_page
		before_existed: true
		before_image:   orig1
		after_image:    dirty1
	})!
	pgb.set_payload(dirty1, lb2.raw())!
	pg_bulk.write_page(&pgb)!
	assert w_bulk.abort_all_active(&ctx)! == 1
	// Physical undo still pending -> checkpoint MUST reject until recover() runs!
	if _ := w_bulk.checkpoint(&ctx, mut pg_bulk, w_bulk.last_lsn(), 0) {
		assert false
	} else {
		assert errors.code_of(err) == err_checkpoint_unsafe
		errors.destroy_error(err)
	}
	st_bulk := recover(&ctx, mut w_bulk, mut pg_bulk)!
	assert st_bulk.undo_applied == 1
	mut rb_after := pg_bulk.read_page(pb1)!
	defer {
		rb_after.destroy()
	}
	assert pages.equal_bytes(rb_after.payload_view(), orig1)

	// Checkpoint floor MUST NEVER regress below current checkpoint_lsn (l4).
	if _ := w.checkpoint(&ctx, mut pg, l1, 0) {
		assert false
	} else {
		assert errors.code_of(err) == err_checkpoint_unsafe
		errors.destroy_error(err)
	}
	assert w.checkpoint_lsn().raw() == l4.raw()

	// CommitGroup preflight MUST reject LSN exhaustion atomically with 0 WAL appends.
	mut w_lim := open_memory(WalConfig{
		durability:       .fsync_data
		checksum:         .crc32c
		recovery:         .strict_fail
		max_record_bytes: 2048
		max_wal_bytes:    32768
	})!
	defer {
		w_lim.destroy()
	}
	_ = w_lim.append_begin(10)!
	_ = w_lim.append_begin(11)!
	mut g := new_commit_group(&w_lim, CommitGroupConfig{
		max_batch_size:      4
		required_durability: .fsync_data
	})!
	defer {
		g.destroy()
	}
	tk1 := g.enqueue(10)!
	tk2 := g.enqueue(11)!
	w_lim.next_lsn_val = max_u64 - 1
	sz_before := w_lim.size_bytes()
	if _ := g.flush(&ctx, mut w_lim) {
		assert false
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}
	assert w_lim.size_bytes() == sz_before
	o1 := g.ticket_status(tk1)!
	o2 := g.ticket_status(tk2)!
	assert o1.status == .failed && o2.status == .failed
}

fn test_wal_rejects_forged_wlhd_2pl_conflict_missing_undo_chain_and_bitflips() ! {
	ctx := bctx.background()
	cfg := mem_wal_cfg(2048, 32768, .strict_fail)

	// 1. Forged WLHD where checkpoint_lsn >= next_lsn must fail closed.
	mut bad_wlhd := []u8{len: wal_file_header_bytes, cap: wal_file_header_bytes}
	defer {
		unsafe { bad_wlhd.free() }
	}
	encode_wlhd(mut bad_wlhd, 77, 10, 5, .crc32c)!
	if mut wbad := open_memory_from_bytes(bad_wlhd, 77, cfg) {
		wbad.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_record
		errors.destroy_error(err)
	}

	// 2. Forged WAL with two active txs writing the same page_id (violating strict 2PL) must fail closed.
	v := bytes_from_str('x')
	defer {
		unsafe { v.free() }
	}
	f_b1 := wal_overhead_bytes
	f_w1 := wal_overhead_bytes + v.len
	f_b2 := wal_overhead_bytes
	f_w2 := wal_overhead_bytes + v.len
	tot2pl := wal_file_header_bytes + f_b1 + f_w1 + f_b2 + f_w2
	mut buf2pl := []u8{len: tot2pl, cap: tot2pl}
	defer {
		unsafe { buf2pl.free() }
	}
	encode_wlhd(mut buf2pl[0..wal_file_header_bytes], 88, 0, 1, .crc32c)!
	mut off := wal_file_header_bytes
	encode_swal_frame(mut buf2pl[off..off + f_b1], 88, 1, .tx_begin, 1, 0, 0, 0, 0, false,
		[]u8{}, []u8{}, .crc32c)!
	off += f_b1
	encode_swal_frame(mut buf2pl[off..off + f_w1], 88, 2, .page_write, 1, 1, 0, 1, u8(pages.PageKind.data_page),
		true, []u8{}, v, .crc32c)!
	off += f_w1
	encode_swal_frame(mut buf2pl[off..off + f_b2], 88, 3, .tx_begin, 2, 0, 0, 0, 0, false,
		[]u8{}, []u8{}, .crc32c)!
	off += f_b2
	encode_swal_frame(mut buf2pl[off..off + f_w2], 88, 4, .page_write, 2, 3, 0, 1, u8(pages.PageKind.data_page),
		true, []u8{}, v, .crc32c)!
	if mut w2pl := open_memory_from_bytes(buf2pl, 88, cfg) {
		w2pl.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_record
		errors.destroy_error(err)
	}

	// 3. Forged WAL with missing prev_lsn (< checkpoint_lsn) in undo chain must fail closed during recover().
	tot_miss := wal_file_header_bytes + f_w1
	mut buf_miss := []u8{len: tot_miss, cap: tot_miss}
	defer {
		unsafe { buf_miss.free() }
	}
	encode_wlhd(mut buf_miss[0..wal_file_header_bytes], 99, 5, 10, .crc32c)!
	encode_swal_frame(mut buf_miss[wal_file_header_bytes..tot_miss], 99, 6, .page_write,
		1, 2, 0, 1, u8(pages.PageKind.data_page), true, []u8{}, v, .crc32c)!
	mut w_miss := open_memory_from_bytes(buf_miss, 99, cfg)!
	defer {
		w_miss.destroy()
	}
	mut pg := pages.open_memory(mem_pager_cfg(512, 8))!
	defer {
		pg.destroy()
	}
	if _ := recover(&ctx, mut w_miss, mut pg) {
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_record
		errors.destroy_error(err)
	}

	// 4. Single-byte bit-flip sweep across a complete committed WAL must fail closed under strict_fail.
	mut w_ok := open_memory(cfg)!
	defer {
		w_ok.destroy()
	}
	_ = w_ok.append_begin(1)!
	_ = w_ok.append_page_write(1, PageWriteDesc{
		page_id:        pages.new_page_id(1)!
		page_kind:      .data_page
		before_existed: false
		before_image:   []u8{}
		after_image:    v
	})!
	_ = w_ok.append_commit(1)!
	raw_sz := int(w_ok.size_bytes())
	mut raw := []u8{len: raw_sz, cap: raw_sz}
	defer {
		unsafe { raw.free() }
	}
	_ = w_ok.copy_raw_bytes_into(mut raw)!
	mut flipped := []u8{len: raw_sz, cap: raw_sz}
	defer {
		unsafe { flipped.free() }
	}
	for pos in 0 .. raw_sz {
		for k in 0 .. raw_sz {
			flipped[k] = raw[k]
		}
		flipped[pos] ^= u8(0x40)
		if mut wf := open_memory_from_bytes(flipped, w_ok.id(), cfg) {
			wf.destroy()
			assert false
		} else {
			assert errors.code_of(err) == err_corrupt_record
			errors.destroy_error(err)
		}
	}
}
