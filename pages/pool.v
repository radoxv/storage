module pages

import base.errors
import collections.hash
import memory
import sync.stdatomic

// Work around V 0.5.3 -skip-unused dropping collections__hash__HashMap_u64__int
// from generated C when downstream modules import storage.journal without calling
// BufferPool methods directly.
fn init() {
	m := hash.HashMap[u64, int]{}
	_ = m.len()
}

struct PoolIdCounter {
mut:
	next u64 = 1
}

const pool_id_counter = PoolIdCounter{}

fn next_pool_id() u64 {
	ptr := unsafe { &u64(&pool_id_counter.next) }
	for {
		cur := stdatomic.load_u64(ptr)
		if stdatomic.compare_and_swap_u64(ptr, cur, cur + 1) {
			return cur
		}
	}
	return 0
}

// FrameHandle is an opaque generational pin token bound to one BufferPool frame and PageId.
// Stale, unpinned, evicted, or cross-pool handles fail closed with err_not_pinned.
pub struct FrameHandle {
	pool_id    u64
	frame_idx  int
	pg_id      PageId
	generation u64
	valid      bool
}

// page_id returns the PageId associated with h.
pub fn (h FrameHandle) page_id() PageId {
	return h.pg_id
}

// is_valid reports whether h carries non-zero pool, page, and generation metadata.
pub fn (h FrameHandle) is_valid() bool {
	return h.valid && h.pool_id > 0 && h.pg_id.is_valid() && h.generation > 0
}

// BufferPoolConfig configures a pinned Clock BufferPool bound to one Pager.
pub struct BufferPoolConfig {
pub:
	pool_capacity      int
	dirty_flush_policy DirtyFlushPolicy
	hash_seed          hash.HashSeed
}

// validate verifies BufferPoolConfig bounds and explicit dirty flush policy.
pub fn (c BufferPoolConfig) validate() ! {
	if c.pool_capacity <= 0 || c.dirty_flush_policy == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid buffer pool config')
	}
}

// BufferPoolStats captures BufferPool residency, pin, dirty, and eviction counters.
pub struct BufferPoolStats {
pub:
	capacity      int
	resident      int
	pinned_frames int
	dirty_frames  int
	min_dirty_lsn u64
	hits          u64
	misses        u64
	evictions     u64
	flushes       u64
}

struct FrameSlot {
mut:
	occupied      bool
	pg_id         PageId
	kind          PageKind
	lsn           u64
	rec_lsn       u64
	pin_count     int
	ref_bit       bool
	dirty         bool
	alloc_gen     u64
	payload_len   int
	active_tokens []u64
	data          []u8
}

// BufferPool caches fixed-size pages with pin-protected Clock eviction.
// Binds to pager.id() without retaining &Pager; call destroy() idempotently under -gc none.
pub struct BufferPool {
mut:
	pool_id        u64
	pager_id       u64
	pg_size        int
	cap            int
	clock_hand     int
	next_pin_token u64 = 1
	frames         []FrameSlot
	page_table     hash.HashMap[u64, int]
	hits           u64
	misses         u64
	evictions      u64
	flushes        u64
	flush_policy   DirtyFlushPolicy
	initialized    bool
}

fn next_pow2_at_least_4(n int) int {
	mut p := 4
	for p < n {
		if p > max_int / 2 {
			return p
		}
		p *= 2
	}
	return p
}

