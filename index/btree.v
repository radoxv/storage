module index

import base.errors
import codec
import storage.pages

const btree_meta_magic = [u8(`B`), `T`, `M`, `0`]!
const btree_leaf_magic = [u8(`B`), `T`, `L`, `F`]!
const btree_internal_magic = [u8(`B`), `T`, `I`, `N`]!
const btree_format_version = u16(1)
const btree_meta_bytes = 52
const btree_node_header_bytes = 8
const btree_leaf_v2_header_bytes = 12
const btree_leaf_v2_min_bytes = 16
const btree_max_height = u32(64)

struct VarintStep {
	val      u32
	next_pos int
	ok       bool
}

fn uvarint_u32_len(v u32) int {
	mut x := v
	mut n := 1
	for x >= 0x80 {
		x >>= 7
		n += 1
	}
	return n
}

fn write_uvarint_u32(mut buf []u8, pos int, v u32) int {
	mut p := pos
	mut x := v
	for x >= 0x80 {
		buf[p] = u8((x & 0x7f) | 0x80)
		p += 1
		x >>= 7
	}
	buf[p] = u8(x)
	return p + 1
}

fn read_uvarint_u32_step(buf []u8, pos int, limit int) VarintStep {
	mut p := pos
	mut shift := u32(0)
	mut res := u32(0)
	for p < limit {
		b := buf[p]
		p += 1
		if shift == 28 {
			if (b & 0xf0) != 0 {
				return VarintStep{}
			}
			res |= u32(b) << 28
			return VarintStep{
				val:      res
				next_pos: p
				ok:       true
			}
		}
		res |= u32(b & 0x7f) << shift
		if (b & 0x80) == 0 {
			return VarintStep{
				val:      res
				next_pos: p
				ok:       true
			}
		}
		shift += 7
	}
	return VarintStep{}
}

fn common_prefix_len_bytes(a []u8, b []u8) int {
	min_len := if a.len < b.len { a.len } else { b.len }
	mut i := 0
	for i < min_len && a[i] == b[i] {
		i += 1
	}
	return i
}

fn compare_buf_slice_lex(buf []u8, off int, len int, other []u8) int {
	min_len := if len < other.len { len } else { other.len }
	for i in 0 .. min_len {
		a := buf[off + i]
		b := other[i]
		if a < b {
			return -1
		}
		if a > b {
			return 1
		}
	}
	if len < other.len {
		return -1
	}
	if len > other.len {
		return 1
	}
	return 0
}

fn compare_two_buf_slices_lex(a []u8, a_off int, a_len int, b []u8, b_off int, b_len int) int {
	min_len := if a_len < b_len { a_len } else { b_len }
	for i in 0 .. min_len {
		av := a[a_off + i]
		bv := b[b_off + i]
		if av < bv {
			return -1
		}
		if av > bv {
			return 1
		}
	}
	if a_len < b_len {
		return -1
	}
	if a_len > b_len {
		return 1
	}
	return 0
}

fn clone_bytes_at(src []u8, off int, len int) []u8 {
	if len <= 0 {
		return []u8{}
	}
	mut out := []u8{len: len, cap: len}
	for i in 0 .. len {
		out[i] = src[off + i]
	}
	return out
}

struct CursorFrame {
mut:
	page_id   pages.PageId
	child_idx int
	key_count int
}

struct LeafEntry {
mut:
	key []u8
	val []u8
}

fn (mut e LeafEntry) destroy() {
	if e.key.cap > 0 {
		unsafe { e.key.free() }
	}
	if e.val.cap > 0 {
		unsafe { e.val.free() }
	}
	e.key = []u8{}
	e.val = []u8{}
}

struct LeafNode {
mut:
	entries []LeafEntry
}

fn (mut n LeafNode) destroy() {
	for i in 0 .. n.entries.len {
		n.entries[i].destroy()
	}
	if n.entries.cap > 0 {
		unsafe { n.entries.free() }
	}
	n.entries = []LeafEntry{}
}

struct SepKey {
mut:
	data []u8
}

fn (mut s SepKey) destroy() {
	if s.data.cap > 0 {
		unsafe { s.data.free() }
	}
	s.data = []u8{}
}

struct InternalNode {
mut:
	children []pages.PageId
	keys     []SepKey
}

fn (mut n InternalNode) destroy() {
	for i in 0 .. n.keys.len {
		n.keys[i].destroy()
	}
	if n.keys.cap > 0 {
		unsafe { n.keys.free() }
	}
	if n.children.cap > 0 {
		unsafe { n.children.free() }
	}
	n.keys = []SepKey{}
	n.children = []pages.PageId{}
}

struct BTreeMeta {
	root_id         pages.PageId
	alt_meta_id     pages.PageId
	primary_meta_id pages.PageId
	entry_count     u64
	generation      u64
	height          u32
}

struct PathStep {
mut:
	page_id   pages.PageId
	child_idx int
	node      InternalNode
}

fn (mut s PathStep) destroy() {
	s.node.destroy()
}

struct PathList {
mut:
	steps []PathStep
}

fn (mut p PathList) destroy() {
	for i in 0 .. p.steps.len {
		p.steps[i].destroy()
	}
	if p.steps.cap > 0 {
		unsafe { p.steps.free() }
	}
	p.steps = []PathStep{}
}

fn map_pages_error(err IError) IError {
	code := errors.code_of(err)
	errors.destroy_error(err)
	return match code {
		pages.err_corrupt_page {
			errors.new_literal(err_corrupt_index, .corrupt, 'corrupt index page')
		}
		pages.err_invalid_page_id {
			errors.new_literal(err_corrupt_index, .corrupt, 'invalid index page id')
		}
		pages.err_double_free {
			errors.new_literal(err_corrupt_index, .corrupt, 'duplicate index page reference')
		}
		pages.err_closed {
			errors.new_literal(err_closed, .closed, 'pager is closed')
		}
		pages.err_disk_full {
			errors.new_literal(err_budget_exceeded, .limit_exceeded, 'pager disk full')
		}
		pages.err_io_failed {
			errors.new_literal(err_io_failed, .unavailable, 'index page io failed')
		}
		else {
			errors.new_literal(err_io_failed, .unavailable, 'index pager error')
		}
	}
}

fn read_page_payload_into(mut pager pages.Pager, id pages.PageId, mut dst []u8) !(pages.PageKind, int) {
	hdr := pager.read_page_into(id, mut dst) or { return map_pages_error(err) }
	return hdr.kind, int(hdr.payload_len)
}

fn write_page_mapped(mut pager pages.Pager, pg &pages.Page) ! {
	pager.write_page(pg) or { return map_pages_error(err) }
}

fn allocate_page_mapped(mut pager pages.Pager, kind pages.PageKind) !pages.PageId {
	pid := pager.allocate_page(kind) or { return map_pages_error(err) }
	return pid
}

fn rollback_allocated_pages(mut pager pages.Pager, mut newly_alloc []pages.PageId) {
	for i in 0 .. newly_alloc.len {
		pager.free_page(newly_alloc[i]) or { errors.destroy_error(err) }
	}
	newly_alloc.trim(0)
}

fn free_superseded_pages(mut pager pages.Pager, mut to_free []pages.PageId) {
	for i in 0 .. to_free.len {
		pager.free_page(to_free[i]) or { errors.destroy_error(err) }
	}
}

fn encode_meta_payload(meta BTreeMeta) ![]u8 {
	mut buf := []u8{len: btree_meta_bytes, cap: btree_meta_bytes}
	mut ok := false
	defer {
		if !ok {
			unsafe { buf.free() }
		}
	}
	mut w := codec.Writer{}
	w = codec.new_writer_into(mut buf, .little, index_codec_limits(128)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_io_failed, .internal, 'meta writer init failed')
	}
	w.write_u8(btree_meta_magic[0])!
	w.write_u8(btree_meta_magic[1])!
	w.write_u8(btree_meta_magic[2])!
	w.write_u8(btree_meta_magic[3])!
	w.write_u16_le(btree_format_version)!
	w.write_u16_le(0)!
	w.write_u64_le(meta.root_id.raw())!
	w.write_u64_le(meta.alt_meta_id.raw())!
	w.write_u64_le(meta.primary_meta_id.raw())!
	w.write_u64_le(meta.entry_count)!
	w.write_u64_le(meta.generation)!
	w.write_u32_le(meta.height)!
	ok = true
	return buf
}

fn decode_meta_payload(kind pages.PageKind, view []u8) !BTreeMeta {
	if kind != .meta_page {
		return errors.new_literal(err_corrupt_index, .corrupt, 'unexpected page kind for btree meta')
	}
	if view.len != btree_meta_bytes {
		return errors.new_literal(err_corrupt_index, .corrupt, 'invalid btree meta payload length')
	}
	for i in 0 .. 4 {
		if view[i] != btree_meta_magic[i] {
			return errors.new_literal(err_corrupt_index, .corrupt, 'btree meta magic mismatch')
		}
	}
	ver := read_u16_le_at(view, 4)!
	res := read_u16_le_at(view, 6)!
	if ver != btree_format_version || res != 0 {
		return errors.new_literal(err_corrupt_index, .corrupt, 'unsupported btree meta version')
	}
	raw_root := read_u64_le_at(view, 8)!
	raw_alt := read_u64_le_at(view, 16)!
	raw_primary := read_u64_le_at(view, 24)!
	entry_count := read_u64_le_at(view, 32)!
	generation := read_u64_le_at(view, 40)!
	height := read_u32_le_at(view, 48)!
	alt_id := pages.new_page_id(raw_alt) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt_index, .corrupt, 'invalid alt meta page id')
	}
	primary_id := pages.new_page_id(raw_primary) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt_index, .corrupt, 'invalid primary meta page id')
	}
	if alt_id == primary_id {
		return errors.new_literal(err_corrupt_index, .corrupt, 'corrupt btree meta self-referencing alt slot')
	}
	if entry_count == 0 {
		if raw_root != 0 || height != 0 {
			return errors.new_literal(err_corrupt_index, .corrupt, 'corrupt empty btree meta state')
		}
		return BTreeMeta{
			root_id:         pages.PageId{}
			alt_meta_id:     alt_id
			primary_meta_id: primary_id
			entry_count:     0
			generation:      generation
			height:          0
		}
	}
	if raw_root == 0 || height == 0 || height > btree_max_height {
		return errors.new_literal(err_corrupt_index, .corrupt, 'corrupt non-empty btree meta state')
	}
	root_id := pages.new_page_id(raw_root) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt_index, .corrupt, 'invalid btree root page id')
	}
	if root_id == primary_id || root_id == alt_id {
		return errors.new_literal(err_corrupt_index, .corrupt, 'btree root collides with meta page')
	}
	return BTreeMeta{
		root_id:         root_id
		alt_meta_id:     alt_id
		primary_meta_id: primary_id
		entry_count:     entry_count
		generation:      generation
		height:          height
	}
}

fn leaf_encoded_size(entries []LeafEntry) int {
	mut total := btree_node_header_bytes
	for i in 0 .. entries.len {
		total += 8 + entries[i].key.len + entries[i].val.len
	}
	return total
}

