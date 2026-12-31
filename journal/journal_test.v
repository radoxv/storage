module journal

import base.context as bctx
import base.errors
import codec
import os
import storage.pages
import tasks.byteio

fn assert_err(err IError, expected_code int, expected_cat errors.Code) {
	assert errors.code_of(err) == expected_code
	assert errors.category_of(err) == expected_cat
	errors.destroy_error(err)
}

fn mem_cfg(recovery RecoveryMode, cs codec.ChecksumPolicy, max_rec u64, max_tot u64) JournalConfig {
	return JournalConfig{
		durability:       .memory_only
		checksum:         cs
		recovery:         recovery
		max_record_bytes: max_rec
		max_total_bytes:  max_tot
	}
}

fn bytes_from_str(s string) []u8 {
	mut out := []u8{len: s.len, cap: s.len}
	for i in 0 .. s.len {
		out[i] = s[i]
	}
	return out
}

fn test_inspection_file_image_is_detached_and_tokens_are_instance_scoped() ! {
	path := '.build/test_journal_inspection_${os.getpid()}.jrnl'
	defer {
		os.rm(path) or { errors.destroy_error(err) }
		unsafe { path.free() }
	}
	cfg := JournalConfig{
		durability:       .buffered_write
		checksum:         .crc32c
		recovery:         .strict_fail
		max_record_bytes: 1024
		max_total_bytes:  65536
	}
	mut log := open_file(path, cfg)!
	defer { log.destroy() }
	event := [u8(`x`)]
	defer {
		unsafe { event.free() }
	}
	log.append(event)!
	pin := log.pin_inspection()!
	if _ := log.pin_inspection() {
		assert false
	} else {
		assert_err(err, err_inspection_pinned, .conflict)
	}
	mut bytes := []u8{len: int(log.size_bytes()) + 1, init: 0xee}
	defer {
		unsafe { bytes.free() }
	}
	mut short := unsafe { bytes[..1] }
	if _ := log.freeze_snapshot_into(mut short) {
		assert false
	} else {
		assert_err(err, err_buffer_too_small, .invalid_input)
	}
	assert bytes[0] == 0xee
	image := log.freeze_snapshot_into(mut bytes)!
	assert log.synced_seq() == 0
	assert image.byte_len + 1 == bytes.len
	assert bytes[image.byte_len] == 0xee
	log.append(event)!
	assert image.last_seq == 1
	assert image.crc32c == pages.crc32c(bytes[..image.byte_len])
	log.unpin_inspection(pin)!
	pin_next := log.pin_inspection()!
	log.close()!
	mut reopened := open_file(path, cfg)!
	defer { reopened.destroy() }
	pin_reopened := reopened.pin_inspection()!
	mut rejected := false
	reopened.unpin_inspection(pin_next) or {
		assert errors.code_of(err) == err_invalid_inspection_pin
		errors.destroy_error(err)
		rejected = true
	}
	assert rejected
	reopened.unpin_inspection(pin_reopened)!
	mut replay := open_memory_from_bytes(bytes[..image.byte_len], mem_cfg(.strict_fail, .crc32c,
		1024, 65536))!
	defer { replay.destroy() }
	assert replay.last_seq() == image.last_seq
}

struct ExportSink {
mut:
	buf         []u8
	write_calls int
}

fn export_write_cb(user_data voidptr, chunk []u8) !int {
	mut sink := unsafe { &ExportSink(user_data) }
	sink.write_calls++
	old_len := sink.buf.len
	new_len := old_len + chunk.len
	if new_len > sink.buf.cap {
		mut new_cap := if sink.buf.cap == 0 { 256 } else { sink.buf.cap * 2 }
		for new_cap < new_len {
			new_cap *= 2
		}
		mut next := []u8{len: new_len, cap: new_cap}
		for i in 0 .. old_len {
			next[i] = sink.buf[i]
		}
		if sink.buf.cap > 0 {
			unsafe { sink.buf.free() }
		}
		sink.buf = next
	} else {
		sink.buf = unsafe { sink.buf[..new_len] }
	}
	for i in 0 .. chunk.len {
		sink.buf[old_len + i] = chunk[i]
	}
	return chunk.len
}

fn test_config_and_zero_value_rejection() {
	bad_cfg := JournalConfig{
		durability:       .unset
		checksum:         .crc32c
		recovery:         .strict_fail
		max_record_bytes: 256
		max_total_bytes:  4096
	}
	if mut j := open_memory(bad_cfg) {
		j.destroy()
		assert false
	} else {
		assert_err(err, err_invalid_config, .invalid_input)
	}

	small_tot := JournalConfig{
		durability:       .memory_only
		checksum:         .crc32c
		recovery:         .strict_fail
		max_record_bytes: 128
		max_total_bytes:  100
	}
	if mut j := open_memory(small_tot) {
		j.destroy()
		assert false
	} else {
		assert_err(err, err_invalid_config, .invalid_input)
	}

	if mut j := open_file('', mem_cfg(.strict_fail, .crc32c, 256, 4096)) {
		j.destroy()
		assert false
	} else {
		assert_err(err, err_invalid_config, .invalid_input)
	}

	mut zj := Journal{}
	defer {
		zj.destroy()
	}
	ev := bytes_from_str('x')
	defer {
		unsafe { ev.free() }
	}
	if _ := zj.append(ev) {
		assert false
	} else {
		assert_err(err, err_uninitialized, .invalid_input)
	}

	mut zr := Record{}
	defer {
		zr.destroy()
	}
	assert zr.payload_view().len == 0

	mut zs := Snapshot{}
	defer {
		zs.destroy()
	}
	assert zs.payload_view().len == 0

	mut zc := ReplayCursor{}
	defer {
		zc.destroy()
	}
	mut zbp := pages.BufferPool{}
	zbp.destroy()
	mut ctx := bctx.background()
	if _, _ := zc.next(&ctx, mut zj) {
		assert false
	} else {
		assert_err(err, err_uninitialized, .invalid_input)
	}
}