// new_buffer_pool constructs a BufferPool bound to pager's identity and page size.
pub fn new_buffer_pool(pager &Pager, cfg BufferPoolConfig) !BufferPool {
	pager.check_ready()!
	cfg.validate()!
	if cfg.pool_capacity > max_int / 4 {
		return errors.new_literal(err_overflow, .invalid_input, 'pool_capacity too large')
	}
	map_cap := next_pow2_at_least_4(cfg.pool_capacity * 2)
	mut pt := hash.new_hash_map[u64, int](hash.HashMapConfig{
		initial_cap:  map_cap
		max_cap:      map_cap
		max_load_num: 3
		max_load_den: 4
		seed:         cfg.hash_seed
	}, hash.hash_u64_key, hash.eq_u64)!
	mut ok := false
	defer {
		if !ok {
			pt.destroy()
		}
	}
	mut frames := []FrameSlot{len: cfg.pool_capacity, cap: cfg.pool_capacity}
	defer {
		if !ok {
			for i in 0 .. frames.len {
				if frames[i].active_tokens.cap > 0 {
					unsafe { frames[i].active_tokens.free() }
				}
				if frames[i].data.cap > 0 {
					unsafe { frames[i].data.free() }
				}
			}
			unsafe { frames.free() }
		}
	}
	pg_sz := pager.page_size()
	for i in 0 .. cfg.pool_capacity {
		frames[i].active_tokens = []u64{cap: 8}
		frames[i].data = []u8{len: pg_sz, cap: pg_sz}
	}
	ok = true
	return BufferPool{
		pool_id:        next_pool_id()
		pager_id:       pager.id()
		pg_size:        pg_sz
		cap:            cfg.pool_capacity
		clock_hand:     0
		next_pin_token: 1
		frames:         frames
		page_table:     pt
		flush_policy:   cfg.dirty_flush_policy
		initialized:    true
	}
}

fn (bp &BufferPool) check_ready_with_pager(pager &Pager) ! {
	if !bp.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'buffer pool uninitialized')
	}
	pager.check_ready()!
	if pager.id() != bp.pager_id {
		return errors.new_literal(err_invalid_config, .invalid_input, 'pager identity mismatch')
	}
}

fn find_token_index(tokens []u64, tok u64) int {
	for i in 0 .. tokens.len {
		if tokens[i] == tok {
			return i
		}
	}
	return -1
}

fn append_token(mut tokens []u64, tok u64) {
	if tokens.len < tokens.cap {
		tokens << tok
		return
	}
	new_cap := if tokens.cap == 0 { 8 } else { tokens.cap * 2 }
	mut next := []u64{cap: new_cap}
	for t in tokens {
		next << t
	}
	next << tok
	if tokens.cap > 0 {
		unsafe { tokens.free() }
	}
	unsafe {
		tokens = next
	}
}

fn (bp &BufferPool) validate_pinned_handle(handle FrameHandle) !int {
	if !bp.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'buffer pool uninitialized')
	}
	if !handle.is_valid() || handle.pool_id != bp.pool_id || handle.frame_idx < 0
		|| handle.frame_idx >= bp.cap {
		return errors.new_literal(err_not_pinned, .invalid_input, 'invalid frame handle')
	}
	slot := &bp.frames[handle.frame_idx]
	if !slot.occupied || slot.pg_id.raw() != handle.pg_id.raw() || slot.pin_count <= 0
		|| find_token_index(slot.active_tokens, handle.generation) < 0 {
		return errors.new_literal(err_not_pinned, .invalid_input, 'stale or unpinned frame handle')
	}
	return handle.frame_idx
}

fn (mut bp BufferPool) drop_slot(idx int) {
	if !bp.frames[idx].occupied {
		return
	}
	_ = bp.page_table.remove(bp.frames[idx].pg_id.raw())
	bp.frames[idx].occupied = false
	bp.frames[idx].pg_id = PageId{}
	bp.frames[idx].kind = .unset
	bp.frames[idx].lsn = 0
	bp.frames[idx].rec_lsn = 0
	bp.frames[idx].pin_count = 0
	bp.frames[idx].ref_bit = false
	bp.frames[idx].dirty = false
	bp.frames[idx].alloc_gen = 0
	bp.frames[idx].payload_len = 0
	bp.frames[idx].active_tokens.clear()
}

fn (mut bp BufferPool) select_victim_slot() !int {
	for i in 0 .. bp.cap {
		if !bp.frames[i].occupied {
			return i
		}
	}
	limit := bp.cap * 2
	for _ in 0 .. limit {
		idx := bp.clock_hand
		bp.clock_hand = (bp.clock_hand + 1) % bp.cap
		if bp.frames[idx].pin_count > 0 {
			continue
		}
		if bp.frames[idx].ref_bit {
			bp.frames[idx].ref_bit = false
			continue
		}
		return idx
	}
	return errors.new_literal(err_pool_pinned, .unavailable, 'all buffer pool frames are pinned')
}

