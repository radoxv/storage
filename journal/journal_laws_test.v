module journal

import base.context as bctx
import base.errors
import storage.pages

fn next_prng(state u64) u64 {
	mut s := state
	s ^= s << 13
	s ^= s >> 7
	s ^= s << 17
	return s
}

fn law_cfg(recovery RecoveryMode) JournalConfig {
	return JournalConfig{
		durability:       .memory_only
		checksum:         .crc32c
		recovery:         recovery
		max_record_bytes: 512
		max_total_bytes:  65536
	}
}

fn free_oracle(mut oracle [][]u8) {
	for i in 0 .. oracle.len {
		if oracle[i].cap > 0 {
			unsafe { oracle[i].free() }
		}
	}
	if oracle.cap > 0 {
		unsafe { oracle.free() }
	}
	oracle = [][]u8{}
}

fn make_oracle(seed u64, count int, min_len int, mod_len int) ([][]u8, u64) {
	mut rng := seed
	mut oracle := [][]u8{cap: count}
	for _ in 0 .. count {
		rng = next_prng(rng)
		plen := int(rng % u64(mod_len)) + min_len
		mut pay := []u8{len: plen, cap: plen}
		for k in 0 .. plen {
			rng = next_prng(rng)
			pay[k] = u8(rng & 0xff)
		}
		oracle << pay
	}
	return oracle, rng
}

fn test_law_header_protected_framing_and_torn_tail_recovery() ! {
	seed := u64(0x9e3779b97f4a7c15)
	n_events := 12

	mut j := open_memory(law_cfg(.strict_fail))!
	defer {
		j.destroy()
	}
	mut zbp := pages.BufferPool{}
	zbp.destroy()
	mut oracle, _ := make_oracle(seed, n_events, 1, 96)
	defer {
		free_oracle(mut oracle)
	}
	mut end_offsets := []u64{cap: n_events}
	defer {
		unsafe { end_offsets.free() }
	}

	for idx in 0 .. n_events {
		meta := j.append(oracle[idx])!
		assert meta.seq == u64(idx + 1)
		end_offsets << meta.offset + u64(meta.total_bytes)
	}

	raw_len := int(j.size_bytes())
	mut raw := []u8{len: raw_len, cap: raw_len}
	defer {
		unsafe { raw.free() }
	}
	_ = j.copy_raw_bytes_into(mut raw)!

	// Test torn tail at every header, payload, and CRC boundary after record #6 (index 5).
	prefix_count := 6
	prefix_end := int(end_offsets[prefix_count - 1])
	next_end := int(end_offsets[prefix_count])
	torn_cuts := [
		prefix_end + 1,
		prefix_end + 16,
		prefix_end + 28,
		prefix_end + record_header_bytes,
		next_end - 4,
		next_end - 1,
	]
	defer {
		unsafe { torn_cuts.free() }
	}
	for cut in torn_cuts {
		if mut js := open_memory_from_bytes(raw[..cut], law_cfg(.strict_fail)) {
			js.destroy()
			assert false, 'seed=${seed} cut=${cut} strict_fail must reject torn tail'
		} else {
			assert errors.code_of(err) == err_corrupt_record
			errors.destroy_error(err)
		}
		mut jt := open_memory_from_bytes(raw[..cut], law_cfg(.truncate_corrupt_tail))!
		rep := jt.recovery_report()
		assert rep.had_corrupt_tail
		assert rep.valid_records == u64(prefix_count)
		assert jt.last_seq() == u64(prefix_count)
		for s in 0 .. prefix_count {
			mut rec := jt.read_seq(u64(s + 1)) or {
				jt.destroy()
				return err
			}
			assert pages.equal_bytes(rec.payload_view(), oracle[s])
			rec.destroy()
		}
		jt.destroy()
	}

	// Bit flips in non-tail records MUST fail closed under both modes.
	flip_offsets := [
		0,
		16,
		36,
		int(end_offsets[0]),
		int(end_offsets[2]) + 24,
		int(end_offsets[4]) + record_header_bytes,
	]
	defer {
		unsafe { flip_offsets.free() }
	}
	mut bad := clone_bytes(raw)
	defer {
		unsafe { bad.free() }
	}
	for foff in flip_offsets {
		bad[foff] ^= 0x01
		if mut jb1 := open_memory_from_bytes(bad, law_cfg(.strict_fail)) {
			jb1.destroy()
			assert false, 'seed=${seed} foff=${foff} strict_fail must reject mid-log flip'
		} else {
			assert errors.code_of(err) == err_corrupt_record
			errors.destroy_error(err)
		}
		if mut jb2 := open_memory_from_bytes(bad, law_cfg(.truncate_corrupt_tail)) {
			jb2.destroy()
			assert false, 'seed=${seed} foff=${foff} truncate_corrupt_tail must reject mid-log flip'
		} else {
			assert errors.code_of(err) == err_corrupt_record
			errors.destroy_error(err)
		}
		bad[foff] ^= 0x01
	}
}

