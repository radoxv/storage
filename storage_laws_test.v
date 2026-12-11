module storage

import base.context as bctx
import base.errors
import storage.pages

struct KvModelEntry {
mut:
	key []u8
	val []u8
}

fn (mut e KvModelEntry) destroy() {
	if e.key.cap > 0 {
		unsafe { e.key.free() }
	}
	if e.val.cap > 0 {
		unsafe { e.val.free() }
	}
	e.key = []u8{}
	e.val = []u8{}
}

fn new_kv_model(cap_n int) []KvModelEntry {
	return []KvModelEntry{cap: cap_n}
}

fn free_kv_model(mut model []KvModelEntry) {
	for i in 0 .. model.len {
		model[i].destroy()
	}
	if model.cap > 0 {
		unsafe { model.free() }
	}
	model = []KvModelEntry{}
}

fn model_cmp(a []u8, b []u8) int {
	n := if a.len < b.len { a.len } else { b.len }
	for i in 0 .. n {
		if a[i] < b[i] {
			return -1
		}
		if a[i] > b[i] {
			return 1
		}
	}
	if a.len < b.len {
		return -1
	}
	if a.len > b.len {
		return 1
	}
	return 0
}

fn model_put(mut model []KvModelEntry, key []u8, val []u8) {
	for i in 0 .. model.len {
		c := model_cmp(model[i].key, key)
		if c == 0 {
			if model[i].val.cap > 0 {
				unsafe { model[i].val.free() }
			}
			model[i].val = clone_model_bytes(val)
			return
		}
		if c > 0 {
			mut next := []KvModelEntry{cap: model.len + 1}
			for j in 0 .. i {
				next << model[j]
			}
			next << KvModelEntry{
				key: clone_model_bytes(key)
				val: clone_model_bytes(val)
			}
			for j in i .. model.len {
				next << model[j]
			}
			if model.cap > 0 {
				unsafe { model.free() }
			}
			model = unsafe { next }
			return
		}
	}
	mut next := []KvModelEntry{cap: model.len + 1}
	for j in 0 .. model.len {
		next << model[j]
	}
	next << KvModelEntry{
		key: clone_model_bytes(key)
		val: clone_model_bytes(val)
	}
	if model.cap > 0 {
		unsafe { model.free() }
	}
	model = unsafe { next }
}

fn model_delete(mut model []KvModelEntry, key []u8) {
	for i in 0 .. model.len {
		if model_cmp(model[i].key, key) == 0 {
			model[i].destroy()
			model.delete(i)
			return
		}
	}
}

fn clone_model_bytes(src []u8) []u8 {
	if src.len == 0 {
		return []u8{}
	}
	mut out := []u8{len: src.len, cap: src.len}
	for i in 0 .. src.len {
		out[i] = src[i]
	}
	return out
}

fn clone_kv_model(src []KvModelEntry) []KvModelEntry {
	mut out := []KvModelEntry{cap: src.len}
	for i in 0 .. src.len {
		out << KvModelEntry{
			key: clone_model_bytes(src[i].key)
			val: clone_model_bytes(src[i].val)
		}
	}
	return out
}

struct LawRng {
mut:
	seed u64
}

fn (mut r LawRng) next() u64 {
	r.seed = r.seed * u64(6364136223846793005) + u64(1442695040888963407)
	return r.seed
}

fn law_store_cfg() StoreConfig {
	return StoreConfig{
		page_size:             512
		max_pages:             128
		max_wal_record_bytes:  4096
		max_wal_bytes:         131072
		max_keys:              64
		max_versions_per_key:  64
		max_active_snapshots:  8
		max_active_txs:        8
		max_savepoints_per_tx: 4
		max_key_bytes:         32
		max_value_bytes:       64
		max_scan_rows:         64
		durability:            .memory_only
		checksum:              .crc32c
		recovery:              .truncate_corrupt_tail
		conflict_policy:       .first_committer_wins
		zero_on_free:          true
	}
}

fn verify_store_matches_model(mut st Store, model []KvModelEntry, seed u64) ! {
	ctx := bctx.background()
	mut rtx := st.begin(&ctx, TxOptions{
		access:     .read_only
		isolation:  .snapshot_isolation
		durability: .memory_only
	})!
	defer {
		rtx.destroy()
	}
	mut cur := rtx.scan(unbounded_bound(), unbounded_bound())!
	defer {
		cur.destroy()
	}
	mut idx := 0
	for {
		mut row, has_next := cur.next()!
		if !has_next {
			break
		}
		assert idx < model.len, 'seed=${seed}: store has extra row at idx=${idx}'
		assert pages.equal_bytes(row.key_view(), model[idx].key), 'seed=${seed}: key mismatch at idx=${idx}'
		assert pages.equal_bytes(row.value_view(), model[idx].val), 'seed=${seed}: val mismatch at idx=${idx}'
		row.destroy()
		idx++
	}
	assert idx == model.len, 'seed=${seed}: row count ${idx} != model ${model.len}'
	rtx.rollback()!
}

