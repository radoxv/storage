module index

import base.errors
import codec
import storage.pages

const manifest_flag_crc32c = u8(0x01)
const manifest_entry_fixed_bytes = 37
const manifest_min_bytes = 36

fn write_and_replace_manifest(dst_path string, raw []u8, dur pages.DurabilityMode, mut st AtomicReplaceState) ! {
	st.post_rename = false
	tmp_path := append_suffix_owned(dst_path, '.tmp')
	idx_write_file_sync(tmp_path, raw, dur) or {
		unsafe { free(tmp_path.str) }
		return err
	}
	idx_atomic_replace_file(tmp_path, dst_path, dur, mut st) or {
		if !st.post_rename {
			idx_remove_file(tmp_path)
		}
		unsafe { free(tmp_path.str) }
		return err
	}
	unsafe { free(tmp_path.str) }
}

fn validate_manifest_tables(tables []TableRef, next_table_id u64, max_tables int, err_code int, err_cat errors.Code) ! {
	if next_table_id == 0 {
		return errors.new_literal(err_code, err_cat, 'manifest next_table_id must be positive')
	}
	if u64(tables.len) > u64(max_tables) {
		return errors.new_literal(err_budget_exceeded, .limit_exceeded, 'manifest table count exceeds ceiling')
	}
	for i in 0 .. tables.len {
		t := &tables[i]
		if t.table_id == 0 || t.table_id >= next_table_id {
			return errors.new_literal(err_code, err_cat, 'invalid table_id in manifest')
		}
		if compare_bytes_lex(t.min_key, t.max_key) > 0 {
			return errors.new_literal(err_code, err_cat, 'table min_key exceeds max_key')
		}
		for j in i + 1 .. tables.len {
			if tables[j].table_id == t.table_id {
				return errors.new_literal(err_code, err_cat, 'duplicate table_id in manifest')
			}
		}
	}
}

fn clone_table_ref(t TableRef) TableRef {
	return TableRef{
		table_id:    t.table_id
		level:       t.level
		min_key:     clone_bytes(t.min_key)
		max_key:     clone_bytes(t.max_key)
		entry_count: t.entry_count
		byte_size:   t.byte_size
		checksum:    t.checksum
	}
}

fn clone_manifest_version(v ManifestVersion) ManifestVersion {
	mut tables := []TableRef{cap: v.tables.len}
	for i in 0 .. v.tables.len {
		tables << clone_table_ref(v.tables[i])
	}
	return ManifestVersion{
		version:       v.version
		next_table_id: v.next_table_id
		tables:        tables
	}
}

fn encode_manifest_bytes(ver ManifestVersion, checksum codec.ChecksumPolicy) ![]u8 {
	mut total := manifest_header_bytes + 4
	for i in 0 .. ver.tables.len {
		total += manifest_entry_fixed_bytes + ver.tables[i].min_key.len + ver.tables[i].max_key.len
	}
	mut buf := []u8{len: total, cap: total}
	mut ok := false
	defer {
		if !ok {
			unsafe { buf.free() }
		}
	}
	mut w := codec.Writer{}
	w = codec.new_writer_into(mut buf, .little, index_codec_limits(u64(total) + 64)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_io_failed, .internal, 'manifest writer init failed')
	}
	has_crc := checksum == .crc32c
	flags := if has_crc { manifest_flag_crc32c } else { u8(0) }
	w.write_u8(manifest_magic[0])!
	w.write_u8(manifest_magic[1])!
	w.write_u8(manifest_magic[2])!
	w.write_u8(manifest_magic[3])!
	w.write_u16_le(manifest_format_version)!
	w.write_u8(flags)!
	w.write_u8(0)!
	w.write_u64_le(ver.version)!
	w.write_u64_le(ver.next_table_id)!
	w.write_u32_le(u32(ver.tables.len))!
	hdr_crc := if has_crc { pages.crc32c(buf[0..28]) } else { u32(0) }
	w.write_u32_le(hdr_crc)!

	for i in 0 .. ver.tables.len {
		t := &ver.tables[i]
		w.write_u64_le(t.table_id)!
		w.write_u8(t.level)!
		w.write_u32_le(u32(t.min_key.len))!
		w.write_u32_le(u32(t.max_key.len))!
		w.write_u64_le(t.entry_count)!
		w.write_u64_le(t.byte_size)!
		w.write_u32_le(t.checksum)!
		w.write_bytes(t.min_key)!
		w.write_bytes(t.max_key)!
	}
	payload_crc := if has_crc { pages.crc32c(buf[0..total - 4]) } else { u32(0) }
	w.write_u32_le(payload_crc)!
	ok = true
	return buf
}

