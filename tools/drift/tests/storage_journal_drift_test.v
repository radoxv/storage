module main

import base.context as bctx
import base.errors
import drift_v
import os
import storage.journal
import storage.pages
import x.json2

fn j_when_str_list(ctx &drift_v.DriftContext, case_id string, key string) ![]string {
	raw := ctx.when_any(case_id, key)!
	arr := raw.as_array()
	mut out := []string{cap: arr.len}
	for item in arr {
		out << item.str()
	}
	return out
}

fn j_bytes_from_text(s string) []u8 {
	mut out := []u8{len: s.len, cap: s.len}
	for i in 0 .. s.len {
		out[i] = s[i]
	}
	return out
}

fn j_text_from_bytes(b []u8) string {
	if b.len == 0 {
		return ''
	}
	mut buf := []u8{len: b.len, cap: b.len}
	for i in 0 .. b.len {
		buf[i] = b[i]
	}
	return unsafe { buf.bytestr() }
}

fn j_mem_cfg(recovery journal.RecoveryMode, max_rec u64, max_tot u64) journal.JournalConfig {
	return journal.JournalConfig{
		durability:       .memory_only
		checksum:         .crc32c
		recovery:         recovery
		max_record_bytes: max_rec
		max_total_bytes:  max_tot
	}
}

fn write_readonly_fixture(path string, cfg journal.JournalConfig, event []u8) ! {
	mut writer := journal.open_file(path, cfg)!
	defer {
		writer.destroy()
	}
	writer.append(event)!
	mut checkpoint := writer.snapshot(event)!
	checkpoint.destroy()
	writer.close()!
}

fn readonly_open_code(path string, cfg journal.JournalConfig) int {
	if mut unexpected := journal.open_file_readonly(path, cfg) {
		unexpected.destroy()
		return 0
	} else {
		code := errors.code_of(err)
		errors.destroy_error(err)
		return code
	}
}

fn readonly_guard_codes(mut reader journal.Journal, event []u8) []json2.Any {
	mut code := 0
	reader.append(event) or {
		code = errors.code_of(err)
		errors.destroy_error(err)
		journal.RecordMeta{}
	}
	mut result := []json2.Any{cap: 4}
	result << json2.Any(code)
	code = 0
	mut snapshot := reader.snapshot(event) or {
		code = errors.code_of(err)
		errors.destroy_error(err)
		journal.Snapshot{}
	}
	snapshot.destroy()
	result << json2.Any(code)
	code = 0
	reader.compact_before(2) or {
		code = errors.code_of(err)
		errors.destroy_error(err)
		u64(0)
	}
	result << json2.Any(code)
	code = 0
	reader.sync() or {
		code = errors.code_of(err)
		errors.destroy_error(err)
	}
	result << json2.Any(code)
	return result
}

fn length_after_readonly_open(path string) !i64 {
	mut file := os.open_file(path, 'rb')!
	defer {
		file.close()
	}
	file.seek(0, .end)!
	return file.tell()
}

fn record_readonly_observation(mut ctx drift_v.DriftContext, case_id string, payload map[string]json2.Any, writes []string) ! {
	encoded := json2.Any(payload).json_str()
	defer {
		unsafe { encoded.free() }
	}
	ctx.check_projection(case_id, encoded)!
	if !ctx.in_mutation {
		ctx.record_observation_with_writes(case_id, json2.decode[json2.Any](encoded)!, writes)
	}
}