fn test_append_read_limits_and_closed_semantics() ! {
	cfg := mem_cfg(.strict_fail, .crc32c, 64, 256)
	mut j := open_memory(cfg)!
	defer {
		j.destroy()
	}
	assert j.id() > 0
	assert j.first_seq() == 0
	assert j.last_seq() == 0
	assert j.next_seq() == 1
	assert j.size_bytes() == u64(journal_file_header_bytes)

	ev1 := bytes_from_str('alpha')
	defer {
		unsafe { ev1.free() }
	}
	ev2 := bytes_from_str('beta')
	defer {
		unsafe { ev2.free() }
	}
	m1 := j.append(ev1)!
	m2 := j.append(ev2)!
	assert m1.seq == 1
	assert m1.offset == u64(journal_file_header_bytes)
	assert m2.seq == 2
	assert m2.offset == m1.offset + u64(m1.total_bytes)
	assert j.first_seq() == 1
	assert j.last_seq() == 2
	assert j.next_seq() == 3

	mut r1 := j.read_seq(1)!
	defer {
		r1.destroy()
	}
	assert r1.seq() == 1
	assert r1.kind() == .event
	assert pages.equal_bytes(r1.payload_view(), ev1)

	mut r2 := j.read_at(m2.offset)!
	defer {
		r2.destroy()
	}
	assert r2.seq() == 2
	assert pages.equal_bytes(r2.payload_view(), ev2)

	// Out-of-bounds seq/offset.
	if mut bad := j.read_seq(99) {
		bad.destroy()
		assert false
	} else {
		assert_err(err, err_out_of_bounds, .invalid_input)
	}

	// Exceeding max_record_bytes fails atomically.
	mut big := []u8{len: 65, cap: 65}
	defer {
		unsafe { big.free() }
	}
	if _ := j.append(big) {
		assert false
	} else {
		assert_err(err, err_limit_exceeded, .limit_exceeded)
	}
	assert j.last_seq() == 2

	// Exceeding max_total_bytes fails atomically.
	mut fill := []u8{len: 64, cap: 64}
	defer {
		unsafe { fill.free() }
	}
	_ = j.append(fill)!
	if _ := j.append(fill) {
		assert false
	} else {
		assert_err(err, err_limit_exceeded, .limit_exceeded)
	}
	assert j.last_seq() == 3

	// Close makes operations fail with err_closed; repeated close/destroy are idempotent.
	j.close()!
	j.close()!
	if _ := j.append(ev1) {
		assert false
	} else {
		assert_err(err, err_closed, .closed)
	}
	j.destroy()
	j.destroy()
}

fn test_file_readonly_is_strict_and_never_writes() ! {
	if !os.exists('.build') {
		os.mkdir('.build') or { errors.destroy_error(err) }
	}
	path := '.build/test_journal_readonly.jrnl'
	if os.exists(path) {
		os.rm(path)!
	}
	defer {
		os.rm(path) or { errors.destroy_error(err) }
	}
	cfg := JournalConfig{
		durability:       .fsync_full
		checksum:         .crc32c
		recovery:         .strict_fail
		max_record_bytes: 1024
		max_total_bytes:  65536
	}
	assert_readonly_open_error(path, cfg, err_io_failed, .not_found)
	assert !os.exists(path)
	os.write_file(path, '')!
	assert_readonly_open_error(path, cfg, err_corrupt_record, .corrupt)
	mut empty := os.open_file(path, 'rb')!
	empty.seek(0, .end)!
	assert empty.tell()! == 0
	empty.close()

	mut writer := open_file(path, cfg)!
	defer {
		writer.destroy()
	}
	payload := bytes_from_str('read me')
	defer {
		unsafe { payload.free() }
	}
	writer.append(payload)!
	mut snap := writer.snapshot(payload)!
	snap.destroy()
	writer.close()!
	before := os.read_bytes(path)!
	defer {
		unsafe { before.free() }
	}
	$if !windows {
		os.chmod(path, 0o444)!
	}
	mut reader := open_file_readonly(path, cfg)!
	defer {
		reader.destroy()
	}
	assert reader.last_seq() == 1
	assert reader.synced_seq() == 0
	mut record := reader.read_seq(1)!
	defer {
		record.destroy()
	}
	assert pages.equal_bytes(record.payload_view(), payload)
	mut checkpoint := reader.latest_snapshot()!
	defer {
		checkpoint.destroy()
	}
	assert pages.equal_bytes(checkpoint.payload_view(), payload)
	if _ := reader.append(payload) {
		assert false
	} else {
		assert_err(err, err_read_only, .unsupported)
	}
	if mut unexpected := reader.snapshot(payload) {
		unexpected.destroy()
		assert false
	} else {
		assert_err(err, err_read_only, .unsupported)
	}
	if _ := reader.compact_before(2) {
		assert false
	} else {
		assert_err(err, err_read_only, .unsupported)
	}
	mut sync_rejected := false
	reader.sync() or {
		assert errors.code_of(err) == err_read_only
		assert errors.category_of(err) == .unsupported
		errors.destroy_error(err)
		sync_rejected = true
	}
	assert sync_rejected
	reader.close()!
	assert_file_bytes(path, before)!
	assert !os.exists('.build/test_journal_readonly.jrnl.tmp')
	$if !windows {
		os.chmod(path, 0o644)!
	}

	// Leave one byte missing from the final frame, a repairable tail for open_file.
	torn := before[..before.len - 1]
	mut f := os.open_file(path, 'wb')!
	f.write(torn)!
	f.close()
	assert_readonly_open_error(path, cfg, err_corrupt_record, .corrupt)
	assert_readonly_open_error(path, JournalConfig{
		...cfg
		recovery: .truncate_corrupt_tail
	}, err_invalid_config, .invalid_input)
	assert_file_bytes(path, torn)!
}

fn assert_readonly_open_error(path string, cfg JournalConfig, code int, category errors.Code) {
	if mut unexpected := open_file_readonly(path, cfg) {
		unexpected.destroy()
		assert false
	} else {
		assert_err(err, code, category)
	}
}

fn assert_file_bytes(path string, expected []u8) ! {
	actual := os.read_bytes(path)!
	defer {
		unsafe { actual.free() }
	}
	assert pages.equal_bytes(actual, expected)
}

fn test_file_tail_recovery_truncates_only_the_corrupt_crc_frame() ! {
	if !os.exists('.build') {
		mkdir_no_leak('.build')!
	}
	path := '.build/test_journal_repair_crc.jrnl'
	unlink_if_any(path)
	defer {
		unlink_if_any(path)
	}
	cfg := JournalConfig{
		durability:       .fsync_full
		checksum:         .crc32c
		recovery:         .strict_fail
		max_record_bytes: 256
		max_total_bytes:  4096
	}
	payload := bytes_from_str('record')
	defer {
		unsafe { payload.free() }
	}
	mut writer := open_file(path, cfg)!
	defer {
		writer.destroy()
	}
	writer.append(payload)!
	valid_bytes := writer.size_bytes()
	writer.append(payload)!
	writer.close()!
	mut raw := os.read_bytes(path)!
	defer {
		unsafe { raw.free() }
	}
	raw[raw.len - 1] ^= 1
	{
		mut file := os.create(path)!
		defer {
			file.close()
		}
		assert file.write(raw)! == raw.len
	}
	if mut rejected := open_file(path, cfg) {
		rejected.destroy()
		assert false
	} else {
		assert_err(err, err_corrupt_record, .corrupt)
	}
	assert_file_bytes(path, raw)!
	$if !windows {
		cpath := c_path_copy(path)!
		defer {
			unsafe { cpath.free() }
		}
		fd := C.open(&char(cpath.data), C.O_RDONLY | C.O_CLOEXEC | C.O_NOFOLLOW, 0)
		assert fd >= 0
		defer {
			file_close_nix(fd) or { panic(err) }
		}
		if _ := file_truncate_nix(fd, valid_bytes) {
			assert false
		} else {
			assert_err(err, err_io_failed, .unavailable)
		}
		assert_file_bytes(path, raw)!
	}
	mut repaired := open_file(path, JournalConfig{ ...cfg, recovery: .truncate_corrupt_tail })!
	defer {
		repaired.destroy()
	}
	report := repaired.recovery_report()
	assert report.had_corrupt_tail && report.valid_bytes == valid_bytes
	assert report.truncated_tail_bytes == u64(raw.len) - valid_bytes
	assert report.valid_records == 1 && report.last_seq == 1 && report.next_seq == 2
	assert_file_bytes(path, raw[..int(valid_bytes)])!
	assert repaired.append(payload)!.seq == 2
	repaired.close()!

	mut reopened := open_file(path, cfg)!
	defer {
		reopened.destroy()
	}
	assert !reopened.recovery_report().had_corrupt_tail && reopened.last_seq() == 2
	mut record := reopened.read_seq(2)!
	defer {
		record.destroy()
	}
	assert record.payload_view() == payload
}

