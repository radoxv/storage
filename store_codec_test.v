module storage

import base.errors
import codec

fn expect_store_codec_error(err IError, code int, category errors.Code) {
	defer {
		errors.destroy_error(err)
	}
	assert errors.code_of(err) == code
	assert errors.category_of(err) == category
}

fn expect_bad_superblock(raw []u8, page_size int, checksum codec.ChecksumPolicy) {
	if _ := decode_superblock(raw, page_size, checksum) {
		assert false
	} else {
		expect_store_codec_error(err, err_corrupt, .corrupt)
	}
}

fn test_store_superblock_rejects_truncation_and_corruption() ! {
	sb := StoreSuperblock{
		store_id:           1
		page_size:          512
		btree_meta_page_id: 3
		checkpoint_lsn:     4
		last_commit_ts:     5
		sb_generation:      6
	}
	mut raw := encode_superblock(sb, .crc32c)!
	mut unchecked := encode_superblock(sb, .none_checksum)!
	defer {
		unsafe {
			raw.free()
			unchecked.free()
		}
	}
	assert decode_superblock(raw, 512, .crc32c)! == StoreSuperblock{ ...sb, checksum_mode: 1 }
	expect_bad_superblock(raw[..raw.len - 1], 512, .crc32c)
	expect_bad_superblock(raw, 1024, .crc32c)
	expect_bad_superblock(raw, 512, .none_checksum)

	// Vary the magic, format version, reserved byte, and stored CRC independently.
	offsets := [0, 4, 7, store_superblock_bytes - 1]!
	for offset in offsets {
		raw[offset] ^= 1
		expect_bad_superblock(raw, 512, .crc32c)
		raw[offset] ^= 1
	}
	unchecked[store_superblock_bytes - 1] = 1
	expect_bad_superblock(unchecked, 512, .none_checksum)

	if mut unexpected := encode_superblock(sb, .unset) {
		unsafe { unexpected.free() }
		assert false
	} else {
		expect_store_codec_error(err, err_invalid_config, .invalid_input)
	}
}

fn expect_bad_kvtx(raw []u8) {
	if _, mut unexpected := decode_kvtx_payload(raw) {
		free_tx_ops(mut unexpected)
		assert false
	} else {
		expect_store_codec_error(err, err_corrupt, .corrupt)
	}
}

fn test_store_kvtx_rejects_truncated_or_malformed_frames() ! {
	mut ops := [
		TxOp{ key: [u8(`a`)], val: [u8(1), 2] },
		TxOp{ key: [u8(`b`)], val: [u8(3), 4] },
	]
	defer {
		free_tx_ops(mut ops)
	}
	mut raw := encode_kvtx_payload(1, ops)!
	defer {
		unsafe { raw.free() }
	}
	// KVTX v1 bytes written before the codec was consolidated.
	wire := [u8(`K`), `V`, `T`, `X`, 1, 0, 0, 0, 0, 0, 0, 0, 2, 0, 0, 0, 1, 1, 0, 0, 0, 2, 0, 0,
		0, `a`, 1, 2, 1, 1, 0, 0, 0, 2, 0, 0, 0, `b`, 3, 4]!
	assert raw.len == wire.len
	for offset, b in wire {
		assert raw[offset] == b
	}
	second := kvtx_header_bytes + kvtx_op_header_bytes + ops[0].key.len + ops[0].val.len
	expect_bad_kvtx(raw[..kvtx_header_bytes - 1])
	expect_bad_kvtx(raw[..second + kvtx_op_header_bytes - 1])
	expect_bad_kvtx(raw[..raw.len - 1])

	mut extended := []u8{len: raw.len + 1}
	defer {
		unsafe { extended.free() }
	}
	copy(mut extended, raw)
	expect_bad_kvtx(extended)

	// Corrupt frame magic, timestamp, operation count, or fields of the second op.
	offsets := [0, 4, 12, second, second, second + 1, second + 1]!
	replacements := [u8(0), 0, 99, 3, 2, 0, 0xff]!
	for i, offset in offsets {
		before := raw[offset]
		raw[offset] = replacements[i]
		expect_bad_kvtx(raw)
		raw[offset] = before
	}
}

fn test_store_kvtx_roundtrip_keeps_only_the_last_operation_for_a_key() ! {
	mut ops := []TxOp{cap: 16}
	defer {
		free_tx_ops(mut ops)
	}
	for i in 0 .. 17 {
		append_tx_op(mut ops, TxOp{
			key: [u8(i)]
			val: [u8(i + 1)]
		})
	}
	append_tx_op(mut ops, TxOp{
		key:       [u8(0)]
		is_delete: true
	})
	raw := encode_kvtx_payload(42, ops)!
	defer {
		unsafe { raw.free() }
	}
	ts, mut decoded := decode_kvtx_payload(raw)!
	defer {
		free_tx_ops(mut decoded)
	}
	assert ts == 42 && decoded.len == 17
	for i in 0 .. 16 {
		op := decoded[i]
		assert !op.is_delete && op.key.len == 1 && op.key[0] == u8(i + 1)
		assert op.val.len == 1 && op.val[0] == u8(i + 2)
	}
	tombstone := decoded[16]
	assert tombstone.is_delete && tombstone.key.len == 1 && tombstone.key[0] == 0
	assert tombstone.val.len == 0
}

fn test_store_btree_value_rejects_truncated_or_zero_commit_timestamp() ! {
	raw := encode_btree_val(0, []u8{})!
	defer {
		unsafe { raw.free() }
	}
	for end in 7 .. 9 {
		if _, mut unexpected := decode_btree_val(raw[..end]) {
			unsafe { unexpected.free() }
			assert false
		} else {
			expect_store_codec_error(err, err_corrupt, .corrupt)
		}
	}
}