fn test_law_snapshot_compaction_and_replay_equivalence() ! {
	seed := u64(0x517cc1b727220a95)
	ctx := bctx.background()

	mut j := open_memory(law_cfg(.strict_fail))!
	defer {
		j.destroy()
	}
	mut oracle, _ := make_oracle(seed, 10, 4, 48)
	defer {
		free_oracle(mut oracle)
	}

	// Append 10 events, snapshot at 5.
	for idx in 0 .. 10 {
		_ = j.append(oracle[idx])!
		if idx == 4 {
			mut s := j.snapshot(oracle[idx])!
			s.destroy()
		}
	}

	// Full replay of events from seq 1 matches oracle.
	mut c1 := j.replay_from(1)!
	defer {
		c1.destroy()
	}
	mut ev_idx := 0
	for {
		mut rec, ok := c1.next(&ctx, mut j)!
		if !ok {
			break
		}
		if rec.kind() == .event {
			assert rec.seq() == u64(ev_idx + 1)
			assert pages.equal_bytes(rec.payload_view(), oracle[ev_idx])
			ev_idx++
		}
		rec.destroy()
	}
	assert ev_idx == 10

	// Snapshot + replay_from(snap.at_seq + 1) matches suffix [5..10).
	mut ls := j.latest_snapshot()!
	defer {
		ls.destroy()
	}
	assert ls.at_seq() == 5
	assert pages.equal_bytes(ls.payload_view(), oracle[4])

	// Compact before seq 6, reopen from persisted bytes, verify snapshot + suffix + next_seq.
	_ = j.compact_before(6)!
	raw_len := int(j.size_bytes())
	mut raw := []u8{len: raw_len, cap: raw_len}
	defer {
		unsafe { raw.free() }
	}
	_ = j.copy_raw_bytes_into(mut raw)!

	mut j2 := open_memory_from_bytes(raw, law_cfg(.strict_fail))!
	defer {
		j2.destroy()
	}
	assert j2.id() == j.id()
	assert j2.first_seq() == 6
	assert j2.last_seq() == 10
	assert j2.next_seq() == 11

	mut ls2 := j2.latest_snapshot()!
	defer {
		ls2.destroy()
	}
	assert ls2.at_seq() == 5
	assert pages.equal_bytes(ls2.payload_view(), oracle[4])

	mut c2 := j2.replay_from(6)!
	defer {
		c2.destroy()
	}
	mut suf_idx := 5
	for {
		mut rec, ok := c2.next(&ctx, mut j2)!
		if !ok {
			break
		}
		assert rec.kind() == .event
		assert rec.seq() == u64(suf_idx + 1)
		assert pages.equal_bytes(rec.payload_view(), oracle[suf_idx])
		suf_idx++
		rec.destroy()
	}
	assert suf_idx == 10

	// Next append after reopen continues at seq 11 (never resets to 1).
	extra := [u8(`e`), `x`, `t`, `r`, `a`]
	defer {
		unsafe { extra.free() }
	}
	m11 := j2.append(extra)!
	assert m11.seq == 11
	assert j2.next_seq() == 12
}