fn observe_readonly_file(mut ctx drift_v.DriftContext, case_id string, live bool) ! {
	path := '.build/drift_journal_readonly.jrnl'
	temp := '.build/drift_journal_readonly.jrnl.tmp'
	if os.exists(path) {
		os.rm(path)!
	}
	if os.exists(temp) {
		os.rm(temp)!
	}
	defer {
		if os.exists(path) {
			os.rm(path) or { errors.destroy_error(err) }
		}
		if os.exists(temp) {
			os.rm(temp) or { errors.destroy_error(err) }
		}
	}
	cfg := journal.JournalConfig{
		durability:       .fsync_full
		checksum:         .crc32c
		recovery:         .strict_fail
		max_record_bytes: 1024
		max_total_bytes:  65536
	}
	mut writes := []string{cap: 2}
	defer {
		unsafe { (&array(&writes)).free() }
	}
	if live {
		event := j_bytes_from_text(ctx.when_str(case_id, 'text_arg')!)
		defer {
			unsafe { event.free() }
		}
		write_readonly_fixture(path, cfg, event)!
		before := os.read_bytes(path)!
		defer {
			unsafe { before.free() }
		}
		$if !windows {
			os.chmod(path, 0o444)!
		}
		mut reader := journal.open_file_readonly(path, cfg)!
		defer {
			reader.destroy()
		}
		mut record := reader.read_seq(1)!
		defer {
			record.destroy()
		}
		text_out := record.payload_view().bytestr()
		codes := readonly_guard_codes(mut reader, event)
		defer {
			unsafe {
				text_out.free()
				codes.free()
			}
		}
		reader.close()!
		after := os.read_bytes(path)!
		defer {
			unsafe { after.free() }
		}
		temp_created := os.exists(temp)
		if before != after {
			writes << path
		}
		if temp_created {
			writes << temp
		}
		record_readonly_observation(mut ctx, case_id, {
			'ok':             json2.Any(true)
			'text_output':    json2.Any(text_out)
			'int_output':     json2.Any(reader.synced_seq())
			'bool_output':    json2.Any(before == after)
			'bool_secondary': json2.Any(temp_created)
			'items':          json2.Any(codes)
		}, writes)!
		return
	}

	missing_code := readonly_open_code(path, cfg)
	created_missing := os.exists(path)
	os.write_file(path, '')!
	empty_code := readonly_open_code(path, cfg)
	empty_size := length_after_readonly_open(path)!
	if created_missing || empty_size != 0 {
		writes << path
	}
	write_readonly_fixture(path, cfg, []u8{})!
	valid := os.read_bytes(path)!
	defer {
		unsafe { valid.free() }
	}
	torn := valid[..valid.len - 1]
	mut file := os.open_file(path, 'wb')!
	file.write(torn)!
	file.close()
	torn_code := readonly_open_code(path, cfg)
	after_strict := os.read_bytes(path)!
	defer {
		unsafe { after_strict.free() }
	}
	truncate_policy_code := readonly_open_code(path, journal.JournalConfig{
		...cfg
		recovery: .truncate_corrupt_tail
	})
	after_truncate_policy := os.read_bytes(path)!
	defer {
		unsafe { after_truncate_policy.free() }
	}
	unchanged := torn == after_strict && torn == after_truncate_policy
	if !unchanged && writes.len == 0 {
		writes << path
	}
	if os.exists(temp) {
		writes << temp
	}
	codes := [json2.Any(missing_code), json2.Any(empty_code), json2.Any(torn_code),
		json2.Any(truncate_policy_code)]
	defer {
		unsafe { codes.free() }
	}
	record_readonly_observation(mut ctx, case_id, {
		'ok':             json2.Any(0 in [missing_code, empty_code, torn_code, truncate_policy_code]!)
		'bool_output':    json2.Any(created_missing)
		'bool_secondary': json2.Any(unchanged)
		'int_output':     json2.Any(empty_size)
		'items':          json2.Any(codes)
	}, writes)!
}

fn j_drift_file_cfg() journal.JournalConfig {
	return journal.JournalConfig{
		...j_mem_cfg(.strict_fail, 512, 8192)
		durability: .fsync_full
	}
}

$if windows {
	fn C.GetProcessHandleCount(process voidptr, count &u32) i32
}

fn j_open_handle_count() !int {
	$if windows {
		mut count := u32(0)
		if C.GetProcessHandleCount(C.GetCurrentProcess(), &count) == 0 {
			return error('GetProcessHandleCount failed')
		}
		return int(count)
	} $else {
		$if linux {
			handles := os.ls('/proc/self/fd')!
			defer { unsafe { handles.free() } }
			return handles.len
		} $else {
			handles := os.ls('/dev/fd')!
			defer { unsafe { handles.free() } }
			return handles.len
		}
	}
}

