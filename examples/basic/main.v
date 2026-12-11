module main

import base.context as bctx
import base.errors
import base.resources
import collections.hash
import storage
import storage.index
import storage.journal
import storage.mvcc
import storage.pages
import storage.wal

fn bytes_of(s string) []u8 {
	mut out := []u8{len: s.len, cap: s.len}
	for i in 0 .. s.len {
		out[i] = s[i]
	}
	return out
}

fn run() ! {
	ctx := bctx.background()

	// 1. storage.pages: Pager + FreePageMap + BufferPool + CRC32C.
	vec := bytes_of('123456789')
	defer {
		unsafe { vec.free() }
	}
	assert pages.crc32c(vec) == u32(0xe3069283)

	mut pg := pages.open_memory(pages.PagerConfig{
		page_size:    512
		max_pages:    16
		durability:   .memory_only
		checksum:     .crc32c
		zero_on_free: true
	})!
	defer {
		pg.destroy()
	}
	mut fm := pages.new_free_page_map(8)!
	defer {
		fm.destroy()
	}
	fm_id := fm.allocate()!
	assert fm_id.raw() == 1
	fm.release(fm_id)!

	p1_id := pg.allocate_page(.data_page)!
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
	fh := bp.pin(mut pg, p1_id, 10)!
	bp.unpin(mut pg, fh, false, 0, 10)!

	// 2. storage.journal: append + sync + snapshot + replay.
	mut j := journal.open_memory(journal.JournalConfig{
		durability:       .memory_only
		checksum:         .crc32c
		recovery:         .strict_fail
		max_record_bytes: 1024
		max_total_bytes:  65536
	})!
	defer {
		j.destroy()
	}
	ev1 := bytes_of('ev1')
	defer {
		unsafe { ev1.free() }
	}
	m1 := j.append(ev1)!
	assert m1.seq == 1
	j.sync()!
	snap_b := bytes_of('snap-v1')
	defer {
		unsafe { snap_b.free() }
	}
	mut jsnap := j.snapshot(snap_b)!
	jsnap.destroy()
	ev2 := bytes_of('ev2')
	defer {
		unsafe { ev2.free() }
	}
	_ = j.append(ev2)!
	mut rcur := j.replay_from(2)!
	defer {
		rcur.destroy()
	}
	mut rec, has_rec := rcur.next(&ctx, mut j)!
	assert has_rec
	rec.destroy()

	// 3. storage.wal: Wal + recover + CommitGroup.
	mut w := wal.open_memory(wal.WalConfig{
		durability:       .memory_only
		checksum:         .crc32c
		recovery:         .strict_fail
		max_record_bytes: 2048
		max_wal_bytes:    65536
	})!
	defer {
		w.destroy()
	}
	_ = w.append_begin(1)!
	after_b := bytes_of('wal_page_1')
	defer {
		unsafe { after_b.free() }
	}
	_ = w.append_page_write(1, wal.PageWriteDesc{
		page_id:        p1_id
		page_kind:      .data_page
		before_existed: false
		before_image:   []u8{}
		after_image:    after_b
	})!
	clsn := w.append_commit(1)!
	w.flush_to(clsn)!
	rec_stats := wal.recover(&ctx, mut w, mut pg)!
	assert rec_stats.committed_txs == 1

	mut cg := wal.new_commit_group(&w, wal.CommitGroupConfig{
		required_durability: .memory_only
		max_batch_size:      8
	})!
	defer {
		cg.destroy()
	}
	_ = w.append_begin(2)!
	tkt := cg.enqueue(2)!
	_ = cg.flush(&ctx, mut w)!
	assert cg.is_ticket_durable(tkt)

	// 4. storage.index: BPlusTree + Manifest + LsmTree.
	mut bt := index.create_bplus_tree(mut pg, index.BPlusTreeConfig{
		max_key_bytes:   64
		max_value_bytes: 128
		max_entries:     64
	})!
	defer {
		bt.destroy()
	}
	bk := bytes_of('bk1')
	bv := bytes_of('bv1')
	defer {
		unsafe {
			bk.free()
			bv.free()
		}
	}
	bt.put(mut pg, bk, bv)!
	mut bres := bt.get(mut pg, bk)!
	assert bres.is_found()
	bres.destroy()

	mut mf := index.open_manifest_memory(index.ManifestConfig{
		durability:             .memory_only
		checksum:               .crc32c
		max_tables_per_version: 16
	})!
	defer {
		mf.destroy()
	}
	t1_min := bytes_of('a')
	t1_max := bytes_of('z')
	defer {
		unsafe {
			t1_min.free()
			t1_max.free()
		}
	}
	valid_tids := [u64(1)]
	defer {
		unsafe { valid_tids.free() }
	}
	tables := [
		index.TableRef{
			table_id:    1
			level:       0
			min_key:     t1_min
			max_key:     t1_max
			entry_count: 1
			byte_size:   64
		},
	]
	defer {
		unsafe { tables.free() }
	}
	mut mv := index.ManifestVersion{
		version:       1
		next_table_id: 3
		tables:        tables
	}
	mf.publish(&mv, valid_tids)!
	assert mf.current_version() == 1

	mut lsm := index.open_lsm_memory(index.LsmConfig{
		durability:           .memory_only
		checksum:             .crc32c
		memtable_max_entries: 16
		memtable_max_bytes:   4096
		max_levels:           4
		max_key_bytes:        64
		max_value_bytes:      128
		max_snapshots:        4
	})!
	defer {
		lsm.destroy()
	}
	lk := bytes_of('lk1')
	lv := bytes_of('lv1')
	defer {
		unsafe {
			lk.free()
			lv.free()
		}
	}
	lsm.put(lk, lv)!
	lsm.flush_memtable()!
	_ = lsm.compact(resources.unlimited_limit())!
	mut lres := lsm.get(lk)!
	assert lres.is_found()
	lres.destroy()

	// 5. storage.mvcc: MvccStore + snapshot + vacuum.
	mut ms := mvcc.new_mvcc_store(mvcc.MvccConfig{
		max_keys:             32
		max_versions_per_key: 8
		max_active_snapshots: 8
		max_active_txs:       8
		conflict_policy:      .first_committer_wins
	})!
	defer {
		ms.destroy()
	}
	mut mtx := ms.begin(.snapshot_isolation)!
	defer {
		mtx.destroy()
	}
	mk := bytes_of('mk1')
	mv1 := bytes_of('mv1')
	mv2 := bytes_of('mv2')
	defer {
		unsafe {
			mk.free()
			mv1.free()
			mv2.free()
		}
	}
	ms.tx_put(mut mtx, mk, mv1)!
	_ = ms.commit(mut mtx)!
	mut mtx2 := ms.begin(.snapshot_isolation)!
	defer {
		mtx2.destroy()
	}
	ms.tx_put(mut mtx2, mk, mv2)!
	ts2 := ms.commit(mut mtx2)!
	msnap := ms.snapshot()!
	mut msnap_mut := msnap
	ms.close_snapshot(mut msnap_mut)!
	vac_rep := ms.vacuum(ts2)!
	assert vac_rep.reclaimed_versions == 1

	// 6. storage: Store tx + savepoint + rollback_to + scan + checkpoint + vacuum.
	mut st := storage.open_memory(storage.StoreConfig{
		page_size:             512
		max_pages:             32
		max_wal_record_bytes:  2048
		max_wal_bytes:         65536
		max_keys:              64
		max_versions_per_key:  8
		max_active_snapshots:  8
		max_active_txs:        8
		max_savepoints_per_tx: 4
		max_key_bytes:         64
		max_value_bytes:       128
		max_scan_rows:         64
		durability:            .memory_only
		checksum:              .crc32c
		recovery:              .strict_fail
		conflict_policy:       .first_committer_wins
		zero_on_free:          true
	})!
	defer {
		st.destroy()
	}
	mut tx := st.begin(&ctx, storage.TxOptions{
		access:     .read_write
		isolation:  .snapshot_isolation
		durability: .memory_only
	})!
	defer {
		tx.destroy()
	}
	k := bytes_of('alpha')
	v := bytes_of('1')
	k_tmp := bytes_of('beta')
	v_tmp := bytes_of('2')
	defer {
		unsafe {
			k.free()
			v.free()
			k_tmp.free()
			v_tmp.free()
		}
	}
	tx.put(k, v)!
	sp := tx.savepoint()!
	tx.put(k_tmp, v_tmp)!
	tx.rollback_to(sp)!
	cts := tx.commit()!
	assert cts == 1

	mut rtx := st.begin(&ctx, storage.TxOptions{
		access:     .read_only
		isolation:  .snapshot_isolation
		durability: .memory_only
	})!
	defer {
		rtx.destroy()
	}
	mut cur := rtx.scan(storage.unbounded_bound(), storage.unbounded_bound())!
	defer {
		cur.destroy()
	}
	mut row, has_row := cur.next()!
	assert has_row
	assert pages.equal_bytes(row.key_view(), k)
	row.destroy()
	_, has_eof := cur.next()!
	assert !has_eof
	rtx.rollback()!

	_ = st.checkpoint(&ctx)!
	_ = st.vacuum(&ctx, cts)!
	stats := st.stats()
	msg := 'radoxv/storage basic example ok (store_id=${stats.store_id}, ts=${stats.current_ts})'
	println(msg)
	unsafe { msg.free() }
}

fn main() {
	run() or {
		eprintln('storage example failed: ${err.msg()}')
		errors.destroy_error(err)
		exit(1)
	}
}
