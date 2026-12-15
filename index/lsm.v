module index

import base.errors
import base.resources
import codec
import storage.pages

const lsm_header_bytes = 24
const lsm_min_bytes = 28
const lsm_flag_crc32c = u8(0x01)
const lsm_max_manifest_tables = 4096

struct LsmEntry {
mut:
	key     []u8
	seq     u64
	deleted bool
	val     []u8
}

fn (mut e LsmEntry) destroy() {
	if e.key.cap > 0 {
		unsafe { e.key.free() }
	}
	if e.val.cap > 0 {
		unsafe { e.val.free() }
	}
	e.key = []u8{}
	e.val = []u8{}
}

struct LsmRun {
mut:
	table_id  u64
	level     u8
	entries   []LsmEntry
	min_key   []u8
	max_key   []u8
	byte_size u64
	checksum  u32
}

fn (mut r LsmRun) destroy() {
	for i in 0 .. r.entries.len {
		r.entries[i].destroy()
	}
	if r.entries.cap > 0 {
		unsafe { r.entries.free() }
	}
	if r.min_key.cap > 0 {
		unsafe { r.min_key.free() }
	}
	if r.max_key.cap > 0 {
		unsafe { r.max_key.free() }
	}
	r.entries = []LsmEntry{}
	r.min_key = []u8{}
	r.max_key = []u8{}
}

struct LsmSnapshotState {
	snap_id u64
	seq     u64
}

fn format_sst_filename(table_id u64) string {
	mut digits := [20]u8{}
	mut n := table_id
	mut dlen := 0
	if n == 0 {
		digits[0] = `0`
		dlen = 1
	} else {
		for n > 0 {
			digits[dlen] = u8(`0` + (n % 10))
			n /= 10
			dlen += 1
		}
	}
	// "sst_" (4) + dlen + ".lsst" (5)
	total := 4 + dlen + 5
	mut buf := []u8{len: total, cap: total}
	buf[0] = `s`
	buf[1] = `s`
	buf[2] = `t`
	buf[3] = `_`
	for i in 0 .. dlen {
		buf[4 + i] = digits[dlen - 1 - i]
	}
	buf[4 + dlen] = `.`
	buf[4 + dlen + 1] = `l`
	buf[4 + dlen + 2] = `s`
	buf[4 + dlen + 3] = `s`
	buf[4 + dlen + 4] = `t`
	res := unsafe { buf.bytestr() }
	unsafe { buf.free() }
	return res
}

fn sst_path_owned(dir_path string, table_id u64) string {
	fname := format_sst_filename(table_id)
	defer {
		unsafe { fname.free() }
	}
	return join_path_owned(dir_path, fname)
}

fn compare_lsm_entries_val(a LsmEntry, b LsmEntry) int {
	kcmp := compare_bytes_lex(a.key, b.key)
	if kcmp != 0 {
		return kcmp
	}
	if a.seq > b.seq {
		return -1
	}
	if a.seq < b.seq {
		return 1
	}
	return 0
}

fn compare_lsm_entry_ptrs(a &LsmEntry, b &LsmEntry) int {
	kcmp := compare_bytes_lex(a.key, b.key)
	if kcmp != 0 {
		return kcmp
	}
	if a.seq > b.seq {
		return -1
	}
	if a.seq < b.seq {
		return 1
	}
	return 0
}

struct SortedSnapshotPins {
mut:
	data []u64
	len  int
}

fn (mut p SortedSnapshotPins) destroy() {
	if p.data.cap > 0 {
		unsafe { p.data.free() }
	}
	p.data = []u64{}
	p.len = 0
}

fn sift_down_u64(mut arr []u64, start int, end int) {
	mut root := start
	for root < end / 2 {
		left := root * 2 + 1
		mut largest := root
		if arr[left] > arr[largest] {
			largest = left
		}
		right := left + 1
		if right < end && arr[right] > arr[largest] {
			largest = right
		}
		if largest == root {
			break
		}
		tmp := arr[root]
		arr[root] = arr[largest]
		arr[largest] = tmp
		root = largest
	}
}

fn sort_u64_asc(mut arr []u64) {
	n := arr.len
	if n <= 1 {
		return
	}
	for i := n / 2 - 1; i >= 0; i-- {
		sift_down_u64(mut arr, i, n)
	}
	for end := n - 1; end > 0; end-- {
		tmp := arr[0]
		arr[0] = arr[end]
		arr[end] = tmp
		sift_down_u64(mut arr, 0, end)
	}
}

fn prepare_sorted_snapshot_pins(snaps []LsmSnapshotState) SortedSnapshotPins {
	if snaps.len == 0 {
		return SortedSnapshotPins{}
	}
	mut data := []u64{len: snaps.len, cap: snaps.len}
	mut is_sorted := true
	for i in 0 .. snaps.len {
		seq := snaps[i].seq
		data[i] = seq
		if i > 0 && seq < data[i - 1] {
			is_sorted = false
		}
	}
	if !is_sorted {
		sort_u64_asc(mut data)
	}
	mut uniq := 1
	for i in 1 .. data.len {
		if data[i] != data[uniq - 1] {
			data[uniq] = data[i]
			uniq += 1
		}
	}
	return SortedSnapshotPins{
		data: data
		len:  uniq
	}
}