fn observe_readonly_hardening(mut ctx drift_v.DriftContext, case_id string) ! {
	dir := '.build/drift_journal_ro_hardening_${os.getpid()}'
	defer { unsafe { dir.free() } }
	os.mkdir(dir)!
	defer { os.rmdir_all(dir) or { errors.destroy_error(err) } }
	path := '${dir}/journal'
	missing := '${dir}/missing'
	link := '${dir}/link'
	defer {
		unsafe {
			path.free()
			missing.free()
			link.free()
		}
	}
	cfg := j_drift_file_cfg()
	mut missing_code := 0
	mut missing_category := ''
	if mut unexpected := journal.open_file_readonly(missing, cfg) {
		unexpected.destroy()
	} else {
		missing_code = errors.code_of(err)
		missing_category = errors.code_name(errors.category_of(err))
		errors.destroy_error(err)
	}
	event := j_bytes_from_text('event')
	defer { unsafe { event.free() } }
	write_readonly_fixture(path, cfg, event)!
	target := os.real_path(path)
	defer { unsafe { target.free() } }
	os.symlink(target, link)!
	link_code := readonly_open_code(link, cfg)
	dir_code := readonly_open_code(dir, cfg)
	before := j_open_handle_count()!
	mut reader := journal.open_file_readonly(path, cfg)!
	defer { reader.destroy() }
	after := j_open_handle_count()!
	codes := readonly_guard_codes(mut reader, event)
	defer { unsafe { codes.free() } }
	missing_text := '${missing_code}'
	defer { unsafe { missing_text.free() } }
	record_readonly_observation(mut ctx, case_id, {
		'ok':            json2.Any(missing_code == 0)
		'error_code':    json2.Any(missing_text)
		'category':      json2.Any(missing_category)
		'int_output':    json2.Any(link_code)
		'int_secondary': json2.Any(dir_code)
		'bool_output':   json2.Any(before == after)
		'items':         json2.Any(codes)
	}, [])!
}

fn j_exclusive_open_code(path string, cfg journal.JournalConfig) int {
	if mut opened := journal.open_file_exclusive(path, cfg) {
		opened.destroy()
		return 0
	} else {
		code := errors.code_of(err)
		errors.destroy_error(err)
		return code
	}
}

fn observe_exclusive_compaction(mut ctx drift_v.DriftContext, case_id string) ! {
	dir := '.build/drift_journal_exclusive_${os.getpid()}'
	defer { unsafe { dir.free() } }
	os.mkdir(dir)!
	defer { os.rmdir_all(dir) or { errors.destroy_error(err) } }
	path := '${dir}/journal'
	tmp_path := '${path}.tmp'
	lock_path := '${path}.lock'
	sentinel := '${dir}/sentinel'
	defer {
		unsafe {
			path.free()
			tmp_path.free()
			lock_path.free()
			sentinel.free()
		}
	}
	cfg := j_drift_file_cfg()
	mut writer := journal.open_file_exclusive(path, cfg)!
	defer { writer.destroy() }
	initial_code := j_exclusive_open_code(path, cfg)
	event := j_bytes_from_text('event')
	snapshot := j_bytes_from_text(ctx.when_str(case_id, 'text_arg')!)
	defer {
		unsafe {
			event.free()
			snapshot.free()
		}
	}
	writer.append(event)!
	mut first := writer.snapshot(snapshot)!
	first.destroy()
	writer.append(event)!
	os.write_file(tmp_path, 'stale-tmp')!
	writer.compact_before(2)!
	stale_replaced := !os.exists(tmp_path)
	stale_code := j_exclusive_open_code(path, cfg)

	os.write_file(sentinel, 'keep-me')!
	target := os.real_path(sentinel)
	defer { unsafe { target.free() } }
	os.symlink(target, tmp_path)!
	mut second := writer.snapshot(snapshot)!
	second.destroy()
	writer.compact_before(3)!
	after := os.read_file(sentinel)!
	defer { unsafe { after.free() } }
	link_replaced := !os.is_link(tmp_path) && !os.exists(tmp_path) && after == 'keep-me'
	link_code := j_exclusive_open_code(path, cfg)

	writer.close()!
	lock_preserved := os.exists(lock_path)
	mut reopened := journal.open_file_exclusive(path, cfg)!
	defer { reopened.destroy() }
	mut saved := reopened.latest_snapshot()!
	defer { saved.destroy() }
	text := saved.payload_view().bytestr()
	defer { unsafe { text.free() } }
	mut codes := []json2.Any{cap: 1}
	codes << json2.Any(link_code)
	defer { unsafe { codes.free() } }
	record_readonly_observation(mut ctx, case_id, {
		'ok':             json2.Any(true)
		'int_output':     json2.Any(initial_code)
		'int_secondary':  json2.Any(stale_code)
		'bool_output':    json2.Any(stale_replaced)
		'bool_secondary': json2.Any(link_replaced && lock_preserved)
		'text_output':    json2.Any(text)
		'items':          json2.Any(codes)
	}, [])!
}

