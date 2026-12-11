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