fn decode_manifest_bytes(raw []u8, cfg ManifestConfig) !ManifestVersion {
	if raw.len < manifest_min_bytes {
		return errors.new_literal(err_corrupt_index, .corrupt, 'manifest too short')
	}
	for i in 0 .. 4 {
		if raw[i] != manifest_magic[i] {
			return errors.new_literal(err_corrupt_index, .corrupt, 'manifest magic mismatch')
		}
	}
	fmt_ver := read_u16_le_at(raw, 4)!
	flags := raw[6]
	res := raw[7]
	if fmt_ver != manifest_format_version || res != 0 {
		return errors.new_literal(err_corrupt_index, .corrupt, 'unsupported manifest format')
	}
	if (flags & ~manifest_flag_crc32c) != 0 {
		return errors.new_literal(err_corrupt_index, .corrupt, 'unsupported manifest flags')
	}
	has_crc := (flags & manifest_flag_crc32c) != 0
	if cfg.checksum == .crc32c && !has_crc {
		return errors.new_literal(err_corrupt_index, .corrupt, 'manifest missing required crc32c')
	}
	man_ver := read_u64_le_at(raw, 8)!
	next_tid := read_u64_le_at(raw, 16)!
	tcount := read_u32_le_at(raw, 24)!
	hdr_crc := read_u32_le_at(raw, 28)!
	if has_crc {
		expected_hdr := pages.crc32c(raw[0..28])
		if hdr_crc != expected_hdr {
			return errors.new_literal(err_corrupt_index, .corrupt, 'manifest header crc32c mismatch')
		}
	} else if hdr_crc != 0 {
		return errors.new_literal(err_corrupt_index, .corrupt, 'unexpected non-zero manifest header crc')
	}
	if u64(tcount) > u64(cfg.max_tables_per_version) {
		return errors.new_literal(err_budget_exceeded, .limit_exceeded, 'manifest table count exceeds ceiling')
	}
	if u64(tcount) > u64(max_int)
		|| u64(tcount) > u64(raw.len - manifest_min_bytes) / u64(manifest_entry_fixed_bytes) {
		return errors.new_literal(err_corrupt_index, .corrupt, 'manifest table count exceeds payload')
	}
	got_payload := read_u32_le_at(raw, raw.len - 4)!
	if has_crc {
		expected_payload := pages.crc32c(raw[0..raw.len - 4])
		if got_payload != expected_payload {
			return errors.new_literal(err_corrupt_index, .corrupt, 'manifest payload crc32c mismatch')
		}
	} else if got_payload != 0 {
		return errors.new_literal(err_corrupt_index, .corrupt, 'unexpected non-zero manifest payload crc')
	}

	mut pos := manifest_header_bytes
	payload_end := raw.len - 4
	mut tables := []TableRef{cap: int(tcount)}
	mut tables_ok := false
	defer {
		if !tables_ok {
			for i in 0 .. tables.len {
				if tables[i].min_key.cap > 0 {
					unsafe { tables[i].min_key.free() }
				}
				if tables[i].max_key.cap > 0 {
					unsafe { tables[i].max_key.free() }
				}
			}
			if tables.cap > 0 {
				unsafe { tables.free() }
			}
		}
	}
	for _ in 0 .. int(tcount) {
		if payload_end - pos < manifest_entry_fixed_bytes {
			return errors.new_literal(err_corrupt_index, .corrupt, 'truncated manifest entry')
		}
		tid := read_u64_le_at(raw, pos)!
		pos += 8
		lvl := raw[pos]
		pos += 1
		min_len := read_u32_le_at(raw, pos)!
		pos += 4
		max_len := read_u32_le_at(raw, pos)!
		pos += 4
		ecount := read_u64_le_at(raw, pos)!
		pos += 8
		bsz := read_u64_le_at(raw, pos)!
		pos += 8
		csum := read_u32_le_at(raw, pos)!
		pos += 4
		if u64(min_len) > u64(payload_end - pos) {
			return errors.new_literal(err_corrupt_index, .corrupt, 'truncated min_key')
		}
		min_k := raw[pos..pos + int(min_len)]
		pos += int(min_len)
		if u64(max_len) > u64(payload_end - pos) {
			return errors.new_literal(err_corrupt_index, .corrupt, 'truncated max_key')
		}
		max_k := raw[pos..pos + int(max_len)]
		pos += int(max_len)
		tables << TableRef{
			table_id:    tid
			level:       lvl
			min_key:     clone_bytes(min_k)
			max_key:     clone_bytes(max_k)
			entry_count: ecount
			byte_size:   bsz
			checksum:    csum
		}
	}
	if pos != payload_end {
		return errors.new_literal(err_corrupt_index, .corrupt, 'trailing bytes in manifest')
	}
	validate_manifest_tables(tables, next_tid, cfg.max_tables_per_version, err_corrupt_index,
		.corrupt)!
	tables_ok = true
	return ManifestVersion{
		version:       man_ver
		next_table_id: next_tid
		tables:        tables
	}
}

