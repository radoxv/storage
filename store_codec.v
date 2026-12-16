module storage

import base.errors
import codec
import storage.pages

const store_superblock_bytes = 56
const kvtx_header_bytes = 16
const kvtx_op_header_bytes = 9
const kvtx_magic = [u8(`K`), `V`, `T`, `X`]!

struct StoreSuperblock {
	store_id           u64
	page_size          u32
	checksum_mode      u8
	btree_meta_page_id u64
	checkpoint_lsn     u64
	last_commit_ts     u64
	sb_generation      u64
}

struct TxOp {
mut:
	is_delete   bool
	baseline_ts u64
	key         []u8
	val         []u8
}

fn (mut o TxOp) destroy() {
	if o.key.cap > 0 {
		unsafe { o.key.free() }
	}
	if o.val.cap > 0 {
		unsafe { o.val.free() }
	}
	o.key = []u8{}
	o.val = []u8{}
}

fn free_tx_ops(mut ops []TxOp) {
	for i in 0 .. ops.len {
		ops[i].destroy()
	}
	if ops.cap > 0 {
		unsafe { ops.free() }
	}
	ops = []TxOp{}
}

fn append_tx_op(mut ops []TxOp, op TxOp) {
	if ops.len >= ops.cap {
		new_cap := if ops.cap == 0 { 16 } else { ops.cap * 2 }
		mut next := []TxOp{cap: new_cap}
		for i in 0 .. ops.len {
			next << ops[i]
		}
		if ops.cap > 0 {
			unsafe { ops.free() }
		}
		ops = unsafe { next }
	}
	ops << op
}

fn clone_bytes(src []u8) []u8 {
	if src.len == 0 {
		return []u8{}
	}
	mut out := []u8{len: src.len, cap: src.len}
	for i in 0 .. src.len {
		out[i] = src[i]
	}
	return out
}

fn store_codec_limits(frame_bytes u64) codec.Limits {
	lim := if frame_bytes < 64 { u64(64) } else { frame_bytes }
	elems := if lim > u64(max_int) { max_int } else { int(lim) }
	return codec.Limits{
		max_frame_bytes:   lim
		max_nesting_depth: 1
		max_elements:      elems
		max_string_bytes:  lim
	}
}

fn checksum_policy_to_byte(p codec.ChecksumPolicy) !u8 {
	return match p {
		.crc32c { u8(1) }
		.none_checksum { u8(2) }
		.unset { errors.new_literal(err_invalid_config, .invalid_input, 'checksum policy unset') }
	}
}

fn encode_superblock(sb StoreSuperblock, checksum codec.ChecksumPolicy) ![]u8 {
	cmode := checksum_policy_to_byte(checksum)!
	mut buf := []u8{len: store_superblock_bytes, cap: store_superblock_bytes}
	mut ok := false
	defer {
		if !ok && buf.cap > 0 {
			unsafe { buf.free() }
		}
	}
	mut w := codec.new_writer_into(mut buf, .little, store_codec_limits(u64(store_superblock_bytes))) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'failed to initialize superblock writer')
	}
	w.write_u8(store_superblock_magic[0]) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'superblock encode failed')
	}
	w.write_u8(store_superblock_magic[1]) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'superblock encode failed')
	}
	w.write_u8(store_superblock_magic[2]) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'superblock encode failed')
	}
	w.write_u8(store_superblock_magic[3]) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'superblock encode failed')
	}
	w.write_u16_le(store_format_version) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'superblock encode failed')
	}
	w.write_u8(cmode) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'superblock encode failed')
	}
	w.write_u8(u8(0)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'superblock encode failed')
	}
	w.write_u64_le(sb.store_id) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'superblock encode failed')
	}
	w.write_u32_le(sb.page_size) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'superblock encode failed')
	}
	w.write_u64_le(sb.btree_meta_page_id) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'superblock encode failed')
	}
	w.write_u64_le(sb.checkpoint_lsn) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'superblock encode failed')
	}
	w.write_u64_le(sb.last_commit_ts) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'superblock encode failed')
	}
	w.write_u64_le(sb.sb_generation) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'superblock encode failed')
	}
	crc := if checksum == .crc32c { pages.crc32c(buf[0..52]) } else { u32(0) }
	w.write_u32_le(crc) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'superblock encode failed')
	}
	ok = true
	return buf
}