fn lower_bound_u64(pins []u64, pin_len int, target u64) int {
	mut lo := 0
	mut hi := pin_len
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if pins[mid] < target {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}

// snapshot_pins_need_version returns true iff some pin in sorted pins[0..pin_len]
// satisfies cur_seq <= pin < prev_seq without +-1 arithmetic (overflow-free across u64).
fn snapshot_pins_need_version(pins []u64, pin_len int, cur_seq u64, prev_seq u64) bool {
	if pin_len == 0 || cur_seq >= prev_seq {
		return false
	}
	if pins[pin_len - 1] < cur_seq || pins[0] >= prev_seq {
		return false
	}
	pos := lower_bound_u64(pins, pin_len, cur_seq)
	return pos < pin_len && pins[pos] < prev_seq
}

// LsmLoserTree performs an O(log K) k-way merge over K sorted LSM runs using
// preallocated index arrays (tree[0] holds the active winning run index).
struct LsmLoserTree {
mut:
	k    int
	pos  []int
	tree []int
}

fn (mut t LsmLoserTree) destroy() {
	if t.pos.cap > 0 {
		unsafe { t.pos.free() }
	}
	if t.tree.cap > 0 {
		unsafe { t.tree.free() }
	}
	t.pos = []int{}
	t.tree = []int{}
	t.k = 0
}

fn lsm_cursor_less(runs []LsmRun, pos []int, a int, b int) bool {
	a_done := pos[a] >= runs[a].entries.len
	b_done := pos[b] >= runs[b].entries.len
	if a_done {
		return false
	}
	if b_done {
		return true
	}
	cmp := compare_lsm_entry_ptrs(&runs[a].entries[pos[a]], &runs[b].entries[pos[b]])
	if cmp != 0 {
		return cmp < 0
	}
	// Tie-breaker for equal (key, seq): newer run (higher index) precedes older run.
	return a > b
}

fn new_lsm_loser_tree(runs []LsmRun) LsmLoserTree {
	k := runs.len
	if k == 0 {
		return LsmLoserTree{}
	}
	mut pos := []int{len: k, cap: k}
	mut tree := []int{len: k, cap: k}
	if k == 1 {
		tree[0] = 0
		return LsmLoserTree{
			k:    k
			pos:  pos
			tree: tree
		}
	}
	mut winners := []int{len: k, cap: k}
	defer {
		unsafe { winners.free() }
	}
	for u := k - 1; u >= 1; u-- {
		lc := u * 2
		rc := lc + 1
		left := if lc >= k { lc - k } else { winners[lc] }
		right := if rc >= k { rc - k } else { winners[rc] }
		if lsm_cursor_less(runs, pos, left, right) {
			winners[u] = left
			tree[u] = right
		} else {
			winners[u] = right
			tree[u] = left
		}
	}
	tree[0] = winners[1]
	return LsmLoserTree{
		k:    k
		pos:  pos
		tree: tree
	}
}

fn (mut t LsmLoserTree) advance(runs []LsmRun, run_idx int) {
	t.pos[run_idx] += 1
	mut winner := run_idx
	mut p := (run_idx + t.k) / 2
	for p > 0 {
		loser := t.tree[p]
		if lsm_cursor_less(runs, t.pos, loser, winner) {
			t.tree[p] = winner
			winner = loser
		}
		p /= 2
	}
	t.tree[0] = winner
}

struct LsmMergeOutput {
mut:
	entries              []LsmEntry
	tombstones_preserved u64
	tombstones_dropped   u64
}

fn (mut o LsmMergeOutput) destroy_entries() {
	for i in 0 .. o.entries.len {
		o.entries[i].destroy()
	}
	if o.entries.cap > 0 {
		unsafe { o.entries.free() }
	}
	o.entries = []LsmEntry{}
}

fn merge_lsm_runs(runs []LsmRun, total_entries int, snaps []LsmSnapshotState) LsmMergeOutput {
	if total_entries == 0 || runs.len == 0 {
		return LsmMergeOutput{}
	}
	mut pins := prepare_sorted_snapshot_pins(snaps)
	defer {
		pins.destroy()
	}
	mut lt := new_lsm_loser_tree(runs)
	defer {
		lt.destroy()
	}

	mut merged := []LsmEntry{cap: total_entries}
	mut tombs_preserved := u64(0)
	mut tombs_dropped := u64(0)

	for {
		w := lt.tree[0]
		if lt.pos[w] >= runs[w].entries.len {
			break
		}
		e0_run := w
		e0_idx := lt.pos[w]
		e0 := &runs[e0_run].entries[e0_idx]
		group_key := e0.key
		mut prev_seq := e0.seq
		mut e0_emitted := false
		if !e0.deleted {
			merged << LsmEntry{
				key:     clone_bytes(e0.key)
				seq:     e0.seq
				deleted: false
				val:     clone_bytes(e0.val)
			}
			e0_emitted = true
		}
		lt.advance(runs, w)

		for {
			nw := lt.tree[0]
			if lt.pos[nw] >= runs[nw].entries.len {
				break
			}
			ne_idx := lt.pos[nw]
			ne := &runs[nw].entries[ne_idx]
			if !pages.equal_bytes(group_key, ne.key) {
				break
			}
			cur_seq := ne.seq
			if snapshot_pins_need_version(pins.data, pins.len, cur_seq, prev_seq) {
				if !e0_emitted {
					merged << LsmEntry{
						key:     clone_bytes(e0.key)
						seq:     e0.seq
						deleted: true
						val:     clone_bytes(e0.val)
					}
					tombs_preserved += 1
					e0_emitted = true
				}
				merged << LsmEntry{
					key:     clone_bytes(ne.key)
					seq:     ne.seq
					deleted: ne.deleted
					val:     clone_bytes(ne.val)
				}
				if ne.deleted {
					tombs_preserved += 1
				}
			} else if ne.deleted {
				tombs_dropped += 1
			}
			prev_seq = cur_seq
			lt.advance(runs, nw)
		}

		if e0.deleted && !e0_emitted {
			tombs_dropped += 1
		}
	}

	if merged.len == 0 {
		if merged.cap > 0 {
			unsafe { merged.free() }
		}
		return LsmMergeOutput{
			entries:              []LsmEntry{}
			tombstones_preserved: tombs_preserved
			tombstones_dropped:   tombs_dropped
		}
	}
	if merged.len < merged.cap / 2 {
		mut shrunk := []LsmEntry{cap: merged.len}
		for i in 0 .. merged.len {
			shrunk << merged[i]
		}
		unsafe { merged.free() }
		return LsmMergeOutput{
			entries:              shrunk
			tombstones_preserved: tombs_preserved
			tombstones_dropped:   tombs_dropped
		}
	}

	return LsmMergeOutput{
		entries:              merged
		tombstones_preserved: tombs_preserved
		tombstones_dropped:   tombs_dropped
	}
}

fn encode_lsst_bytes(table_id u64, level u8, entries []LsmEntry, checksum codec.ChecksumPolicy) ![]u8 {
	mut total := lsm_header_bytes + 4
	for i in 0 .. entries.len {
		total += 17 + entries[i].key.len + entries[i].val.len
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
		return errors.new_literal(err_io_failed, .internal, 'lsst writer init failed')
	}
	has_crc := checksum == .crc32c
	flags := if has_crc { lsm_flag_crc32c } else { u8(0) }
	w.write_u8(sstable_magic[0])!
	w.write_u8(sstable_magic[1])!
	w.write_u8(sstable_magic[2])!
	w.write_u8(sstable_magic[3])!
	w.write_u16_le(sstable_format_version)!
	w.write_u8(flags)!
	w.write_u8(level)!
	w.write_u64_le(table_id)!
	w.write_u32_le(u32(entries.len))!
	hdr_crc := if has_crc { pages.crc32c(buf[0..20]) } else { u32(0) }
	w.write_u32_le(hdr_crc)!

	for i in 0 .. entries.len {
		e := &entries[i]
		w.write_u64_le(e.seq)!
		w.write_u8(if e.deleted { u8(1) } else { u8(0) })!
		w.write_u32_le(u32(e.key.len))!
		w.write_u32_le(u32(e.val.len))!
		w.write_bytes(e.key)!
		w.write_bytes(e.val)!
	}
	payload_crc := if has_crc { pages.crc32c(buf[0..total - 4]) } else { u32(0) }
	w.write_u32_le(payload_crc)!
	ok = true
	return buf
}

fn decode_lsst_bytes(raw []u8, checksum codec.ChecksumPolicy) !LsmRun {
	if raw.len < lsm_min_bytes {
		return errors.new_literal(err_corrupt_index, .corrupt, 'lsst file too short')
	}
	for i in 0 .. 4 {
		if raw[i] != sstable_magic[i] {
			return errors.new_literal(err_corrupt_index, .corrupt, 'lsst magic mismatch')
		}
	}
	ver := read_u16_le_at(raw, 4)!
	flags := raw[6]
	level := raw[7]
	if ver != sstable_format_version {
		return errors.new_literal(err_corrupt_index, .corrupt, 'unsupported lsst version')
	}
	has_crc := (flags & lsm_flag_crc32c) != 0
	if checksum == .crc32c && !has_crc {
		return errors.new_literal(err_corrupt_index, .corrupt, 'lsst missing required crc32c')
	}
	table_id := read_u64_le_at(raw, 8)!
	ecount := read_u32_le_at(raw, 16)!
	hdr_crc := read_u32_le_at(raw, 20)!
	if has_crc {
		expected_hdr := pages.crc32c(raw[0..20])
		if hdr_crc != expected_hdr {
			return errors.new_literal(err_corrupt_index, .corrupt, 'lsst header crc32c mismatch')
		}
		expected_payload := pages.crc32c(raw[0..raw.len - 4])
		got_payload := read_u32_le_at(raw, raw.len - 4)!
		if got_payload != expected_payload {
			return errors.new_literal(err_corrupt_index, .corrupt, 'lsst payload crc32c mismatch')
		}
	}

	mut pos := lsm_header_bytes
	payload_end := raw.len - 4
	if u64(ecount) > u64(max_int) || u64(ecount) * 17 > u64(raw.len - lsm_min_bytes) {
		return errors.new_literal(err_corrupt_index, .corrupt, 'lsst entry count exceeds file size')
	}
	mut entries := []LsmEntry{cap: int(ecount)}
	mut entries_ok := false
	defer {
		if !entries_ok {
			for j in 0 .. entries.len {
				entries[j].destroy()
			}
			if entries.cap > 0 {
				unsafe { entries.free() }
			}
		}
	}
	for i in 0 .. int(ecount) {
		if payload_end - pos < 17 {
			return errors.new_literal(err_corrupt_index, .corrupt, 'truncated lsst entry')
		}
		seq := read_u64_le_at(raw, pos)!
		pos += 8
		del_b := raw[pos]
		pos += 1
		if del_b > 1 {
			return errors.new_literal(err_corrupt_index, .corrupt, 'invalid lsst deleted flag')
		}
		klen := read_u32_le_at(raw, pos)!
		pos += 4
		vlen := read_u32_le_at(raw, pos)!
		pos += 4
		if klen == 0 {
			return errors.new_literal(err_corrupt_index, .corrupt, 'empty key in lsst')
		}
		if u64(klen) > u64(payload_end - pos) {
			return errors.new_literal(err_corrupt_index, .corrupt, 'truncated lsst key')
		}
		kview := raw[pos..pos + int(klen)]
		pos += int(klen)
		if u64(vlen) > u64(payload_end - pos) {
			return errors.new_literal(err_corrupt_index, .corrupt, 'truncated lsst val')
		}
		vview := raw[pos..pos + int(vlen)]
		pos += int(vlen)
		cur := LsmEntry{
			key:     clone_bytes(kview)
			seq:     seq
			deleted: del_b == 1
			val:     clone_bytes(vview)
		}
		if i > 0 && compare_lsm_entries_val(entries[i - 1], cur) >= 0 {
			mut mut_cur := cur
			mut_cur.destroy()
			return errors.new_literal(err_corrupt_index, .corrupt, 'lsst entries out of order')
		}
		entries << cur
	}
	if pos != payload_end {
		return errors.new_literal(err_corrupt_index, .corrupt, 'trailing bytes in lsst')
	}
	entries_ok = true
	min_k := if entries.len > 0 { clone_bytes(entries[0].key) } else { []u8{} }
	max_k := if entries.len > 0 { clone_bytes(entries[entries.len - 1].key) } else { []u8{} }
	return LsmRun{
		table_id:  table_id
		level:     level
		entries:   entries
		min_key:   min_k
		max_key:   max_k
		byte_size: u64(raw.len)
		checksum:  pages.crc32c(raw)
	}
}

fn alloc_tree_id_tag() u64 {
	ptr := unsafe { vcalloc(1) }
	if ptr == unsafe { nil } {
		return 0
	}
	return u64(ptr)
}

fn free_tree_id_tag(id u64) {
	if id != 0 {
		unsafe { free(voidptr(id)) }
	}
}

// open_lsm_dir opens or creates a directory-backed LsmTree persisting runs as LSST files
// coordinated via an atomic SMNF Manifest inside dir_path.
pub fn open_lsm_dir(dir_path string, cfg LsmConfig) !LsmTree {
	cfg.validate()!
	if dir_path == '' || cfg.durability == .memory_only {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid directory lsm config')
	}
	idx_ensure_dir(dir_path)!
	lock_path := join_path_owned(dir_path, 'lsm.lock')
	mut dir_lock := idx_acquire_dir_lock(lock_path) or {
		unsafe { lock_path.free() }
		return err
	}
	unsafe { lock_path.free() }

	mpath := join_path_owned(dir_path, 'MANIFEST')
	defer {
		unsafe { mpath.free() }
	}
	mut man := open_manifest_file(mpath, ManifestConfig{
		durability:             cfg.durability
		checksum:               cfg.checksum
		max_tables_per_version: lsm_max_manifest_tables
	}) or {
		dir_lock.release()
		return err
	}
	mut cur_ver := man.current() or {
		man.destroy()
		dir_lock.release()
		return err
	}
	defer {
		cur_ver.destroy()
	}

	mut runs := []LsmRun{cap: cur_ver.tables.len}
	mut max_seq := u64(0)
	for i in 0 .. cur_ver.tables.len {
		tref := &cur_ver.tables[i]
		fpath := sst_path_owned(dir_path, tref.table_id)
		raw := idx_read_entire_file(fpath) or {
			unsafe { fpath.free() }
			for j in 0 .. runs.len {
				runs[j].destroy()
			}
			unsafe { runs.free() }
			man.destroy()
			dir_lock.release()
			code := errors.code_of(err)
			errors.destroy_error(err)
			if code == err_not_found {
				return errors.new_literal(err_corrupt_index, .corrupt, 'missing sstable referenced by manifest')
			}
			return errors.new_literal(err_io_failed, .unavailable, 'failed to read sstable')
		}
		unsafe { fpath.free() }
		mut run := decode_lsst_bytes(raw, cfg.checksum) or {
			unsafe { raw.free() }
			for j in 0 .. runs.len {
				runs[j].destroy()
			}
			unsafe { runs.free() }
			man.destroy()
			dir_lock.release()
			return err
		}
		unsafe { raw.free() }
		if run.table_id != tref.table_id || run.level != tref.level
			|| run.byte_size != tref.byte_size || run.checksum != tref.checksum
			|| u64(run.entries.len) != tref.entry_count
			|| compare_bytes_lex(run.min_key, tref.min_key) != 0
			|| compare_bytes_lex(run.max_key, tref.max_key) != 0 {
			run.destroy()
			for j in 0 .. runs.len {
				runs[j].destroy()
			}
			unsafe { runs.free() }
			man.destroy()
			dir_lock.release()
			return errors.new_literal(err_corrupt_index, .corrupt, 'sstable metadata mismatch with manifest')
		}
		for j in 0 .. run.entries.len {
			if run.entries[j].seq > max_seq {
				max_seq = run.entries[j].seq
			}
		}
		runs << run
	}

	return LsmTree{
		cfg:           cfg
		initialized:   true
		tree_id:       alloc_tree_id_tag()
		is_dir:        true
		dir_path:      dir_path.clone()
		dir_lock:      dir_lock
		manifest:      man
		next_seq:      max_seq + 1
		next_table_id: cur_ver.next_table_id
		next_snap_id:  1
		memtable:      []LsmEntry{cap: cfg.memtable_max_entries}
		runs:          runs
		snapshots:     []LsmSnapshotState{cap: cfg.max_snapshots}
	}
}

// open_lsm_memory creates an in-memory LsmTree supporting fault injection and budgeted compaction.
pub fn open_lsm_memory(cfg LsmConfig) !LsmTree {
	cfg.validate()!
	man := open_manifest_memory(ManifestConfig{
		durability:             .memory_only
		checksum:               cfg.checksum
		max_tables_per_version: lsm_max_manifest_tables
	})!
	return LsmTree{
		cfg:           cfg
		initialized:   true
		tree_id:       alloc_tree_id_tag()
		is_dir:        false
		manifest:      man
		next_seq:      1
		next_table_id: 1
		next_snap_id:  1
		memtable:      []LsmEntry{cap: cfg.memtable_max_entries}
		snapshots:     []LsmSnapshotState{cap: cfg.max_snapshots}
	}
}

// set_fault installs a deterministic fault specification on l.
pub fn (mut l LsmTree) set_fault(spec pages.FaultSpec) ! {
	if !l.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'lsm tree is uninitialized')
	}
	spec.validate() or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid fault spec')
	}
	l.fault_active = true
	l.fault = spec
	l.write_ops = 0
	l.sync_ops = 0
}