fn (mut bp BufferPool) flush_slot(mut pager Pager, idx int, durable_wal_lsn u64) ! {
	slot := &bp.frames[idx]
	if !slot.occupied || !slot.dirty {
		return
	}
	if !pager.is_page_allocated(slot.pg_id) || pager.alloc_gen(slot.pg_id) != slot.alloc_gen {
		if slot.pin_count > 0 {
			return errors.new_literal(err_pool_pinned, .unavailable, 'stale dirty frame is pinned')
		}
		bp.drop_slot(idx)
		return
	}
	if slot.lsn > durable_wal_lsn {
		return errors.new_literal(err_wal_order_violation, .conflict, 'dirty frame lsn exceeds durable wal lsn')
	}
	payload := if slot.payload_len > 0 {
		slot.data[page_header_bytes..page_header_bytes + slot.payload_len]
	} else {
		[]u8{}
	}
	pager.write_frame_params(slot.pg_id, slot.kind, slot.lsn, payload)!
	bp.frames[idx].dirty = false
	bp.frames[idx].rec_lsn = 0
	bp.flushes++
}

// invalidate removes id from the buffer pool without flushing, failing with err_pool_pinned if pinned.
pub fn (mut bp BufferPool) invalidate(id PageId) ! {
	if !bp.initialized {
		return errors.new_literal(err_uninitialized, .invalid_input, 'buffer pool uninitialized')
	}
	if !id.is_valid() {
		return errors.new_literal(err_invalid_page_id, .invalid_input, 'invalid page id')
	}
	if idx := bp.page_table.get(id.raw()) {
		if bp.frames[idx].pin_count > 0 || bp.frames[idx].active_tokens.len > 0 {
			return errors.new_literal(err_pool_pinned, .unavailable, 'cannot invalidate pinned frame')
		}
		bp.drop_slot(idx)
	}
}

// pin ensures id is resident and increments its pin count, enforcing durable_wal_lsn on any
// dirty victim evicted by Clock sweep. Returns a unique per-pin FrameHandle.
pub fn (mut bp BufferPool) pin(mut pager Pager, id PageId, durable_wal_lsn u64) !FrameHandle {
	bp.check_ready_with_pager(pager)!
	if !id.is_valid() {
		return errors.new_literal(err_invalid_page_id, .invalid_input, 'invalid page id')
	}
	cur_gen := pager.alloc_gen(id)
	if idx := bp.page_table.get(id.raw()) {
		if bp.frames[idx].alloc_gen == cur_gen {
			tok := bp.next_pin_token
			bp.next_pin_token++
			append_token(mut bp.frames[idx].active_tokens, tok)
			bp.frames[idx].pin_count++
			bp.frames[idx].ref_bit = true
			bp.hits++
			return FrameHandle{
				pool_id:    bp.pool_id
				frame_idx:  idx
				pg_id:      id
				generation: tok
				valid:      true
			}
		}
		if bp.frames[idx].pin_count > 0 {
			return errors.new_literal(err_pool_pinned, .unavailable, 'stale frame is still pinned')
		}
		bp.drop_slot(idx)
	}
	victim_idx := bp.select_victim_slot()!
	was_occupied := bp.frames[victim_idx].occupied
	victim_dirty := was_occupied && bp.frames[victim_idx].dirty
	if victim_dirty && pager.is_page_allocated(bp.frames[victim_idx].pg_id)
		&& pager.alloc_gen(bp.frames[victim_idx].pg_id) == bp.frames[victim_idx].alloc_gen
		&& bp.frames[victim_idx].lsn > durable_wal_lsn {
		return errors.new_literal(err_wal_order_violation, .conflict, 'dirty frame lsn exceeds durable wal lsn')
	}
	mut pg := pager.read_page(id)!
	defer {
		pg.destroy()
	}
	if victim_dirty {
		bp.flush_slot(mut pager, victim_idx, durable_wal_lsn)!
	}
	if was_occupied && bp.frames[victim_idx].occupied {
		_ = bp.page_table.remove(bp.frames[victim_idx].pg_id.raw())
		bp.evictions++
	}
	bp.page_table.insert(id.raw(), victim_idx)!
	tok := bp.next_pin_token
	bp.next_pin_token++
	bp.frames[victim_idx].occupied = true
	bp.frames[victim_idx].pg_id = id
	bp.frames[victim_idx].kind = pg.kind()
	bp.frames[victim_idx].lsn = pg.lsn()
	bp.frames[victim_idx].rec_lsn = 0
	bp.frames[victim_idx].active_tokens.clear()
	append_token(mut bp.frames[victim_idx].active_tokens, tok)
	bp.frames[victim_idx].pin_count = 1
	bp.frames[victim_idx].ref_bit = true
	bp.frames[victim_idx].dirty = false
	bp.frames[victim_idx].alloc_gen = pager.alloc_gen(id)
	plen := pg.payload_len()
	bp.frames[victim_idx].payload_len = plen
	pv := pg.payload_view()
	for i in 0 .. plen {
		bp.frames[victim_idx].data[page_header_bytes + i] = pv[i]
	}
	for i in page_header_bytes + plen .. bp.pg_size {
		bp.frames[victim_idx].data[i] = 0
	}
	bp.misses++
	return FrameHandle{
		pool_id:    bp.pool_id
		frame_idx:  victim_idx
		pg_id:      id
		generation: tok
		valid:      true
	}
}