fn run_law_step(mut st Store, mut model []KvModelEntry, mut rng LawRng, step int) ! {
	ctx := bctx.background()
	mut tx := st.begin(&ctx, TxOptions{
		access:     .read_write
		isolation:  .snapshot_isolation
		durability: .memory_only
	})!
	mut staged := clone_kv_model(model)
	mut staged_owned := true
	defer {
		tx.destroy()
		if staged_owned {
			free_kv_model(mut staged)
		}
	}
	k_idx := int((rng.next() >> 8) % 12)
	k1 := [u8(`k`), u8(`a` + k_idx)]
	v1 := [u8(`v`), u8(`0` + (step % 10)), u8(`a` + (k_idx % 26))]
	defer {
		unsafe {
			k1.free()
			v1.free()
		}
	}
	tx.put(k1, v1)!
	model_put(mut staged, k1, v1)

	sp := tx.savepoint()!
	k2_idx := int((rng.next() >> 8) % 12)
	k2 := [u8(`k`), u8(`a` + k2_idx)]
	defer {
		unsafe { k2.free() }
	}
	tx.delete(k2)!

	if (rng.next() & 1) == 1 {
		tx.rollback_to(sp)!
	} else {
		model_delete(mut staged, k2)
	}

	if int(rng.next() % 5) == 2 {
		tx.rollback()!
	} else {
		_ = tx.commit()!
		free_kv_model(mut model)
		model = unsafe { staged }
		staged_owned = false
	}
	verify_store_matches_model(mut st, model, rng.seed)!
}

fn test_law_stateful_kv_savepoint_and_crash_reopen_refinement() ! {
	mut rng := LawRng{
		seed: u64(0x9e3779b97f4a7c15)
	}
	cfg := law_store_cfg()
	ctx := bctx.background()
	mut st := open_memory(cfg)!
	defer {
		st.destroy()
	}
	mut model := new_kv_model(16)
	defer {
		free_kv_model(mut model)
	}

	mut pages_img := []u8{len: 128 * 512, cap: 128 * 512}
	mut wal_img := []u8{len: 131072, cap: 131072}
	defer {
		unsafe {
			pages_img.free()
			wal_img.free()
		}
	}

	for step in 0 .. 45 {
		r := rng.next()
		action := int(r % 5)
		if action == 3 && step > 0 {
			_ = st.checkpoint(&ctx)!
			verify_store_matches_model(mut st, model, rng.seed)!
			continue
		}
		if action == 4 && step > 0 {
			// Simulate crash without graceful close + reopen from images
			plen, wlen := st.export_images_into(mut pages_img, mut wal_img)!
			prev_ts := st.current_ts()
			st.destroy()
			st = open_memory_from_images(pages_img[0..plen], wal_img[0..wlen], cfg)!
			assert st.current_ts() == prev_ts
			verify_store_matches_model(mut st, model, rng.seed)!
			continue
		}
		run_law_step(mut st, mut model, mut rng, step)!
	}
}

fn law_concurrent_worker(h_in Store, worker_id int, iters int) {
	mut st := h_in
	ctx := bctx.background()
	mut k_own := [u8(`p`), u8(`0` + worker_id)]
	mut k_shared := [u8(`s`), u8(`h`)]
	defer {
		unsafe {
			k_own.free()
			k_shared.free()
		}
	}
	for i in 0 .. iters {
		mut v := [u8(worker_id), u8(i & 0xff)]
		mut tx := st.begin(&ctx, TxOptions{
			access:     .read_write
			isolation:  .snapshot_isolation
			durability: .memory_only
		}) or {
			unsafe { v.free() }
			errors.destroy_error(err)
			continue
		}
		tx.put(k_own, v) or { errors.destroy_error(err) }
		if i % 3 == 0 {
			tx.put(k_shared, v) or { errors.destroy_error(err) }
		}
		if _ := tx.commit() {
		} else {
			errors.destroy_error(err)
		}
		tx.destroy()
		unsafe { v.free() }
	}
	st.destroy()
}

fn run_law_concurrent(h1 Store, h2 Store, h3 Store) {
	t1 := spawn law_concurrent_worker(h1, 1, 20)
	t2 := spawn law_concurrent_worker(h2, 2, 20)
	t3 := spawn law_concurrent_worker(h3, 3, 20)
	t1.wait()
	t2.wait()
	t3.wait()
}

fn test_law_concurrent_tsan_and_reopen() ! {
	cfg := law_store_cfg()
	mut st := open_memory(cfg)!
	defer {
		st.destroy()
	}
	h1 := st.clone_handle()!
	h2 := st.clone_handle()!
	h3 := st.clone_handle()!
	run_law_concurrent(h1, h2, h3)

	stats := st.stats()
	assert stats.committed_txs + stats.conflicts == 60
	assert stats.current_ts == stats.committed_txs

	mut pages_img := []u8{len: 128 * 512, cap: 128 * 512}
	mut wal_img := []u8{len: 131072, cap: 131072}
	defer {
		unsafe {
			pages_img.free()
			wal_img.free()
		}
	}
	plen, wlen := st.export_images_into(mut pages_img, mut wal_img)!
	mut reopened := open_memory_from_images(pages_img[0..plen], wal_img[0..wlen], cfg)!
	defer {
		reopened.destroy()
	}
	assert reopened.current_ts() == stats.current_ts
}