fn decode_superblock(buf []u8, expected_page_size int, expected_checksum codec.ChecksumPolicy) !StoreSuperblock {
	if buf.len != store_superblock_bytes {
		return errors.new_literal(err_corrupt, .corrupt, 'invalid superblock length')
	}
	expected_cmode := checksum_policy_to_byte(expected_checksum)!
	mut r := codec.new_reader(buf, .little, store_codec_limits(u64(store_superblock_bytes))) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'failed to initialize superblock reader')
	}
	m0 := r.read_u8() or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'corrupt superblock header')
	}
	m1 := r.read_u8() or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'corrupt superblock header')
	}
	m2 := r.read_u8() or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'corrupt superblock header')
	}
	m3 := r.read_u8() or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'corrupt superblock header')
	}
	if m0 != store_superblock_magic[0] || m1 != store_superblock_magic[1]
		|| m2 != store_superblock_magic[2] || m3 != store_superblock_magic[3] {
		return errors.new_literal(err_corrupt, .corrupt, 'superblock magic mismatch')
	}
	ver := r.read_u16_le() or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'corrupt superblock version')
	}
	if ver != store_format_version {
		return errors.new_literal(err_corrupt, .corrupt, 'unsupported superblock version')
	}
	cmode := r.read_u8() or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'corrupt superblock checksum mode')
	}
	reserved := r.read_u8() or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'corrupt superblock reserved byte')
	}
	if cmode != expected_cmode || reserved != 0 {
		return errors.new_literal(err_corrupt, .corrupt, 'superblock checksum policy mismatch')
	}
	store_id := r.read_u64_le() or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'corrupt superblock store_id')
	}
	pg_sz := r.read_u32_le() or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'corrupt superblock page_size')
	}
	btree_meta := r.read_u64_le() or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'corrupt superblock btree_meta_page_id')
	}
	ckpt_lsn := r.read_u64_le() or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'corrupt superblock checkpoint_lsn')
	}
	last_ts := r.read_u64_le() or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'corrupt superblock last_commit_ts')
	}
	sb_gen := r.read_u64_le() or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'corrupt superblock sb_generation')
	}
	crc := r.read_u32_le() or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'corrupt superblock crc')
	}
	if expected_checksum == .crc32c {
		computed := pages.crc32c(buf[0..52])
		if crc != computed {
			return errors.new_literal(err_corrupt, .corrupt, 'superblock crc32c mismatch')
		}
	} else if crc != 0 {
		return errors.new_literal(err_corrupt, .corrupt, 'unexpected non-zero superblock crc')
	}
	if store_id == 0 || pg_sz != u32(expected_page_size) || btree_meta < 3 || sb_gen == 0 {
		return errors.new_literal(err_corrupt, .corrupt, 'superblock invariants violated')
	}
	return StoreSuperblock{
		store_id:           store_id
		page_size:          pg_sz
		checksum_mode:      cmode
		btree_meta_page_id: btree_meta
		checkpoint_lsn:     ckpt_lsn
		last_commit_ts:     last_ts
		sb_generation:      sb_gen
	}
}

