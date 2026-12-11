module wal

import base.context as bctx
import base.errors
import collections.hash
import storage.pages

const wal_law_seed = u64(0x9e3779b97f4a7c15)

fn lcg_next(state u64) u64 {
	return state * u64(6364136223846793005) + u64(1442695040888963407)
}

struct OracleUndoOp {
	page_id        u64
	before_existed bool
	before_bytes   []u8
}

fn free_oracle_map(mut m map[u64][]u8) {
	for _, v in m {
		if v.cap > 0 {
			unsafe { v.free() }
		}
	}
	unsafe { m.free() }
}

fn clone_bytes(src []u8) []u8 {
	if src.len == 0 {
		return []u8{}
	}
	mut out := []u8{len: src.len, cap: src.len}
	for i in 0 .. src.len {
		out[i] = src[i]
	}
	return out
}

fn test_law_aries_crash_recovery_refinement_and_idempotency() ! {
	ctx := bctx.background()
	mut rng := wal_law_seed
	w_cfg := WalConfig{
		durability:       .buffered_write
		checksum:         .crc32c
		recovery:         .truncate_corrupt_tail
		max_record_bytes: 2048
		max_wal_bytes:    65536
	}
	p_cfg := pages.PagerConfig{
		page_size:    512
		max_pages:    8
		durability:   .memory_only
		checksum:     .crc32c
		zero_on_free: true
	}

	mut w := open_memory(w_cfg)!
	defer {
		w.destroy()
	}
	mut pg := pages.open_memory(p_cfg)!
	defer {
		pg.destroy()
	}

	// Independent oracle state: committed page images & allocation status.
	mut committed_pages := map[u64][]u8{}
	defer {
		free_oracle_map(mut committed_pages)
	}
	mut live_pages := map[u64][]u8{}
	defer {
		free_oracle_map(mut live_pages)
	}
	mut page_owner := map[u64]u64{}
	defer {
		unsafe { page_owner.free() }
	}
	mut active_txs := map[u64]bool{}
	defer {
		unsafe { active_txs.free() }
	}
	mut tx_undos := map[u64][]OracleUndoOp{}
	defer {
		for _, ops in tx_undos {
			for op in ops {
				if op.before_bytes.cap > 0 {
					unsafe { op.before_bytes.free() }
				}
			}
			if ops.cap > 0 {
				unsafe { ops.free() }
			}
		}
		unsafe { tx_undos.free() }
	}

	mut next_tx := u64(1)
	for step in 0 .. 40 {
		rng = lcg_next(rng)
		r := rng
		op_sel := r % 10
		if active_txs.len < 3 && (active_txs.len == 0 || op_sel < 3) {
			tx_id := next_tx
			next_tx++
			_ = w.append_begin(tx_id)!
			active_txs[tx_id] = true
			tx_undos[tx_id] = []OracleUndoOp{cap: 8}
			continue
		}
		// Pick an active tx.
		mut chosen_tx := u64(0)
		mut idx := 0
		target_idx := int(r % u64(active_txs.len))
		for tid, _ in active_txs {
			if idx == target_idx {
				chosen_tx = tid
				break
			}
			idx++
		}
		if op_sel < 7 {
			// Page write on page 1..6.
			rng = lcg_next(rng)
			pid_u := (rng % 6) + 1
			pid := pages.new_page_id(pid_u)!
			mut payload := []u8{len: 24, cap: 24}
			for j in 0 .. 24 {
				payload[j] = u8((step + j + int(chosen_tx)) & 0xff)
			}
			defer {
				unsafe { payload.free() }
			}
			mut before_existed := false
			mut before_bytes := []u8{}
			if cur_live := live_pages[pid_u] {
				before_existed = true
				before_bytes = clone_bytes(cur_live)
			}
			if owner := page_owner[pid_u] {
				if owner != chosen_tx {
					// Verify 2PL rejects!
					if _ := w.append_page_write(chosen_tx, PageWriteDesc{
						page_id:        pid
						page_kind:      .data_page
						before_existed: before_existed
						before_image:   before_bytes
						after_image:    payload
					}) {
						if before_bytes.cap > 0 {
							unsafe { before_bytes.free() }
						}
						assert false
					} else {
						assert errors.code_of(err) == err_page_locked
						errors.destroy_error(err)
					}
					if before_bytes.cap > 0 {
						unsafe { before_bytes.free() }
					}
					continue
				}
			}
			lsn := w.append_page_write(chosen_tx, PageWriteDesc{
				page_id:        pid
				page_kind:      .data_page
				before_existed: before_existed
				before_image:   before_bytes
				after_image:    payload
			})!
			w.flush_to(lsn)!
			if !pg.is_page_allocated(pid) {
				pg.ensure_allocated(pid, .data_page)!
			}
			mut np := pages.new_page(pid, .data_page, 512)!
			np.set_payload(payload, lsn.raw())!
			pg.write_page(&np)!
			np.destroy()

			page_owner[pid_u] = chosen_tx
			if old := live_pages[pid_u] {
				if old.cap > 0 {
					unsafe { old.free() }
				}
			}
			live_pages[pid_u] = clone_bytes(payload)
			mut ops := tx_undos[chosen_tx]
			ops << OracleUndoOp{
				page_id:        pid_u
				before_existed: before_existed
				before_bytes:   before_bytes
			}
			tx_undos[chosen_tx] = ops
		} else if op_sel < 9 {
			// Commit chosen_tx.
			c_lsn := w.append_commit(chosen_tx)!
			w.flush_to(c_lsn)!
			active_txs.delete(chosen_tx)
			// Release locks and update committed_pages.
			mut to_del := []u64{cap: page_owner.len}
			for pid_u, owner in page_owner {
				if owner == chosen_tx {
					to_del << pid_u
					if old := committed_pages[pid_u] {
						if old.cap > 0 {
							unsafe { old.free() }
						}
					}
					committed_pages[pid_u] = clone_bytes(live_pages[pid_u])
				}
			}
			for pid_u in to_del {
				page_owner.delete(pid_u)
			}
			if to_del.cap > 0 {
				unsafe { to_del.free() }
			}
		} else {
			// Abort chosen_tx (rollback live_pages & pager to pre-tx state).
			a_lsn := w.append_abort(chosen_tx)!
			w.flush_to(a_lsn)!
			active_txs.delete(chosen_tx)
			ops := tx_undos[chosen_tx]
			for k := ops.len - 1; k >= 0; k-- {
				op := ops[k]
				pid := pages.new_page_id(op.page_id)!
				if op.before_existed {
					mut np := pages.new_page(pid, .data_page, 512)!
					np.set_payload(op.before_bytes, a_lsn.raw())!
					pg.write_page(&np)!
					np.destroy()
					if old := live_pages[op.page_id] {
						if old.cap > 0 {
							unsafe { old.free() }
						}
					}
					live_pages[op.page_id] = clone_bytes(op.before_bytes)
				} else {
					if pg.is_page_allocated(pid) {
						pg.free_page(pid)!
					}
					if op.page_id in live_pages {
						old := live_pages[op.page_id]
						if old.cap > 0 {
							unsafe { old.free() }
						}
						live_pages.delete(op.page_id)
					}
				}
			}
			mut to_del := []u64{cap: page_owner.len}
			for pid_u, owner in page_owner {
				if owner == chosen_tx {
					to_del << pid_u
				}
			}
			for pid_u in to_del {
				page_owner.delete(pid_u)
			}
			if to_del.cap > 0 {
				unsafe { to_del.free() }
			}
		}
	}

	// Simulate crash + reopen from raw bytes + ARIES recover.
	w_len := int(w.size_bytes())
	mut w_raw := []u8{len: w_len, cap: w_len}
	defer {
		unsafe { w_raw.free() }
	}
	_ = w.copy_raw_bytes_into(mut w_raw)!

	pg_len := int(pg.raw_size_bytes())
	mut pg_raw := []u8{len: pg_len, cap: pg_len}
	defer {
		unsafe { pg_raw.free() }
	}
	_ = pg.copy_raw_bytes_into(mut pg_raw)!

	mut w2 := open_memory_from_bytes(w_raw, w.id(), w_cfg)!
	defer {
		w2.destroy()
	}
	mut pg2 := pages.open_memory_from_bytes(pg_raw, p_cfg)!
	defer {
		pg2.destroy()
	}
	mut bp := pages.new_buffer_pool(&pg2, pages.BufferPoolConfig{
		pool_capacity:      4
		dirty_flush_policy: .write_back
		hash_seed:          hash.HashSeed{
			k0: 3
			k1: 4
		}
	})!
	defer {
		bp.destroy()
	}

	_ = recover(&ctx, mut w2, mut pg2)!

	// Verify exact match with committed_pages oracle!
	for pid_u in 1 .. 7 {
		pid := pages.new_page_id(u64(pid_u))!
		if u64(pid_u) in committed_pages {
			assert pg2.is_page_allocated(pid)
			mut got := pg2.read_page(pid)!
			assert pages.equal_bytes(got.payload_view(), committed_pages[u64(pid_u)])
			got.destroy()
		} else {
			assert !pg2.is_page_allocated(pid)
		}
	}

	// Verify strict idempotency on repeat recover.
	s2 := recover(&ctx, mut w2, mut pg2)!
	assert s2.redo_applied == 0
	assert s2.undo_applied == 0
	assert s2.clrs_written == 0
	assert s2.aborted_txs == 0
}