fn test_file_backed_buffered_vs_sync_and_reopen() ! {
	if !os.exists('.build') {
		os.mkdir('.build') or { errors.destroy_error(err) }
	}
	jpath := '.build/test_journal_sync.jrnl'
	if os.exists(jpath) {
		os.rm(jpath) or { errors.destroy_error(err) }
	}
	defer {
		if os.exists(jpath) {
			os.rm(jpath) or { errors.destroy_error(err) }
		}
	}

	cfg := JournalConfig{
		durability:       .buffered_write
		checksum:         .crc32c
		recovery:         .strict_fail
		max_record_bytes: 1024
		max_total_bytes:  65536
	}
	mut j := open_file(jpath, cfg)!
	ev1 := bytes_from_str('one')
	defer {
		unsafe { ev1.free() }
	}
	ev2 := bytes_from_str('two')
	defer {
		unsafe { ev2.free() }
	}
	m1 := j.append(ev1)!
	m2 := j.append(ev2)!
	assert !m1.synced
	assert !m2.synced
	assert j.synced_seq() == 0

	j.sync()!
	assert j.synced_seq() == 2
	jid := j.id()
	j.close()!
	j.destroy()

	mut j2 := open_file(jpath, cfg)!
	defer {
		j2.destroy()
	}
	assert j2.id() == jid
	assert j2.last_seq() == 2
	assert j2.next_seq() == 3
	mut r2 := j2.read_seq(2)!
	defer {
		r2.destroy()
	}
	assert pages.equal_bytes(r2.payload_view(), ev2)
}

fn test_torn_tail_mid_log_interior_len_and_zero_sector() ! {
	cfg_strict := mem_cfg(.strict_fail, .crc32c, 256, 4096)
	cfg_trunc := mem_cfg(.truncate_corrupt_tail, .crc32c, 256, 4096)

	mut j := open_memory(cfg_strict)!
	defer {
		j.destroy()
	}
	ev1 := bytes_from_str('ev1')
	defer {
		unsafe { ev1.free() }
	}
	ev2 := bytes_from_str('ev2')
	defer {
		unsafe { ev2.free() }
	}
	ev3 := bytes_from_str('ev3')
	defer {
		unsafe { ev3.free() }
	}
	m1 := j.append(ev1)!
	m2 := j.append(ev2)!
	_ = j.append(ev3)!

	raw_len := int(j.size_bytes())
	mut raw := []u8{len: raw_len, cap: raw_len}
	defer {
		unsafe { raw.free() }
	}
	_ = j.copy_raw_bytes_into(mut raw)!

	// 1. Torn tail at EOF: strict fails, truncate recovers [ev1, ev2].
	torn_end := int(m2.offset + u64(m2.total_bytes)) + 16
	if mut js := open_memory_from_bytes(raw[..torn_end], cfg_strict) {
		js.destroy()
		assert false
	} else {
		assert_err(err, err_corrupt_record, .corrupt)
	}
	mut jt := open_memory_from_bytes(raw[..torn_end], cfg_trunc)!
	defer {
		jt.destroy()
	}
	rep := jt.recovery_report()
	assert rep.had_corrupt_tail
	assert rep.truncated_tail_bytes == 16
	assert rep.valid_records == 2
	assert jt.last_seq() == 2

	// 2. Mid-log bit flip in ev2 fails under BOTH strict and truncate.
	mut mid_bad := clone_bytes(raw)
	defer {
		unsafe { mid_bad.free() }
	}
	mid_bad[int(m2.offset) + record_header_bytes] ^= 0x80
	if mut jb := open_memory_from_bytes(mid_bad, cfg_trunc) {
		jb.destroy()
		assert false
	} else {
		assert_err(err, err_corrupt_record, .corrupt)
	}

	// 3. Corrupt interior payload_len in ev1 past EOF MUST fail even under truncate_corrupt_tail.
	mut len_bad := clone_bytes(raw)
	defer {
		unsafe { len_bad.free() }
	}
	write_u32_le_at(mut len_bad, int(m1.offset) + 24, u32(9999))
	if mut jl := open_memory_from_bytes(len_bad, cfg_trunc) {
		jl.destroy()
		assert false
	} else {
		assert_err(err, err_corrupt_record, .corrupt)
	}

	// 4. Zero-filled tail sector fails under strict_fail.
	mut ztail := []u8{len: raw_len + 64, cap: raw_len + 64}
	defer {
		unsafe { ztail.free() }
	}
	for i in 0 .. raw_len {
		ztail[i] = raw[i]
	}
	if mut jz := open_memory_from_bytes(ztail, cfg_strict) {
		jz.destroy()
		assert false
	} else {
		assert_err(err, err_corrupt_record, .corrupt)
	}
}