fn leaf_encoded_size_v2(entries []LeafEntry, restart_interval int) int {
	if entries.len == 0 || entries.len > 65535 || restart_interval <= 0 {
		return max_int
	}
	num_restarts := (entries.len + restart_interval - 1) / restart_interval
	if num_restarts > 65535 {
		return max_int
	}
	mut total := u64(btree_leaf_v2_header_bytes) + u64(num_restarts) * 4
	for i in 0 .. entries.len {
		shared := if i % restart_interval == 0 {
			0
		} else {
			common_prefix_len_bytes(entries[i - 1].key, entries[i].key)
		}
		unshared := entries[i].key.len - shared
		add := u64(uvarint_u32_len(u32(shared))) + u64(uvarint_u32_len(u32(unshared))) +
			u64(uvarint_u32_len(u32(entries[i].val.len))) + u64(unshared) + u64(entries[i].val.len)
		if add > u64(max_int) - total {
			return max_int
		}
		total += add
	}
	return int(total)
}

fn leaf_encoded_size_for_cfg(entries []LeafEntry, cfg BPlusTreeConfig) int {
	if cfg.leaf_encoding == .prefix_v2 {
		return leaf_encoded_size_v2(entries, cfg.leaf_restart_interval)
	}
	return leaf_encoded_size(entries)
}

fn encode_leaf_payload(entries []LeafEntry) ![]u8 {
	total := leaf_encoded_size(entries)
	mut buf := []u8{len: total, cap: total}
	mut ok := false
	defer {
		if !ok {
			unsafe { buf.free() }
		}
	}
	mut w := codec.Writer{}
	w = codec.new_writer_into(mut buf, .little, index_codec_limits(u64(total) + 16)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_io_failed, .internal, 'leaf writer init failed')
	}
	w.write_u8(btree_leaf_magic[0])!
	w.write_u8(btree_leaf_magic[1])!
	w.write_u8(btree_leaf_magic[2])!
	w.write_u8(btree_leaf_magic[3])!
	w.write_u16_le(u16(entries.len))!
	w.write_u16_le(0)!
	for i in 0 .. entries.len {
		w.write_u32_le(u32(entries[i].key.len))!
		w.write_u32_le(u32(entries[i].val.len))!
		w.write_bytes(entries[i].key)!
		w.write_bytes(entries[i].val)!
	}
	ok = true
	return buf
}

fn encode_leaf_v2_payload(entries []LeafEntry, restart_interval int) ![]u8 {
	if entries.len == 0 || entries.len > 65535 || restart_interval <= 0 || restart_interval > 65535 {
		return errors.new_literal(err_invalid_key, .invalid_input, 'invalid prefix_v2 leaf parameters')
	}
	total := leaf_encoded_size_v2(entries, restart_interval)
	if total == max_int {
		return errors.new_literal(err_invalid_key, .invalid_input, 'prefix_v2 leaf size overflow')
	}
	num_restarts := (entries.len + restart_interval - 1) / restart_interval
	mut buf := []u8{len: total, cap: total}
	mut ok := false
	defer {
		if !ok {
			unsafe { buf.free() }
		}
	}
	buf[0] = btree_leaf_v2_magic[0]
	buf[1] = btree_leaf_v2_magic[1]
	buf[2] = btree_leaf_v2_magic[2]
	buf[3] = btree_leaf_v2_magic[3]
	buf[4] = u8(entries.len & 0xff)
	buf[5] = u8((entries.len >> 8) & 0xff)
	buf[6] = u8(restart_interval & 0xff)
	buf[7] = u8((restart_interval >> 8) & 0xff)
	buf[8] = u8(num_restarts & 0xff)
	buf[9] = u8((num_restarts >> 8) & 0xff)
	buf[10] = 0
	buf[11] = 0

	mut r_offs := []u32{len: num_restarts, cap: num_restarts}
	defer {
		unsafe { r_offs.free() }
	}
	mut pos := btree_leaf_v2_header_bytes
	mut r_idx := 0
	for i in 0 .. entries.len {
		is_restart := (i % restart_interval) == 0
		if is_restart {
			r_offs[r_idx] = u32(pos)
			r_idx += 1
		}
		shared := if is_restart {
			0
		} else {
			common_prefix_len_bytes(entries[i - 1].key, entries[i].key)
		}
		unshared := entries[i].key.len - shared
		pos = write_uvarint_u32(mut buf, pos, u32(shared))
		pos = write_uvarint_u32(mut buf, pos, u32(unshared))
		pos = write_uvarint_u32(mut buf, pos, u32(entries[i].val.len))
		for j in 0 .. unshared {
			buf[pos + j] = entries[i].key[shared + j]
		}
		pos += unshared
		for j in 0 .. entries[i].val.len {
			buf[pos + j] = entries[i].val[j]
		}
		pos += entries[i].val.len
	}
	for i in 0 .. num_restarts {
		off := r_offs[i]
		buf[pos] = u8(off & 0xff)
		buf[pos + 1] = u8((off >> 8) & 0xff)
		buf[pos + 2] = u8((off >> 16) & 0xff)
		buf[pos + 3] = u8((off >> 24) & 0xff)
		pos += 4
	}
	ok = true
	return buf
}

fn encode_leaf_payload_for_cfg(entries []LeafEntry, cfg BPlusTreeConfig) ![]u8 {
	if cfg.leaf_encoding == .prefix_v2 {
		return encode_leaf_v2_payload(entries, cfg.leaf_restart_interval)
	}
	return encode_leaf_payload(entries)
}

fn encode_leaf_payload_fitting(entries []LeafEntry, cfg BPlusTreeConfig, payload_cap int) ![]u8 {
	if leaf_encoded_size_for_cfg(entries, cfg) <= payload_cap {
		return encode_leaf_payload_for_cfg(entries, cfg)
	}
	// Fallback for restart-alignment shifts or dense v2 leaves reopened under plain_v1:
	// widen the BTL2 restart interval until the encoded leaf fits within payload_cap.
	mut ri := if cfg.leaf_encoding == .prefix_v2 {
		cfg.leaf_restart_interval
	} else {
		16
	}
	if ri < 1 {
		ri = 1
	}
	for ri < entries.len && leaf_encoded_size_v2(entries, ri) > payload_cap {
		if ri > entries.len / 2 {
			ri = entries.len
		} else {
			ri *= 2
		}
	}
	if leaf_encoded_size_v2(entries, ri) > payload_cap {
		return errors.new_literal(err_invalid_key, .invalid_input, 'leaf exceeds page capacity')
	}
	return encode_leaf_v2_payload(entries, ri)
}

fn find_valid_leaf_split_idx(entries []LeafEntry, cfg BPlusTreeConfig, payload_cap int, allow_v2_fallback bool) int {
	if entries.len < 2 {
		return -1
	}
	mid := entries.len / 2
	max_d := entries.len
	for d in 0 .. max_d {
		for sign in 0 .. 2 {
			if d == 0 && sign == 1 {
				continue
			}
			cand := if sign == 0 { mid + d } else { mid - d }
			if cand < 1 || cand >= entries.len {
				continue
			}
			if !allow_v2_fallback {
				if leaf_encoded_size_for_cfg(entries[..cand], cfg) <= payload_cap
					&& leaf_encoded_size_for_cfg(entries[cand..], cfg) <= payload_cap {
					return cand
				}
			} else {
				if leaf_encoded_size_v2(entries[..cand], cand) <= payload_cap
					&& leaf_encoded_size_v2(entries[cand..], entries.len - cand) <= payload_cap {
					return cand
				}
			}
		}
	}
	return -1
}

struct LeafV2Header {
	count            int
	restart_interval int
	num_restarts     int
	restarts_base    int
}

fn parse_leaf_v2_header(view []u8) !LeafV2Header {
	if view.len < btree_leaf_v2_min_bytes {
		return errors.new_literal(err_corrupt_index, .corrupt, 'truncated btree v2 leaf page')
	}
	count := int(read_u16_le_at(view, 4)!)
	restart_interval := int(read_u16_le_at(view, 6)!)
	num_restarts := int(read_u16_le_at(view, 8)!)
	res := read_u16_le_at(view, 10)!
	if count == 0 || restart_interval == 0 || num_restarts == 0 || res != 0 {
		return errors.new_literal(err_corrupt_index, .corrupt, 'invalid btree v2 leaf header')
	}
	exp_restarts := (count + restart_interval - 1) / restart_interval
	if num_restarts != exp_restarts {
		return errors.new_literal(err_corrupt_index, .corrupt, 'btree v2 restart count mismatch')
	}
	restarts_bytes := num_restarts * 4
	if view.len - btree_leaf_v2_header_bytes < restarts_bytes {
		return errors.new_literal(err_corrupt_index, .corrupt, 'truncated btree v2 restart table')
	}
	restarts_base := view.len - restarts_bytes
	mut prev_off := u32(0)
	mut prev_k_pos := 0
	mut prev_k_len := 0
	for r in 0 .. num_restarts {
		off := read_u32_le_at(view, restarts_base + r * 4)!
		if r == 0 {
			if off != u32(btree_leaf_v2_header_bytes) {
				return errors.new_literal(err_corrupt_index, .corrupt, 'btree v2 first restart offset invalid')
			}
		} else {
			if off <= prev_off {
				return errors.new_literal(err_corrupt_index, .corrupt, 'btree v2 restart offsets out of order')
			}
		}
		if u64(off) >= u64(restarts_base) {
			return errors.new_literal(err_corrupt_index, .corrupt, 'btree v2 restart offset out of bounds')
		}
		// Validate restart entry header and strict global monotonicity across all restart points.
		s_step := read_uvarint_u32_step(view, int(off), restarts_base)
		if !s_step.ok || s_step.val != 0 {
			return errors.new_literal(err_corrupt_index, .corrupt, 'corrupt btree v2 restart entry')
		}
		u_step := read_uvarint_u32_step(view, s_step.next_pos, restarts_base)
		if !u_step.ok || u_step.val == 0 {
			return errors.new_literal(err_corrupt_index, .corrupt, 'corrupt btree v2 restart key len')
		}
		v_step := read_uvarint_u32_step(view, u_step.next_pos, restarts_base)
		if !v_step.ok {
			return errors.new_literal(err_corrupt_index, .corrupt, 'corrupt btree v2 restart val len')
		}
		k_pos := v_step.next_pos
		if u64(u_step.val) > u64(restarts_base - k_pos) {
			return errors.new_literal(err_corrupt_index, .corrupt, 'truncated btree v2 restart key')
		}
		v_pos := k_pos + int(u_step.val)
		if u64(v_step.val) > u64(restarts_base - v_pos) {
			return errors.new_literal(err_corrupt_index, .corrupt, 'truncated btree v2 restart value')
		}
		if r > 0
			&& compare_two_buf_slices_lex(view, prev_k_pos, prev_k_len, view, k_pos, int(u_step.val)) >= 0 {
			return errors.new_literal(err_corrupt_index, .corrupt, 'btree v2 restart keys out of order')
		}
		prev_off = off
		prev_k_pos = k_pos
		prev_k_len = int(u_step.val)
	}
	return LeafV2Header{
		count:            count
		restart_interval: restart_interval
		num_restarts:     num_restarts
		restarts_base:    restarts_base
	}
}

