module main

import base.context as bctx
import base.errors
import storage
import storage.index
import storage.journal
import storage.mvcc
import storage.pages
import storage.wal

fn run() ! {
	_ = storage.version
	vec := [u8(`1`), `2`, `3`, `4`, `5`, `6`, `7`, `8`, `9`]
	defer {
		unsafe { vec.free() }
	}
	assert pages.crc32c(vec) == u32(0xe3069283)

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
	ev := [u8(`e`), `v`, `1`]
	defer {
		unsafe { ev.free() }
	}
	meta := j.append(ev)!
	assert meta.seq == 1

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

	mut bt := index.create_bplus_tree(mut pg, index.BPlusTreeConfig{
		max_key_bytes:   64
		max_value_bytes: 128
		max_entries:     64
	})!
	defer {
		bt.destroy()
	}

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
	ctx := bctx.background()
	mut tx := st.begin(&ctx, storage.TxOptions{
		access:     .read_write
		isolation:  .snapshot_isolation
		durability: .memory_only
	})!
	defer {
		tx.destroy()
	}
	k := [u8(`a`), `l`, `p`, `h`, `a`]
	defer {
		unsafe { k.free() }
	}
	v := [u8(`1`)]
	defer {
		unsafe { v.free() }
	}
	tx.put(k, v)!
	tx.commit()!
}

fn main() {
	run() or {
		errors.destroy_error(err)
		eprintln('storage example failed')
		exit(1)
	}
}