struct LawGroupWorkerArgs {
	group    CommitGroup
	tx_start u64
	count    int
}

fn law_group_worker(args LawGroupWorkerArgs) {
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
				assert out.status == .durable
				assert out.commit_lsn.raw() > 0
				break
			}
		}
	}
}

fn run_law_group_workers(ctx &bctx.Context, mut g CommitGroup, mut w Wal) ! {
	for th in 0 .. 3 {
		for i in 0 .. 15 {
			_ = w.append_begin(u64(1000 + th * 100 + i))!
		}
	}
	mut h1 := g.clone_handle()!
	mut h2 := g.clone_handle()!
	mut h3 := g.clone_handle()!
	t1 := spawn law_group_worker(LawGroupWorkerArgs{
		group:    h1
		tx_start: 1000
		count:    15
	})
	t2 := spawn law_group_worker(LawGroupWorkerArgs{
		group:    h2
		tx_start: 1100
		count:    15
	})
	t3 := spawn law_group_worker(LawGroupWorkerArgs{
		group:    h3
		tx_start: 1200
		count:    15
	})
	for w.active_tx_count() > 0 {
		_ = g.flush(ctx, mut w)!
	}
	t1.wait()
	t2.wait()
	t3.wait()
}

fn test_law_commit_group_concurrent_durability() ! {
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
	mut g := new_commit_group(&w, CommitGroupConfig{
		max_batch_size:      64
		required_durability: .fsync_data
	})!
	defer {
		g.destroy()
	}

	run_law_group_workers(&ctx, mut g, mut w)!
}