fn (mut l LsmTree) check_io_fault(is_sync bool) ! {
	if !l.fault_active {
		return
	}
	if !is_sync && l.fault.kind in [.disk_full, .io_write_error, .torn_write] {
		l.write_ops += 1
		if l.write_ops >= l.fault.after_ops {
			if l.fault.lifetime == .one_shot {
				l.fault_active = false
			}
			return errors.new_literal(err_io_failed, .unavailable, 'injected lsm write fault')
		}
	}
	if is_sync && l.fault.kind == .io_sync_error {
		l.sync_ops += 1
		if l.sync_ops >= l.fault.after_ops {
			if l.fault.lifetime == .one_shot {
				l.fault_active = false
			}
			return errors.new_literal(err_io_failed, .unavailable, 'injected lsm sync fault')
		}
	}
}

fn (l &LsmTree) validate_open() ! {
	if !l.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'lsm tree is uninitialized')
	}
	if l.closed {
		return errors.new_literal(err_closed, .closed, 'lsm tree is closed')
	}
	if l.fenced {
		return errors.new_literal(err_io_failed, .unavailable, 'lsm tree is fenced after indeterminate manifest sync')
	}
}

fn (mut l LsmTree) write_entry(key []u8, value []u8, deleted bool) ! {
	l.validate_open()!
	if key.len == 0 || key.len > l.cfg.max_key_bytes || value.len > l.cfg.max_value_bytes {
		return errors.new_literal(err_invalid_key, .invalid_input, 'invalid key or value length')
	}
	entry_bytes := u64(key.len + value.len)
	if entry_bytes > l.cfg.memtable_max_bytes {
		return errors.new_literal(err_budget_exceeded, .limit_exceeded, 'entry exceeds memtable_max_bytes')
	}
	if l.memtable.len >= l.cfg.memtable_max_entries
		|| l.mem_bytes + entry_bytes > l.cfg.memtable_max_bytes {
		_ = l.flush_memtable()!
	}

	seq := l.next_seq
	l.next_seq += 1
	// Insert maintaining (key ASC, seq DESC)
	mut pos := 0
	for pos < l.memtable.len {
		kcmp := compare_bytes_lex(l.memtable[pos].key, key)
		if kcmp > 0 || (kcmp == 0 && l.memtable[pos].seq < seq) {
			break
		}
		pos += 1
	}
	l.memtable.insert(pos, LsmEntry{
		key:     clone_bytes(key)
		seq:     seq
		deleted: deleted
		val:     clone_bytes(value)
	})
	l.mem_bytes += entry_bytes
}