fn run_journal_case(mut ctx drift_v.DriftContext, case_id string) ! {
	op := ctx.when_str(case_id, 'operation')!
	if op == 'journal_readonly_live' || op == 'journal_readonly_invalid_files' {
		observe_readonly_file(mut ctx, case_id, op == 'journal_readonly_live')!
		return
	}
	if op == 'journal_open_file_readonly_hardening' {
		observe_readonly_hardening(mut ctx, case_id)!
		return
	}
	if op == 'journal_open_file_exclusive_and_compact' {
		observe_exclusive_compaction(mut ctx, case_id)!
		return
	}
	mut ok := true
	mut err_code := ''
	mut category := ''
	mut int_out := i64(0)
	mut int_sec := i64(0)
	mut bool_out := false
	mut bool_sec := false
	mut text_out := ''
	mut items_out := []json2.Any{}

	match op {
		'journal_append_sync_read' {
			samples := j_when_str_list(&ctx, case_id, 'samples')!
			defer {
				unsafe { samples.free() }
			}
			jpath := '.build/drift_journal_sync.jrnl'
			if os.exists(jpath) {
				os.rm(jpath) or { errors.destroy_error(err) }
			}
			defer {
				if os.exists(jpath) {
					os.rm(jpath) or { errors.destroy_error(err) }
				}
			}
			mut j := journal.open_file(jpath, journal.JournalConfig{
				durability:       .buffered_write
				checksum:         .crc32c
				recovery:         .strict_fail
				max_record_bytes: 1024
				max_total_bytes:  65536
			})!
			defer {
				j.destroy()
			}
			mut all_synced_on_append := false
			for s in samples {
				b := j_bytes_from_text(s)
				meta := j.append(b)!
				unsafe { b.free() }
				if meta.synced {
					all_synced_on_append = true
				}
			}
			bool_out = all_synced_on_append
			j.sync()!
			int_out = i64(j.last_seq())
			int_sec = i64(j.synced_seq())
			items_out = []json2.Any{cap: samples.len}
			mut match_all := true
			for idx in 0 .. samples.len {
				mut rec := j.read_seq(u64(idx + 1))!
				txt := j_text_from_bytes(rec.payload_view())
				if txt != samples[idx] {
					match_all = false
				}
				items_out << json2.Any(txt)
				rec.destroy()
			}
			bool_sec = match_all
		}
		'journal_unset_policy' {
			bad := journal.JournalConfig{
				durability:       .unset
				checksum:         .crc32c
				recovery:         .strict_fail
				max_record_bytes: 256
				max_total_bytes:  4096
			}
			if mut j := journal.open_memory(bad) {
				j.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'journal_zero_value' {
			mut zj := journal.Journal{}
			defer {
				zj.destroy()
			}
			b := j_bytes_from_text('x')
			defer {
				unsafe { b.free() }
			}
			if _ := zj.append(b) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'journal_max_bytes' {
			lim := u64(ctx.when_int(case_id, 'int_limit')!)
			samples := j_when_str_list(&ctx, case_id, 'samples')!
			defer {
				unsafe { samples.free() }
			}
			mut j := journal.open_memory(j_mem_cfg(.strict_fail, 48, lim))!
			defer {
				j.destroy()
			}
			for s in samples {
				b := j_bytes_from_text(s)
				if _ := j.append(b) {
					unsafe { b.free() }
				} else {
					unsafe { b.free() }
					ok = false
					err_code = '${errors.code_of(err)}'
					category = errors.code_name(errors.category_of(err))
					errors.destroy_error(err)
					break
				}
			}
			int_out = i64(j.last_seq())
			items_out = []json2.Any{cap: int(j.last_seq())}
			for seq_i in u64(1) .. j.last_seq() + 1 {
				mut rec := j.read_seq(seq_i)!
				items_out << json2.Any(j_text_from_bytes(rec.payload_view()))
				rec.destroy()
			}
		}
		'journal_torn_tail_strict' {
			torn_b := int(ctx.when_int(case_id, 'int_arg')!)
			mut j := journal.open_memory(j_mem_cfg(.strict_fail, 256, 4096))!
			defer {
				j.destroy()
			}
			b1 := j_bytes_from_text('ev1')
			defer {
				unsafe { b1.free() }
			}
			b2 := j_bytes_from_text('ev2')
			defer {
				unsafe { b2.free() }
			}
			b3 := j_bytes_from_text('ev3')
			defer {
				unsafe { b3.free() }
			}
			_ = j.append(b1)!
			m2 := j.append(b2)!
			_ = j.append(b3)!
			raw_len := int(j.size_bytes())
			mut raw := []u8{len: raw_len, cap: raw_len}
			defer {
				unsafe { raw.free() }
			}
			_ = j.copy_raw_bytes_into(mut raw)!
			cut := int(m2.offset + u64(m2.total_bytes)) + torn_b
			if mut js := journal.open_memory_from_bytes(raw[..cut], j_mem_cfg(.strict_fail,
				256, 4096)) {
				js.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'journal_torn_tail_truncate' {
			torn_b := int(ctx.when_int(case_id, 'int_arg')!)
			mut j := journal.open_memory(j_mem_cfg(.strict_fail, 256, 4096))!
			defer {
				j.destroy()
			}
			b1 := j_bytes_from_text('ev1')
			defer {
				unsafe { b1.free() }
			}
			b2 := j_bytes_from_text('ev2')
			defer {
				unsafe { b2.free() }
			}
			b3 := j_bytes_from_text('ev3')
			defer {
				unsafe { b3.free() }
			}
			_ = j.append(b1)!
			m2 := j.append(b2)!
			_ = j.append(b3)!
			raw_len := int(j.size_bytes())
			mut raw := []u8{len: raw_len, cap: raw_len}
			defer {
				unsafe { raw.free() }
			}
			_ = j.copy_raw_bytes_into(mut raw)!
			cut := int(m2.offset + u64(m2.total_bytes)) + torn_b
			mut jt := journal.open_memory_from_bytes(raw[..cut], j_mem_cfg(.truncate_corrupt_tail,
				256, 4096))!
			defer {
				jt.destroy()
			}
			rep := jt.recovery_report()
			int_out = i64(rep.valid_records)
			int_sec = i64(jt.last_seq())
			bool_out = rep.had_corrupt_tail
			items_out = []json2.Any{cap: int(jt.last_seq())}
			for seq_i in u64(1) .. jt.last_seq() + 1 {
				mut rec := jt.read_seq(seq_i)!
				items_out << json2.Any(j_text_from_bytes(rec.payload_view()))
				rec.destroy()
			}
		}
		'journal_mid_log_corrupt' {
			mut j := journal.open_memory(j_mem_cfg(.strict_fail, 256, 4096))!
			defer {
				j.destroy()
			}
			b1 := j_bytes_from_text('ev1')
			defer {
				unsafe { b1.free() }
			}
			b2 := j_bytes_from_text('ev2')
			defer {
				unsafe { b2.free() }
			}
			b3 := j_bytes_from_text('ev3')
			defer {
				unsafe { b3.free() }
			}
			m1 := j.append(b1)!
			m2 := j.append(b2)!
			_ = j.append(b3)!
			raw_len := int(j.size_bytes())
			mut raw := []u8{len: raw_len, cap: raw_len}
			defer {
				unsafe { raw.free() }
			}
			_ = j.copy_raw_bytes_into(mut raw)!

			// Mid-log bit flip in ev2.
			mut mid := []u8{len: raw_len, cap: raw_len}
			defer {
				unsafe { mid.free() }
			}
			for i in 0 .. raw_len {
				mid[i] = raw[i]
			}
			mid[int(m2.offset) + journal.record_header_bytes] ^= 0x01
			mut mid_failed := false
			if mut jm := journal.open_memory_from_bytes(mid, j_mem_cfg(.truncate_corrupt_tail,
				256, 4096)) {
				jm.destroy()
			} else {
				mid_failed = errors.code_of(err) == journal.err_corrupt_record
				errors.destroy_error(err)
			}
			bool_out = mid_failed

			// Interior payload_len corruption in ev1.
			raw[int(m1.offset) + 24] = 0xff
			raw[int(m1.offset) + 25] = 0x0f
			if mut ji := journal.open_memory_from_bytes(raw, j_mem_cfg(.truncate_corrupt_tail,
				256, 4096)) {
				ji.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'journal_replay_corrupt' {
			mut j := journal.open_memory(j_mem_cfg(.strict_fail, 256, 4096))!
			defer {
				j.destroy()
			}
			b1 := j_bytes_from_text('ev1')
			defer {
				unsafe { b1.free() }
			}
			b2 := j_bytes_from_text('ev2')
			defer {
				unsafe { b2.free() }
			}
			_ = j.append(b1)!
			_ = j.append(b2)!
			j.set_fault(pages.FaultSpec{
				kind:           .corrupt_byte
				lifetime:       .one_shot
				after_ops:      2
				corrupt_offset: journal.record_header_bytes
				corrupt_mask:   0x01
			})!
			mut cur := j.replay_from(1)!
			defer {
				cur.destroy()
			}
			bctx_bg := bctx.background()
			mut r1, ok1 := cur.next(&bctx_bg, mut j)!
			if ok1 {
				int_out = i64(r1.seq())
				text_out = j_text_from_bytes(r1.payload_view())
				r1.destroy()
			}
			if mut r2, _ := cur.next(&bctx_bg, mut j) {
				r2.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'journal_snapshot_verify' {
			txt := ctx.when_str(case_id, 'text_arg')!
			mut j := journal.open_memory(j_mem_cfg(.strict_fail, 256, 4096))!
			defer {
				j.destroy()
			}
			for _ in 0 .. 3 {
				ev := j_bytes_from_text('ev')
				_ = j.append(ev)!
				unsafe { ev.free() }
			}
			int_out = i64(j.last_seq())
			sb := j_bytes_from_text(txt)
			defer {
				unsafe { sb.free() }
			}
			mut snap := j.snapshot(sb)!
			defer {
				snap.destroy()
			}

			mut j2 := journal.open_memory(j_mem_cfg(.strict_fail, 256, 4096))!
			defer {
				j2.destroy()
			}
			if _ := j2.verify_snapshot(&snap) {
			} else {
				int_sec = i64(errors.code_of(err))
				errors.destroy_error(err)
			}

			mut enc := []u8{len: journal.record_overhead_bytes + txt.len, cap: journal.record_overhead_bytes + txt.len}
			defer {
				unsafe { enc.free() }
			}
			n := snap.encode_into(mut enc)!
			mut dec := journal.decode_snapshot(enc[..n], .crc32c)!
			text_out = j_text_from_bytes(dec.payload_view())
			dec.destroy()

			enc[journal.record_header_bytes] ^= 0x01
			if mut bad := journal.decode_snapshot(enc[..n], .crc32c) {
				bad.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'journal_compact_before' {
			floor := u64(ctx.when_int(case_id, 'int_arg')!)
			snap_txt := ctx.when_str(case_id, 'text_arg')!
			cfg := j_mem_cfg(.strict_fail, 256, 8192)
			mut j := journal.open_memory(cfg)!
			defer {
				j.destroy()
			}
			evs := ['ev1', 'ev2', 'ev3', 'ev4', 'ev5']
			for idx in 0 .. evs.len {
				b := j_bytes_from_text(evs[idx])
				_ = j.append(b)!
				unsafe { b.free() }
				if idx == 1 {
					sb := j_bytes_from_text(snap_txt)
					mut s := j.snapshot(sb)!
					s.destroy()
					unsafe { sb.free() }
				}
			}
			if _ := j.compact_before(floor + 1) {
			} else {
				int_out = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
			_ = j.compact_before(floor)!
			raw_len := int(j.size_bytes())
			mut raw := []u8{len: raw_len, cap: raw_len}
			defer {
				unsafe { raw.free() }
			}
			_ = j.copy_raw_bytes_into(mut raw)!

			mut j2 := journal.open_memory_from_bytes(raw, cfg)!
			defer {
				j2.destroy()
			}
			mut ls := j2.latest_snapshot()!
			text_out = j_text_from_bytes(ls.payload_view())
			ls.destroy()
			int_sec = i64(j2.last_seq())
			items_out = []json2.Any{cap: 3}
			mut cur := j2.replay_from(floor)!
			defer {
				cur.destroy()
			}
			bctx_bg := bctx.background()
			for {
				mut rec, has_more := cur.next(&bctx_bg, mut j2)!
				if !has_more {
					break
				}
				items_out << json2.Any(j_text_from_bytes(rec.payload_view()))
				rec.destroy()
			}
		}
		else {
			return error('unsupported operation: ${op}')
		}
	}

	mut obs_map := map[string]json2.Any{}
	obs_map['ok'] = json2.Any(ok)
	obs_map['error_code'] = json2.Any(err_code)
	obs_map['category'] = json2.Any(category)
	obs_map['int_output'] = json2.Any(int_out)
	obs_map['int_secondary'] = json2.Any(int_sec)
	obs_map['bool_output'] = json2.Any(bool_out)
	obs_map['bool_secondary'] = json2.Any(bool_sec)
	obs_map['text_output'] = json2.Any(text_out)
	obs_map['items'] = json2.Any(items_out)
	obs := json2.Any(obs_map).json_str()
	defer {
		unsafe {
			if items_out.cap > 0 {
				items_out.free()
			}
			obs.free()
			if err_code != '' {
				err_code.free()
			}
			if text_out != '' {
				text_out.free()
			}
		}
	}
	ctx.check_projection(case_id, obs)!
	if !ctx.in_mutation {
		payload := json2.decode[json2.Any](obs)!
		ctx.record_observation_with_writes(case_id, payload, []string{})
	}
}

fn test_storage_journal_contract() ! {
	mut zbp := pages.BufferPool{}
	zbp.destroy()
	cases := [
		'journal-append-monotonic-seq-and-read',
		'journal-unset-policy-rejected',
		'journal-zero-value-rejected',
		'journal-max-bytes-limit-atomic',
		'journal-torn-tail-strict-fail',
		'journal-torn-tail-truncate-recovers-prefix',
		'journal-mid-log-and-interior-len-corruption-fails',
		'journal-replay-cursor-stops-on-corrupt-record',
		'journal-snapshot-encode-tamper-and-misalign',
		'journal-compact-reopen-preserves-snapshot-suffix-and-next-seq',
		'journal-readonly-rejects-writes-and-preserves-file',
		'journal-readonly-rejects-missing-empty-and-torn-file',
		'journal-open-file-readonly-hardening-not-found-and-symlink',
		'journal-open-file-exclusive-lock-contention-and-compaction-recovery',
	]
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'storage-journal'
		test:     'tools.drift.tests.storage_journal_drift_test#test_storage_journal_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			run_journal_case(mut ctx, cid)!
		}
	})!
	assert outcome == 'passed'
}