// open_manifest_file opens or creates a file-backed Manifest at path.
pub fn open_manifest_file(path string, cfg ManifestConfig) !Manifest {
	cfg.validate()!
	if path == '' || cfg.durability == .memory_only {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid file manifest config')
	}
	exists := idx_file_exists(path)!
	if exists {
		raw := idx_read_entire_file(path)!
		if raw.len == 0 {
			unsafe { raw.free() }
			return errors.new_literal(err_corrupt_index, .corrupt, 'manifest file is empty')
		}
		ver := decode_manifest_bytes(raw, cfg) or {
			unsafe { raw.free() }
			return err
		}
		return Manifest{
			cfg:         cfg
			cur_version: ver.version
			cur_tables:  ver.tables.len
			initialized: true
			is_file:     true
			file_path:   path.clone()
			cur_ver:     ver
			raw_bytes:   raw
		}
	}

	init_ver := ManifestVersion{
		version:       0
		next_table_id: 1
		tables:        []TableRef{}
	}
	raw := encode_manifest_bytes(init_ver, cfg.checksum)!
	mut raw_ok := false
	defer {
		if !raw_ok {
			unsafe { raw.free() }
		}
	}
	mut st := AtomicReplaceState{}
	write_and_replace_manifest(path, raw, cfg.durability, mut st)!
	raw_ok = true
	return Manifest{
		cfg:         cfg
		cur_version: 0
		cur_tables:  0
		initialized: true
		is_file:     true
		file_path:   path.clone()
		cur_ver:     init_ver
		raw_bytes:   raw
	}
}

// open_manifest_memory creates an in-memory Manifest.
pub fn open_manifest_memory(cfg ManifestConfig) !Manifest {
	cfg.validate()!
	init_ver := ManifestVersion{
		version:       0
		next_table_id: 1
		tables:        []TableRef{}
	}
	raw := encode_manifest_bytes(init_ver, cfg.checksum)!
	return Manifest{
		cfg:         cfg
		cur_version: 0
		cur_tables:  0
		initialized: true
		cur_ver:     init_ver
		raw_bytes:   raw
	}
}

// open_manifest_memory_from_bytes opens and validates a Manifest from raw SMNF bytes.
pub fn open_manifest_memory_from_bytes(raw []u8, cfg ManifestConfig) !Manifest {
	cfg.validate()!
	ver := decode_manifest_bytes(raw, cfg)!
	return Manifest{
		cfg:         cfg
		cur_version: ver.version
		cur_tables:  ver.tables.len
		initialized: true
		cur_ver:     ver
		raw_bytes:   clone_bytes(raw)
	}
}

// current returns an owned deep copy of the latest committed ManifestVersion (call destroy()).
pub fn (m &Manifest) current() !ManifestVersion {
	if !m.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'manifest is uninitialized')
	}
	if m.closed {
		return errors.new_literal(err_closed, .closed, 'manifest is closed')
	}
	return clone_manifest_version(m.cur_ver)
}

// copy_raw_bytes_into copies the serialized SMNF manifest bytes into dst.
pub fn (m &Manifest) copy_raw_bytes_into(mut dst []u8) !int {
	if !m.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'manifest is uninitialized')
	}
	if m.closed {
		return errors.new_literal(err_closed, .closed, 'manifest is closed')
	}
	if dst.len < m.raw_bytes.len {
		return errors.new_literal(err_invalid_config, .invalid_input, 'destination buffer too small')
	}
	for i in 0 .. m.raw_bytes.len {
		dst[i] = m.raw_bytes[i]
	}
	return m.raw_bytes.len
}

// set_fault installs a deterministic fault specification on m (e.g. crash before atomic rename).
pub fn (mut m Manifest) set_fault(spec pages.FaultSpec) ! {
	if !m.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'manifest is uninitialized')
	}
	spec.validate() or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid fault spec')
	}
	m.fault_active = true
	m.fault = spec
	m.write_ops = 0
	m.sync_ops = 0
}