// put writes key -> value at a new monotonic sequence number.
pub fn (mut l LsmTree) put(key []u8, value []u8) ! {
	l.write_entry(key, value, false)!
}

// delete writes an explicit tombstone for key at a new monotonic sequence number.
pub fn (mut l LsmTree) delete(key []u8) ! {
	l.write_entry(key, []u8{}, true)!
}

fn lookup_in_sorted_entries(entries []LsmEntry, key []u8, max_seq u64) (bool, LsmEntry) {
	mut lo := 0
	mut hi := entries.len
	for lo < hi {
		mid := lo + (hi - lo) / 2
		cmp := compare_bytes_lex(entries[mid].key, key)
		if cmp < 0 {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	mut idx := lo
	for idx < entries.len && compare_bytes_lex(entries[idx].key, key) == 0 {
		if entries[idx].seq <= max_seq {
			return true, entries[idx]
		}
		idx += 1
	}
	return false, LsmEntry{}
}

fn (l &LsmTree) get_with_max_seq(key []u8, max_seq u64) !LookupResult {
	mut best_found := false
	mut best_seq := u64(0)
	mut best_deleted := false
	mut best_val := []u8{}

	if l.memtable.len > 0 {
		found, entry := lookup_in_sorted_entries(l.memtable, key, max_seq)
		if found {
			best_found = true
			best_seq = entry.seq
			best_deleted = entry.deleted
			best_val = entry.val
		}
	}

	for i := l.runs.len - 1; i >= 0; i-- {
		run := &l.runs[i]
		if run.entries.len == 0 {
			continue
		}
		if compare_bytes_lex(key, run.min_key) < 0 || compare_bytes_lex(key, run.max_key) > 0 {
			continue
		}
		found, entry := lookup_in_sorted_entries(run.entries, key, max_seq)
		if found && (!best_found || entry.seq > best_seq) {
			best_found = true
			best_seq = entry.seq
			best_deleted = entry.deleted
			best_val = entry.val
		}
	}

	if !best_found || best_deleted {
		return LookupResult{
			found:       false
			initialized: true
		}
	}
	return LookupResult{
		found:       true
		val:         clone_bytes(best_val)
		initialized: true
	}
}

// get reads the latest visible state of key across memtable and flushed runs.
pub fn (mut l LsmTree) get(key []u8) !LookupResult {
	l.validate_open()!
	if key.len == 0 || key.len > l.cfg.max_key_bytes {
		return errors.new_literal(err_invalid_key, .invalid_input, 'invalid key length')
	}
	return l.get_with_max_seq(key, u64(0xffffffffffffffff))
}

fn build_manifest_tables_from_runs(runs []LsmRun) []TableRef {
	mut tables := []TableRef{cap: runs.len}
	for i in 0 .. runs.len {
		r := &runs[i]
		tables << TableRef{
			table_id:    r.table_id
			level:       r.level
			min_key:     clone_bytes(r.min_key)
			max_key:     clone_bytes(r.max_key)
			entry_count: u64(r.entries.len)
			byte_size:   r.byte_size
			checksum:    r.checksum
		}
	}
	return tables
}

// flush_memtable freezes the active memtable into a sorted CRC32C-verified immutable run
// and publishes the updated Manifest version (forcing run durability before Manifest switch).
pub fn (mut l LsmTree) flush_memtable() !u64 {
	l.validate_open()!
	if l.memtable.len == 0 {
		return u64(0)
	}
	tid := l.next_table_id
	raw := encode_lsst_bytes(tid, 0, l.memtable, l.cfg.checksum)!
	defer {
		unsafe { raw.free() }
	}
	l.check_io_fault(false)!
	l.check_io_fault(true)!

	min_k := clone_bytes(l.memtable[0].key)
	max_k := clone_bytes(l.memtable[l.memtable.len - 1].key)
	mut new_run := LsmRun{
		table_id:  tid
		level:     0
		entries:   l.memtable
		min_key:   min_k
		max_key:   max_k
		byte_size: u64(raw.len)
		checksum:  pages.crc32c(raw)
	}

	if l.is_dir {
		fpath := sst_path_owned(l.dir_path, tid)
		defer {
			unsafe { fpath.free() }
		}
		idx_write_new_file_sync(fpath, raw, l.cfg.durability) or {
			new_run.entries = []LsmEntry{}
			if new_run.min_key.cap > 0 {
				unsafe { new_run.min_key.free() }
			}
			if new_run.max_key.cap > 0 {
				unsafe { new_run.max_key.free() }
			}
			return err
		}
	}

	mut all_runs := []LsmRun{cap: l.runs.len + 1}
	for i in 0 .. l.runs.len {
		all_runs << l.runs[i]
	}
	all_runs << new_run

	mut tables := build_manifest_tables_from_runs(all_runs)
	mut valid_ids := []u64{cap: all_runs.len}
	for i in 0 .. all_runs.len {
		valid_ids << all_runs[i].table_id
	}
	mut new_ver := ManifestVersion{
		version:       l.manifest.current_version() + 1
		next_table_id: tid + 1
		tables:        tables
	}
	l.manifest.publish(&new_ver, valid_ids) or {
		new_ver.destroy()
		unsafe {
			valid_ids.free()
			all_runs.free()
		}
		if new_run.min_key.cap > 0 {
			unsafe { new_run.min_key.free() }
		}
		if new_run.max_key.cap > 0 {
			unsafe { new_run.max_key.free() }
		}
		if l.manifest.last_publish_indeterminate {
			l.fenced = true
		} else if l.is_dir {
			fpath := sst_path_owned(l.dir_path, tid)
			idx_remove_file(fpath)
			unsafe { fpath.free() }
		}
		return err
	}
	new_ver.destroy()
	unsafe { valid_ids.free() }
	if l.runs.cap > 0 {
		unsafe { l.runs.free() }
	}
	l.runs = all_runs
	l.memtable = []LsmEntry{cap: l.cfg.memtable_max_entries}
	l.mem_bytes = 0
	l.next_table_id = tid + 1
	return tid
}

// snapshot pins the current sequence watermark against compaction reclamation.
pub fn (mut l LsmTree) snapshot() !LsmSnapshot {
	l.validate_open()!
	if l.snapshots.len >= l.cfg.max_snapshots {
		return errors.new_literal(err_budget_exceeded, .limit_exceeded, 'max_snapshots exceeded')
	}
	seq := l.next_seq - 1
	sid := l.next_snap_id
	l.next_snap_id += 1
	l.snapshots << LsmSnapshotState{
		snap_id: sid
		seq:     seq
	}
	return LsmSnapshot{
		tree_id: l.tree_id
		snap_id: sid
		seq_val: seq
		valid:   true
	}
}

// release_snapshot unpins snap idempotently, rejecting cross-tree snapshots.
pub fn (mut l LsmTree) release_snapshot(mut snap LsmSnapshot) ! {
	l.validate_open()!
	if !snap.valid {
		if snap.tree_id != 0 && snap.tree_id != l.tree_id {
			return errors.new_literal(err_not_found, .not_found, 'cross-tree snapshot')
		}
		return
	}
	if snap.tree_id != l.tree_id {
		return errors.new_literal(err_not_found, .not_found, 'cross-tree snapshot')
	}
	for i in 0 .. l.snapshots.len {
		if l.snapshots[i].snap_id == snap.snap_id {
			l.snapshots.delete(i)
			snap = LsmSnapshot{}
			return
		}
	}
	return errors.new_literal(err_not_found, .not_found, 'snapshot not found')
}

// get_at reads key as of the pinned snapshot snap.
pub fn (mut l LsmTree) get_at(snap LsmSnapshot, key []u8) !LookupResult {
	l.validate_open()!
	if !snap.valid || snap.tree_id != l.tree_id {
		return errors.new_literal(err_not_found, .not_found, 'invalid or cross-tree snapshot')
	}
	mut found_snap := false
	for i in 0 .. l.snapshots.len {
		if l.snapshots[i].snap_id == snap.snap_id {
			found_snap = true
			break
		}
	}
	if !found_snap {
		return errors.new_literal(err_not_found, .not_found, 'snapshot already released')
	}
	if key.len == 0 || key.len > l.cfg.max_key_bytes {
		return errors.new_literal(err_invalid_key, .invalid_input, 'invalid key length')
	}
	return l.get_with_max_seq(key, snap.seq_val)
}

// compact merges runs within budget while preserving tombstones needed by active snapshots or deeper levels.
pub fn (mut l LsmTree) compact(budget resources.Limit) !CompactionReport {
	l.validate_open()!
	budget.validate() or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid compaction budget')
	}
	if l.runs.len < 2 {
		return CompactionReport{}
	}

	mut total_bytes := u64(0)
	mut total_entries := 0
	mut max_level := u8(0)
	for i in 0 .. l.runs.len {
		total_bytes += l.runs[i].byte_size
		if l.runs[i].entries.len > max_int - total_entries {
			return errors.new_literal(err_budget_exceeded, .limit_exceeded, 'compaction entry count overflow')
		}
		total_entries += l.runs[i].entries.len
		if l.runs[i].level > max_level {
			max_level = l.runs[i].level
		}
	}
	if budget.kind() == .finite && total_bytes > budget.value() {
		return errors.new_literal(err_budget_exceeded, .limit_exceeded, 'compaction budget exceeded')
	}

	mut merge_out := merge_lsm_runs(l.runs, total_entries, l.snapshots)
	tombs_preserved := merge_out.tombstones_preserved
	tombs_dropped := merge_out.tombstones_dropped

	runs_merged := l.runs.len
	target_level := if int(max_level) + 1 < l.cfg.max_levels {
		u8(int(max_level) + 1)
	} else {
		u8(l.cfg.max_levels - 1)
	}

	if merge_out.entries.len == 0 {
		merge_out.destroy_entries()
		mut new_ver := ManifestVersion{
			version:       l.manifest.current_version() + 1
			next_table_id: l.next_table_id
			tables:        []TableRef{}
		}
		l.manifest.publish(&new_ver, []u64{}) or {
			new_ver.destroy()
			if l.manifest.last_publish_indeterminate {
				l.fenced = true
			}
			return err
		}
		new_ver.destroy()
		if l.is_dir {
			for i in 0 .. l.runs.len {
				old_p := sst_path_owned(l.dir_path, l.runs[i].table_id)
				idx_remove_file(old_p)
				unsafe { old_p.free() }
			}
		}
		for i in 0 .. l.runs.len {
			l.runs[i].destroy()
		}
		if l.runs.cap > 0 {
			unsafe { l.runs.free() }
		}
		l.runs = []LsmRun{}
		return CompactionReport{
			runs_merged:          runs_merged
			bytes_read:           total_bytes
			bytes_written:        0
			tombstones_preserved: tombs_preserved
			tombstones_dropped:   tombs_dropped
		}
	}

	new_tid := l.next_table_id
	raw := encode_lsst_bytes(new_tid, target_level, merge_out.entries, l.cfg.checksum) or {
		merge_out.destroy_entries()
		return err
	}
	defer {
		unsafe { raw.free() }
	}
	l.check_io_fault(false) or {
		merge_out.destroy_entries()
		return err
	}

	if l.is_dir {
		fpath := sst_path_owned(l.dir_path, new_tid)
		defer {
			unsafe { fpath.free() }
		}
		idx_write_new_file_sync(fpath, raw, l.cfg.durability) or {
			merge_out.destroy_entries()
			return err
		}
	}

	min_k := clone_bytes(merge_out.entries[0].key)
	max_k := clone_bytes(merge_out.entries[merge_out.entries.len - 1].key)
	mut new_run := LsmRun{
		table_id:  new_tid
		level:     target_level
		entries:   merge_out.entries
		min_key:   min_k
		max_key:   max_k
		byte_size: u64(raw.len)
		checksum:  pages.crc32c(raw)
	}
	mut new_runs := []LsmRun{cap: 1}
	new_runs << new_run

	mut tables := build_manifest_tables_from_runs(new_runs)
	valid_ids := [new_tid]
	mut new_ver := ManifestVersion{
		version:       l.manifest.current_version() + 1
		next_table_id: new_tid + 1
		tables:        tables
	}
	l.manifest.publish(&new_ver, valid_ids) or {
		new_ver.destroy()
		unsafe { valid_ids.free() }
		new_runs[0].destroy()
		unsafe { new_runs.free() }
		if l.manifest.last_publish_indeterminate {
			l.fenced = true
		} else if l.is_dir {
			fpath := sst_path_owned(l.dir_path, new_tid)
			idx_remove_file(fpath)
			unsafe { fpath.free() }
		}
		return err
	}
	new_ver.destroy()
	unsafe { valid_ids.free() }

	if l.is_dir {
		for i in 0 .. l.runs.len {
			old_p := sst_path_owned(l.dir_path, l.runs[i].table_id)
			idx_remove_file(old_p)
			unsafe { old_p.free() }
		}
	}
	for i in 0 .. l.runs.len {
		l.runs[i].destroy()
	}
	if l.runs.cap > 0 {
		unsafe { l.runs.free() }
	}
	l.runs = new_runs
	l.next_table_id = new_tid + 1

	return CompactionReport{
		runs_merged:          runs_merged
		bytes_read:           total_bytes
		bytes_written:        u64(raw.len)
		tombstones_preserved: tombs_preserved
		tombstones_dropped:   tombs_dropped
	}
}

// close flushes/closes backing manifest/run descriptors idempotently.
pub fn (mut l LsmTree) close() ! {
	if !l.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'lsm tree is uninitialized')
	}
	if l.closed {
		return
	}
	l.closed = true
	l.dir_lock.release()
	if l.manifest.initialized {
		l.manifest.close()!
	}
}

// destroy frees all memtable, run, manifest, and snapshot storage idempotently under -gc none.
pub fn (mut l LsmTree) destroy() {
	if !l.initialized {
		return
	}
	l.closed = true
	l.initialized = false
	l.dir_lock.release()
	free_tree_id_tag(l.tree_id)
	l.tree_id = 0
	for i in 0 .. l.memtable.len {
		l.memtable[i].destroy()
	}
	if l.memtable.cap > 0 {
		unsafe { l.memtable.free() }
	}
	l.memtable = []LsmEntry{}
	for i in 0 .. l.runs.len {
		l.runs[i].destroy()
	}
	if l.runs.cap > 0 {
		unsafe { l.runs.free() }
	}
	l.runs = []LsmRun{}
	if l.snapshots.cap > 0 {
		unsafe { l.snapshots.free() }
	}
	l.snapshots = []LsmSnapshotState{}
	l.manifest.destroy()
	if l.dir_path != '' {
		unsafe { l.dir_path.free() }
		l.dir_path = ''
	}
}