// unpin decrements the pinned frame's count and optionally marks it dirty at new_lsn.
// Under DirtyFlushPolicy.write_through, dirty unpin immediately flushes the page to pager
// respecting durable_wal_lsn (failing atomically on WAL ordering violation without losing pin state).
pub fn (mut bp BufferPool) unpin(mut pager Pager, handle FrameHandle, dirty bool, new_lsn u64, durable_wal_lsn u64) ! {
	bp.check_ready_with_pager(pager)!
	idx := bp.validate_pinned_handle(handle)!
	if dirty {
		if new_lsn > 0 && new_lsn < bp.frames[idx].lsn {
			return errors.new_literal(err_invalid_config, .invalid_input, 'lsn regression on dirty unpin')
		}
		eff_lsn := if new_lsn > 0 { new_lsn } else { bp.frames[idx].lsn }
		if bp.flush_policy == .write_through {
			if eff_lsn > durable_wal_lsn {
				return errors.new_literal(err_wal_order_violation, .conflict, 'dirty unpin lsn exceeds durable wal lsn')
			}
			plen := bp.frames[idx].payload_len
			payload := if plen > 0 {
				bp.frames[idx].data[page_header_bytes..page_header_bytes + plen]
			} else {
				[]u8{}
			}
			pager.write_frame_params(bp.frames[idx].pg_id, bp.frames[idx].kind, eff_lsn,
				payload)!
			bp.frames[idx].lsn = eff_lsn
			bp.frames[idx].dirty = false
			bp.frames[idx].rec_lsn = 0
			bp.flushes++
		} else {
			if !bp.frames[idx].dirty {
				bp.frames[idx].dirty = true
				bp.frames[idx].rec_lsn = eff_lsn
			}
			bp.frames[idx].lsn = eff_lsn
		}
	}
	tok_idx := find_token_index(bp.frames[idx].active_tokens, handle.generation)
	if tok_idx < 0 {
		return errors.new_literal(err_not_pinned, .invalid_input, 'stale or unpinned frame handle')
	}
	bp.frames[idx].active_tokens.delete(tok_idx)
	bp.frames[idx].pin_count--
}

// frame_payload_view returns a non-owning view of a currently pinned frame's payload.
pub fn (bp &BufferPool) frame_payload_view(handle FrameHandle) ![]u8 {
	idx := bp.validate_pinned_handle(handle)!
	plen := bp.frames[idx].payload_len
	if plen <= 0 {
		return []u8{}
	}
	return bp.frames[idx].data[page_header_bytes..page_header_bytes + plen]
}

// write_frame_payload stages an updated payload and monotonic LSN into a pinned frame.
pub fn (mut bp BufferPool) write_frame_payload(handle FrameHandle, data []u8, lsn u64) ! {
	idx := bp.validate_pinned_handle(handle)!
	if data.len > bp.pg_size - page_header_bytes {
		return errors.new_literal(err_buffer_too_small, .invalid_input, 'payload exceeds page capacity')
	}
	if lsn > 0 && lsn < bp.frames[idx].lsn {
		return errors.new_literal(err_invalid_config, .invalid_input, 'lsn regression on frame write')
	}
	for i in 0 .. data.len {
		bp.frames[idx].data[page_header_bytes + i] = data[i]
	}
	for i in page_header_bytes + data.len .. bp.pg_size {
		bp.frames[idx].data[i] = 0
	}
	bp.frames[idx].payload_len = data.len
	eff_lsn := if lsn > 0 { lsn } else { bp.frames[idx].lsn }
	if !bp.frames[idx].dirty {
		bp.frames[idx].dirty = true
		bp.frames[idx].rec_lsn = eff_lsn
	}
	bp.frames[idx].lsn = eff_lsn
}