fn encode_kvtx_payload(commit_ts u64, ops []TxOp) ![]u8 {
	mut total := u64(kvtx_header_bytes)
	mut unique_cnt := u32(0)
	for i in 0 .. ops.len {
		mut shadowed := false
		for j := i + 1; j < ops.len; j++ {
			if pages.equal_bytes(ops[i].key, ops[j].key) {
				shadowed = true
				break
			}
		}
		if shadowed {
			continue
		}
		val_len := if ops[i].is_delete { u64(0) } else { u64(ops[i].val.len) }
		total += u64(kvtx_op_header_bytes) + u64(ops[i].key.len) + val_len
		if total > u64(max_int) {
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'kvtx payload size overflow')
		}
		unique_cnt++
	}
	mut buf := []u8{len: int(total), cap: int(total)}
	mut ok := false
	defer {
		if !ok && buf.cap > 0 {
			unsafe { buf.free() }
		}
	}
	mut w := codec.new_writer_into(mut buf, .little, store_codec_limits(total)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'failed to init kvtx writer')
	}
	w.write_u8(kvtx_magic[0]) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'kvtx encode failed')
	}
	w.write_u8(kvtx_magic[1]) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'kvtx encode failed')
	}
	w.write_u8(kvtx_magic[2]) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'kvtx encode failed')
	}
	w.write_u8(kvtx_magic[3]) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'kvtx encode failed')
	}
	w.write_u64_le(commit_ts) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'kvtx encode failed')
	}
	w.write_u32_le(unique_cnt) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'kvtx encode failed')
	}
	for i in 0 .. ops.len {
		mut shadowed := false
		for j := i + 1; j < ops.len; j++ {
			if pages.equal_bytes(ops[i].key, ops[j].key) {
				shadowed = true
				break
			}
		}
		if shadowed {
			continue
		}
		op_code := if ops[i].is_delete { u8(2) } else { u8(1) }
		val_len := if ops[i].is_delete { u32(0) } else { u32(ops[i].val.len) }
		w.write_u8(op_code) or {
			errors.destroy_error(err)
			return errors.new_literal(err_corrupt, .corrupt, 'kvtx encode failed')
		}
		w.write_u32_le(u32(ops[i].key.len)) or {
			errors.destroy_error(err)
			return errors.new_literal(err_corrupt, .corrupt, 'kvtx encode failed')
		}
		w.write_u32_le(val_len) or {
			errors.destroy_error(err)
			return errors.new_literal(err_corrupt, .corrupt, 'kvtx encode failed')
		}
		for b in ops[i].key {
			w.write_u8(b) or {
				errors.destroy_error(err)
				return errors.new_literal(err_corrupt, .corrupt, 'kvtx encode failed')
			}
		}
		if !ops[i].is_delete {
			for b in ops[i].val {
				w.write_u8(b) or {
					errors.destroy_error(err)
					return errors.new_literal(err_corrupt, .corrupt, 'kvtx encode failed')
				}
			}
		}
	}
	ok = true
	return buf
}

