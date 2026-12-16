module index

import base.errors
import base.resources
import codec
import storage.pages

const lsm_header_bytes = 24
const lsm_min_bytes = 28
const lsm_flag_crc32c = u8(0x01)
const lsm_flag_bloom = u8(0x02)
const lsm_max_manifest_tables = 4096

struct LsmBloomFilter {
mut:
	words      []u64
	num_blocks int
	k          u8
}

fn (mut b LsmBloomFilter) destroy() {
	if b.words.cap > 0 {
		unsafe { b.words.free() }
	}
	b.words = []u64{}
	b.num_blocks = 0
	b.k = 0
}

@[inline]
fn lsm_splitmix64(x u64) u64 {
	mut z := x + u64(0x9e3779b97f4a7c15)
	z = (z ^ (z >> 30)) * u64(0xbf58476d1ce4e5b9)
	z = (z ^ (z >> 27)) * u64(0x94d049bb133111eb)
	return z ^ (z >> 31)
}

@[inline]
fn lsm_bloom_hash_key(key []u8) (u64, u64) {
	mut h := u64(0xcbf29ce484222325) ^ (u64(key.len) * u64(0x9e3779b97f4a7c15))
	mut i := 0
	for key.len - i >= 8 {
		v := u64(key[i]) | (u64(key[i + 1]) << 8) | (u64(key[i + 2]) << 16) | (u64(key[i + 3]) << 24) | (u64(key[i + 4]) << 32) | (u64(key[i + 5]) << 40) | (u64(key[i + 6]) << 48) | (u64(key[i + 7]) << 56)
		h ^= v
		h *= u64(0x100000001b3)
		h ^= h >> 33
		i += 8
	}
	for i < key.len {
		h ^= u64(key[i])
		h *= u64(0x100000001b3)
		i += 1
	}
	h1 := lsm_splitmix64(h)
	h2 := lsm_splitmix64(h1 ^ u64(0x517cc1b727220a95))
	return h1, h2
}

@[inline]
fn (mut b LsmBloomFilter) add_hashed(h1 u64, h2 u64) {
	if b.num_blocks <= 0 {
		return
	}
	blk := int(((h1 >> 32) * u64(b.num_blocks)) >> 32)
	base := blk * 8
	mut s := h2
	for _ in 0 .. int(b.k) {
		bit := int(s >> 55)
		b.words[base + (bit >> 6)] |= u64(1) << u64(bit & 63)
		s = s * u64(0x9e3779b97f4a7c15) + u64(0x517cc1b727220a95)
	}
}

@[inline]
fn (b &LsmBloomFilter) may_contain_hashed(h1 u64, h2 u64) bool {
	if b.num_blocks <= 0 || b.k == 0 || b.words.len < b.num_blocks * 8 {
		return true
	}
	blk := int(((h1 >> 32) * u64(b.num_blocks)) >> 32)
	base := blk * 8
	mut s := h2
	for _ in 0 .. int(b.k) {
		bit := int(s >> 55)
		if (b.words[base + (bit >> 6)] & (u64(1) << u64(bit & 63))) == 0 {
			return false
		}
		s = s * u64(0x9e3779b97f4a7c15) + u64(0x517cc1b727220a95)
	}
	return true
}

fn build_lsm_bloom(entries []LsmEntry, cfg LsmConfig) !LsmBloomFilter {
	if cfg.bloom_policy != .blocked_64b || entries.len == 0 {
		return LsmBloomFilter{}
	}
	mut distinct := 1
	for i in 1 .. entries.len {
		if !pages.equal_bytes(entries[i - 1].key, entries[i].key) {
			distinct += 1
		}
	}
	bits_u64 := u64(distinct) * u64(cfg.bloom_bits_per_key)
	eff_bits := if bits_u64 < 512 { u64(512) } else { bits_u64 }
	num_blocks_u64 := (eff_bits + 511) / 512
	if num_blocks_u64 == 0 || num_blocks_u64 > u64(max_int) / 64 {
		return errors.new_literal(err_budget_exceeded, .limit_exceeded, 'bloom filter size overflow')
	}
	num_blocks := int(num_blocks_u64)
	mut k := (cfg.bloom_bits_per_key * 693 + 500) / 1000
	if k < 1 {
		k = 1
	}
	if k > 16 {
		k = 16
	}
	mut bloom := LsmBloomFilter{
		words:      []u64{len: num_blocks * 8, cap: num_blocks * 8}
		num_blocks: num_blocks
		k:          u8(k)
	}
	for i in 0 .. entries.len {
		if i > 0 && pages.equal_bytes(entries[i - 1].key, entries[i].key) {
			continue
		}
		h1, h2 := lsm_bloom_hash_key(entries[i].key)
		bloom.add_hashed(h1, h2)
	}
	return bloom
}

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
	min_seq   u64
	max_seq   u64
	byte_size u64
	checksum  u32
	bloom     LsmBloomFilter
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
	r.bloom.destroy()
	r.entries = []LsmEntry{}
	r.min_key = []u8{}
	r.max_key = []u8{}
	r.min_seq = 0
	r.max_seq = 0
}