fn decode_leaf_v2_payload(view []u8) !LeafNode {
	hdr := parse_leaf_v2_header(view)!
	mut pos := btree_leaf_v2_header_bytes
	mut entries := []LeafEntry{cap: hdr.count}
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
	for i in 0 .. hdr.count {
		is_restart := (i % hdr.restart_interval) == 0
		if is_restart {
			r_idx := i / hdr.restart_interval
			exp_off := read_u32_le_at(view, hdr.restarts_base + r_idx * 4)!
			if u64(pos) != u64(exp_off) {
				return errors.new_literal(err_corrupt_index, .corrupt, 'btree v2 restart offset mismatch')
			}
		}
		s_step := read_uvarint_u32_step(view, pos, hdr.restarts_base)
		if !s_step.ok {
			return errors.new_literal(err_corrupt_index, .corrupt, 'corrupt btree v2 shared prefix varint')
		}
		u_step := read_uvarint_u32_step(view, s_step.next_pos, hdr.restarts_base)
		if !u_step.ok {
			return errors.new_literal(err_corrupt_index, .corrupt, 'corrupt btree v2 unshared len varint')
		}
		v_step := read_uvarint_u32_step(view, u_step.next_pos, hdr.restarts_base)
		if !v_step.ok {
			return errors.new_literal(err_corrupt_index, .corrupt, 'corrupt btree v2 value len varint')
		}
		pos = v_step.next_pos
		shared := s_step.val
		unshared := u_step.val
		vlen := v_step.val
		if is_restart && shared != 0 {
			return errors.new_literal(err_corrupt_index, .corrupt, 'btree v2 restart point has non-zero shared prefix')
		}
		if i > 0 && u64(shared) > u64(entries[i - 1].key.len) {
			return errors.new_literal(err_corrupt_index, .corrupt, 'btree v2 shared prefix exceeds previous key length')
		}
		full_klen_u64 := u64(shared) + u64(unshared)
		if full_klen_u64 == 0 || full_klen_u64 > u64(max_int) {
			return errors.new_literal(err_corrupt_index, .corrupt, 'invalid btree v2 reconstructed key length')
		}
		if u64(unshared) > u64(hdr.restarts_base - pos) {
			return errors.new_literal(err_corrupt_index, .corrupt, 'truncated btree v2 key delta')
		}
		delta_pos := pos
		pos += int(unshared)
		if u64(vlen) > u64(hdr.restarts_base - pos) {
			return errors.new_literal(err_corrupt_index, .corrupt, 'truncated btree v2 value')
		}
		val_pos := pos
		pos += int(vlen)

		mut full_key := []u8{len: int(full_klen_u64), cap: int(full_klen_u64)}
		if shared > 0 {
			prev_k := entries[i - 1].key
			for j in 0 .. int(shared) {
				full_key[j] = prev_k[j]
			}
		}
		for j in 0 .. int(unshared) {
			full_key[int(shared) + j] = view[delta_pos + j]
		}
		if i > 0 && compare_bytes_lex(entries[i - 1].key, full_key) >= 0 {
			unsafe { full_key.free() }
			return errors.new_literal(err_corrupt_index, .corrupt, 'btree v2 leaf keys out of order')
		}
		entries << LeafEntry{
			key: full_key
			val: clone_bytes_at(view, val_pos, int(vlen))
		}
	}
	if pos != hdr.restarts_base {
		return errors.new_literal(err_corrupt_index, .corrupt, 'trailing bytes in btree v2 leaf page')
	}
	entries_ok = true
	return LeafNode{
		entries: entries
	}
}

fn lookup_leaf_v2_payload(view []u8, key []u8) !LookupResult {
	hdr := parse_leaf_v2_header(view)!
	mut lo := 0
	mut hi := hdr.num_restarts
	for lo < hi {
		mid := lo + (hi - lo) / 2
		off := int(read_u32_le_at(view, hdr.restarts_base + mid * 4)!)
		s_step := read_uvarint_u32_step(view, off, hdr.restarts_base)
		u_step := read_uvarint_u32_step(view, s_step.next_pos, hdr.restarts_base)
		v_step := read_uvarint_u32_step(view, u_step.next_pos, hdr.restarts_base)
		k_pos := v_step.next_pos
		cmp := compare_buf_slice_lex(view, k_pos, int(u_step.val), key)
		if cmp <= 0 {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	if lo == 0 {
		return LookupResult{
			found:       false
			initialized: true
		}
	}
	r_idx := lo - 1
	block_start := int(read_u32_le_at(view, hdr.restarts_base + r_idx * 4)!)
	block_end := if r_idx + 1 < hdr.num_restarts {
		int(read_u32_le_at(view, hdr.restarts_base + (r_idx + 1) * 4)!)
	} else {
		hdr.restarts_base
	}
	exp_block_entries := if r_idx + 1 < hdr.num_restarts {
		hdr.restart_interval
	} else {
		hdr.count - r_idx * hdr.restart_interval
	}
	block_len := block_end - block_start
	mut scratch := []u8{len: block_len, cap: block_len}
	defer {
		unsafe { scratch.free() }
	}
	mut pos := block_start
	mut cur_len := 0
	mut step_idx := 0
	mut found := false
	mut match_val_pos := 0
	mut match_vlen := 0
	// Validate every entry and exact cardinality of the target restart block before returning.
	for pos < block_end {
		if step_idx >= exp_block_entries {
			return errors.new_literal(err_corrupt_index, .corrupt, 'btree v2 restart block exceeds expected count')
		}
		s_step := read_uvarint_u32_step(view, pos, block_end)
		if !s_step.ok {
			return errors.new_literal(err_corrupt_index, .corrupt, 'corrupt btree v2 shared prefix varint')
		}
		u_step := read_uvarint_u32_step(view, s_step.next_pos, block_end)
		if !u_step.ok {
			return errors.new_literal(err_corrupt_index, .corrupt, 'corrupt btree v2 unshared len varint')
		}
		v_step := read_uvarint_u32_step(view, u_step.next_pos, block_end)
		if !v_step.ok {
			return errors.new_literal(err_corrupt_index, .corrupt, 'corrupt btree v2 value len varint')
		}
		pos = v_step.next_pos
		shared := int(s_step.val)
		unshared := int(u_step.val)
		vlen := int(v_step.val)
		if step_idx == 0 && shared != 0 {
			return errors.new_literal(err_corrupt_index, .corrupt, 'btree v2 restart entry has non-zero shared prefix')
		}
		if step_idx > 0 && u64(s_step.val) > u64(cur_len) {
			return errors.new_literal(err_corrupt_index, .corrupt, 'btree v2 shared prefix exceeds previous key length')
		}
		full_klen_u64 := u64(s_step.val) + u64(u_step.val)
		if full_klen_u64 == 0 || full_klen_u64 > u64(block_len) {
			return errors.new_literal(err_corrupt_index, .corrupt, 'invalid btree v2 key length')
		}
		if u64(u_step.val) > u64(block_end - pos) {
			return errors.new_literal(err_corrupt_index, .corrupt, 'truncated btree v2 key delta')
		}
		delta_pos := pos
		pos += unshared
		if u64(v_step.val) > u64(block_end - pos) {
			return errors.new_literal(err_corrupt_index, .corrupt, 'truncated btree v2 value')
		}
		val_pos := pos
		pos += vlen

		if step_idx > 0 {
			// Verify strict ascending order against previous key still stored in scratch[..cur_len].
			ord := compare_two_buf_slices_lex(scratch, shared, cur_len - shared, view,
				delta_pos, unshared)
			if ord >= 0 {
				return errors.new_literal(err_corrupt_index, .corrupt, 'btree v2 leaf keys out of order')
			}
		}
		for j in 0 .. unshared {
			scratch[shared + j] = view[delta_pos + j]
		}
		cur_len = int(full_klen_u64)
		step_idx += 1

		if !found && compare_buf_slice_lex(scratch, 0, cur_len, key) == 0 {
			found = true
			match_val_pos = val_pos
			match_vlen = vlen
		}
	}
	if step_idx != exp_block_entries || pos != block_end {
		return errors.new_literal(err_corrupt_index, .corrupt, 'btree v2 restart block count mismatch')
	}
	if r_idx + 1 < hdr.num_restarts && cur_len > 0 {
		// Verify last key of block r_idx is strictly less than first key of block r_idx + 1.
		ns_step := read_uvarint_u32_step(view, block_end, hdr.restarts_base)
		nu_step := read_uvarint_u32_step(view, ns_step.next_pos, hdr.restarts_base)
		nv_step := read_uvarint_u32_step(view, nu_step.next_pos, hdr.restarts_base)
		if compare_two_buf_slices_lex(scratch, 0, cur_len, view, nv_step.next_pos, int(nu_step.val)) >= 0 {
			return errors.new_literal(err_corrupt_index, .corrupt, 'btree v2 restart blocks out of order')
		}
	}
	if !found {
		return LookupResult{
			found:       false
			initialized: true
		}
	}
	return LookupResult{
		found:       true
		val:         clone_bytes_at(view, match_val_pos, match_vlen)
		initialized: true
	}
}

fn is_leaf_v2_magic(view []u8) bool {
	return view.len >= 4 && view[0] == btree_leaf_v2_magic[0]
		&& view[1] == btree_leaf_v2_magic[1] && view[2] == btree_leaf_v2_magic[2]
		&& view[3] == btree_leaf_v2_magic[3]
}

fn decode_leaf_payload(kind pages.PageKind, view []u8) !LeafNode {
	if kind != .index_leaf {
		return errors.new_literal(err_corrupt_index, .corrupt, 'unexpected page kind for btree leaf')
	}
	if view.len < btree_node_header_bytes {
		return errors.new_literal(err_corrupt_index, .corrupt, 'truncated btree leaf page')
	}
	if is_leaf_v2_magic(view) {
		return decode_leaf_v2_payload(view)
	}
	for i in 0 .. 4 {
		if view[i] != btree_leaf_magic[i] {
			return errors.new_literal(err_corrupt_index, .corrupt, 'btree leaf magic mismatch')
		}
	}
	count := read_u16_le_at(view, 4)!
	res := read_u16_le_at(view, 6)!
	if res != 0 || count == 0 {
		return errors.new_literal(err_corrupt_index, .corrupt, 'invalid btree leaf header')
	}
	mut pos := btree_node_header_bytes
	mut entries := []LeafEntry{cap: int(count)}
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
	for i in 0 .. int(count) {
		klen := read_u32_le_at(view, pos)!
		pos += 4
		vlen := read_u32_le_at(view, pos)!
		pos += 4
		if klen == 0 {
			return errors.new_literal(err_corrupt_index, .corrupt, 'empty key in leaf page')
		}
		if u64(klen) > u64(view.len - pos) {
			return errors.new_literal(err_corrupt_index, .corrupt, 'truncated leaf key')
		}
		kview := view[pos..pos + int(klen)]
		pos += int(klen)
		if u64(vlen) > u64(view.len - pos) {
			return errors.new_literal(err_corrupt_index, .corrupt, 'truncated leaf value')
		}
		vview := view[pos..pos + int(vlen)]
		pos += int(vlen)
		if i > 0 && compare_bytes_lex(entries[i - 1].key, kview) >= 0 {
			return errors.new_literal(err_corrupt_index, .corrupt, 'leaf keys out of order')
		}
		entries << LeafEntry{
			key: clone_bytes(kview)
			val: clone_bytes(vview)
		}
	}
	if pos != view.len {
		return errors.new_literal(err_corrupt_index, .corrupt, 'trailing bytes in leaf page')
	}
	entries_ok = true
	return LeafNode{
		entries: entries
	}
}

fn internal_encoded_size(children_len int, keys []SepKey) int {
	mut total := btree_node_header_bytes + children_len * 8
	for i in 0 .. keys.len {
		total += 4 + keys[i].data.len
	}
	return total
}

fn encode_internal_payload(children []pages.PageId, keys []SepKey) ![]u8 {
	total := internal_encoded_size(children.len, keys)
	mut buf := []u8{len: total, cap: total}
	mut ok := false
	defer {
		if !ok {
			unsafe { buf.free() }
		}
	}
	mut w := codec.Writer{}
	w = codec.new_writer_into(mut buf, .little, index_codec_limits(u64(total) + 16)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_io_failed, .internal, 'internal writer init failed')
	}
	w.write_u8(btree_internal_magic[0])!
	w.write_u8(btree_internal_magic[1])!
	w.write_u8(btree_internal_magic[2])!
	w.write_u8(btree_internal_magic[3])!
	w.write_u16_le(u16(keys.len))!
	w.write_u16_le(0)!
	for i in 0 .. children.len {
		w.write_u64_le(children[i].raw())!
	}
	for i in 0 .. keys.len {
		w.write_u32_le(u32(keys[i].data.len))!
		w.write_bytes(keys[i].data)!
	}
	ok = true
	return buf
}

fn decode_internal_payload(kind pages.PageKind, view []u8) !InternalNode {
	if kind != .index_internal {
		return errors.new_literal(err_corrupt_index, .corrupt, 'unexpected page kind for btree internal')
	}
	if view.len < btree_node_header_bytes {
		return errors.new_literal(err_corrupt_index, .corrupt, 'truncated btree internal page')
	}
	for i in 0 .. 4 {
		if view[i] != btree_internal_magic[i] {
			return errors.new_literal(err_corrupt_index, .corrupt, 'btree internal magic mismatch')
		}
	}
	key_count := read_u16_le_at(view, 4)!
	res := read_u16_le_at(view, 6)!
	if res != 0 {
		return errors.new_literal(err_corrupt_index, .corrupt, 'invalid btree internal header')
	}
	mut pos := btree_node_header_bytes
	child_count := int(key_count) + 1
	mut children := []pages.PageId{cap: child_count}
	mut children_ok := false
	defer {
		if !children_ok && children.cap > 0 {
			unsafe { children.free() }
		}
	}
	for _ in 0 .. child_count {
		raw_id := read_u64_le_at(view, pos)!
		pos += 8
		cid := pages.new_page_id(raw_id) or {
			errors.destroy_error(err)
			return errors.new_literal(err_corrupt_index, .corrupt, 'invalid internal child id')
		}
		children << cid
	}
	mut keys := []SepKey{cap: int(key_count)}
	mut keys_ok := false
	defer {
		if !keys_ok {
			for j in 0 .. keys.len {
				keys[j].destroy()
			}
			if keys.cap > 0 {
				unsafe { keys.free() }
			}
		}
	}
	for i in 0 .. int(key_count) {
		klen := read_u32_le_at(view, pos)!
		pos += 4
		if klen == 0 {
			return errors.new_literal(err_corrupt_index, .corrupt, 'empty separator key')
		}
		if u64(klen) > u64(view.len - pos) {
			return errors.new_literal(err_corrupt_index, .corrupt, 'truncated internal key')
		}
		kview := view[pos..pos + int(klen)]
		pos += int(klen)
		if i > 0 && compare_bytes_lex(keys[i - 1].data, kview) >= 0 {
			return errors.new_literal(err_corrupt_index, .corrupt, 'internal keys out of order')
		}
		keys << SepKey{
			data: clone_bytes(kview)
		}
	}
	if pos != view.len {
		return errors.new_literal(err_corrupt_index, .corrupt, 'trailing bytes in internal page')
	}
	children_ok = true
	keys_ok = true
	return InternalNode{
		children: children
		keys:     keys
	}
}

fn cow_write_page(mut pager pages.Pager, kind pages.PageKind, payload []u8, lsn u64, mut newly_alloc []pages.PageId) !pages.PageId {
	pid := allocate_page_mapped(mut pager, kind)!
	newly_alloc << pid
	mut pg := pages.new_page(pid, kind, pager.page_size()) or {
		return map_pages_error(err)
	}
	defer {
		pg.destroy()
	}
	pg.set_payload(payload, lsn) or {
		return map_pages_error(err)
	}
	write_page_mapped(mut pager, &pg)!
	return pid
}

fn write_meta_page(mut pager pages.Pager, meta_id pages.PageId, meta BTreeMeta) ! {
	payload := encode_meta_payload(meta)!
	defer {
		unsafe { payload.free() }
	}
	mut pg := pages.new_page(meta_id, .meta_page, pager.page_size()) or {
		return map_pages_error(err)
	}
	defer {
		pg.destroy()
	}
	pg.set_payload(payload, meta.generation) or {
		return map_pages_error(err)
	}
	write_page_mapped(mut pager, &pg)!
}

fn find_child_index(keys []SepKey, key []u8) int {
	mut lo := 0
	mut hi := keys.len
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if compare_bytes_lex(key, keys[mid].data) < 0 {
			hi = mid
		} else {
			lo = mid + 1
		}
	}
	return lo
}