fn test_snapshot_compaction_replay_and_export() ! {
	if !os.exists('.build') {
		os.mkdir('.build') or { errors.destroy_error(err) }
	}
	jpath := '.build/test_journal_compact.jrnl'
	if os.exists(jpath) {
		os.rm(jpath) or { errors.destroy_error(err) }
	}
	defer {
		if os.exists(jpath) {
			os.rm(jpath) or { errors.destroy_error(err) }
		}
	}
	cfg := JournalConfig{
		durability:       .fsync_data
		checksum:         .crc32c
		recovery:         .strict_fail
		max_record_bytes: 512
		max_total_bytes:  8192
	}
	mut j := open_file(jpath, cfg)!
	defer {
		j.destroy()
	}
	e1 := bytes_from_str('ev1')
	defer {
		unsafe { e1.free() }
	}
	e2 := bytes_from_str('ev2')
	defer {
		unsafe { e2.free() }
	}
	e3 := bytes_from_str('ev3')
	defer {
		unsafe { e3.free() }
	}
	e4 := bytes_from_str('ev4')
	defer {
		unsafe { e4.free() }
	}
	_ = j.append(e1)!
	_ = j.append(e2)!
	st2 := bytes_from_str('state-at-2')
	defer {
		unsafe { st2.free() }
	}
	mut snap := j.snapshot(st2)!
	defer {
		snap.destroy()
	}
	assert snap.at_seq() == 2
	j.verify_snapshot(&snap)!

	_ = j.append(e3)!
	_ = j.append(e4)!

	// Compaction past snapshot fails closed.
	if _ := j.compact_before(4) {
		assert false
	} else {
		assert_err(err, err_snapshot_misaligned, .conflict)
	}

	// Open a ReplayCursor before compaction, then compact -> stale cursor fails closed.
	mut stale_cur := j.replay_from(1)!
	defer {
		stale_cur.destroy()
	}
	reclaimed := j.compact_before(3)!
	assert reclaimed > 0
	assert j.first_seq() == 3
	assert j.last_seq() == 4
	assert j.next_seq() == 5

	mut ctx := bctx.background()
	if mut sr, _ := stale_cur.next(&ctx, mut j) {
		sr.destroy()
		assert false
	} else {
		assert_err(err, err_out_of_bounds, .invalid_input)
	}

	// Export to WriterRef and verify cancelation.
	mut sink := ExportSink{}
	defer {
		if sink.buf.cap > 0 {
			unsafe { sink.buf.free() }
		}
	}
	wref := byteio.new_writer_ref(export_write_cb, voidptr(&sink))!
	exported := j.export_to(&ctx, wref)!
	assert exported == j.size_bytes()
	assert u64(sink.buf.len) == exported

	mut cctx, mut cancel_fn := bctx.with_cancel(mut ctx, bctx.ContextOptions{
		max_callbacks: 4
		max_children:  4
	})!
	defer {
		cctx.destroy()
		cancel_fn.close()
	}
	cancel_fn.cancel()
	if _ := j.export_to(&cctx, wref) {
		assert false
	} else {
		assert_err(err, err_canceled, .canceled)
	}

	// Reopen compacted file and verify snapshot, suffix, and next_seq continuity.
	j.close()!
	mut j2 := open_file(jpath, cfg)!
	defer {
		j2.destroy()
	}
	mut ls := j2.latest_snapshot()!
	defer {
		ls.destroy()
	}
	assert ls.at_seq() == 2
	assert pages.equal_bytes(ls.payload_view(), st2)
	assert j2.first_seq() == 3
	assert j2.next_seq() == 5

	e5 := bytes_from_str('ev5')
	defer {
		unsafe { e5.free() }
	}
	m5 := j2.append(e5)!
	assert m5.seq == 5
	assert j2.next_seq() == 6

	mut cur := j2.replay_from(3)!
	defer {
		cur.destroy()
	}
	mut seqs := []u64{cap: 3}
	defer {
		unsafe { seqs.free() }
	}
	for {
		mut rec, ok := cur.next(&ctx, mut j2)!
		if !ok {
			break
		}
		seqs << rec.seq()
		rec.destroy()
	}
	assert seqs.len == 3
	assert seqs[0] == 3 && seqs[1] == 4 && seqs[2] == 5
}

fn test_none_checksum_interior_length_overrun_does_not_truncate() ! {
	if !os.exists('.build') {
		os.mkdir('.build') or { errors.destroy_error(err) }
	}
	jpath := '.build/test_journal_none_cs_overrun.jrnl'
	if os.exists(jpath) {
		os.rm(jpath) or { errors.destroy_error(err) }
	}
	defer {
		if os.exists(jpath) {
			os.rm(jpath) or { errors.destroy_error(err) }
		}
	}
	cfg := JournalConfig{
		durability:       .fsync_data
		checksum:         .none_checksum
		recovery:         .truncate_corrupt_tail
		max_record_bytes: 256
		max_total_bytes:  4096
	}
	mut j := open_file(jpath, cfg)!
	e1 := bytes_from_str('r1')
	defer {
		unsafe { e1.free() }
	}
	e2 := bytes_from_str('r2')
	defer {
		unsafe { e2.free() }
	}
	e3 := bytes_from_str('r3')
	defer {
		unsafe { e3.free() }
	}
	m1 := j.append(e1)!
	_ = j.append(e2)!
	_ = j.append(e3)!

	raw_len := int(j.size_bytes())
	mut raw := []u8{len: raw_len, cap: raw_len}
	defer {
		unsafe { raw.free() }
	}
	_ = j.copy_raw_bytes_into(mut raw)!
	j.close()!
	j.destroy()

	// Corrupt record 1's payload_len to 200 (<= max_record_bytes, > remaining bytes).
	write_u32_le_at(mut raw, int(m1.offset) + 24, u32(200))
	mut f := os.open_file(jpath, 'wb')!
	f.write(raw)!
	f.close()

	if mut j2 := open_file(jpath, cfg) {
		j2.destroy()
		assert false
	} else {
		assert_err(err, err_corrupt_record, .corrupt)
	}

	after := os.read_bytes(jpath)!
	defer {
		unsafe { after.free() }
	}
	assert after.len == raw.len
	assert pages.equal_bytes(after, raw)
}

fn test_failed_sync_during_append_fences_journal() ! {
	if !os.exists('.build') {
		os.mkdir('.build') or { errors.destroy_error(err) }
	}
	jpath := '.build/test_journal_sync_fence.jrnl'
	if os.exists(jpath) {
		os.rm(jpath) or { errors.destroy_error(err) }
	}
	defer {
		if os.exists(jpath) {
			os.rm(jpath) or { errors.destroy_error(err) }
		}
	}
	cfg := JournalConfig{
		durability:       .fsync_data
		checksum:         .crc32c
		recovery:         .strict_fail
		max_record_bytes: 256
		max_total_bytes:  4096
	}
	mut j := open_file(jpath, cfg)!
	defer {
		j.destroy()
	}
	e1 := bytes_from_str('ok1')
	defer {
		unsafe { e1.free() }
	}
	e2 := bytes_from_str('fail-sync')
	defer {
		unsafe { e2.free() }
	}
	e3 := bytes_from_str('retry-must-fail')
	defer {
		unsafe { e3.free() }
	}
	_ = j.append(e1)!
	// Verify relative fault counter: after_ops: 2 fires on 2nd sync after set_fault,
	// even though 1 sync already occurred before set_fault.
	j.set_fault(pages.FaultSpec{
		kind:      .io_sync_error
		lifetime:  .one_shot
		after_ops: 1
	})!
	if _ := j.append(e2) {
		assert false
	} else {
		assert_err(err, err_io_failed, .unavailable)
	}
	// Journal must now be fenced; shorter retry must fail with err_io_failed.
	if _ := j.append(e3) {
		assert false
	} else {
		assert_err(err, err_io_failed, .unavailable)
	}
	if _ := j.snapshot(e1) {
		assert false
	} else {
		assert_err(err, err_io_failed, .unavailable)
	}
	if _ := j.sync() {
		assert false
	} else {
		assert_err(err, err_io_failed, .unavailable)
	}
	assert j.last_seq() == 1
	mut r1 := j.read_seq(1)!
	defer {
		r1.destroy()
	}
	assert pages.equal_bytes(r1.payload_view(), e1)
	j.close()!
}

fn test_explicit_sync_fault_fences_journal() ! {
	mut j := open_memory(JournalConfig{
		durability:       .buffered_write
		checksum:         .crc32c
		recovery:         .strict_fail
		max_record_bytes: 1024
		max_total_bytes:  65536
	})!
	defer {
		j.destroy()
	}
	e1 := bytes_from_str('buffered-ev1')
	defer {
		unsafe { e1.free() }
	}
	e2 := bytes_from_str('after-fenced-sync')
	defer {
		unsafe { e2.free() }
	}
	m1 := j.append(e1)!
	assert m1.seq == 1
	assert !m1.synced
	j.set_fault(pages.FaultSpec{
		kind:      .io_sync_error
		lifetime:  .one_shot
		after_ops: 1
	})!
	if _ := j.sync() {
		assert false
	} else {
		assert_err(err, err_io_failed, .unavailable)
	}
	// Explicit sync() failure must fence subsequent writes and syncs just like append/snapshot.
	if _ := j.append(e2) {
		assert false
	} else {
		assert_err(err, err_io_failed, .unavailable)
	}
	if _ := j.snapshot(e1) {
		assert false
	} else {
		assert_err(err, err_io_failed, .unavailable)
	}
	if _ := j.sync() {
		assert false
	} else {
		assert_err(err, err_io_failed, .unavailable)
	}
	mut r1 := j.read_seq(1)!
	defer {
		r1.destroy()
	}
	assert pages.equal_bytes(r1.payload_view(), e1)
	j.close()!
}