fn (mut m Manifest) check_write_fault() !bool {
	if !m.fault_active {
		return false
	}
	if m.fault.kind in [.disk_full, .io_write_error, .torn_write] {
		m.write_ops += 1
		if m.write_ops >= m.fault.after_ops {
			kind := m.fault.kind
			if m.fault.lifetime == .one_shot {
				m.fault_active = false
			}
			if kind == .torn_write {
				return true
			}
			return errors.new_literal(err_io_failed, .unavailable, 'injected manifest write fault')
		}
	}
	return false
}

fn (mut m Manifest) check_sync_fault() ! {
	if !m.fault_active {
		return
	}
	if m.fault.kind == .io_sync_error {
		m.sync_ops += 1
		if m.sync_ops >= m.fault.after_ops {
			if m.fault.lifetime == .one_shot {
				m.fault_active = false
			}
			return errors.new_literal(err_io_failed, .unavailable, 'injected manifest sync fault')
		}
	}
}

fn contains_u64(arr []u64, target u64) bool {
	for i in 0 .. arr.len {
		if arr[i] == target {
			return true
		}
	}
	return false
}

// publish atomically switches to ver after verifying ver.version == cur_version + 1,
// unique table IDs < next_table_id, min_key <= max_key, and every table_id in valid_table_ids.
pub fn (mut m Manifest) publish(ver &ManifestVersion, valid_table_ids []u64) ! {
	if !m.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'manifest is uninitialized')
	}
	if m.closed {
		return errors.new_literal(err_closed, .closed, 'manifest is closed')
	}
	m.last_publish_indeterminate = false
	if m.cur_version == max_u64 || ver.version != m.cur_version + 1 {
		return errors.new_literal(err_invalid_manifest_ref, .conflict, 'manifest version must be strictly cur_version + 1')
	}
	if ver.next_table_id == 0 || ver.next_table_id < m.cur_ver.next_table_id {
		return errors.new_literal(err_invalid_manifest_ref, .conflict, 'manifest next_table_id must be monotonic and positive')
	}
	validate_manifest_tables(ver.tables, ver.next_table_id, m.cfg.max_tables_per_version,
		err_invalid_manifest_ref, .conflict)!
	for i in 0 .. ver.tables.len {
		if !contains_u64(valid_table_ids, ver.tables[i].table_id) {
			return errors.new_literal(err_invalid_manifest_ref, .conflict, 'unknown table_id in manifest')
		}
	}

	new_raw := encode_manifest_bytes(*ver, m.cfg.checksum)!
	torn := m.check_write_fault() or {
		unsafe { new_raw.free() }
		return err
	}
	if torn {
		if m.is_file {
			tmp_path := append_suffix_owned(m.file_path, '.tmp')
			n := if m.fault.torn_bytes < new_raw.len { m.fault.torn_bytes } else { new_raw.len }
			idx_write_file_sync(tmp_path, new_raw[..n], .buffered_write) or {
				errors.destroy_error(err)
			}
			unsafe { free(tmp_path.str) }
		}
		unsafe { new_raw.free() }
		return errors.new_literal(err_io_failed, .unavailable, 'injected manifest torn write before rename')
	}

	m.check_sync_fault() or {
		unsafe { new_raw.free() }
		return err
	}

	if m.is_file {
		mut st := AtomicReplaceState{}
		write_and_replace_manifest(m.file_path, new_raw, m.cfg.durability, mut st) or {
			m.last_publish_indeterminate = st.post_rename
			unsafe { new_raw.free() }
			return err
		}
	}

	new_ver := clone_manifest_version(*ver)
	m.cur_ver.destroy()
	if m.raw_bytes.cap > 0 {
		unsafe { m.raw_bytes.free() }
	}
	m.cur_ver = new_ver
	m.raw_bytes = new_raw
	m.cur_version = ver.version
	m.cur_tables = ver.tables.len
}

// destroy releases owned manifest memory idempotently under -gc none.
pub fn (mut m Manifest) destroy() {
	if !m.initialized {
		return
	}
	m.closed = true
	m.initialized = false
	m.cur_ver.destroy()
	if m.raw_bytes.cap > 0 {
		unsafe { m.raw_bytes.free() }
	}
	m.raw_bytes = []u8{}
	if m.file_path != '' {
		unsafe { m.file_path.free() }
		m.file_path = ''
	}
}