fn find_leaf_index(entries []LeafEntry, key []u8) (int, bool) {
	mut lo := 0
	mut hi := entries.len
	for lo < hi {
		mid := lo + (hi - lo) / 2
		cmp := compare_bytes_lex(entries[mid].key, key)
		if cmp == 0 {
			return mid, true
		}
		if cmp < 0 {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo, false
}

fn (t &BPlusTree) validate_op_pager(pager &pages.Pager) ! {
	if !t.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'bplus tree is uninitialized')
	}
	if t.fenced {
		return errors.new_literal(err_io_failed, .unavailable, 'bplus tree is fenced after indeterminate metadata write')
	}
	if pager.id() != t.pager_id {
		return errors.new_literal(err_invalid_config, .invalid_input, 'pager mismatch')
	}
}

fn (t &BPlusTree) validate_destroy_pager(pager &pages.Pager) ! {
	if !t.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'bplus tree is uninitialized')
	}
	if pager.id() != t.pager_id {
		return errors.new_literal(err_invalid_config, .invalid_input, 'pager mismatch')
	}
}

fn (t &BPlusTree) validate_kv(pager &pages.Pager, key []u8, value []u8) ! {
	if key.len == 0 || key.len > t.cfg.max_key_bytes || value.len > t.cfg.max_value_bytes {
		return errors.new_literal(err_invalid_key, .invalid_input, 'invalid key or value length')
	}
	payload_cap := u64(pager.page_size() - pages.page_header_bytes)
	single_leaf_bytes := if t.cfg.leaf_encoding == .prefix_v2 {
		u64(btree_leaf_v2_header_bytes) + u64(4) + u64(1) + u64(uvarint_u32_len(u32(key.len))) +
			u64(uvarint_u32_len(u32(value.len))) + u64(key.len) + u64(value.len)
	} else {
		u64(btree_node_header_bytes) + u64(8) + u64(key.len) + u64(value.len)
	}
	if single_leaf_bytes > payload_cap {
		return errors.new_literal(err_invalid_key, .invalid_input, 'entry exceeds leaf page capacity')
	}
	internal_bytes := u64(btree_node_header_bytes) + u64(16) + u64(4) + u64(key.len)
	if internal_bytes > payload_cap {
		return errors.new_literal(err_invalid_key, .invalid_input, 'key exceeds internal page capacity')
	}
}

fn read_page_payload_and_lsn_into(mut pager pages.Pager, id pages.PageId, mut dst []u8) !(pages.PageKind, int, u64) {
	hdr := pager.read_page_into(id, mut dst) or { return map_pages_error(err) }
	return hdr.kind, int(hdr.payload_len), hdr.page_lsn
}

fn read_meta_slot(mut pager pages.Pager, slot_id pages.PageId, mut pbuf []u8) !BTreeMeta {
	kind, plen, page_lsn := read_page_payload_and_lsn_into(mut pager, slot_id, mut pbuf)!
	meta := decode_meta_payload(kind, pbuf[..plen])!
	if page_lsn != meta.generation {
		return errors.new_literal(err_corrupt_index, .corrupt, 'btree meta page_lsn mismatch with generation')
	}
	if meta.height > 0 && u64(meta.height) > pager.page_count() {
		return errors.new_literal(err_corrupt_index, .corrupt, 'btree height exceeds allocated page count')
	}
	if meta.height > 0 && meta.root_id.is_valid() {
		mut spine_seen := [64]u64{}
		mut cur := meta.root_id
		for lvl in 0 .. int(meta.height) {
			if cur == meta.primary_meta_id || cur == meta.alt_meta_id {
				return errors.new_literal(err_corrupt_index, .corrupt, 'btree spine references meta page')
			}
			for prev_i in 0 .. lvl {
				if spine_seen[prev_i] == cur.raw() {
					return errors.new_literal(err_corrupt_index, .corrupt, 'cycle detected in btree spine')
				}
			}
			spine_seen[lvl] = cur.raw()
			if !pager.is_page_allocated(cur) {
				return errors.new_literal(err_corrupt_index, .corrupt, 'btree meta spine page is not allocated')
			}
			is_leaf_lvl := lvl == int(meta.height) - 1
			if rkind, rplen := read_page_payload_into(mut pager, cur, mut pbuf) {
				expected_kind := if is_leaf_lvl {
					pages.PageKind.index_leaf
				} else {
					pages.PageKind.index_internal
				}
				if rkind != expected_kind {
					return errors.new_literal(err_corrupt_index, .corrupt, 'btree meta height mismatches spine page kind')
				}
				if !is_leaf_lvl {
					mut inode := decode_internal_payload(rkind, pbuf[..rplen]) or {
						if errors.code_of(err) != err_corrupt_index {
							return err
						}
						errors.destroy_error(err)
						break
					}
					next_pid := inode.children[0]
					inode.destroy()
					cur = next_pid
				}
			} else {
				if errors.code_of(err) != err_corrupt_index {
					return err
				}
				errors.destroy_error(err)
				break
			}
		}
	}
	return meta
}

fn read_latest_btree_meta(mut pager pages.Pager, meta_page_id pages.PageId, alt_hint pages.PageId, mut pbuf []u8) !BTreeMeta {
	mut has_a := false
	mut meta_a := BTreeMeta{}
	if m_a := read_meta_slot(mut pager, meta_page_id, mut pbuf) {
		if m_a.primary_meta_id == meta_page_id {
			has_a = true
			meta_a = m_a
		}
	} else {
		if errors.code_of(err) != err_corrupt_index {
			return err
		}
		errors.destroy_error(err)
	}

	cand_alt := if has_a && meta_a.alt_meta_id.is_valid() {
		meta_a.alt_meta_id
	} else if alt_hint.is_valid() {
		alt_hint
	} else {
		pages.new_page_id(meta_page_id.raw() + 1) or {
			errors.destroy_error(err)
			pages.PageId{}
		}
	}

	if cand_alt.is_valid() && cand_alt != meta_page_id && pager.is_page_allocated(cand_alt) {
		if meta_b := read_meta_slot(mut pager, cand_alt, mut pbuf) {
			if meta_b.primary_meta_id == meta_page_id {
				if !has_a || meta_b.generation > meta_a.generation {
					return meta_b
				}
			}
		} else {
			if errors.code_of(err) != err_corrupt_index {
				return err
			}
			errors.destroy_error(err)
		}
	}

	if has_a {
		return meta_a
	}
	return errors.new_literal(err_corrupt_index, .corrupt, 'corrupt btree meta page')
}