fn test_memory_journal_ensure_extent_reuses_capacity() ! {
	mut j := open_memory(JournalConfig{
		durability:       .memory_only
		checksum:         .crc32c
		recovery:         .strict_fail
		max_record_bytes: 1024
		max_total_bytes:  65536
	})!
	defer {
		j.destroy()
	}
	payload := bytes_from_str('abc')
	defer {
		unsafe { payload.free() }
	}
	// First append grows mem_buf beyond the 512B header to >= 1024B cap.
	_ = j.append(payload)!
	ptr_after_first := j.mem_buf.data
	cap_after_first := j.mem_buf.cap
	assert cap_after_first >= j.mem_buf.len + 64
	// Subsequent appends within existing capacity must not reallocate mem_buf.
	for _ in 0 .. 4 {
		_ = j.append(payload)!
	}
	assert j.mem_buf.data == ptr_after_first
	assert j.mem_buf.cap == cap_after_first
	assert j.last_seq() == 5
	mut r5 := j.read_seq(5)!
	defer {
		r5.destroy()
	}
	assert pages.equal_bytes(r5.payload_view(), payload)
	j.close()!
}

fn test_failed_compact_before_preserves_live_fd_and_removes_tmp() ! {
	if !os.exists('.build') {
		os.mkdir('.build') or { errors.destroy_error(err) }
	}
	jpath := '.build/test_journal_compact_fault.jrnl'
	tmp_path := jpath + '.tmp'
	defer {
		unsafe { tmp_path.free() }
	}
	if os.exists(jpath) {
		os.rm(jpath) or { errors.destroy_error(err) }
	}
	if os.exists(tmp_path) {
		os.rm(tmp_path) or { errors.destroy_error(err) }
	}
	defer {
		if os.exists(jpath) {
			os.rm(jpath) or { errors.destroy_error(err) }
		}
		if os.exists(tmp_path) {
			os.rm(tmp_path) or { errors.destroy_error(err) }
		}
	}
	cfg := JournalConfig{
		durability:       .fsync_data
		checksum:         .crc32c
		recovery:         .strict_fail
		max_record_bytes: 512
		max_total_bytes:  8192
	}
	mut j := open_file(jpath, cfg)!
	defer {
		j.destroy()
	}
	e1 := bytes_from_str('ev1')
	defer {
		unsafe { e1.free() }
	}
	e2 := bytes_from_str('ev2')
	defer {
		unsafe { e2.free() }
	}
	e3 := bytes_from_str('ev3')
	defer {
		unsafe { e3.free() }
	}
	e4 := bytes_from_str('ev4')
	defer {
		unsafe { e4.free() }
	}
	_ = j.append(e1)!
	_ = j.append(e2)!
	st2 := bytes_from_str('snap2')
	defer {
		unsafe { st2.free() }
	}
	mut snap := j.snapshot(st2)!
	snap.destroy()
	_ = j.append(e3)!

	j.set_fault(pages.FaultSpec{
		kind:      .io_write_error
		lifetime:  .one_shot
		after_ops: 1
	})!
	if _ := j.compact_before(3) {
		assert false
	} else {
		assert_err(err, err_io_failed, .unavailable)
	}
	assert !os.exists(tmp_path)

	mut r1 := j.read_seq(1)!
	defer {
		r1.destroy()
	}
	assert pages.equal_bytes(r1.payload_view(), e1)
	mut r3 := j.read_seq(3)!
	defer {
		r3.destroy()
	}
	assert pages.equal_bytes(r3.payload_view(), e3)

	m4 := j.append(e4)!
	assert m4.seq == 4
}

fn test_journal_id_entropy_non_trivial() ! {
	cfg := mem_cfg(.strict_fail, .crc32c, 256, 4096)
	mut j1 := open_memory(cfg)!
	defer {
		j1.destroy()
	}
	mut j2 := open_memory(cfg)!
	defer {
		j2.destroy()
	}
	assert j1.id() != 0
	assert j2.id() != 0
	assert j1.id() != j2.id()
	assert j1.id() != 1
}

fn test_compacted_torn_tail_preserves_contiguous_seq_and_strict_reopen() ! {
	cfg := mem_cfg(.truncate_corrupt_tail, .crc32c, 256, 4096)
	strict_cfg := mem_cfg(.strict_fail, .crc32c, 256, 4096)
	mut j := open_memory(cfg)!
	defer {
		j.destroy()
	}
	ev1 := [u8(`e`), `1`]
	ev2 := [u8(`e`), `2`]
	ev3 := [u8(`e`), `3`]
	ev4 := [u8(`e`), `4`]
	s2 := [u8(`s`), `2`]
	defer {
		unsafe {
			ev1.free()
			ev2.free()
			ev3.free()
			ev4.free()
			s2.free()
		}
	}
	j.append(ev1)!
	j.append(ev2)!
	mut snap := j.snapshot(s2)!
	snap.destroy()
	j.append(ev3)!
	j.append(ev4)!
	_ = j.compact_before(3)!

	raw_sz := int(j.size_bytes())
	mut raw := []u8{len: raw_sz, cap: raw_sz}
	defer {
		unsafe { raw.free() }
	}
	n := j.copy_raw_bytes_into(mut raw)!

	// Case 1: tear trailing ev4 -> recovers ev3 (last_seq=3, next_seq=4), append gets seq 4, strict reopen succeeds.
	mut j2 := open_memory_from_bytes(raw[..n - 10], cfg)!
	defer {
		j2.destroy()
	}
	assert j2.last_seq() == 3
	assert j2.next_seq() == 4
	assert j2.recovery_report().had_corrupt_tail
	m4 := j2.append(ev4)!
	assert m4.seq == 4

	raw2_sz := int(j2.size_bytes())
	mut raw2 := []u8{len: raw2_sz, cap: raw2_sz}
	defer {
		unsafe { raw2.free() }
	}
	n2 := j2.copy_raw_bytes_into(mut raw2)!
	mut j3 := open_memory_from_bytes(raw2[..n2], strict_cfg)!
	defer {
		j3.destroy()
	}
	assert j3.first_seq() == 3
	assert j3.last_seq() == 4
	assert j3.next_seq() == 5

	// Case 2: tear ev3 as well (0 retained events survive) -> recovers base last_seq=2, next_seq=3, append gets seq 3.
	rec_sz := record_overhead_bytes + 2
	mut j4 := open_memory_from_bytes(raw[..n - rec_sz - 10], cfg)!
	defer {
		j4.destroy()
	}
	assert j4.first_seq() == 0
	assert j4.last_seq() == 2
	assert j4.next_seq() == 3
	m3 := j4.append(ev3)!
	assert m3.seq == 3
	raw4_sz := int(j4.size_bytes())
	mut raw4 := []u8{len: raw4_sz, cap: raw4_sz}
	defer {
		unsafe { raw4.free() }
	}
	n4 := j4.copy_raw_bytes_into(mut raw4)!
	mut j5 := open_memory_from_bytes(raw4[..n4], strict_cfg)!
	defer {
		j5.destroy()
	}
	assert j5.first_seq() == 3
	assert j5.last_seq() == 3
	assert j5.next_seq() == 4
}