// flush_page persists a dirty resident page to pager respecting durable_wal_lsn.
pub fn (mut bp BufferPool) flush_page(mut pager Pager, id PageId, durable_wal_lsn u64) ! {
	bp.check_ready_with_pager(pager)!
	if !id.is_valid() {
		return errors.new_literal(err_invalid_page_id, .invalid_input, 'invalid page id')
	}
	if idx := bp.page_table.get(id.raw()) {
		bp.flush_slot(mut pager, idx, durable_wal_lsn)!
	}
}

// flush_all persists all dirty resident pages to pager respecting durable_wal_lsn.
pub fn (mut bp BufferPool) flush_all(mut pager Pager, durable_wal_lsn u64) ! {
	bp.check_ready_with_pager(pager)!
	for i in 0 .. bp.cap {
		if bp.frames[i].occupied && bp.frames[i].dirty {
			bp.flush_slot(mut pager, i, durable_wal_lsn)!
		}
	}
}

// min_dirty_lsn returns the minimum recovery LSN among currently dirty frames (0 if none).
pub fn (bp &BufferPool) min_dirty_lsn() u64 {
	if !bp.initialized {
		return 0
	}
	mut min_lsn := u64(0)
	for i in 0 .. bp.cap {
		if bp.frames[i].occupied && bp.frames[i].dirty && bp.frames[i].rec_lsn > 0 {
			if min_lsn == 0 || bp.frames[i].rec_lsn < min_lsn {
				min_lsn = bp.frames[i].rec_lsn
			}
		}
	}
	return min_lsn
}

// is_resident reports whether id is currently cached in bp.
pub fn (bp &BufferPool) is_resident(id PageId) bool {
	if !bp.initialized || !id.is_valid() {
		return false
	}
	return bp.page_table.contains(id.raw())
}

// stats returns descriptive BufferPool residency and hit/eviction counters.
pub fn (bp &BufferPool) stats() BufferPoolStats {
	if !bp.initialized {
		return BufferPoolStats{}
	}
	mut res := 0
	mut pinned := 0
	mut dirty := 0
	mut min_lsn := u64(0)
	for i in 0 .. bp.cap {
		if bp.frames[i].occupied {
			res++
			if bp.frames[i].pin_count > 0 {
				pinned++
			}
			if bp.frames[i].dirty {
				dirty++
				if bp.frames[i].rec_lsn > 0 && (min_lsn == 0 || bp.frames[i].rec_lsn < min_lsn) {
					min_lsn = bp.frames[i].rec_lsn
				}
			}
		}
	}
	return BufferPoolStats{
		capacity:      bp.cap
		resident:      res
		pinned_frames: pinned
		dirty_frames:  dirty
		min_dirty_lsn: min_lsn
		hits:          bp.hits
		misses:        bp.misses
		evictions:     bp.evictions
		flushes:       bp.flushes
	}
}

// destroy zeroes and frees all pooled frame buffers idempotently under -gc none.
pub fn (mut bp BufferPool) destroy() {
	if !bp.initialized {
		return
	}
	bp.initialized = false
	for i in 0 .. bp.frames.len {
		if bp.frames[i].active_tokens.cap > 0 {
			unsafe { bp.frames[i].active_tokens.free() }
			bp.frames[i].active_tokens = []u64{}
		}
		if bp.frames[i].data.cap > 0 {
			memory.zeroize_bytes(mut bp.frames[i].data)
			unsafe { bp.frames[i].data.free() }
			bp.frames[i].data = []u8{}
		}
	}
	if bp.frames.cap > 0 {
		unsafe { bp.frames.free() }
	}
	bp.frames = []FrameSlot{}
	bp.page_table.destroy()
	bp.cap = 0
}