// create_bplus_tree allocates two alternating meta pages on pager and initializes an empty BPlusTree.
pub fn create_bplus_tree(mut pager pages.Pager, cfg BPlusTreeConfig) !BPlusTree {
	cfg.validate()!
	meta_id_a := allocate_page_mapped(mut pager, .meta_page)!
	meta_id_b := allocate_page_mapped(mut pager, .meta_page) or {
		pager.free_page(meta_id_a) or { errors.destroy_error(err) }
		return err
	}
	meta_a := BTreeMeta{
		root_id:         pages.PageId{}
		alt_meta_id:     meta_id_b
		primary_meta_id: meta_id_a
		entry_count:     0
		generation:      1
		height:          0
	}
	meta_b := BTreeMeta{
		root_id:         pages.PageId{}
		alt_meta_id:     meta_id_b
		primary_meta_id: meta_id_a
		entry_count:     0
		generation:      0
		height:          0
	}
	write_meta_page(mut pager, meta_id_a, meta_a) or {
		pager.free_page(meta_id_b) or { errors.destroy_error(err) }
		pager.free_page(meta_id_a) or { errors.destroy_error(err) }
		return err
	}
	write_meta_page(mut pager, meta_id_b, meta_b) or {
		pager.free_page(meta_id_b) or { errors.destroy_error(err) }
		pager.free_page(meta_id_a) or { errors.destroy_error(err) }
		return err
	}
	if pager.durability() in [.fsync_data, .fsync_full] {
		pager.sync() or {
			pager.free_page(meta_id_b) or { errors.destroy_error(err) }
			pager.free_page(meta_id_a) or { errors.destroy_error(err) }
			return map_pages_error(err)
		}
	}
	return BPlusTree{
		pager_id:    pager.id()
		meta_id:     meta_id_a
		alt_meta_id: meta_id_b
		cfg:         cfg
		entry_count: 0
		tree_height: 0
		root_id:     pages.PageId{}
		generation:  1
		initialized: true
	}
}

// open_bplus_tree opens and validates an existing BPlusTree rooted at meta_page_id on pager.
pub fn open_bplus_tree(mut pager pages.Pager, meta_page_id pages.PageId, cfg BPlusTreeConfig) !BPlusTree {
	if !meta_page_id.is_valid() {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid meta_page_id')
	}
	cfg.validate()!
	mut pbuf := []u8{len: pager.page_size(), cap: pager.page_size()}
	defer {
		unsafe { pbuf.free() }
	}
	meta := read_latest_btree_meta(mut pager, meta_page_id, pages.PageId{}, mut pbuf)!
	return BPlusTree{
		pager_id:    pager.id()
		meta_id:     meta_page_id
		alt_meta_id: meta.alt_meta_id
		cfg:         cfg
		entry_count: meta.entry_count
		tree_height: meta.height
		root_id:     meta.root_id
		generation:  meta.generation
		initialized: true
	}
}

fn collect_subtree_pages(mut pager pages.Pager, pid pages.PageId, height u32, meta_id pages.PageId, alt_meta_id pages.PageId, max_nodes u64, mut seen map[u64]bool, mut collected []pages.PageId, mut pbuf []u8) ! {
	if !pid.is_valid() || height == 0 {
		return
	}
	if pid == meta_id || pid == alt_meta_id {
		return errors.new_literal(err_corrupt_index, .corrupt, 'index node references meta page')
	}
	raw_id := pid.raw()
	if raw_id in seen {
		return errors.new_literal(err_corrupt_index, .corrupt, 'duplicate or cyclic btree page reference')
	}
	if u64(collected.len) >= max_nodes {
		return errors.new_literal(err_corrupt_index, .corrupt, 'btree reachable pages exceed pager allocation count')
	}
	seen[raw_id] = true
	if collected.len >= collected.cap {
		new_cap := if collected.cap == 0 { 16 } else { collected.cap * 2 }
		mut next := []pages.PageId{cap: new_cap}
		for i in 0 .. collected.len {
			next << collected[i]
		}
		if collected.cap > 0 {
			unsafe { collected.free() }
		}
		collected = unsafe { next }
	}
	collected << pid
	if height == 1 {
		lkind, _ := read_page_payload_into(mut pager, pid, mut pbuf)!
		if lkind != .index_leaf {
			return errors.new_literal(err_corrupt_index, .corrupt, 'unexpected page kind for btree leaf')
		}
		return
	}
	ikind, iplen := read_page_payload_into(mut pager, pid, mut pbuf)!
	mut inode := decode_internal_payload(ikind, pbuf[..iplen])!
	for i in 0 .. inode.children.len {
		collect_subtree_pages(mut pager, inode.children[i], height - 1, meta_id, alt_meta_id,
			max_nodes, mut seen, mut collected, mut pbuf) or {
			inode.destroy()
			return err
		}
	}
	inode.destroy()
}

fn collect_subtree_pages_allow_shared(mut pager pages.Pager, pid pages.PageId, height u32, meta_id pages.PageId, alt_meta_id pages.PageId, max_nodes u64, mut seen map[u64]bool, mut collected []pages.PageId, mut pbuf []u8) ! {
	if !pid.is_valid() || height == 0 {
		return
	}
	if pid == meta_id || pid == alt_meta_id {
		return errors.new_literal(err_corrupt_index, .corrupt, 'index node references meta page')
	}
	raw_id := pid.raw()
	if raw_id in seen {
		return
	}
	if u64(collected.len) >= max_nodes {
		return errors.new_literal(err_corrupt_index, .corrupt, 'btree reachable pages exceed pager allocation count')
	}
	seen[raw_id] = true
	if collected.len >= collected.cap {
		new_cap := if collected.cap == 0 { 16 } else { collected.cap * 2 }
		mut next := []pages.PageId{cap: new_cap}
		for i in 0 .. collected.len {
			next << collected[i]
		}
		if collected.cap > 0 {
			unsafe { collected.free() }
		}
		collected = unsafe { next }
	}
	collected << pid
	if height == 1 {
		lkind, _ := read_page_payload_into(mut pager, pid, mut pbuf)!
		if lkind != .index_leaf {
			return errors.new_literal(err_corrupt_index, .corrupt, 'unexpected page kind for btree leaf')
		}
		return
	}
	ikind, iplen := read_page_payload_into(mut pager, pid, mut pbuf)!
	mut inode := decode_internal_payload(ikind, pbuf[..iplen])!
	for i in 0 .. inode.children.len {
		collect_subtree_pages_allow_shared(mut pager, inode.children[i], height - 1, meta_id,
			alt_meta_id, max_nodes, mut seen, mut collected, mut pbuf) or {
			inode.destroy()
			return err
		}
	}
	inode.destroy()
}

// Returns true if target slot validly published new_gen (or changed away from prev_meta) OR
// if reading target slot failed with a non-corrupt I/O error (fail-closed on unknown status).
// Returns false ONLY when slot is confirmed corrupt (safe fallback) or still equals prev_meta.
fn meta_slot_may_have_published(mut pager pages.Pager, slot_id pages.PageId, prev_root pages.PageId, prev_count u64, prev_gen u64, prev_height u32) bool {
	mut pbuf := []u8{len: pager.page_size(), cap: pager.page_size()}
	defer {
		unsafe { pbuf.free() }
	}
	m := read_meta_slot(mut pager, slot_id, mut pbuf) or {
		code := errors.code_of(err)
		errors.destroy_error(err)
		return code != err_corrupt_index
	}
	if m.root_id == prev_root && m.entry_count == prev_count && m.generation == prev_gen
		&& m.height == prev_height {
		return false
	}
	return true
}

// destroy_pages validates the full reachable tree atomically in O(N) before freeing any page,
// then frees all reachable tree pages and both meta pages on pager and destroys t.
pub fn (mut t BPlusTree) destroy_pages(mut pager pages.Pager) ! {
	t.validate_destroy_pager(&pager)!
	mut collected := []pages.PageId{cap: 16}
	defer {
		if collected.cap > 0 {
			unsafe { collected.free() }
		}
	}
	mut pbuf := []u8{len: pager.page_size(), cap: pager.page_size()}
	defer {
		unsafe { pbuf.free() }
	}
	mut seen := map[u64]bool{}
	defer {
		unsafe { seen.free() }
	}
	max_nodes := pager.page_count()
	if t.tree_height > 0 && t.root_id.is_valid() {
		collect_subtree_pages(mut pager, t.root_id, t.tree_height, t.meta_id, t.alt_meta_id,
			max_nodes, mut seen, mut collected, mut pbuf)!
	}
	// If t was fenced after an indeterminate metadata publication, also reclaim any newer
	// generation reachable from the persisted meta slots (propagating read errors before freeing).
	if t.fenced {
		latest := read_latest_btree_meta(mut pager, t.meta_id, t.alt_meta_id, mut pbuf)!
		if latest.height > 0 && latest.root_id.is_valid() && latest.root_id != t.root_id {
			collect_subtree_pages_allow_shared(mut pager, latest.root_id, latest.height,
				t.meta_id, t.alt_meta_id, max_nodes, mut seen, mut collected, mut pbuf)!
		}
	}
	for i := collected.len - 1; i >= 0; i-- {
		pager.free_page(collected[i]) or { return map_pages_error(err) }
	}
	if t.meta_id.is_valid() && pager.is_page_allocated(t.meta_id) {
		pager.free_page(t.meta_id) or { return map_pages_error(err) }
	}
	if t.alt_meta_id.is_valid() && t.alt_meta_id != t.meta_id
		&& pager.is_page_allocated(t.alt_meta_id) {
		pager.free_page(t.alt_meta_id) or { return map_pages_error(err) }
	}
	t.destroy()
}