fn test_compact_before_below_prior_floor_preserves_reopen_and_monotonic_seq() ! {
	cfg := mem_cfg(.strict_fail, .crc32c, 256, 8192)
	mut j := open_memory(cfg)!
	defer {
		j.destroy()
	}
	ev := [u8(`e`), `v`]
	st := [u8(`s`), `5`]
	defer {
		unsafe {
			ev.free()
			st.free()
		}
	}
	for _ in 0 .. 5 {
		_ = j.append(ev)!
	}
	mut snap := j.snapshot(st)!
	snap.destroy()

	// Compact to floor 4 (retains seq 4, 5).
	_ = j.compact_before(4)!
	assert j.first_seq() == 4
	assert j.last_seq() == 5
	assert j.next_seq() == 6

	// Repeating compact_before with a lower floor (2 < 4) must NOT regress JRHD.next_seq!
	_ = j.compact_before(2)!
	sz1 := int(j.size_bytes())
	mut raw1 := []u8{len: sz1, cap: sz1}
	defer {
		unsafe { raw1.free() }
	}
	n1 := j.copy_raw_bytes_into(mut raw1)!
	mut reopened1 := open_memory_from_bytes(raw1[..n1], cfg)!
	defer {
		reopened1.destroy()
	}
	assert reopened1.first_seq() == 4
	assert reopened1.last_seq() == 5
	assert reopened1.next_seq() == 6

	// Full compaction to floor 6 (0 retained events, next_seq=6), followed by lower floor 2.
	_ = j.compact_before(6)!
	assert j.first_seq() == 0
	assert j.last_seq() == 5
	assert j.next_seq() == 6
	_ = j.compact_before(2)!
	sz2 := int(j.size_bytes())
	mut raw2 := []u8{len: sz2, cap: sz2}
	defer {
		unsafe { raw2.free() }
	}
	n2 := j.copy_raw_bytes_into(mut raw2)!
	mut reopened2 := open_memory_from_bytes(raw2[..n2], cfg)!
	defer {
		reopened2.destroy()
	}
	assert reopened2.first_seq() == 0
	assert reopened2.last_seq() == 5
	assert reopened2.next_seq() == 6
}

fn encode_jrnl_frame_discard(mut dst []u8, kind RecordKind, seq u64, prev_offset u64, payload []u8, has_crc bool) ! {
	_ = encode_jrnl_frame(mut dst, kind, seq, prev_offset, payload, has_crc)!
}

fn test_scan_rejects_embedded_snapshot_ahead_of_last_seq_and_fuzz_bitflips() ! {
	cfg := mem_cfg(.strict_fail, .crc32c, 256, 8192)
	trunc_cfg := mem_cfg(.truncate_corrupt_tail, .crc32c, 256, 8192)

	// Craft a valid-CRC JRHD + embedded JSNP claiming snapshot_seq=10 while next_seq=3 (last_seq=2 < 10).
	st_bytes := [u8(`s`), `t`]
	defer {
		unsafe { st_bytes.free() }
	}
	jsnp_len := record_overhead_bytes + st_bytes.len
	total := journal_file_header_bytes + jsnp_len
	mut forged := []u8{len: total, cap: total}
	defer {
		unsafe { forged.free() }
	}
	encode_jrhd_header(mut forged[0..journal_file_header_bytes], 42, 3, 10, u32(jsnp_len),
		true)!
	encode_jsnp_frame_discard_crc(mut forged[journal_file_header_bytes..total], 42, 10,
		st_bytes, true)!
	if mut bad := open_memory_from_bytes(forged, cfg) {
		bad.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_record
		errors.destroy_error(err)
	}
	if mut bad2 := open_memory_from_bytes(forged, trunc_cfg) {
		bad2.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_record
		errors.destroy_error(err)
	}

	// Event record at terminal seq == max_u64 must never wrap next_seq to 0 during recovery.
	ev_max := [u8(`m`), `x`]
	defer {
		unsafe { ev_max.free() }
	}
	rec_max_len := record_overhead_bytes + ev_max.len
	mut forged_max := []u8{len: journal_file_header_bytes + rec_max_len, cap: journal_file_header_bytes + rec_max_len}
	defer {
		unsafe { forged_max.free() }
	}
	encode_jrhd_header(mut forged_max[0..journal_file_header_bytes], 55, max_u64, 0, 0,
		true)!
	encode_jrnl_frame_discard(mut forged_max[journal_file_header_bytes..], .event, max_u64,
		0, ev_max, true)!
	if mut bm := open_memory_from_bytes(forged_max, cfg) {
		bm.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_corrupt_record
		errors.destroy_error(err)
	}
	// Under truncate_corrupt_tail, the invalid max_u64 tail record is truncated and next_seq stays max_u64 (so append rejects).
	mut jt_max := open_memory_from_bytes(forged_max, trunc_cfg)!
	defer {
		jt_max.destroy()
	}
	assert jt_max.next_seq() == max_u64
	if _ := jt_max.append(ev_max) {
		assert false
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}

	// Deterministic bit-flip and truncation sweep across a valid 3-record journal.
	mut j := open_memory(cfg)!
	defer {
		j.destroy()
	}
	ev := [u8(`a`), `b`, `c`, `d`]
	defer {
		unsafe { ev.free() }
	}
	_ = j.append(ev)!
	_ = j.append(ev)!
	_ = j.append(ev)!
	raw_sz := int(j.size_bytes())
	mut raw := []u8{len: raw_sz, cap: raw_sz}
	defer {
		unsafe { raw.free() }
	}
	_ = j.copy_raw_bytes_into(mut raw)!

	// Every strict truncation [0..raw_sz-1] must fail closed cleanly with 0 leaks.
	for cut in 0 .. raw_sz {
		if cut == journal_file_header_bytes
			|| cut == journal_file_header_bytes + record_overhead_bytes + ev.len
			|| cut == journal_file_header_bytes + (record_overhead_bytes + ev.len) * 2 {
			continue
		}
		if mut jt := open_memory_from_bytes(raw[..cut], cfg) {
			jt.destroy()
			assert false
		} else {
			assert errors.code_of(err) == err_corrupt_record
			errors.destroy_error(err)
		}
	}
	// Every single-byte bit flip across the entire image must fail closed under strict_fail.
	mut flipped := []u8{len: raw_sz, cap: raw_sz}
	defer {
		unsafe { flipped.free() }
	}
	for pos in 0 .. raw_sz {
		for k in 0 .. raw_sz {
			flipped[k] = raw[k]
		}
		flipped[pos] ^= u8(0x80)
		if mut jf := open_memory_from_bytes(flipped, cfg) {
			jf.destroy()
			assert false
		} else {
			assert errors.code_of(err) == err_corrupt_record
			errors.destroy_error(err)
		}
	}
}