fn compute_entry_seq_bounds(entries []LsmEntry) (u64, u64) {
	if entries.len == 0 {
		return u64(0), u64(0)
	}
	mut min_s := entries[0].seq
	mut max_s := entries[0].seq
	for i in 1 .. entries.len {
		s := entries[i].seq
		if s < min_s {
			min_s = s
		}
		if s > max_s {
			max_s = s
		}
	}
	return min_s, max_s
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

fn lsm_cursor_less_indexed(runs []LsmRun, selected []int, pos []int, a int, b int) bool {
	ra := &runs[selected[a]]
	rb := &runs[selected[b]]
	a_done := pos[a] >= ra.entries.len
	b_done := pos[b] >= rb.entries.len
	if a_done {
		return false
	}
	if b_done {
		return true
	}
	cmp := compare_lsm_entry_ptrs(&ra.entries[pos[a]], &rb.entries[pos[b]])
	if cmp != 0 {
		return cmp < 0
	}
	// Tie-breaker for equal (key, seq): newer run (higher index in table_id-sorted selected) precedes older.
	return a > b
}

fn new_lsm_loser_tree_indexed(runs []LsmRun, selected []int) LsmLoserTree {
	k := selected.len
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
		if lsm_cursor_less_indexed(runs, selected, pos, left, right) {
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

fn (mut t LsmLoserTree) advance_indexed(runs []LsmRun, selected []int, slot int) {
	t.pos[slot] += 1
	mut winner := slot
	mut p := (slot + t.k) / 2
	for p > 0 {
		loser := t.tree[p]
		if lsm_cursor_less_indexed(runs, selected, t.pos, loser, winner) {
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

fn has_older_outside_run(runs []LsmRun, other_indices []int, key []u8, seq u64) bool {
	for idx in other_indices {
		u := &runs[idx]
		if u.entries.len == 0 || u.min_seq >= seq {
			continue
		}
		if compare_bytes_lex(key, u.min_key) >= 0 && compare_bytes_lex(key, u.max_key) <= 0 {
			return true
		}
	}
	return false
}

fn merge_lsm_runs_indexed(runs []LsmRun, selected []int, other_overlap []int, total_entries int, snaps []LsmSnapshotState) LsmMergeOutput {
	if total_entries == 0 || selected.len == 0 {
		return LsmMergeOutput{}
	}
	mut pins := prepare_sorted_snapshot_pins(snaps)
	defer {
		pins.destroy()
	}
	mut lt := new_lsm_loser_tree_indexed(runs, selected)
	defer {
		lt.destroy()
	}

	mut merged := []LsmEntry{cap: total_entries}
	mut tombs_preserved := u64(0)
	mut tombs_dropped := u64(0)

	for {
		w := lt.tree[0]
		w_run := &runs[selected[w]]
		if lt.pos[w] >= w_run.entries.len {
			break
		}
		e0_idx := lt.pos[w]
		e0 := &w_run.entries[e0_idx]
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
		} else if other_overlap.len > 0 && has_older_outside_run(runs, other_overlap, group_key, e0.seq) {
			// Preserve tombstone: an uncompacted run with older sequences overlaps this key.
			merged << LsmEntry{
				key:     clone_bytes(e0.key)
				seq:     e0.seq
				deleted: true
				val:     clone_bytes(e0.val)
			}
			tombs_preserved += 1
			e0_emitted = true
		}
		lt.advance_indexed(runs, selected, w)

		for {
			nw := lt.tree[0]
			nw_run := &runs[selected[nw]]
			if lt.pos[nw] >= nw_run.entries.len {
				break
			}
			ne_idx := lt.pos[nw]
			ne := &nw_run.entries[ne_idx]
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
			lt.advance_indexed(runs, selected, nw)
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

fn encode_lsst_bytes_with_bloom(table_id u64, level u8, entries []LsmEntry, bloom &LsmBloomFilter, checksum codec.ChecksumPolicy) ![]u8 {
	has_bloom := bloom.num_blocks > 0
	mut total := u64(lsm_header_bytes + 4)
	for i in 0 .. entries.len {
		add := u64(17) + u64(entries[i].key.len) + u64(entries[i].val.len)
		if add > u64(max_int) - total {
			return errors.new_literal(err_budget_exceeded, .limit_exceeded, 'lsst size overflow')
		}
		total += add
	}
	if has_bloom {
		bloom_bytes := u64(8) + u64(bloom.num_blocks) * 64 + u64(4)
		if bloom_bytes > u64(max_int) - total {
			return errors.new_literal(err_budget_exceeded, .limit_exceeded, 'lsst bloom size overflow')
		}
		total += bloom_bytes
	}
	total_i := int(total)
	mut buf := []u8{len: total_i, cap: total_i}
	mut ok := false
	defer {
		if !ok {
			unsafe { buf.free() }
		}
	}
	mut w := codec.Writer{}
	w = codec.new_writer_into(mut buf, .little, index_codec_limits(total + 64)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_io_failed, .internal, 'lsst writer init failed')
	}
	has_crc := checksum == .crc32c
	mut flags := if has_crc { lsm_flag_crc32c } else { u8(0) }
	fmt_ver := if has_bloom {
		flags |= lsm_flag_bloom
		sstable_format_version_v2
	} else {
		sstable_format_version
	}
	w.write_u8(sstable_magic[0])!
	w.write_u8(sstable_magic[1])!
	w.write_u8(sstable_magic[2])!
	w.write_u8(sstable_magic[3])!
	w.write_u16_le(fmt_ver)!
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
	if has_bloom {
		bloom_crc_pos := total_i - 8
		bloom_start := bloom_crc_pos - (8 + bloom.num_blocks * 64)
		w.write_u8(bloom.k)!
		w.write_u8(0)!
		w.write_u8(0)!
		w.write_u8(0)!
		w.write_u32_le(u32(bloom.num_blocks))!
		for i in 0 .. bloom.num_blocks * 8 {
			w.write_u64_le(bloom.words[i])!
		}
		bloom_crc := pages.crc32c(buf[bloom_start..bloom_crc_pos])
		w.write_u32_le(bloom_crc)!
	}
	payload_crc := if has_crc { pages.crc32c(buf[0..total_i - 4]) } else { u32(0) }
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
	if ver == sstable_format_version {
		if (flags & ~lsm_flag_crc32c) != 0 {
			return errors.new_literal(err_corrupt_index, .corrupt, 'unsupported lsst v1 flags')
		}
	} else if ver == sstable_format_version_v2 {
		if (flags & ~(lsm_flag_crc32c | lsm_flag_bloom)) != 0 {
			return errors.new_literal(err_corrupt_index, .corrupt, 'unsupported lsst v2 flags')
		}
		if (flags & lsm_flag_bloom) == 0 {
			return errors.new_literal(err_corrupt_index, .corrupt, 'lsst v2 missing required bloom flag')
		}
	} else {
		return errors.new_literal(err_corrupt_index, .corrupt, 'unsupported lsst version')
	}
	has_crc := (flags & lsm_flag_crc32c) != 0
	has_bloom := ver == sstable_format_version_v2 && (flags & lsm_flag_bloom) != 0
	if checksum == .crc32c && !has_crc {
		return errors.new_literal(err_corrupt_index, .corrupt, 'lsst missing required crc32c')
	}
	table_id := read_u64_le_at(raw, 8)!
	ecount := read_u32_le_at(raw, 16)!
	hdr_crc := read_u32_le_at(raw, 20)!
	if table_id == 0 || ecount == 0 {
		return errors.new_literal(err_corrupt_index, .corrupt, 'lsst table_id and entry_count must be positive')
	}
	got_payload := read_u32_le_at(raw, raw.len - 4)!
	if has_crc {
		expected_hdr := pages.crc32c(raw[0..20])
		if hdr_crc != expected_hdr {
			return errors.new_literal(err_corrupt_index, .corrupt, 'lsst header crc32c mismatch')
		}
		expected_payload := pages.crc32c(raw[0..raw.len - 4])
		if got_payload != expected_payload {
			return errors.new_literal(err_corrupt_index, .corrupt, 'lsst payload crc32c mismatch')
		}
	} else if hdr_crc != 0 || got_payload != 0 {
		return errors.new_literal(err_corrupt_index, .corrupt, 'unexpected non-zero lsst crc')
	}

	mut pos := lsm_header_bytes
	payload_end := raw.len - 4
	if u64(ecount) > u64(max_int) || u64(ecount) * 17 > u64(raw.len - lsm_min_bytes) {
		return errors.new_literal(err_corrupt_index, .corrupt, 'lsst entry count exceeds file size')
	}
	mut entries := []LsmEntry{cap: int(ecount)}
	mut bloom_words := []u64{}
	mut bloom_nb := 0
	mut bloom_k := u8(0)
	mut entries_ok := false
	defer {
		if !entries_ok {
			for j in 0 .. entries.len {
				entries[j].destroy()
			}
			if entries.cap > 0 {
				unsafe { entries.free() }
			}
			if bloom_words.cap > 0 {
				unsafe { bloom_words.free() }
			}
		}
	}
	for i in 0 .. int(ecount) {
		if payload_end - pos < 17 {
			return errors.new_literal(err_corrupt_index, .corrupt, 'truncated lsst entry')
		}
		seq := read_u64_le_at(raw, pos)!
		pos += 8
		if seq == 0 || seq == max_u64 {
			return errors.new_literal(err_corrupt_index, .corrupt, 'invalid lsst entry sequence number')
		}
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
	if has_bloom {
		if payload_end - pos < 12 {
			return errors.new_literal(err_corrupt_index, .corrupt, 'truncated lsst v2 bloom header')
		}
		bloom_start := pos
		bk := raw[pos]
		if bk == 0 || bk > 16 || raw[pos + 1] != 0 || raw[pos + 2] != 0 || raw[pos + 3] != 0 {
			return errors.new_literal(err_corrupt_index, .corrupt, 'corrupt lsst v2 bloom header')
		}
		nb := read_u32_le_at(raw, pos + 4)!
		if nb == 0 || u64(nb) > u64(max_int) / 64 {
			return errors.new_literal(err_corrupt_index, .corrupt, 'invalid lsst v2 bloom block count')
		}
		words_bytes := u64(nb) * 64
		if u64(payload_end - (pos + 8)) != words_bytes + 4 {
			return errors.new_literal(err_corrupt_index, .corrupt, 'lsst v2 bloom length mismatch')
		}
		bloom_crc_pos := pos + 8 + int(words_bytes)
		got_bloom_crc := read_u32_le_at(raw, bloom_crc_pos)!
		exp_bloom_crc := pages.crc32c(raw[bloom_start..bloom_crc_pos])
		if got_bloom_crc != exp_bloom_crc {
			return errors.new_literal(err_corrupt_index, .corrupt, 'lsst v2 bloom crc32c mismatch')
		}
		bloom_words = []u64{len: int(nb) * 8, cap: int(nb) * 8}
		bloom_nb = int(nb)
		bloom_k = bk
		mut wpos := pos + 8
		for wi in 0 .. int(nb) * 8 {
			bloom_words[wi] = read_u64_le_at(raw, wpos)!
			wpos += 8
		}
		// Semantic consistency check: verify every distinct key (live or tombstone) is present in Bloom.
		check_bloom := LsmBloomFilter{
			words:      bloom_words
			num_blocks: bloom_nb
			k:          bloom_k
		}
		for ei in 0 .. entries.len {
			if ei > 0 && pages.equal_bytes(entries[ei - 1].key, entries[ei].key) {
				continue
			}
			h1, h2 := lsm_bloom_hash_key(entries[ei].key)
			if !check_bloom.may_contain_hashed(h1, h2) {
				return errors.new_literal(err_corrupt_index, .corrupt, 'lsst v2 bloom filter omits stored key')
			}
		}
		pos = bloom_crc_pos + 4
	}
	if pos != payload_end {
		return errors.new_literal(err_corrupt_index, .corrupt, 'trailing bytes in lsst')
	}
	entries_ok = true
	min_k := if entries.len > 0 { clone_bytes(entries[0].key) } else { []u8{} }
	max_k := if entries.len > 0 { clone_bytes(entries[entries.len - 1].key) } else { []u8{} }
	min_s, max_s := compute_entry_seq_bounds(entries)
	return LsmRun{
		table_id:  table_id
		level:     level
		entries:   entries
		min_key:   min_k
		max_key:   max_k
		min_seq:   min_s
		max_seq:   max_s
		byte_size: u64(raw.len)
		checksum:  pages.crc32c(raw)
		bloom:     LsmBloomFilter{
			words:      bloom_words
			num_blocks: bloom_nb
			k:          bloom_k
		}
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

	mut live_ids := []u64{cap: runs.len}
	for i in 0 .. runs.len {
		live_ids << runs[i].table_id
	}
	idx_sweep_orphan_ssts(dir_path, live_ids)
	if live_ids.cap > 0 {
		unsafe { live_ids.free() }
	}

	mut tree := LsmTree{
		cfg:            cfg
		initialized:    true
		tree_id:        alloc_tree_id_tag()
		is_dir:         true
		dir_path:       dir_path.clone()
		dir_lock:       dir_lock
		manifest:       man
		next_seq:       max_seq + 1
		next_table_id:  cur_ver.next_table_id
		next_snap_id:   1
		memtable:       []LsmEntry{cap: cfg.memtable_max_entries}
		runs:           runs
		level_starts:   []int{len: cfg.max_levels, cap: cfg.max_levels}
		level_ends:     []int{len: cfg.max_levels, cap: cfg.max_levels}
		level_disjoint: []bool{len: cfg.max_levels, cap: cfg.max_levels}
		snapshots:      []LsmSnapshotState{cap: cfg.max_snapshots}
	}
	tree.rebuild_level_index()
	return tree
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
		cfg:            cfg
		initialized:    true
		tree_id:        alloc_tree_id_tag()
		is_dir:         false
		manifest:       man
		next_seq:       1
		next_table_id:  1
		next_snap_id:   1
		memtable:       []LsmEntry{cap: cfg.memtable_max_entries}
		level_starts:   []int{len: cfg.max_levels, cap: cfg.max_levels}
		level_ends:     []int{len: cfg.max_levels, cap: cfg.max_levels}
		level_disjoint: []bool{len: cfg.max_levels, cap: cfg.max_levels}
		snapshots:      []LsmSnapshotState{cap: cfg.max_snapshots}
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
	if l.next_seq == max_u64 {
		return errors.new_literal(err_budget_exceeded, .limit_exceeded, 'lsm sequence overflow')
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

fn run_level_clamped(level u8, max_levels int) int {
	lv := int(level)
	if lv < max_levels {
		return lv
	}
	return max_levels - 1
}

fn run_order_before(a &LsmRun, b &LsmRun, max_levels int) bool {
	la := run_level_clamped(a.level, max_levels)
	lb := run_level_clamped(b.level, max_levels)
	if la != lb {
		return la < lb
	}
	if la == 0 {
		return a.table_id < b.table_id
	}
	cmp := compare_bytes_lex(a.min_key, b.min_key)
	if cmp != 0 {
		return cmp < 0
	}
	return a.table_id < b.table_id
}

fn (mut l LsmTree) rebuild_level_index() {
	n := l.runs.len
	// In-place insertion sort moves LsmRun structs without cloning or freeing owned slices.
	for i in 1 .. n {
		cur := l.runs[i]
		mut j := i - 1
		for j >= 0 && run_order_before(&cur, &l.runs[j], l.cfg.max_levels) {
			l.runs[j + 1] = l.runs[j]
			j -= 1
		}
		l.runs[j + 1] = cur
	}
	for lv in 0 .. l.cfg.max_levels {
		l.level_starts[lv] = 0
		l.level_ends[lv] = 0
		l.level_disjoint[lv] = false
	}
	mut pos := 0
	for lv in 0 .. l.cfg.max_levels {
		start := pos
		for pos < n && run_level_clamped(l.runs[pos].level, l.cfg.max_levels) == lv {
			pos += 1
		}
		l.level_starts[lv] = start
		l.level_ends[lv] = pos
		if lv >= 1 {
			mut disjoint := true
			for k := start + 1; k < pos; k++ {
				if l.runs[k - 1].entries.len == 0 || l.runs[k].entries.len == 0
					|| compare_bytes_lex(l.runs[k - 1].max_key, l.runs[k].min_key) >= 0 {
					disjoint = false
					break
				}
			}
			l.level_disjoint[lv] = disjoint
		}
	}
}

fn find_run_in_disjoint_level(runs []LsmRun, start int, end int, key []u8) int {
	mut lo := start
	mut hi := end
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if compare_bytes_lex(runs[mid].max_key, key) < 0 {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	if lo < end && compare_bytes_lex(key, runs[lo].min_key) >= 0
		&& compare_bytes_lex(key, runs[lo].max_key) <= 0 {
		return lo
	}
	return -1
}

struct LsmProbeState {
mut:
	has_hash      bool
	h1            u64
	h2            u64
	best_found    bool
	best_seq      u64
	best_table_id u64
	best_deleted  bool
	best_val      []u8
}

fn (mut l LsmTree) probe_run_for_key(run_idx int, key []u8, max_seq u64, mut st LsmProbeState) {
	run := &l.runs[run_idx]
	if run.entries.len == 0 {
		return
	}
	if st.best_found
		&& (run.max_seq < st.best_seq || (run.max_seq == st.best_seq && run.table_id < st.best_table_id)) {
		return
	}
	if compare_bytes_lex(key, run.min_key) < 0 || compare_bytes_lex(key, run.max_key) > 0 {
		return
	}
	if run.bloom.num_blocks > 0 {
		if !st.has_hash {
			k1, k2 := lsm_bloom_hash_key(key)
			st.h1 = k1
			st.h2 = k2
			st.has_hash = true
		}
		if !run.bloom.may_contain_hashed(st.h1, st.h2) {
			l.bloom_rejects += 1
			return
		}
	}
	l.run_lookups += 1
	found, entry := lookup_in_sorted_entries(run.entries, key, max_seq)
	if found && (!st.best_found || entry.seq > st.best_seq
		|| (entry.seq == st.best_seq && run.table_id > st.best_table_id)) {
		st.best_found = true
		st.best_seq = entry.seq
		st.best_table_id = run.table_id
		st.best_deleted = entry.deleted
		st.best_val = entry.val
	}
}

fn (mut l LsmTree) get_with_max_seq(key []u8, max_seq u64) !LookupResult {
	mut st := LsmProbeState{}

	if l.memtable.len > 0 {
		found, entry := lookup_in_sorted_entries(l.memtable, key, max_seq)
		if found {
			st.best_found = true
			st.best_seq = entry.seq
			st.best_table_id = max_u64
			st.best_deleted = entry.deleted
			st.best_val = entry.val
		}
	}

	// Level 0 runs may overlap; scan newest-to-oldest (highest table_id first).
	l0_start := l.level_starts[0]
	l0_end := l.level_ends[0]
	for i := l0_end - 1; i >= l0_start; i-- {
		l.probe_run_for_key(i, key, max_seq, mut st)
	}

	// Levels >= 1: binary search verified-disjoint runs in O(log R_L), else scan all runs in level.
	for lv in 1 .. l.cfg.max_levels {
		start := l.level_starts[lv]
		end := l.level_ends[lv]
		if start >= end {
			continue
		}
		if l.level_disjoint[lv] {
			cand := find_run_in_disjoint_level(l.runs, start, end, key)
			if cand >= 0 {
				l.probe_run_for_key(cand, key, max_seq, mut st)
			}
		} else {
			for i := end - 1; i >= start; i-- {
				l.probe_run_for_key(i, key, max_seq, mut st)
			}
		}
	}

	if !st.best_found || st.best_deleted {
		return LookupResult{
			found:       false
			initialized: true
		}
	}
	return LookupResult{
		found:       true
		val:         clone_bytes(st.best_val)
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
	if l.next_table_id == max_u64 {
		return errors.new_literal(err_budget_exceeded, .limit_exceeded, 'lsm table_id overflow')
	}
	tid := l.next_table_id
	mut bloom := build_lsm_bloom(l.memtable, l.cfg)!
	raw := encode_lsst_bytes_with_bloom(tid, 0, l.memtable, &bloom, l.cfg.checksum) or {
		bloom.destroy()
		return err
	}
	defer {
		unsafe { raw.free() }
	}
	l.check_io_fault(false) or {
		bloom.destroy()
		return err
	}
	l.check_io_fault(true) or {
		bloom.destroy()
		return err
	}

	min_k := clone_bytes(l.memtable[0].key)
	max_k := clone_bytes(l.memtable[l.memtable.len - 1].key)
	min_s, max_s := compute_entry_seq_bounds(l.memtable)
	mut new_run := LsmRun{
		table_id:  tid
		level:     0
		entries:   l.memtable
		min_key:   min_k
		max_key:   max_k
		min_seq:   min_s
		max_seq:   max_s
		byte_size: u64(raw.len)
		checksum:  pages.crc32c(raw)
		bloom:     bloom
	}

	if l.is_dir {
		fpath := sst_path_owned(l.dir_path, tid)
		defer {
			unsafe { fpath.free() }
		}
		idx_write_new_file_sync(fpath, raw, l.cfg.durability) or {
			new_run.entries = []LsmEntry{}
			new_run.bloom.destroy()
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
		new_run.bloom.destroy()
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
	l.rebuild_level_index()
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

fn key_ranges_overlap(a_min []u8, a_max []u8, b_min []u8, b_max []u8) bool {
	return compare_bytes_lex(a_min, b_max) <= 0 && compare_bytes_lex(b_min, a_max) <= 0
}

fn level_byte_limit(cfg LsmConfig, level int) u64 {
	mut limit := cfg.level_base_bytes
	mult := u64(cfg.level_size_multiplier)
	for _ in 1 .. level {
		if mult > 0 && limit > max_u64 / mult {
			return max_u64
		}
		limit *= mult
	}
	return limit
}

fn (l &LsmTree) pick_leveled_source_level() int {
	mut best_level := -1
	mut best_score := 0.0
	l0_cnt := l.level_ends[0] - l.level_starts[0]
	if l0_cnt >= l.cfg.l0_compaction_trigger {
		best_level = 0
		best_score = f64(l0_cnt) / f64(l.cfg.l0_compaction_trigger)
	}
	for lv in 1 .. l.cfg.max_levels - 1 {
		start := l.level_starts[lv]
		end := l.level_ends[lv]
		if start >= end {
			continue
		}
		mut lv_bytes := u64(0)
		for i in start .. end {
			lv_bytes += l.runs[i].byte_size
		}
		limit := level_byte_limit(l.cfg, lv)
		if lv_bytes > limit {
			score := f64(lv_bytes) / f64(limit)
			if best_level < 0 || score > best_score {
				best_level = lv
				best_score = score
			}
		}
	}
	return best_level
}

fn sort_indices_by_table_id(runs []LsmRun, mut idxs []int) {
	for i in 1 .. idxs.len {
		cur := idxs[i]
		mut j := i - 1
		for j >= 0 && runs[idxs[j]].table_id > runs[cur].table_id {
			idxs[j + 1] = idxs[j]
			j -= 1
		}
		idxs[j + 1] = cur
	}
}

fn (mut l LsmTree) execute_compaction_step(selected []int, target_level u8, split_outputs bool, budget resources.Limit) !CompactionReport {
	if selected.len == 0 {
		return CompactionReport{}
	}
	mut sel_mask := []bool{len: l.runs.len, cap: l.runs.len}
	defer {
		unsafe { sel_mask.free() }
	}
	mut sel_sorted := []int{len: selected.len, cap: selected.len}
	defer {
		unsafe { sel_sorted.free() }
	}
	mut total_bytes := u64(0)
	mut total_entries := 0
	mut compact_max_seq := u64(0)
	mut min_idx := -1
	mut max_idx := -1
	for i in 0 .. selected.len {
		r_idx := selected[i]
		sel_mask[r_idx] = true
		sel_sorted[i] = r_idx
		r := &l.runs[r_idx]
		total_bytes += r.byte_size
		if r.entries.len > max_int - total_entries {
			return errors.new_literal(err_budget_exceeded, .limit_exceeded, 'compaction entry count overflow')
		}
		total_entries += r.entries.len
		if r.max_seq > compact_max_seq {
			compact_max_seq = r.max_seq
		}
		if r.entries.len > 0 {
			if min_idx < 0 || compare_bytes_lex(r.min_key, l.runs[min_idx].min_key) < 0 {
				min_idx = r_idx
			}
			if max_idx < 0 || compare_bytes_lex(r.max_key, l.runs[max_idx].max_key) > 0 {
				max_idx = r_idx
			}
		}
	}
	if budget.kind() == .finite && total_bytes > budget.value() {
		return errors.new_literal(err_budget_exceeded, .limit_exceeded, 'compaction budget exceeded')
	}
	sort_indices_by_table_id(l.runs, mut sel_sorted)

	mut other_count := l.runs.len - sel_sorted.len
	mut other_indices := []int{cap: other_count}
	defer {
		if other_indices.cap > 0 {
			unsafe { other_indices.free() }
		}
	}
	mut other_overlap := []int{cap: other_count}
	defer {
		if other_overlap.cap > 0 {
			unsafe { other_overlap.free() }
		}
	}
	for i in 0 .. l.runs.len {
		if !sel_mask[i] {
			other_indices << i
			if min_idx >= 0 && l.runs[i].entries.len > 0 && l.runs[i].min_seq < compact_max_seq
				&& key_ranges_overlap(l.runs[i].min_key, l.runs[i].max_key, l.runs[min_idx].min_key,
					l.runs[max_idx].max_key) {
				other_overlap << i
			}
		}
	}

	mut merge_out := merge_lsm_runs_indexed(l.runs, sel_sorted, other_overlap, total_entries,
		l.snapshots)
	tombs_preserved := merge_out.tombstones_preserved
	tombs_dropped := merge_out.tombstones_dropped
	runs_merged := sel_sorted.len

	if merge_out.entries.len == 0 {
		merge_out.destroy_entries()
		mut next_runs := []LsmRun{cap: other_indices.len}
		for idx in other_indices {
			next_runs << l.runs[idx]
		}
		mut tables := build_manifest_tables_from_runs(next_runs)
		mut valid_ids := []u64{cap: next_runs.len}
		for i in 0 .. next_runs.len {
			valid_ids << next_runs[i].table_id
		}
		mut new_ver := ManifestVersion{
			version:       l.manifest.current_version() + 1
			next_table_id: l.next_table_id
			tables:        tables
		}
		l.manifest.publish(&new_ver, valid_ids) or {
			new_ver.destroy()
			if valid_ids.cap > 0 {
				unsafe { valid_ids.free() }
			}
			if next_runs.cap > 0 {
				unsafe { next_runs.free() }
			}
			if l.manifest.last_publish_indeterminate {
				l.fenced = true
			}
			return err
		}
		new_ver.destroy()
		if valid_ids.cap > 0 {
			unsafe { valid_ids.free() }
		}
		if l.is_dir {
			for idx in sel_sorted {
				old_p := sst_path_owned(l.dir_path, l.runs[idx].table_id)
				idx_remove_file(old_p)
				unsafe { old_p.free() }
			}
		}
		for idx in sel_sorted {
			l.runs[idx].destroy()
		}
		if l.runs.cap > 0 {
			unsafe { l.runs.free() }
		}
		l.runs = next_runs
		l.rebuild_level_index()
		l.compaction_reads += total_bytes
		return CompactionReport{
			runs_merged:          runs_merged
			bytes_read:           total_bytes
			bytes_written:        0
			tombstones_preserved: tombs_preserved
			tombstones_dropped:   tombs_dropped
		}
	}

	// Partition merged entries into 1 run (full_merge) or target_run_bytes disjoint runs (leveled),
	// never splitting versions of the same key across two runs.
	mut chunk_starts := []int{cap: 16}
	mut chunk_ends := []int{cap: 16}
	defer {
		if chunk_starts.cap > 0 {
			unsafe { chunk_starts.free() }
		}
		if chunk_ends.cap > 0 {
			unsafe { chunk_ends.free() }
		}
	}
	if !split_outputs {
		chunk_starts << 0
		chunk_ends << merge_out.entries.len
	} else {
		mut pos := 0
		for pos < merge_out.entries.len {
			c_start := pos
			mut c_bytes := u64(lsm_min_bytes)
			mut c_distinct := u64(0)
			for pos < merge_out.entries.len {
				e := &merge_out.entries[pos]
				eb := u64(17) + u64(e.key.len) + u64(e.val.len)
				same_key := pos > c_start
					&& pages.equal_bytes(merge_out.entries[pos - 1].key, e.key)
				mut bloom_est := u64(0)
				if l.cfg.bloom_policy == .blocked_64b {
					est_keys := if same_key { c_distinct } else { c_distinct + 1 }
					est_bits := est_keys * u64(l.cfg.bloom_bits_per_key)
					bloom_est = u64(12) + ((est_bits + 511) / 512) * 64
				}
				if pos > c_start && !same_key && c_bytes + eb + bloom_est > l.cfg.target_run_bytes {
					break
				}
				c_bytes += eb
				if !same_key {
					c_distinct += 1
				}
				pos += 1
			}
			// Grow chunk bound arrays safely without uncapped append leaks.
			if chunk_starts.len == chunk_starts.cap {
				new_cap := chunk_starts.cap * 2
				mut ns := []int{cap: new_cap}
				mut ne := []int{cap: new_cap}
				for ci in 0 .. chunk_starts.len {
					ns << chunk_starts[ci]
					ne << chunk_ends[ci]
				}
				unsafe {
					chunk_starts.free()
					chunk_ends.free()
					chunk_starts = ns
					chunk_ends = ne
				}
			}
			chunk_starts << c_start
			chunk_ends << pos
		}
	}

	num_chunks := chunk_starts.len
	if other_indices.len + num_chunks > lsm_max_manifest_tables {
		merge_out.destroy_entries()
		return errors.new_literal(err_budget_exceeded, .limit_exceeded, 'compaction output exceeds manifest table limit')
	}
	if u64(num_chunks) > max_u64 - l.next_table_id {
		merge_out.destroy_entries()
		return errors.new_literal(err_budget_exceeded, .limit_exceeded, 'table_id overflow')
	}

	mut new_runs := []LsmRun{cap: num_chunks}
	mut written_tids := []u64{cap: num_chunks}
	mut consumed := 0
	mut bytes_written := u64(0)
	mut build_ok := false
	defer {
		if !build_ok {
			for j in consumed .. merge_out.entries.len {
				merge_out.entries[j].destroy()
			}
			if merge_out.entries.cap > 0 {
				unsafe { merge_out.entries.free() }
				merge_out.entries = []LsmEntry{}
			}
			for j in 0 .. new_runs.len {
				new_runs[j].destroy()
			}
			if new_runs.cap > 0 {
				unsafe { new_runs.free() }
			}
			if l.is_dir && !l.manifest.last_publish_indeterminate {
				for j in 0 .. written_tids.len {
					fp := sst_path_owned(l.dir_path, written_tids[j])
					idx_remove_file(fp)
					unsafe { fp.free() }
				}
			}
			if written_tids.cap > 0 {
				unsafe { written_tids.free() }
			}
		}
	}

	new_tid_base := l.next_table_id
	for c in 0 .. num_chunks {
		cs := chunk_starts[c]
		ce := chunk_ends[c]
		tid := new_tid_base + u64(c)
		mut chunk_entries := []LsmEntry{cap: ce - cs}
		for j in cs .. ce {
			chunk_entries << merge_out.entries[j]
		}
		consumed = ce

		mut bloom := build_lsm_bloom(chunk_entries, l.cfg) or {
			for j in 0 .. chunk_entries.len {
				chunk_entries[j].destroy()
			}
			unsafe { chunk_entries.free() }
			return err
		}
		raw := encode_lsst_bytes_with_bloom(tid, target_level, chunk_entries, &bloom,
			l.cfg.checksum) or {
			bloom.destroy()
			for j in 0 .. chunk_entries.len {
				chunk_entries[j].destroy()
			}
			unsafe { chunk_entries.free() }
			return err
		}
		l.check_io_fault(false) or {
			unsafe { raw.free() }
			bloom.destroy()
			for j in 0 .. chunk_entries.len {
				chunk_entries[j].destroy()
			}
			unsafe { chunk_entries.free() }
			return err
		}
		l.check_io_fault(true) or {
			unsafe { raw.free() }
			bloom.destroy()
			for j in 0 .. chunk_entries.len {
				chunk_entries[j].destroy()
			}
			unsafe { chunk_entries.free() }
			return err
		}
		if l.is_dir {
			fpath := sst_path_owned(l.dir_path, tid)
			idx_write_new_file_sync(fpath, raw, l.cfg.durability) or {
				unsafe {
					fpath.free()
					raw.free()
				}
				bloom.destroy()
				for j in 0 .. chunk_entries.len {
					chunk_entries[j].destroy()
				}
				unsafe { chunk_entries.free() }
				return err
			}
			unsafe { fpath.free() }
			written_tids << tid
		}

		min_k := clone_bytes(chunk_entries[0].key)
		max_k := clone_bytes(chunk_entries[chunk_entries.len - 1].key)
		min_s, max_s := compute_entry_seq_bounds(chunk_entries)
		raw_len := u64(raw.len)
		raw_crc := pages.crc32c(raw)
		unsafe { raw.free() }
		bytes_written += raw_len
		new_runs << LsmRun{
			table_id:  tid
			level:     target_level
			entries:   chunk_entries
			min_key:   min_k
			max_key:   max_k
			min_seq:   min_s
			max_seq:   max_s
			byte_size: raw_len
			checksum:  raw_crc
			bloom:     bloom
		}
	}
	if merge_out.entries.cap > 0 {
		unsafe { merge_out.entries.free() }
		merge_out.entries = []LsmEntry{}
	}

	mut combined := []LsmRun{cap: other_indices.len + new_runs.len}
	for idx in other_indices {
		combined << l.runs[idx]
	}
	for i in 0 .. new_runs.len {
		combined << new_runs[i]
	}

	mut tables := build_manifest_tables_from_runs(combined)
	mut valid_ids := []u64{cap: combined.len}
	for i in 0 .. combined.len {
		valid_ids << combined[i].table_id
	}
	mut new_ver := ManifestVersion{
		version:       l.manifest.current_version() + 1
		next_table_id: new_tid_base + u64(num_chunks)
		tables:        tables
	}
	l.manifest.publish(&new_ver, valid_ids) or {
		new_ver.destroy()
		if valid_ids.cap > 0 {
			unsafe { valid_ids.free() }
		}
		if combined.cap > 0 {
			unsafe { combined.free() }
		}
		if l.manifest.last_publish_indeterminate {
			l.fenced = true
		}
		return err
	}
	new_ver.destroy()
	if valid_ids.cap > 0 {
		unsafe { valid_ids.free() }
	}
	build_ok = true
	if new_runs.cap > 0 {
		unsafe { new_runs.free() }
	}
	if written_tids.cap > 0 {
		unsafe { written_tids.free() }
	}

	if l.is_dir {
		for idx in sel_sorted {
			old_p := sst_path_owned(l.dir_path, l.runs[idx].table_id)
			idx_remove_file(old_p)
			unsafe { old_p.free() }
		}
	}
	for idx in sel_sorted {
		l.runs[idx].destroy()
	}
	if l.runs.cap > 0 {
		unsafe { l.runs.free() }
	}
	l.runs = combined
	l.rebuild_level_index()
	l.next_table_id = new_tid_base + u64(num_chunks)
	l.compaction_reads += total_bytes
	l.compaction_writes += bytes_written

	return CompactionReport{
		runs_merged:          runs_merged
		bytes_read:           total_bytes
		bytes_written:        bytes_written
		tombstones_preserved: tombs_preserved
		tombstones_dropped:   tombs_dropped
	}
}

fn (mut l LsmTree) compact_leveled_step(budget resources.Limit) !CompactionReport {
	src_level := l.pick_leveled_source_level()
	if src_level < 0 {
		return CompactionReport{}
	}
	target_level := u8(src_level + 1)
	src_start := l.level_starts[src_level]
	src_end := l.level_ends[src_level]
	dst_start := l.level_starts[int(target_level)]
	dst_end := l.level_ends[int(target_level)]

	mut sel_mask := []bool{len: l.runs.len, cap: l.runs.len}
	defer {
		unsafe { sel_mask.free() }
	}
	mut seed := -1
	if src_level == 0 {
		// Pick oldest L0 run (lowest table_id) to guarantee FIFO progress without starvation.
		for i in src_start .. src_end {
			if seed < 0 || l.runs[i].table_id < l.runs[seed].table_id {
				seed = i
			}
		}
	} else {
		// Overlap-aware run selection: pick run in src_level overlapping fewest bytes in target_level.
		mut best_ov_bytes := max_u64
		mut best_tot_bytes := max_u64
		mut best_ov_cnt := max_int
		for i in src_start .. src_end {
			mut ov_bytes := u64(0)
			mut ov_cnt := 0
			if l.runs[i].entries.len > 0 {
				for j in dst_start .. dst_end {
					if l.runs[j].entries.len > 0
						&& key_ranges_overlap(l.runs[i].min_key, l.runs[i].max_key, l.runs[j].min_key,
							l.runs[j].max_key) {
						ov_bytes += l.runs[j].byte_size
						ov_cnt += 1
					}
				}
			}
			tot_b := l.runs[i].byte_size + ov_bytes
			if seed < 0 || ov_bytes < best_ov_bytes
				|| (ov_bytes == best_ov_bytes && tot_b < best_tot_bytes)
				|| (ov_bytes == best_ov_bytes && tot_b == best_tot_bytes && ov_cnt < best_ov_cnt)
				|| (ov_bytes == best_ov_bytes && tot_b == best_tot_bytes && ov_cnt == best_ov_cnt
					&& l.runs[i].table_id < l.runs[seed].table_id) {
				seed = i
				best_ov_bytes = ov_bytes
				best_tot_bytes = tot_b
				best_ov_cnt = ov_cnt
			}
		}
	}
	if seed < 0 {
		return CompactionReport{}
	}

	sel_mask[seed] = true
	mut lo_idx := seed
	mut hi_idx := seed
	// Expand transitive overlap closure within src_level so no uncompacted run at src_level
	// overlaps the compacted range (required for L0 and safe if reopened from non-disjoint manifests).
	if l.runs[seed].entries.len > 0 && (src_level == 0 || !l.level_disjoint[src_level]) {
		mut changed := true
		for changed {
			changed = false
			for i in src_start .. src_end {
				if sel_mask[i] || l.runs[i].entries.len == 0 {
					continue
				}
				if key_ranges_overlap(l.runs[lo_idx].min_key, l.runs[hi_idx].max_key, l.runs[i].min_key,
					l.runs[i].max_key) {
					sel_mask[i] = true
					if compare_bytes_lex(l.runs[i].min_key, l.runs[lo_idx].min_key) < 0 {
						lo_idx = i
					}
					if compare_bytes_lex(l.runs[i].max_key, l.runs[hi_idx].max_key) > 0 {
						hi_idx = i
					}
					changed = true
				}
			}
		}
	}

	// Include all runs in target_level overlapping [lo_idx.min_key, hi_idx.max_key].
	if l.runs[seed].entries.len > 0 {
		for j in dst_start .. dst_end {
			if l.runs[j].entries.len > 0
				&& key_ranges_overlap(l.runs[lo_idx].min_key, l.runs[hi_idx].max_key, l.runs[j].min_key,
					l.runs[j].max_key) {
				sel_mask[j] = true
			}
		}
	}

	mut sel_count := 0
	for i in 0 .. l.runs.len {
		if sel_mask[i] {
			sel_count += 1
		}
	}
	mut selected := []int{cap: sel_count}
	defer {
		if selected.cap > 0 {
			unsafe { selected.free() }
		}
	}
	for i in 0 .. l.runs.len {
		if sel_mask[i] {
			selected << i
		}
	}
	return l.execute_compaction_step(selected, target_level, true, budget)
}

// compact_all forces a full merge of all retained runs within budget, regardless of compaction policy.
pub fn (mut l LsmTree) compact_all(budget resources.Limit) !CompactionReport {
	l.validate_open()!
	budget.validate() or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid compaction budget')
	}
	if l.runs.len < 2 {
		return CompactionReport{}
	}
	mut max_level := u8(0)
	mut selected := []int{len: l.runs.len, cap: l.runs.len}
	defer {
		if selected.cap > 0 {
			unsafe { selected.free() }
		}
	}
	for i in 0 .. l.runs.len {
		selected[i] = i
		if l.runs[i].level > max_level {
			max_level = l.runs[i].level
		}
	}
	target_level := if int(max_level) + 1 < l.cfg.max_levels {
		u8(int(max_level) + 1)
	} else {
		u8(l.cfg.max_levels - 1)
	}
	return l.execute_compaction_step(selected, target_level, false, budget)
}

// compact merges runs within budget according to LsmConfig.compaction_policy while preserving
// tombstones needed by active snapshots or uncompacted older runs.
pub fn (mut l LsmTree) compact(budget resources.Limit) !CompactionReport {
	l.validate_open()!
	budget.validate() or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid compaction budget')
	}
	if l.cfg.compaction_policy == .leveled {
		return l.compact_leveled_step(budget)
	}
	return l.compact_all(budget)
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
	if l.level_starts.cap > 0 {
		unsafe { l.level_starts.free() }
	}
	l.level_starts = []int{}
	if l.level_ends.cap > 0 {
		unsafe { l.level_ends.free() }
	}
	l.level_ends = []int{}
	if l.level_disjoint.cap > 0 {
		unsafe { l.level_disjoint.free() }
	}
	l.level_disjoint = []bool{}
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