fn (mut t BPlusTree) upsert_internal(mut pager pages.Pager, key []u8, value []u8, insert_only bool) ! {
	t.validate_op_pager(&pager)!
	t.validate_kv(&pager, key, value)!
	if t.generation == max_u64 {
		return errors.new_literal(err_budget_exceeded, .limit_exceeded, 'btree generation overflow')
	}
	payload_cap := pager.page_size() - pages.page_header_bytes
	next_gen := t.generation + 1

	mut newly_alloc := []pages.PageId{cap: int(t.tree_height) * 2 + 4}
	mut committed := false
	mut indeterminate_sync := false
	defer {
		if !committed && !indeterminate_sync {
			rollback_allocated_pages(mut pager, mut newly_alloc)
		}
		if newly_alloc.cap > 0 {
			unsafe { newly_alloc.free() }
		}
	}
	mut to_free := []pages.PageId{cap: int(t.tree_height) + 2}
	defer {
		if to_free.cap > 0 {
			unsafe { to_free.free() }
		}
	}

	if t.tree_height == 0 {
		if t.entry_count >= t.cfg.max_entries {
			return errors.new_literal(err_budget_exceeded, .limit_exceeded, 'max_entries exceeded')
		}
		mut entries := []LeafEntry{cap: 1}
		entries << LeafEntry{
			key: clone_bytes(key)
			val: clone_bytes(value)
		}
		defer {
			for i in 0 .. entries.len {
				entries[i].destroy()
			}
			unsafe { entries.free() }
		}
		payload := encode_leaf_payload_for_cfg(entries, t.cfg)!
		defer {
			unsafe { payload.free() }
		}
		new_root := cow_write_page(mut pager, .index_leaf, payload, next_gen, mut newly_alloc)!
		if pager.durability() in [.fsync_data, .fsync_full] {
			pager.sync() or { return map_pages_error(err) }
		}
		target_meta := if next_gen % 2 == 0 && t.alt_meta_id.is_valid() {
			t.alt_meta_id
		} else {
			t.meta_id
		}
		new_meta := BTreeMeta{
			root_id:         new_root
			alt_meta_id:     t.alt_meta_id
			primary_meta_id: t.meta_id
			entry_count:     1
			generation:      next_gen
			height:          1
		}
		prev_slot_gen := if target_meta == t.alt_meta_id && t.generation == 1 {
			u64(0)
		} else {
			t.generation
		}
		syncs_before := pager.stats().syncs
		write_meta_page(mut pager, target_meta, new_meta) or {
			if pager.stats().syncs > syncs_before
				|| meta_slot_may_have_published(mut pager, target_meta, t.root_id, t.entry_count,
					prev_slot_gen, 0) {
				indeterminate_sync = true
				t.fenced = true
			}
			return err
		}
		if pager.durability() in [.fsync_data, .fsync_full] {
			pager.sync() or {
				indeterminate_sync = true
				t.fenced = true
				return map_pages_error(err)
			}
		}
		committed = true
		t.root_id = new_root
		t.entry_count = 1
		t.generation = next_gen
		t.tree_height = 1
		other_meta := if target_meta == t.meta_id { t.alt_meta_id } else { t.meta_id }
		if other_meta.is_valid() && other_meta != target_meta {
			write_meta_page(mut pager, other_meta, new_meta) or {
				t.fenced = true
				return err
			}
		}
		return
	}

	mut path := PathList{
		steps: []PathStep{cap: int(t.tree_height)}
	}
	defer {
		path.destroy()
	}
	mut pbuf := []u8{len: pager.page_size(), cap: pager.page_size()}
	defer {
		unsafe { pbuf.free() }
	}
	mut cur_pid := t.root_id
	for _ in 0 .. int(t.tree_height) - 1 {
		if cur_pid == t.meta_id || cur_pid == t.alt_meta_id {
			return errors.new_literal(err_corrupt_index, .corrupt, 'index node references meta page')
		}
		for s in path.steps {
			if s.page_id == cur_pid {
				return errors.new_literal(err_corrupt_index, .corrupt, 'cycle detected in btree pages')
			}
		}
		ikind, iplen := read_page_payload_into(mut pager, cur_pid, mut pbuf)!
		inode := decode_internal_payload(ikind, pbuf[..iplen])!
		cidx := find_child_index(inode.keys, key)
		next_pid := inode.children[cidx]
		path.steps << PathStep{
			page_id:   cur_pid
			child_idx: cidx
			node:      inode
		}
		cur_pid = next_pid
	}
	if cur_pid == t.meta_id || cur_pid == t.alt_meta_id {
		return errors.new_literal(err_corrupt_index, .corrupt, 'index leaf references meta page')
	}
	for s in path.steps {
		if s.page_id == cur_pid {
			return errors.new_literal(err_corrupt_index, .corrupt, 'cycle detected in btree pages')
		}
	}

	lkind, lplen := read_page_payload_into(mut pager, cur_pid, mut pbuf)!
	mut leaf := decode_leaf_payload(lkind, pbuf[..lplen])!
	defer {
		leaf.destroy()
	}

	pos, found := find_leaf_index(leaf.entries, key)
	if found && insert_only {
		return errors.new_literal(err_duplicate_key, .conflict, 'duplicate key')
	}
	mut new_entry_count := t.entry_count
	if !found {
		if t.entry_count >= t.cfg.max_entries {
			return errors.new_literal(err_budget_exceeded, .limit_exceeded, 'max_entries exceeded')
		}
		new_entry_count += 1
	}

	mut updated := []LeafEntry{cap: leaf.entries.len + 1}
	for i in 0 .. pos {
		updated << LeafEntry{
			key: clone_bytes(leaf.entries[i].key)
			val: clone_bytes(leaf.entries[i].val)
		}
	}
	updated << LeafEntry{
		key: clone_bytes(key)
		val: clone_bytes(value)
	}
	start_after := if found { pos + 1 } else { pos }
	for i in start_after .. leaf.entries.len {
		updated << LeafEntry{
			key: clone_bytes(leaf.entries[i].key)
			val: clone_bytes(leaf.entries[i].val)
		}
	}
	defer {
		for i in 0 .. updated.len {
			updated[i].destroy()
		}
		if updated.cap > 0 {
			unsafe { updated.free() }
		}
	}

	to_free << cur_pid
	mut has_split := false
	mut up_left := pages.PageId{}
	mut up_right := pages.PageId{}
	mut up_sep := []u8{}
	defer {
		if up_sep.cap > 0 {
			unsafe { up_sep.free() }
		}
	}

	if leaf_encoded_size_for_cfg(updated, t.cfg) <= payload_cap {
		lpayload := encode_leaf_payload_for_cfg(updated, t.cfg)!
		defer {
			unsafe { lpayload.free() }
		}
		up_left = cow_write_page(mut pager, .index_leaf, lpayload, next_gen, mut newly_alloc)!
	} else {
		// Scan all split points ordered by proximity to midpoint (handles non-monotonic prefix restart shifts).
		mut split_idx := find_valid_leaf_split_idx(updated, t.cfg, payload_cap, false)
		mut use_fallback := false
		if split_idx < 0 {
			split_idx = find_valid_leaf_split_idx(updated, t.cfg, payload_cap, true)
			use_fallback = true
		}
		if split_idx < 0 {
			return errors.new_literal(err_invalid_key, .invalid_input, 'leaf split exceeds page capacity')
		}
		left_payload := if use_fallback {
			encode_leaf_payload_fitting(updated[..split_idx], t.cfg, payload_cap)!
		} else {
			encode_leaf_payload_for_cfg(updated[..split_idx], t.cfg)!
		}
		defer {
			unsafe { left_payload.free() }
		}
		right_payload := if use_fallback {
			encode_leaf_payload_fitting(updated[split_idx..], t.cfg, payload_cap)!
		} else {
			encode_leaf_payload_for_cfg(updated[split_idx..], t.cfg)!
		}
		defer {
			unsafe { right_payload.free() }
		}
		up_left = cow_write_page(mut pager, .index_leaf, left_payload, next_gen, mut newly_alloc)!
		up_right = cow_write_page(mut pager, .index_leaf, right_payload, next_gen, mut newly_alloc)!
		up_sep = clone_bytes(updated[split_idx].key)
		has_split = true
	}

	for lvl := path.steps.len - 1; lvl >= 0; lvl-- {
		to_free << path.steps[lvl].page_id
		cidx := path.steps[lvl].child_idx
		old_node := &path.steps[lvl].node
		if !has_split {
			mut new_children := []pages.PageId{cap: old_node.children.len}
			defer {
				if new_children.cap > 0 {
					unsafe { new_children.free() }
				}
			}
			for i in 0 .. old_node.children.len {
				new_children << if i == cidx { up_left } else { old_node.children[i] }
			}
			ipayload := encode_internal_payload(new_children, old_node.keys)!
			defer {
				unsafe { ipayload.free() }
			}
			up_left = cow_write_page(mut pager, .index_internal, ipayload, next_gen, mut newly_alloc)!
		} else {
			mut new_children := []pages.PageId{cap: old_node.children.len + 1}
			defer {
				if new_children.cap > 0 {
					unsafe { new_children.free() }
				}
			}
			for i in 0 .. cidx {
				new_children << old_node.children[i]
			}
			new_children << up_left
			new_children << up_right
			for i in cidx + 1 .. old_node.children.len {
				new_children << old_node.children[i]
			}
			mut new_keys := []SepKey{cap: old_node.keys.len + 1}
			defer {
				for i in 0 .. new_keys.len {
					new_keys[i].destroy()
				}
				if new_keys.cap > 0 {
					unsafe { new_keys.free() }
				}
			}
			for i in 0 .. cidx {
				new_keys << SepKey{
					data: clone_bytes(old_node.keys[i].data)
				}
			}
			new_keys << SepKey{
				data: clone_bytes(up_sep)
			}
			for i in cidx .. old_node.keys.len {
				new_keys << SepKey{
					data: clone_bytes(old_node.keys[i].data)
				}
			}
			if internal_encoded_size(new_children.len, new_keys) <= payload_cap {
				ipayload := encode_internal_payload(new_children, new_keys)!
				defer {
					unsafe { ipayload.free() }
				}
				up_left = cow_write_page(mut pager, .index_internal, ipayload, next_gen, mut
					newly_alloc)!
				has_split = false
				if up_sep.cap > 0 {
					unsafe { up_sep.free() }
					up_sep = []u8{}
				}
			} else {
				mut mid := new_keys.len / 2
				if mid < 1 {
					mid = 1
				}
				for mid < new_keys.len - 1
					&& internal_encoded_size(new_children[mid + 1..].len, new_keys[mid + 1..]) > payload_cap {
					mid += 1
				}
				for mid > 1
					&& internal_encoded_size(new_children[..mid + 1].len, new_keys[..mid]) > payload_cap {
					mid -= 1
				}
				if internal_encoded_size(new_children[..mid + 1].len, new_keys[..mid]) > payload_cap
					|| internal_encoded_size(new_children[mid + 1..].len, new_keys[mid + 1..]) > payload_cap {
					return errors.new_literal(err_invalid_key, .invalid_input, 'internal split exceeds page capacity')
				}
				left_ip := encode_internal_payload(new_children[..mid + 1], new_keys[..mid])!
				right_ip := encode_internal_payload(new_children[mid + 1..], new_keys[mid + 1..]) or {
					unsafe { left_ip.free() }
					return err
				}
				up_left = cow_write_page(mut pager, .index_internal, left_ip, next_gen, mut newly_alloc) or {
					unsafe {
						left_ip.free()
						right_ip.free()
					}
					return err
				}
				unsafe { left_ip.free() }
				up_right = cow_write_page(mut pager, .index_internal, right_ip, next_gen, mut newly_alloc) or {
					unsafe { right_ip.free() }
					return err
				}
				unsafe { right_ip.free() }
				if up_sep.cap > 0 {
					unsafe { up_sep.free() }
				}
				up_sep = clone_bytes(new_keys[mid].data)
				has_split = true
			}
		}
	}

	mut final_root := up_left
	mut final_height := t.tree_height
	if has_split {
		if t.tree_height >= btree_max_height {
			return errors.new_literal(err_budget_exceeded, .limit_exceeded, 'btree max height exceeded')
		}
		mut root_children := [up_left, up_right]
		mut root_keys := [SepKey{
			data: up_sep
		}]
		defer {
			unsafe {
				root_children.free()
				root_keys.free()
			}
		}
		root_ip := encode_internal_payload(root_children, root_keys)!
		defer {
			unsafe { root_ip.free() }
		}
		final_root = cow_write_page(mut pager, .index_internal, root_ip, next_gen, mut newly_alloc)!
		final_height += 1
	}

	if pager.durability() in [.fsync_data, .fsync_full] {
		pager.sync() or { return map_pages_error(err) }
	}
	target_meta := if next_gen % 2 == 0 && t.alt_meta_id.is_valid() {
		t.alt_meta_id
	} else {
		t.meta_id
	}
	new_meta := BTreeMeta{
		root_id:         final_root
		alt_meta_id:     t.alt_meta_id
		primary_meta_id: t.meta_id
		entry_count:     new_entry_count
		generation:      next_gen
		height:          final_height
	}
	syncs_before := pager.stats().syncs
	write_meta_page(mut pager, target_meta, new_meta) or {
		if pager.stats().syncs > syncs_before
			|| meta_slot_may_have_published(mut pager, target_meta, t.root_id, t.entry_count,
				t.generation, t.tree_height) {
			indeterminate_sync = true
			t.fenced = true
		}
		return err
	}
	if pager.durability() in [.fsync_data, .fsync_full] {
		pager.sync() or {
			indeterminate_sync = true
			t.fenced = true
			return map_pages_error(err)
		}
	}

	committed = true
	free_superseded_pages(mut pager, mut to_free)
	t.root_id = final_root
	t.entry_count = new_entry_count
	t.generation = next_gen
	t.tree_height = final_height
	other_meta := if target_meta == t.meta_id { t.alt_meta_id } else { t.meta_id }
	if other_meta.is_valid() && other_meta != target_meta {
		write_meta_page(mut pager, other_meta, new_meta) or {
			t.fenced = true
			return err
		}
	}
}