$if !windows {
	fn C.mkdir(pathname &char, mode u32) i32
}

fn file_size_for_assert(path string) !u64 {
	$if !windows {
		cpath := c_path_copy(path)!
		defer {
			unsafe { cpath.free() }
		}
		fd := C.open(&char(cpath.data), C.O_RDONLY | C.O_CLOEXEC | C.O_NOFOLLOW, 0)
		if fd < 0 {
			return errors.new_literal(err_io_failed, .unavailable, 'test stat open failed')
		}
		defer {
			C.close(fd)
		}
		return stat_regular_file_size_nix(fd)
	} $else {
		return os.file_size(path)
	}
}

fn mkdir_no_leak(path string) ! {
	$if !windows {
		cpath := c_path_copy(path)!
		defer {
			unsafe { cpath.free() }
		}
		if C.mkdir(&char(cpath.data), 0o755) != 0 {
			return errors.new_literal(err_io_failed, .unavailable, 'test mkdir failed')
		}
	} $else {
		os.mkdir(path)!
	}
}

fn unlink_if_any(path string) {
	$if !windows {
		cpath := c_path_copy(path) or {
			errors.destroy_error(err)
			return
		}
		_ = C.unlink(&char(cpath.data))
		unsafe { cpath.free() }
	} $else {
		if os.exists(path) {
			os.rm(path) or { errors.destroy_error(err) }
		}
	}
}

fn test_open_file_readonly_blocks_mutations_and_edge_cases() ! {
	if !os.exists('.build') {
		mkdir_no_leak('.build')!
	}
	jpath := '.build/test_journal_ro.jrnl'
	lpath := '.build/test_journal_ro.jrnl.lock'
	empty_path := '.build/test_journal_ro_empty.jrnl'
	missing_path := '.build/test_journal_ro_missing.jrnl'
	link_path := '.build/test_journal_ro_link.jrnl'
	dir_path := '.build/test_journal_ro_dir'
	for p in [jpath, lpath, empty_path, missing_path, link_path] {
		unlink_if_any(p)
	}
	if os.exists(dir_path) {
		os.rmdir(dir_path) or { errors.destroy_error(err) }
	}
	defer {
		for p in [jpath, lpath, empty_path, missing_path, link_path] {
			unlink_if_any(p)
		}
		if os.exists(dir_path) {
			os.rmdir(dir_path) or { errors.destroy_error(err) }
		}
	}

	cfg := JournalConfig{
		durability:       .fsync_full
		checksum:         .crc32c
		recovery:         .strict_fail
		max_record_bytes: 512
		max_total_bytes:  8192
	}
	trunc_cfg := JournalConfig{
		durability:       .fsync_full
		checksum:         .crc32c
		recovery:         .truncate_corrupt_tail
		max_record_bytes: 512
		max_total_bytes:  8192
	}
	small_cfg := JournalConfig{
		durability:       .fsync_full
		checksum:         .crc32c
		recovery:         .strict_fail
		max_record_bytes: 16
		max_total_bytes:  100
	}

	// ENOENT fails closed and never creates the file.
	if mut jm := open_file_readonly(missing_path, cfg) {
		jm.destroy()
		assert false
	} else {
		assert_err(err, err_io_failed, .not_found)
	}
	assert !os.exists(missing_path)

	// Empty file (0 bytes) fails closed and is never modified/header-initialized.
	mut ef := os.open_file(empty_path, 'wb')!
	ef.close()
	if mut je := open_file_readonly(empty_path, cfg) {
		je.destroy()
		assert false
	} else {
		assert_err(err, err_corrupt_record, .corrupt)
	}
	assert file_size_for_assert(empty_path)! == 0

	// Write a valid journal with 2 events and 1 snapshot.
	mut jw := open_file(jpath, cfg)!
	e1 := bytes_from_str('alpha')
	defer {
		unsafe { e1.free() }
	}
	e2 := bytes_from_str('beta')
	defer {
		unsafe { e2.free() }
	}
	snap_data := bytes_from_str('ckpt1')
	defer {
		unsafe { snap_data.free() }
	}
	_ = jw.append(e1)!
	mut s := jw.snapshot(snap_data)!
	s.destroy()
	_ = jw.append(e2)!
	orig_id := jw.id()
	orig_size := jw.size_bytes()
	jw.close()!
	jw.destroy()

	// Size bound exceeded fails closed.
	assert orig_size > small_cfg.max_total_bytes
	if mut js := open_file_readonly(jpath, small_cfg) {
		js.destroy()
		assert false
	} else {
		assert_err(err, err_limit_exceeded, .limit_exceeded)
	}

	// Open read-only succeeds, reads data, never creates a .lock sidecar.
	mut jr := open_file_readonly(jpath, cfg)!
	assert !os.exists(lpath)
	assert jr.fd == -1
	assert jr.win_handle == unsafe { nil }
	assert jr.id() == orig_id
	assert jr.last_seq() == 2
	mut r1 := jr.read_seq(1)!
	assert r1.payload_view() == e1
	r1.destroy()
	mut r2 := jr.read_seq(2)!
	assert r2.payload_view() == e2
	r2.destroy()
	mut rs := jr.latest_snapshot()!
	assert rs.payload_view() == snap_data
	rs.destroy()

	// All mutating operations must fail closed with err_read_only.
	if _ := jr.append(e1) {
		jr.destroy()
		assert false
	} else {
		assert_err(err, err_read_only, .unsupported)
	}
	if mut sp := jr.snapshot(snap_data) {
		sp.destroy()
		jr.destroy()
		assert false
	} else {
		assert_err(err, err_read_only, .unsupported)
	}
	if _ := jr.compact_before(2) {
		jr.destroy()
		assert false
	} else {
		assert_err(err, err_read_only, .unsupported)
	}
	if _ := jr.sync() {
		jr.destroy()
		assert false
	} else {
		assert_err(err, err_read_only, .unsupported)
	}
	assert file_size_for_assert(jpath)! == orig_size
	// close()/destroy() must be idempotent.
	jr.close()!
	jr.close()!
	jr.destroy()
	jr.destroy()

	// Append a torn trailing byte and confirm readonly never truncates the file on disk.
	mut tf := os.open_file(jpath, 'ab')!
	torn := [u8(0x55), 0xaa, 0x11]
	defer {
		unsafe { torn.free() }
	}
	tf.write(torn)!
	tf.close()
	torn_size := file_size_for_assert(jpath)!
	assert torn_size == orig_size + u64(torn.len)
	if mut jrs := open_file_readonly(jpath, cfg) {
		jrs.destroy()
		assert false
	} else {
		assert_err(err, err_corrupt_record, .corrupt)
	}
	assert file_size_for_assert(jpath)! == torn_size
	assert_readonly_open_error(jpath, trunc_cfg, err_invalid_config, .invalid_input)
	assert file_size_for_assert(jpath)! == torn_size

	$if !windows {
		// Symlink fails closed (O_NOFOLLOW).
		os.symlink('test_journal_ro.jrnl', link_path)!
		if mut jl := open_file_readonly(link_path, cfg) {
			jl.destroy()
			assert false
		} else {
			assert_err(err, err_io_failed, .unavailable)
		}
		if mut linked_writer := open_file(link_path, trunc_cfg) {
			linked_writer.destroy()
			assert false
		} else {
			assert_err(err, err_io_failed, .unavailable)
		}
		assert file_size_for_assert(jpath)! == torn_size
		// Non-regular file (directory) fails closed (fstat / S_ISREG).
		mkdir_no_leak(dir_path)!
		if mut jd := open_file_readonly(dir_path, cfg) {
			jd.destroy()
			assert false
		} else {
			assert_err(err, err_invalid_config, .invalid_input)
		}
	}
}