fn decode_kvtx_payload(buf []u8) !(u64, []TxOp) {
	if buf.len < kvtx_header_bytes {
		return errors.new_literal(err_corrupt, .corrupt, 'kvtx payload too short')
	}
	mut r := codec.new_reader(buf, .little, store_codec_limits(u64(buf.len))) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'kvtx reader init failed')
	}
	m0 := r.read_u8() or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'corrupt kvtx header')
	}
	m1 := r.read_u8() or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'corrupt kvtx header')
	}
	m2 := r.read_u8() or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'corrupt kvtx header')
	}
	m3 := r.read_u8() or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'corrupt kvtx header')
	}
	if m0 != kvtx_magic[0] || m1 != kvtx_magic[1] || m2 != kvtx_magic[2] || m3 != kvtx_magic[3] {
		return errors.new_literal(err_corrupt, .corrupt, 'kvtx magic mismatch')
	}
	commit_ts := r.read_u64_le() or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'corrupt kvtx commit_ts')
	}
	op_count := r.read_u32_le() or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'corrupt kvtx op_count')
	}
	if commit_ts == 0 {
		return errors.new_literal(err_corrupt, .corrupt, 'kvtx commit_ts must be positive')
	}
	if u64(op_count) > u64(buf.len - kvtx_header_bytes) / u64(kvtx_op_header_bytes) {
		return errors.new_literal(err_corrupt, .corrupt, 'kvtx op_count exceeds payload length')
	}
	mut ops := []TxOp{cap: int(op_count)}
	mut ok := false
	defer {
		if !ok {
			free_tx_ops(mut ops)
		}
	}
	mut pos := kvtx_header_bytes
	for _ in 0 .. int(op_count) {
		if pos + kvtx_op_header_bytes > buf.len {
			return errors.new_literal(err_corrupt, .corrupt, 'kvtx truncated op header')
		}
		op_code := r.read_u8() or {
			errors.destroy_error(err)
			return errors.new_literal(err_corrupt, .corrupt, 'corrupt kvtx op')
		}
		if op_code != 1 && op_code != 2 {
			return errors.new_literal(err_corrupt, .corrupt, 'invalid kvtx op code')
		}
		klen := r.read_u32_le() or {
			errors.destroy_error(err)
			return errors.new_literal(err_corrupt, .corrupt, 'corrupt kvtx key_len')
		}
		vlen := r.read_u32_le() or {
			errors.destroy_error(err)
			return errors.new_literal(err_corrupt, .corrupt, 'corrupt kvtx val_len')
		}
		pos += kvtx_op_header_bytes
		if klen == 0 || (op_code == 2 && vlen != 0) {
			return errors.new_literal(err_corrupt, .corrupt, 'invalid kvtx key/value lengths')
		}
		if u64(pos) + u64(klen) + u64(vlen) > u64(buf.len) {
			return errors.new_literal(err_corrupt, .corrupt, 'kvtx op exceeds payload length')
		}
		mut key := []u8{len: int(klen), cap: int(klen)}
		for j in 0 .. int(klen) {
			key[j] = r.read_u8() or {
				unsafe { key.free() }
				errors.destroy_error(err)
				return errors.new_literal(err_corrupt, .corrupt, 'corrupt kvtx key bytes')
			}
		}
		pos += int(klen)
		mut val := []u8{}
		if vlen > 0 {
			val = []u8{len: int(vlen), cap: int(vlen)}
			for j in 0 .. int(vlen) {
				val[j] = r.read_u8() or {
					unsafe {
						key.free()
						val.free()
					}
					errors.destroy_error(err)
					return errors.new_literal(err_corrupt, .corrupt, 'corrupt kvtx val bytes')
				}
			}
			pos += int(vlen)
		}
		ops << TxOp{
			is_delete: op_code == 2
			key:       key
			val:       val
		}
	}
	if pos != buf.len {
		return errors.new_literal(err_corrupt, .corrupt, 'kvtx trailing bytes')
	}
	ok = true
	return commit_ts, ops
}

fn encode_btree_val(commit_ts u64, val []u8) ![]u8 {
	total := 8 + val.len
	mut buf := []u8{len: total, cap: total}
	mut ok := false
	defer {
		if !ok && buf.cap > 0 {
			unsafe { buf.free() }
		}
	}
	mut w := codec.new_writer_into(mut buf[0..8], .little, store_codec_limits(64)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'btree val writer init failed')
	}
	w.write_u64_le(commit_ts) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'btree val encode failed')
	}
	for i in 0 .. val.len {
		buf[8 + i] = val[i]
	}
	ok = true
	return buf
}

fn decode_btree_val(buf []u8) !(u64, []u8) {
	if buf.len < 8 {
		return errors.new_literal(err_corrupt, .corrupt, 'btree value too short for commit_ts')
	}
	mut r := codec.new_reader(buf[0..8], .little, store_codec_limits(64)) or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'btree val reader init failed')
	}
	ts := r.read_u64_le() or {
		errors.destroy_error(err)
		return errors.new_literal(err_corrupt, .corrupt, 'corrupt btree commit_ts')
	}
	if ts == 0 {
		return errors.new_literal(err_corrupt, .corrupt, 'btree commit_ts must be positive')
	}
	return ts, clone_bytes(buf[8..])
}