// insert adds a new unique key/value entry atomically (CoW), failing with err_duplicate_key if present.
pub fn (mut t BPlusTree) insert(mut pager pages.Pager, key []u8, value []u8) ! {
	t.upsert_internal(mut pager, key, value, true)!
}

// put inserts or updates key with value atomically via CoW path update.
pub fn (mut t BPlusTree) put(mut pager pages.Pager, key []u8, value []u8) ! {
	t.upsert_internal(mut pager, key, value, false)!
}

// remove deletes key if present via CoW path update, returning RemoveResult{ removed }.
pub fn (mut t BPlusTree) remove(mut pager pages.Pager, key []u8) !RemoveResult {
	t.validate_op_pager(&pager)!
	if key.len == 0 || key.len > t.cfg.max_key_bytes {
		return errors.new_literal(err_invalid_key, .invalid_input, 'invalid key length')
	}
	if t.tree_height == 0 {
		return RemoveResult{
			removed: false
		}
	}

	mut path := PathList{
		steps: []PathStep{cap: int(t.tree_height)}
	}
	defer {
		path.destroy()
	}
	mut pbuf := []u8{len: pager.page_size(), cap: pager.page_size()}
	defer {
		unsafe { pbuf.free() }
	}
	mut cur_pid := t.root_id
	for _ in 0 .. int(t.tree_height) - 1 {
		if cur_pid == t.meta_id || cur_pid == t.alt_meta_id {
			return errors.new_literal(err_corrupt_index, .corrupt, 'index node references meta page')
		}
		for s in path.steps {
			if s.page_id == cur_pid {
				return errors.new_literal(err_corrupt_index, .corrupt, 'cycle detected in btree pages')
			}
		}
		ikind, iplen := read_page_payload_into(mut pager, cur_pid, mut pbuf)!
		inode := decode_internal_payload(ikind, pbuf[..iplen])!
		cidx := find_child_index(inode.keys, key)
		next_pid := inode.children[cidx]
		path.steps << PathStep{
			page_id:   cur_pid
			child_idx: cidx
			node:      inode
		}
		cur_pid = next_pid
	}
	if cur_pid == t.meta_id || cur_pid == t.alt_meta_id {
		return errors.new_literal(err_corrupt_index, .corrupt, 'index leaf references meta page')
	}
	for s in path.steps {
		if s.page_id == cur_pid {
			return errors.new_literal(err_corrupt_index, .corrupt, 'cycle detected in btree pages')
		}
	}

	lkind, lplen := read_page_payload_into(mut pager, cur_pid, mut pbuf)!
	mut leaf := decode_leaf_payload(lkind, pbuf[..lplen])!
	defer {
		leaf.destroy()
	}

	pos, found := find_leaf_index(leaf.entries, key)
	if !found {
		return RemoveResult{
			removed: false
		}
	}

	if t.generation == max_u64 {
		return errors.new_literal(err_budget_exceeded, .limit_exceeded, 'btree generation overflow')
	}
	next_gen := t.generation + 1
	new_entry_count := t.entry_count - 1

	mut newly_alloc := []pages.PageId{cap: int(t.tree_height) + 1}
	mut committed := false
	mut indeterminate_sync := false
	defer {
		if !committed && !indeterminate_sync {
			rollback_allocated_pages(mut pager, mut newly_alloc)
		}
		if newly_alloc.cap > 0 {
			unsafe { newly_alloc.free() }
		}
	}
	mut to_free := []pages.PageId{cap: int(t.tree_height) + 1}
	defer {
		if to_free.cap > 0 {
			unsafe { to_free.free() }
		}
	}

	if new_entry_count == 0 {
		for i in 0 .. path.steps.len {
			to_free << path.steps[i].page_id
		}
		to_free << cur_pid
		target_meta := if next_gen % 2 == 0 && t.alt_meta_id.is_valid() {
			t.alt_meta_id
		} else {
			t.meta_id
		}
		new_meta := BTreeMeta{
			root_id:         pages.PageId{}
			alt_meta_id:     t.alt_meta_id
			primary_meta_id: t.meta_id
			entry_count:     0
			generation:      next_gen
			height:          0
		}
		syncs_before := pager.stats().syncs
		write_meta_page(mut pager, target_meta, new_meta) or {
			if pager.stats().syncs > syncs_before
				|| meta_slot_may_have_published(mut pager, target_meta, t.root_id, t.entry_count,
					t.generation, t.tree_height) {
				indeterminate_sync = true
				t.fenced = true
			}
			return err
		}
		if pager.durability() in [.fsync_data, .fsync_full] {
			pager.sync() or {
				indeterminate_sync = true
				t.fenced = true
				return map_pages_error(err)
			}
		}
		committed = true
		free_superseded_pages(mut pager, mut to_free)
		t.root_id = pages.PageId{}
		t.entry_count = 0
		t.generation = next_gen
		t.tree_height = 0
		other_meta := if target_meta == t.meta_id { t.alt_meta_id } else { t.meta_id }
		if other_meta.is_valid() && other_meta != target_meta {
			write_meta_page(mut pager, other_meta, new_meta) or {
				t.fenced = true
				return err
			}
		}
		return RemoveResult{
			removed: true
		}
	}

	to_free << cur_pid
	mut child_deleted := false
	mut up_pid := pages.PageId{}

	if leaf.entries.len == 1 {
		child_deleted = true
	} else {
		mut updated := []LeafEntry{cap: leaf.entries.len - 1}
		for i in 0 .. leaf.entries.len {
			if i == pos {
				continue
			}
			updated << LeafEntry{
				key: clone_bytes(leaf.entries[i].key)
				val: clone_bytes(leaf.entries[i].val)
			}
		}
		defer {
			for i in 0 .. updated.len {
				updated[i].destroy()
			}
			if updated.cap > 0 {
				unsafe { updated.free() }
			}
		}
		payload_cap := pager.page_size() - pages.page_header_bytes
		lpayload := encode_leaf_payload_fitting(updated, t.cfg, payload_cap)!
		defer {
			unsafe { lpayload.free() }
		}
		up_pid = cow_write_page(mut pager, .index_leaf, lpayload, next_gen, mut newly_alloc)!
	}

	mut final_height := t.tree_height
	for lvl := path.steps.len - 1; lvl >= 0; lvl-- {
		to_free << path.steps[lvl].page_id
		cidx := path.steps[lvl].child_idx
		old_node := &path.steps[lvl].node
		if !child_deleted {
			mut new_children := []pages.PageId{cap: old_node.children.len}
			defer {
				if new_children.cap > 0 {
					unsafe { new_children.free() }
				}
			}
			for i in 0 .. old_node.children.len {
				new_children << if i == cidx { up_pid } else { old_node.children[i] }
			}
			ipayload := encode_internal_payload(new_children, old_node.keys)!
			defer {
				unsafe { ipayload.free() }
			}
			up_pid = cow_write_page(mut pager, .index_internal, ipayload, next_gen, mut newly_alloc)!
		} else {
			if old_node.children.len == 1 {
				// Sole child was deleted; propagate deletion up to parent.
				child_deleted = true
			} else if old_node.children.len == 2 && lvl == 0 {
				// Collapse root internal node with 1 remaining child.
				rem_pid := if cidx == 0 { old_node.children[1] } else { old_node.children[0] }
				up_pid = rem_pid
				child_deleted = false
				final_height -= 1
			} else {
				mut new_children := []pages.PageId{cap: old_node.children.len - 1}
				defer {
					if new_children.cap > 0 {
						unsafe { new_children.free() }
					}
				}
				for i in 0 .. old_node.children.len {
					if i != cidx {
						new_children << old_node.children[i]
					}
				}
				drop_key_idx := if cidx == 0 { 0 } else { cidx - 1 }
				mut new_keys := []SepKey{cap: old_node.keys.len - 1}
				defer {
					for i in 0 .. new_keys.len {
						new_keys[i].destroy()
					}
					if new_keys.cap > 0 {
						unsafe { new_keys.free() }
					}
				}
				for i in 0 .. old_node.keys.len {
					if i != drop_key_idx {
						new_keys << SepKey{
							data: clone_bytes(old_node.keys[i].data)
						}
					}
				}
				ipayload := encode_internal_payload(new_children, new_keys)!
				defer {
					unsafe { ipayload.free() }
				}
				up_pid = cow_write_page(mut pager, .index_internal, ipayload, next_gen, mut newly_alloc)!
				child_deleted = false
			}
		}
	}

	if newly_alloc.len > 0 && pager.durability() in [.fsync_data, .fsync_full] {
		pager.sync() or { return map_pages_error(err) }
	}
	target_meta := if next_gen % 2 == 0 && t.alt_meta_id.is_valid() {
		t.alt_meta_id
	} else {
		t.meta_id
	}
	new_meta := BTreeMeta{
		root_id:         up_pid
		alt_meta_id:     t.alt_meta_id
		primary_meta_id: t.meta_id
		entry_count:     new_entry_count
		generation:      next_gen
		height:          final_height
	}
	syncs_before := pager.stats().syncs
	write_meta_page(mut pager, target_meta, new_meta) or {
		if pager.stats().syncs > syncs_before
			|| meta_slot_may_have_published(mut pager, target_meta, t.root_id, t.entry_count,
				t.generation, t.tree_height) {
			indeterminate_sync = true
			t.fenced = true
		}
		return err
	}
	if pager.durability() in [.fsync_data, .fsync_full] {
		pager.sync() or {
			indeterminate_sync = true
			t.fenced = true
			return map_pages_error(err)
		}
	}
	committed = true
	free_superseded_pages(mut pager, mut to_free)
	t.root_id = up_pid
	t.entry_count = new_entry_count
	t.generation = next_gen
	t.tree_height = final_height
	other_meta := if target_meta == t.meta_id { t.alt_meta_id } else { t.meta_id }
	if other_meta.is_valid() && other_meta != target_meta {
		write_meta_page(mut pager, other_meta, new_meta) or {
			t.fenced = true
			return err
		}
	}
	return RemoveResult{
		removed: true
	}
}