fn test_journal_fsync_full_compaction_through_symlinked_directory() ! {
	$if !windows {
		if !os.exists('.build') {
			mkdir_no_leak('.build')!
		}
		dir := '.build/test_journal_fsync_full_${os.getpid()}'
		link := '${dir}/linked'
		path := '${link}/events'
		staged := '${path}.tmp'
		mkdir_no_leak(dir)!
		defer {
			unlink_if_any(staged)
			unlink_if_any(path)
			unlink_if_any(link)
			os.rmdir(dir) or { errors.destroy_error(err) }
			unsafe {
				path.free()
				staged.free()
				link.free()
				dir.free()
			}
		}
		os.symlink('.', link)!
		cfg := JournalConfig{
			durability:       .fsync_full
			checksum:         .crc32c
			recovery:         .strict_fail
			max_record_bytes: 512
			max_total_bytes:  8192
		}
		payload := bytes_from_str('event')
		defer {
			unsafe { payload.free() }
		}
		{
			mut j := open_file(path, cfg)!
			defer {
				j.destroy()
			}
			_ = j.append(payload)!
			mut snap := j.snapshot(payload)!
			snap.destroy()
			_ = j.append(payload)!
			before := os.read_bytes(path)!
			defer {
				unsafe { before.free() }
			}
			faults := [pages.FaultKind.io_write_error, .io_sync_error]!
			for kind in faults {
				j.set_fault(pages.FaultSpec{ kind: kind, lifetime: .one_shot, after_ops: 1 })!
				if _ := j.compact_before(2) {
					assert false
				} else {
					assert_err(err, err_io_failed, .unavailable)
				}
				assert !os.exists(staged)
				assert_file_bytes(path, before)!
				assert j.first_seq() == 1 && j.last_seq() == 2
			}
			_ = j.compact_before(2)!
			j.close()!
		}
		mut reopened := open_file_readonly(path, cfg)!
		defer {
			reopened.destroy()
		}
		assert reopened.first_seq() == 2
		mut record := reopened.read_seq(2)!
		defer {
			record.destroy()
		}
		assert record.payload_view() == payload
	}
}

fn test_open_file_exclusive_lock_compaction_and_symlink_hardening() ! {
	if !os.exists('.build') {
		mkdir_no_leak('.build')!
	}
	jpath := '.build/test_journal_excl.jrnl'
	lpath := '.build/test_journal_excl.jrnl.lock'
	tpath := '.build/test_journal_excl.jrnl.tmp'
	sentinel := '.build/test_journal_sentinel.dat'
	for p in [jpath, lpath, tpath, sentinel] {
		unlink_if_any(p)
	}
	defer {
		for p in [jpath, lpath, tpath, sentinel] {
			unlink_if_any(p)
		}
	}

	cfg := JournalConfig{
		durability:       .fsync_full
		checksum:         .crc32c
		recovery:         .strict_fail
		max_record_bytes: 512
		max_total_bytes:  8192
	}

	// Default open_file does not create a .lock sidecar.
	mut jdef := open_file(jpath, cfg)!
	assert !os.exists(lpath)
	e1 := bytes_from_str('one')
	defer {
		unsafe { e1.free() }
	}
	e2 := bytes_from_str('two')
	defer {
		unsafe { e2.free() }
	}
	snap_data := bytes_from_str('s1')
	defer {
		unsafe { snap_data.free() }
	}
	_ = jdef.append(e1)!
	jdef.close()!
	jdef.destroy()

	// open_file_exclusive acquires sidecar .lock and rejects a second writer with err_conflict.
	mut j1 := open_file_exclusive(jpath, cfg)!
	assert os.exists(lpath)
	if mut j_dup := open_file_exclusive(jpath, cfg) {
		j_dup.destroy()
		j1.destroy()
		assert false
	} else {
		assert_err(err, err_conflict, .conflict)
	}

	// Compaction renames data file inode, yet the sidecar lock must remain held.
	mut s1 := j1.snapshot(snap_data)!
	s1.destroy()
	_ = j1.append(e2)!
	_ = j1.compact_before(2)!
	if mut j_dup2 := open_file_exclusive(jpath, cfg) {
		j_dup2.destroy()
		j1.destroy()
		assert false
	} else {
		assert_err(err, err_conflict, .conflict)
	}

	// A stale regular <path>.tmp left behind by a crash must be unlinked and replaced so compaction succeeds.
	stale_bytes := bytes_from_str('stale-tmp')
	defer {
		unsafe { stale_bytes.free() }
	}
	mut stale_f := os.open_file(tpath, 'wb')!
	stale_f.write(stale_bytes)!
	stale_f.close()
	mut s_stale := j1.snapshot(snap_data)!
	s_stale.destroy()
	_ = j1.compact_before(2)!
	assert !os.exists(tpath)
	mut r_after_stale := j1.read_seq(2)!
	assert r_after_stale.payload_view() == e2
	r_after_stale.destroy()

	// Plant a symlink at <path>.tmp pointing to sentinel; compact_before must unlink the symlink
	// without following it, succeed with a fresh regular temp file, and leave sentinel untouched.
	$if !windows {
		sentinel_bytes := bytes_from_str('KEEP-ME')
		defer {
			unsafe { sentinel_bytes.free() }
		}
		mut sf := os.open_file(sentinel, 'wb')!
		sf.write(sentinel_bytes)!
		sf.close()
		os.symlink('test_journal_sentinel.dat', tpath)!
		mut s2 := j1.snapshot(snap_data)!
		s2.destroy()
		_ = j1.compact_before(3)!
		assert !os.exists(tpath)
		got := os.read_bytes(sentinel)!
		defer {
			unsafe { got.free() }
		}
		assert got == sentinel_bytes
		// Sidecar lock must still be held after compaction over the unlinked symlink.
		if mut j_dup3 := open_file_exclusive(jpath, cfg) {
			j_dup3.destroy()
			j1.destroy()
			assert false
		} else {
			assert_err(err, err_conflict, .conflict)
		}
	}

	// Closing/destroying releases the lock without unlinking the .lock sidecar, allowing reopen.
	j1.close()!
	j1.close()!
	assert os.exists(lpath)
	j1.destroy()
	assert os.exists(lpath)

	mut j2 := open_file_exclusive(jpath, cfg)!
	assert j2.last_seq() == 2
	j2.close()!
	j2.destroy()
	assert os.exists(lpath)

	// Symlink at <path>.lock must fail closed (O_NOFOLLOW).
	$if !windows {
		os.rm(lpath) or { errors.destroy_error(err) }
		os.symlink('test_journal_excl.jrnl', lpath)!
		if mut j_sym := open_file_exclusive(jpath, cfg) {
			j_sym.destroy()
			assert false
		} else {
			assert_err(err, err_io_failed, .unavailable)
		}
	}
}