// get looks up key from persisted pages, surfacing corruption explicitly as err_corrupt_index.
pub fn (mut t BPlusTree) get(mut pager pages.Pager, key []u8) !LookupResult {
	t.validate_op_pager(&pager)!
	if key.len == 0 || key.len > t.cfg.max_key_bytes {
		return errors.new_literal(err_invalid_key, .invalid_input, 'invalid key length')
	}
	if t.tree_height == 0 {
		return LookupResult{
			found:       false
			initialized: true
		}
	}
	mut pbuf := []u8{len: pager.page_size(), cap: pager.page_size()}
	defer {
		unsafe { pbuf.free() }
	}
	mut visited := [64]u64{}
	mut depth := 0
	mut cur_pid := t.root_id
	for _ in 0 .. int(t.tree_height) - 1 {
		if cur_pid == t.meta_id || cur_pid == t.alt_meta_id {
			return errors.new_literal(err_corrupt_index, .corrupt, 'index node references meta page')
		}
		for i in 0 .. depth {
			if visited[i] == cur_pid.raw() {
				return errors.new_literal(err_corrupt_index, .corrupt, 'cycle detected in btree pages')
			}
		}
		visited[depth] = cur_pid.raw()
		depth++
		ikind, iplen := read_page_payload_into(mut pager, cur_pid, mut pbuf)!
		mut inode := decode_internal_payload(ikind, pbuf[..iplen])!
		cidx := find_child_index(inode.keys, key)
		next_pid := inode.children[cidx]
		inode.destroy()
		cur_pid = next_pid
	}
	if cur_pid == t.meta_id || cur_pid == t.alt_meta_id {
		return errors.new_literal(err_corrupt_index, .corrupt, 'index leaf references meta page')
	}
	for i in 0 .. depth {
		if visited[i] == cur_pid.raw() {
			return errors.new_literal(err_corrupt_index, .corrupt, 'cycle detected in btree pages')
		}
	}
	lkind, lplen := read_page_payload_into(mut pager, cur_pid, mut pbuf)!
	if lkind != .index_leaf {
		return errors.new_literal(err_corrupt_index, .corrupt, 'unexpected page kind for btree leaf')
	}
	if is_leaf_v2_magic(pbuf[..lplen]) {
		return lookup_leaf_v2_payload(pbuf[..lplen], key)
	}
	mut leaf := decode_leaf_payload(lkind, pbuf[..lplen])!
	defer {
		leaf.destroy()
	}
	pos, found := find_leaf_index(leaf.entries, key)
	if !found {
		return LookupResult{
			found:       false
			initialized: true
		}
	}
	return LookupResult{
		found:       true
		val:         clone_bytes(leaf.entries[pos].val)
		initialized: true
	}
}

// range opens a lazy fallible RangeCursor over [start, end) pinned to the current generation.
pub fn (mut t BPlusTree) range(mut pager pages.Pager, start RangeBound, end RangeBound) !RangeCursor {
	t.validate_op_pager(&pager)!
	if start.mode == .unset || end.mode == .unset {
		return errors.new_literal(err_invalid_range, .invalid_input, 'range bound mode must not be unset')
	}
	if (start.mode == .inclusive || start.mode == .exclusive)
		&& (end.mode == .inclusive || end.mode == .exclusive) {
		if compare_bytes_lex(start.key, end.key) > 0 {
			return errors.new_literal(err_invalid_range, .invalid_input, 'range start exceeds end')
		}
	}
	mut pbuf := []u8{len: pager.page_size(), cap: pager.page_size()}
	defer {
		unsafe { pbuf.free() }
	}
	meta := read_latest_btree_meta(mut pager, t.meta_id, t.alt_meta_id, mut pbuf)!

	cloned_end := RangeBound{
		mode: end.mode
		key:  clone_bytes(end.key)
	}
	if meta.height == 0 {
		return RangeCursor{
			pager_id:    t.pager_id
			meta_id:     t.meta_id
			alt_meta_id: t.alt_meta_id
			gen_snap:    meta.generation
			initialized: true
			end_bound:   cloned_end
			done:        true
		}
	}

	mut frames := []CursorFrame{cap: int(meta.height)}
	mut cur_pid := meta.root_id
	for _ in 0 .. int(meta.height) - 1 {
		mut has_cycle := cur_pid == t.meta_id || cur_pid == t.alt_meta_id
		for f in frames {
			if f.page_id == cur_pid {
				has_cycle = true
				break
			}
		}
		if has_cycle {
			if cloned_end.key.cap > 0 {
				unsafe { cloned_end.key.free() }
			}
			if frames.cap > 0 {
				unsafe { frames.free() }
			}
			return errors.new_literal(err_corrupt_index, .corrupt, 'cycle detected in btree pages')
		}
		ikind, iplen := read_page_payload_into(mut pager, cur_pid, mut pbuf) or {
			if cloned_end.key.cap > 0 {
				unsafe { cloned_end.key.free() }
			}
			if frames.cap > 0 {
				unsafe { frames.free() }
			}
			return err
		}
		mut inode := decode_internal_payload(ikind, pbuf[..iplen]) or {
			if cloned_end.key.cap > 0 {
				unsafe { cloned_end.key.free() }
			}
			if frames.cap > 0 {
				unsafe { frames.free() }
			}
			return err
		}
		cidx := if start.mode == .unbounded {
			0
		} else {
			find_child_index(inode.keys, start.key)
		}
		next_pid := inode.children[cidx]
		kcount := inode.keys.len
		inode.destroy()
		frames << CursorFrame{
			page_id:   cur_pid
			child_idx: cidx
			key_count: kcount
		}
		cur_pid = next_pid
	}
	mut leaf_cycle := cur_pid == t.meta_id || cur_pid == t.alt_meta_id
	for f in frames {
		if f.page_id == cur_pid {
			leaf_cycle = true
			break
		}
	}
	if leaf_cycle {
		if cloned_end.key.cap > 0 {
			unsafe { cloned_end.key.free() }
		}
		if frames.cap > 0 {
			unsafe { frames.free() }
		}
		return errors.new_literal(err_corrupt_index, .corrupt, 'cycle detected in btree pages')
	}

	lkind, lplen := read_page_payload_into(mut pager, cur_pid, mut pbuf) or {
		if cloned_end.key.cap > 0 {
			unsafe { cloned_end.key.free() }
		}
		if frames.cap > 0 {
			unsafe { frames.free() }
		}
		return err
	}
	leaf := decode_leaf_payload(lkind, pbuf[..lplen]) or {
		if cloned_end.key.cap > 0 {
			unsafe { cloned_end.key.free() }
		}
		if frames.cap > 0 {
			unsafe { frames.free() }
		}
		return err
	}

	mut pos := 0
	if start.mode == .inclusive {
		for pos < leaf.entries.len && compare_bytes_lex(leaf.entries[pos].key, start.key) < 0 {
			pos += 1
		}
	} else if start.mode == .exclusive {
		for pos < leaf.entries.len && compare_bytes_lex(leaf.entries[pos].key, start.key) <= 0 {
			pos += 1
		}
	}

	return RangeCursor{
		pager_id:     t.pager_id
		meta_id:      t.meta_id
		alt_meta_id:  t.alt_meta_id
		gen_snap:     meta.generation
		tree_height:  meta.height
		initialized:  true
		end_bound:    cloned_end
		frames:       frames
		leaf_entries: leaf.entries
		leaf_pos:     pos
		done:         false
	}
}

fn (mut c RangeCursor) advance_to_next_leaf(mut pager pages.Pager, mut pbuf []u8) !bool {
	for i := c.frames.len - 1; i >= 0; i-- {
		if c.frames[i].child_idx < c.frames[i].key_count {
			c.frames[i].child_idx += 1
			// Truncate deeper frames
			for c.frames.len > i + 1 {
				c.frames.delete(c.frames.len - 1)
			}
			cur_pid := c.frames[i].page_id
			ikind, iplen := read_page_payload_into(mut pager, cur_pid, mut pbuf)!
			mut inode := decode_internal_payload(ikind, pbuf[..iplen])!
			mut next_pid := inode.children[c.frames[i].child_idx]
			inode.destroy()

			// Descend leftmost path until leaf
			for c.frames.len < int(c.tree_height) - 1 {
				if next_pid == c.meta_id || next_pid == c.alt_meta_id {
					return errors.new_literal(err_corrupt_index, .corrupt, 'index node references meta page')
				}
				for f in c.frames {
					if f.page_id == next_pid {
						return errors.new_literal(err_corrupt_index, .corrupt, 'cycle detected in btree pages')
					}
				}
				mkind, mplen := read_page_payload_into(mut pager, next_pid, mut pbuf)!
				mut mnode := decode_internal_payload(mkind, pbuf[..mplen])!
				c.frames << CursorFrame{
					page_id:   next_pid
					child_idx: 0
					key_count: mnode.keys.len
				}
				next_pid = mnode.children[0]
				mnode.destroy()
			}
			if next_pid == c.meta_id || next_pid == c.alt_meta_id {
				return errors.new_literal(err_corrupt_index, .corrupt, 'index leaf references meta page')
			}
			for f in c.frames {
				if f.page_id == next_pid {
					return errors.new_literal(err_corrupt_index, .corrupt, 'cycle detected in btree pages')
				}
			}

			lkind, lplen := read_page_payload_into(mut pager, next_pid, mut pbuf)!
			leaf := decode_leaf_payload(lkind, pbuf[..lplen])!

			for j in 0 .. c.leaf_entries.len {
				c.leaf_entries[j].destroy()
			}
			if c.leaf_entries.cap > 0 {
				unsafe { c.leaf_entries.free() }
			}
			c.leaf_entries = leaf.entries
			c.leaf_pos = 0
			return true
		}
	}
	return false
}

// next reads the next entry from pager, returning (IndexEntry{}, false) strictly at clean end.
// Propagates page corruption, I/O errors, cross-pager mismatch, and cursor invalidation explicitly.
pub fn (mut c RangeCursor) next(mut pager pages.Pager) !(IndexEntry, bool) {
	if !c.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'cursor is uninitialized')
	}
	if pager.id() != c.pager_id {
		return errors.new_literal(err_invalid_config, .invalid_input, 'pager mismatch')
	}
	if c.done {
		return IndexEntry{}, false
	}

	mut pbuf := []u8{len: pager.page_size(), cap: pager.page_size()}
	defer {
		unsafe { pbuf.free() }
	}
	meta := read_latest_btree_meta(mut pager, c.meta_id, c.alt_meta_id, mut pbuf)!
	if meta.generation != c.gen_snap {
		return errors.new_literal(err_cursor_invalidated, .conflict, 'tree mutated during range scan')
	}

	for c.leaf_pos >= c.leaf_entries.len {
		has_more := c.advance_to_next_leaf(mut pager, mut pbuf)!
		if !has_more {
			c.done = true
			return IndexEntry{}, false
		}
	}

	entry := &c.leaf_entries[c.leaf_pos]
	if c.end_bound.mode == .inclusive {
		if compare_bytes_lex(entry.key, c.end_bound.key) > 0 {
			c.done = true
			return IndexEntry{}, false
		}
	} else if c.end_bound.mode == .exclusive {
		if compare_bytes_lex(entry.key, c.end_bound.key) >= 0 {
			c.done = true
			return IndexEntry{}, false
		}
	}

	c.leaf_pos += 1
	return IndexEntry{
		key:         clone_bytes(entry.key)
		val:         clone_bytes(entry.val)
		initialized: true
	}, true
}

// destroy frees cursor resources idempotently under -gc none.
pub fn (mut c RangeCursor) destroy() {
	if !c.initialized {
		return
	}
	c.initialized = false
	c.done = true
	if c.end_bound.key.cap > 0 {
		unsafe { c.end_bound.key.free() }
	}
	c.end_bound = RangeBound{}
	if c.frames.cap > 0 {
		unsafe { c.frames.free() }
	}
	c.frames = []CursorFrame{}
	for i in 0 .. c.leaf_entries.len {
		c.leaf_entries[i].destroy()
	}
	if c.leaf_entries.cap > 0 {
		unsafe { c.leaf_entries.free() }
	}
	c.leaf_entries = []LeafEntry{}
}
