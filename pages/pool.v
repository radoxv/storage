module pages

import base.errors
import collections.hash
import memory
import sync.stdatomic

// Work around V 0.5.3 -skip-unused dropping collections__hash__HashMap_u64__int
// when downstream modules reference hash.HashSeed via storage.pages.
fn init() {
	_ = hash.HashSeed{}
}

// PoolSlotMap is a fixed-capacity, zero-tombstone, allocation-free open-addressing map
// from non-zero u64 PageIds to non-negative slot/node indices using backward-shift deletion.
// Sized to a power of two >= 2 * max_entries so load factor stays <= 0.5 and insert() cannot fail.
struct PoolSlotMap {
mut:
	keys  []u64
	vals  []int
	mask  int
	seed0 u64
	seed1 u64
}

fn new_pool_slot_map(max_entries int, seed hash.HashSeed) !PoolSlotMap {
	if max_entries <= 0 || max_entries > max_int / 4 {
		return errors.new_literal(err_overflow, .invalid_input, 'pool map capacity overflow')
	}
	cap_pow2 := next_pow2_at_least_4(max_entries * 2)
	return PoolSlotMap{
		keys:  []u64{len: cap_pow2, cap: cap_pow2}
		vals:  []int{len: cap_pow2, cap: cap_pow2, init: -1}
		mask:  cap_pow2 - 1
		seed0: seed.k0 ^ u64(0x9e3779b97f4a7c15)
		seed1: seed.k1 ^ u64(0xbf58476d1ce4e5b9)
	}
}

fn (mut m PoolSlotMap) destroy() {
	if m.keys.cap > 0 {
		unsafe { m.keys.free() }
	}
	if m.vals.cap > 0 {
		unsafe { m.vals.free() }
	}
	m.keys = []u64{}
	m.vals = []int{}
	m.mask = 0
}

@[inline]
fn (m &PoolSlotMap) slot_for(k u64) int {
	mut z := (k ^ m.seed0) + u64(0x9e3779b97f4a7c15)
	z = (z ^ (z >> 30)) * u64(0xbf58476d1ce4e5b9)
	z = (z ^ (z >> 27)) * (m.seed1 | u64(1))
	z = z ^ (z >> 31)
	return int(z & u64(m.mask))
}

fn (m &PoolSlotMap) get_idx(k u64) int {
	if k == 0 || m.keys.len == 0 {
		return -1
	}
	mut i := m.slot_for(k)
	for {
		cur := m.keys[i]
		if cur == 0 {
			return -1
		}
		if cur == k {
			return m.vals[i]
		}
		i = (i + 1) & m.mask
	}
	return -1
}

fn (m &PoolSlotMap) contains(k u64) bool {
	return m.get_idx(k) >= 0
}

fn (mut m PoolSlotMap) set_val(k u64, v int) {
	if k == 0 || m.keys.len == 0 {
		return
	}
	mut i := m.slot_for(k)
	for {
		cur := m.keys[i]
		if cur == 0 || cur == k {
			m.keys[i] = k
			m.vals[i] = v
			return
		}
		i = (i + 1) & m.mask
	}
}

fn (mut m PoolSlotMap) remove(k u64) {
	if k == 0 || m.keys.len == 0 {
		return
	}
	mut i := m.slot_for(k)
	for {
		cur := m.keys[i]
		if cur == 0 {
			return
		}
		if cur == k {
			break
		}
		i = (i + 1) & m.mask
	}
	// Backward-shift deletion preserves probe chains with zero tombstones and zero rehashes.
	mut hole := i
	mut j := (i + 1) & m.mask
	for m.keys[j] != 0 {
		home := m.slot_for(m.keys[j])
		if ((hole - home) & m.mask) < ((j - home) & m.mask) {
			m.keys[hole] = m.keys[j]
			m.vals[hole] = m.vals[j]
			hole = j
		}
		j = (j + 1) & m.mask
	}
	m.keys[hole] = 0
	m.vals[hole] = -1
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

// BufferPoolConfig configures a pinned Clock or CLOCK-Pro BufferPool bound to one Pager.
pub struct BufferPoolConfig {
pub:
	pool_capacity      int
	dirty_flush_policy DirtyFlushPolicy
	hash_seed          hash.HashSeed
	replacement        ReplacementPolicy = .clock
}

// validate verifies BufferPoolConfig bounds and explicit flush/replacement policies.
pub fn (c BufferPoolConfig) validate() ! {
	if c.pool_capacity <= 0 || c.dirty_flush_policy == .unset || c.replacement == .unset {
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

enum ClockProStatus {
	free_node
	hot
	cold_resident
	cold_ghost
}

struct ClockProNode {
mut:
	status  ClockProStatus
	pg_id   u64
	slot    int
	ref_bit bool
	in_test bool
	prev    int
	next    int
}

struct ClockProNodeUndo {
	nidx    int
	status  ClockProStatus
	ref_bit bool
	in_test bool
}

struct ClockProState {
mut:
	enabled       bool
	max_ghosts    int
	cold_target   int
	hot_count     int
	cold_resident int
	ghost_count   int
	hand_hot      int
	hand_cold     int
	hand_test     int
	nodes         []ClockProNode
	free_stack    []int
	free_top      int
	slot_to_node  []int
	ghost_table   PoolSlotMap
	// Preallocated transactional undo log for atomic victim selection rollback on failed pin().
	tx_active    bool
	tx_hand_hot  int
	tx_hand_cold int
	tx_hot_count int
	tx_cold_res  int
	undo_log     []ClockProNodeUndo
	undo_seen    []bool
	undo_len     int
}

fn (mut cp ClockProState) destroy() {
	if !cp.enabled {
		return
	}
	cp.enabled = false
	if cp.nodes.cap > 0 {
		unsafe { cp.nodes.free() }
	}
	if cp.free_stack.cap > 0 {
		unsafe { cp.free_stack.free() }
	}
	if cp.slot_to_node.cap > 0 {
		unsafe { cp.slot_to_node.free() }
	}
	if cp.undo_log.cap > 0 {
		unsafe { cp.undo_log.free() }
	}
	if cp.undo_seen.cap > 0 {
		unsafe { cp.undo_seen.free() }
	}
	cp.ghost_table.destroy()
	cp.nodes = []ClockProNode{}
	cp.free_stack = []int{}
	cp.slot_to_node = []int{}
	cp.undo_log = []ClockProNodeUndo{}
	cp.undo_seen = []bool{}
	cp.undo_len = 0
	cp.tx_active = false
	cp.free_top = 0
	cp.max_ghosts = 0
	cp.cold_target = 0
	cp.hot_count = 0
	cp.cold_resident = 0
	cp.ghost_count = 0
	cp.hand_hot = -1
	cp.hand_cold = -1
	cp.hand_test = -1
}

fn new_clock_pro_state(cap int, seed hash.HashSeed) !ClockProState {
	if cap > max_int / 8 {
		return errors.new_literal(err_overflow, .invalid_input, 'pool_capacity too large for clock_pro')
	}
	max_ghosts := cap
	max_nodes := cap + max_ghosts
	gt := new_pool_slot_map(max_ghosts, seed)!
	mut nodes := []ClockProNode{len: max_nodes, cap: max_nodes}
	mut free_stack := []int{len: max_nodes, cap: max_nodes}
	for i in 0 .. max_nodes {
		free_stack[i] = max_nodes - 1 - i
		nodes[i].slot = -1
		nodes[i].prev = -1
		nodes[i].next = -1
	}
	mut slot_to_node := []int{len: cap, cap: cap, init: -1}
	mut undo_log := []ClockProNodeUndo{len: max_nodes, cap: max_nodes}
	mut undo_seen := []bool{len: max_nodes, cap: max_nodes}
	mut ct := cap / 2
	if ct < 1 {
		ct = 1
	}
	return ClockProState{
		enabled:      true
		max_ghosts:   max_ghosts
		cold_target:  ct
		hand_hot:     -1
		hand_cold:    -1
		hand_test:    -1
		nodes:        nodes
		free_stack:   free_stack
		free_top:     max_nodes
		slot_to_node: slot_to_node
		ghost_table:  gt
		undo_log:     undo_log
		undo_seen:    undo_seen
	}
}

fn (mut cp ClockProState) begin_selection_tx() {
	if !cp.enabled {
		return
	}
	cp.tx_active = true
	cp.tx_hand_hot = cp.hand_hot
	cp.tx_hand_cold = cp.hand_cold
	cp.tx_hot_count = cp.hot_count
	cp.tx_cold_res = cp.cold_resident
	cp.undo_len = 0
}

fn (mut cp ClockProState) record_node_undo(nidx int) {
	if !cp.tx_active || cp.undo_seen[nidx] {
		return
	}
	cp.undo_seen[nidx] = true
	cp.undo_log[cp.undo_len] = ClockProNodeUndo{
		nidx:    nidx
		status:  cp.nodes[nidx].status
		ref_bit: cp.nodes[nidx].ref_bit
		in_test: cp.nodes[nidx].in_test
	}
	cp.undo_len++
}

fn (mut cp ClockProState) clear_selection_tx() {
	if !cp.tx_active {
		return
	}
	for i in 0 .. cp.undo_len {
		cp.undo_seen[cp.undo_log[i].nidx] = false
	}
	cp.undo_len = 0
	cp.tx_active = false
}

fn (mut cp ClockProState) rollback_selection_tx() {
	if !cp.tx_active {
		return
	}
	for i := cp.undo_len - 1; i >= 0; i-- {
		u := cp.undo_log[i]
		cp.nodes[u.nidx].status = u.status
		cp.nodes[u.nidx].ref_bit = u.ref_bit
		cp.nodes[u.nidx].in_test = u.in_test
		cp.undo_seen[u.nidx] = false
	}
	cp.undo_len = 0
	cp.hand_hot = cp.tx_hand_hot
	cp.hand_cold = cp.tx_hand_cold
	cp.hot_count = cp.tx_hot_count
	cp.cold_resident = cp.tx_cold_res
	cp.tx_active = false
}

fn (mut cp ClockProState) pop_free_node() int {
	cp.free_top--
	return cp.free_stack[cp.free_top]
}

fn (mut cp ClockProState) push_free_node(nidx int) {
	cp.free_stack[cp.free_top] = nidx
	cp.free_top++
}

fn (mut cp ClockProState) link_before_hot(nidx int) {
	if cp.hand_hot == -1 {
		cp.nodes[nidx].prev = nidx
		cp.nodes[nidx].next = nidx
		cp.hand_hot = nidx
		cp.hand_cold = nidx
		cp.hand_test = nidx
		return
	}
	h := cp.hand_hot
	p := cp.nodes[h].prev
	cp.nodes[nidx].prev = p
	cp.nodes[nidx].next = h
	cp.nodes[p].next = nidx
	cp.nodes[h].prev = nidx
}

fn (mut cp ClockProState) unlink_node(nidx int) {
	next_n := cp.nodes[nidx].next
	prev_n := cp.nodes[nidx].prev
	if next_n == nidx {
		cp.hand_hot = -1
		cp.hand_cold = -1
		cp.hand_test = -1
	} else {
		cp.nodes[prev_n].next = next_n
		cp.nodes[next_n].prev = prev_n
		if cp.hand_hot == nidx {
			cp.hand_hot = next_n
		}
		if cp.hand_cold == nidx {
			cp.hand_cold = next_n
		}
		if cp.hand_test == nidx {
			cp.hand_test = next_n
		}
	}
	cp.nodes[nidx] = ClockProNode{
		status: .free_node
		slot:   -1
		prev:   -1
		next:   -1
	}
	cp.push_free_node(nidx)
}

fn (mut cp ClockProState) evict_one_ghost() {
	if cp.hand_test == -1 || cp.ghost_count == 0 {
		return
	}
	max_steps := cp.nodes.len * 2 + 4
	for _ in 0 .. max_steps {
		if cp.hand_test == -1 || cp.ghost_count == 0 {
			return
		}
		cur := cp.hand_test
		nxt := cp.nodes[cur].next
		if cp.nodes[cur].status == .cold_ghost {
			cp.ghost_table.remove(cp.nodes[cur].pg_id)
			cp.ghost_count--
			if cp.cold_target > 1 {
				cp.cold_target--
			}
			cp.unlink_node(cur)
			return
		}
		if cp.nodes[cur].status == .cold_resident && cp.nodes[cur].in_test {
			cp.nodes[cur].in_test = false
		}
		cp.hand_test = nxt
	}
}

// BufferPool caches fixed-size pages with pin-protected Clock or CLOCK-Pro eviction.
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
	page_table     PoolSlotMap
	cp             ClockProState
	hits           u64
	misses         u64
	evictions      u64
	flushes        u64
	flush_policy   DirtyFlushPolicy
	replacement    ReplacementPolicy
	initialized    bool
}

// replacement_policy returns the active replacement policy configured on bp.
pub fn (bp &BufferPool) replacement_policy() ReplacementPolicy {
	if !bp.initialized {
		return .unset
	}
	return bp.replacement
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
	mut pt := new_pool_slot_map(cfg.pool_capacity, cfg.hash_seed)!
	mut ok := false
	defer {
		if !ok {
			pt.destroy()
		}
	}
	mut cp := ClockProState{}
	if cfg.replacement == .clock_pro {
		cp = new_clock_pro_state(cfg.pool_capacity, cfg.hash_seed)!
	}
	defer {
		if !ok {
			cp.destroy()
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
		cp:             cp
		flush_policy:   cfg.dirty_flush_policy
		replacement:    cfg.replacement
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
	if bp.cp.enabled {
		nidx := bp.cp.slot_to_node[idx]
		if nidx >= 0 {
			if bp.cp.nodes[nidx].status == .hot {
				bp.cp.hot_count--
			} else if bp.cp.nodes[nidx].status == .cold_resident {
				bp.cp.cold_resident--
			}
			bp.cp.slot_to_node[idx] = -1
			bp.cp.unlink_node(nidx)
		}
	}
	bp.page_table.remove(bp.frames[idx].pg_id.raw())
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

fn (bp &BufferPool) clock_pro_has_unpinned_cold() bool {
	if bp.cp.cold_resident <= 0 {
		return false
	}
	for i in 0 .. bp.cap {
		nidx := bp.cp.slot_to_node[i]
		if nidx >= 0 && bp.cp.nodes[nidx].status == .cold_resident && bp.frames[i].pin_count == 0 {
			return true
		}
	}
	return false
}

fn (mut bp BufferPool) clock_pro_run_hand_hot(evict_ghosts bool) {
	if bp.cp.hand_hot == -1 || bp.cp.hot_count == 0 {
		return
	}
	max_steps := bp.cp.nodes.len * 3 + 8
	for _ in 0 .. max_steps {
		if bp.cp.hand_hot == -1 || bp.cp.hot_count == 0 {
			return
		}
		cur := bp.cp.hand_hot
		if bp.cp.nodes[cur].status == .hot {
			slot := bp.cp.nodes[cur].slot
			if bp.frames[slot].pin_count > 0 {
				bp.cp.hand_hot = bp.cp.nodes[cur].next
				continue
			}
			if bp.cp.nodes[cur].ref_bit {
				bp.cp.record_node_undo(cur)
				bp.cp.nodes[cur].ref_bit = false
				bp.cp.hand_hot = bp.cp.nodes[cur].next
				continue
			}
			// Demote unreferenced unpinned hot page to cold resident (not in test).
			bp.cp.record_node_undo(cur)
			bp.cp.nodes[cur].status = .cold_resident
			bp.cp.nodes[cur].in_test = false
			bp.cp.hot_count--
			bp.cp.cold_resident++
			bp.cp.hand_hot = bp.cp.nodes[cur].next
			// Advance hand_hot to next hot node; defer ghost unlink until commit when evict_ghosts is false.
			for _ in 0 .. max_steps {
				if bp.cp.hand_hot == -1 || bp.cp.hot_count == 0
					|| bp.cp.nodes[bp.cp.hand_hot].status == .hot {
					break
				}
				hcur := bp.cp.hand_hot
				if bp.cp.nodes[hcur].status == .cold_ghost {
					if evict_ghosts {
						bp.cp.ghost_table.remove(bp.cp.nodes[hcur].pg_id)
						bp.cp.ghost_count--
						if bp.cp.cold_target > 1 {
							bp.cp.cold_target--
						}
						bp.cp.unlink_node(hcur)
					} else {
						bp.cp.hand_hot = bp.cp.nodes[hcur].next
					}
				} else {
					if bp.cp.nodes[hcur].status == .cold_resident && bp.cp.nodes[hcur].in_test {
						bp.cp.record_node_undo(hcur)
						bp.cp.nodes[hcur].in_test = false
					}
					bp.cp.hand_hot = bp.cp.nodes[hcur].next
				}
			}
			return
		}
		bp.cp.hand_hot = bp.cp.nodes[cur].next
	}
}

fn (mut bp BufferPool) select_victim_clock_pro() !int {
	mut has_unpinned := false
	for i in 0 .. bp.cap {
		if !bp.frames[i].occupied {
			return i
		}
		if bp.frames[i].pin_count == 0 {
			has_unpinned = true
		}
	}
	if !has_unpinned {
		return errors.new_literal(err_pool_pinned, .unavailable, 'all buffer pool frames are pinned')
	}
	bp.cp.begin_selection_tx()
	max_steps := bp.cp.nodes.len * 4 + 8
	for _ in 0 .. max_steps {
		if !bp.clock_pro_has_unpinned_cold() {
			bp.clock_pro_run_hand_hot(false)
		}
		if bp.cp.hand_cold == -1 {
			break
		}
		cur := bp.cp.hand_cold
		if bp.cp.nodes[cur].status == .cold_resident {
			slot := bp.cp.nodes[cur].slot
			if bp.frames[slot].pin_count > 0 {
				bp.cp.hand_cold = bp.cp.nodes[cur].next
				continue
			}
			if bp.cp.nodes[cur].ref_bit {
				bp.cp.record_node_undo(cur)
				bp.cp.nodes[cur].ref_bit = false
				if bp.cp.nodes[cur].in_test && bp.cap > 1 {
					bp.cp.nodes[cur].status = .hot
					bp.cp.nodes[cur].in_test = false
					bp.cp.cold_resident--
					bp.cp.hot_count++
					bp.cp.hand_cold = bp.cp.nodes[cur].next
					if bp.cp.hot_count > bp.cap - bp.cp.cold_target {
						bp.clock_pro_run_hand_hot(false)
					}
				} else {
					bp.cp.hand_cold = bp.cp.nodes[cur].next
				}
				continue
			}
			// Found unpinned unreferenced cold victim; keep undo tx open until pin commits.
			return slot
		}
		bp.cp.hand_cold = bp.cp.nodes[cur].next
	}
	for i in 0 .. bp.cap {
		if bp.frames[i].pin_count == 0 {
			return i
		}
	}
	bp.cp.rollback_selection_tx()
	return errors.new_literal(err_pool_pinned, .unavailable, 'all buffer pool frames are pinned')
}

fn (mut bp BufferPool) commit_clock_pro_miss(victim_idx int, was_occupied bool, new_pg_id u64) {
	if !bp.cp.enabled {
		return
	}
	bp.cp.clear_selection_tx()
	mut is_ghost_hit := false
	g_idx := bp.cp.ghost_table.get_idx(new_pg_id)
	if g_idx >= 0 {
		is_ghost_hit = true
		bp.cp.ghost_table.remove(new_pg_id)
		bp.cp.ghost_count--
		bp.cp.unlink_node(g_idx)
	}
	if was_occupied {
		old_n := bp.cp.slot_to_node[victim_idx]
		if old_n >= 0 {
			bp.cp.slot_to_node[victim_idx] = -1
			if bp.cp.hand_cold == old_n {
				bp.cp.hand_cold = bp.cp.nodes[old_n].next
			}
			if bp.cp.nodes[old_n].status == .cold_resident {
				bp.cp.cold_resident--
				if bp.cp.nodes[old_n].in_test && bp.cp.max_ghosts > 0 {
					for bp.cp.ghost_count >= bp.cp.max_ghosts {
						bp.cp.evict_one_ghost()
					}
					old_pg := bp.cp.nodes[old_n].pg_id
					bp.cp.nodes[old_n].status = .cold_ghost
					bp.cp.nodes[old_n].slot = -1
					bp.cp.nodes[old_n].ref_bit = false
					bp.cp.nodes[old_n].in_test = true
					bp.cp.ghost_table.set_val(old_pg, old_n)
					bp.cp.ghost_count++
				} else {
					bp.cp.unlink_node(old_n)
				}
			} else if bp.cp.nodes[old_n].status == .hot {
				bp.cp.hot_count--
				bp.cp.unlink_node(old_n)
			}
		}
	}

	if is_ghost_hit {
		if bp.cap > 1 && bp.cp.cold_target < bp.cap - 1 {
			bp.cp.cold_target++
		}
		if bp.cap > 1 && bp.cp.hot_count >= bp.cap - bp.cp.cold_target {
			bp.clock_pro_run_hand_hot(true)
		}
		if bp.cp.free_top == 0 {
			bp.cp.evict_one_ghost()
		}
		new_n := bp.cp.pop_free_node()
		if bp.cap == 1 {
			bp.cp.nodes[new_n] = ClockProNode{
				status:  .cold_resident
				pg_id:   new_pg_id
				slot:    victim_idx
				ref_bit: false
				in_test: true
				prev:    -1
				next:    -1
			}
			bp.cp.cold_resident++
		} else {
			bp.cp.nodes[new_n] = ClockProNode{
				status:  .hot
				pg_id:   new_pg_id
				slot:    victim_idx
				ref_bit: false
				in_test: false
				prev:    -1
				next:    -1
			}
			bp.cp.hot_count++
		}
		bp.cp.slot_to_node[victim_idx] = new_n
		bp.cp.link_before_hot(new_n)
		return
	}

	if bp.cp.free_top == 0 {
		bp.cp.evict_one_ghost()
	}
	new_n := bp.cp.pop_free_node()
	bp.cp.nodes[new_n] = ClockProNode{
		status:  .cold_resident
		pg_id:   new_pg_id
		slot:    victim_idx
		ref_bit: false
		in_test: true
		prev:    -1
		next:    -1
	}
	bp.cp.slot_to_node[victim_idx] = new_n
	bp.cp.cold_resident++
	bp.cp.link_before_hot(new_n)
	if bp.cp.hand_cold == -1 {
		bp.cp.hand_cold = new_n
	}
}

fn (mut bp BufferPool) select_victim_slot() !int {
	if bp.replacement == .clock_pro {
		return bp.select_victim_clock_pro()
	}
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
	idx := bp.page_table.get_idx(id.raw())
	if idx >= 0 {
		if bp.frames[idx].pin_count > 0 || bp.frames[idx].active_tokens.len > 0 {
			return errors.new_literal(err_pool_pinned, .unavailable, 'cannot invalidate pinned frame')
		}
		bp.drop_slot(idx)
	}
	if bp.cp.enabled {
		g_idx := bp.cp.ghost_table.get_idx(id.raw())
		if g_idx >= 0 {
			bp.cp.ghost_table.remove(id.raw())
			bp.cp.ghost_count--
			bp.cp.unlink_node(g_idx)
		}
	}
}

// pin ensures id is resident and increments its pin count, enforcing durable_wal_lsn on any
// dirty victim evicted by Clock or CLOCK-Pro sweep. Returns a unique per-pin FrameHandle.
pub fn (mut bp BufferPool) pin(mut pager Pager, id PageId, durable_wal_lsn u64) !FrameHandle {
	bp.check_ready_with_pager(pager)!
	if !id.is_valid() {
		return errors.new_literal(err_invalid_page_id, .invalid_input, 'invalid page id')
	}
	cur_gen := pager.alloc_gen(id)
	hit_idx := bp.page_table.get_idx(id.raw())
	if hit_idx >= 0 {
		if bp.frames[hit_idx].alloc_gen == cur_gen {
			tok := bp.next_pin_token
			bp.next_pin_token++
			append_token(mut bp.frames[hit_idx].active_tokens, tok)
			bp.frames[hit_idx].pin_count++
			bp.frames[hit_idx].ref_bit = true
			if bp.cp.enabled {
				nidx := bp.cp.slot_to_node[hit_idx]
				if nidx >= 0 {
					bp.cp.nodes[nidx].ref_bit = true
				}
			}
			bp.hits++
			return FrameHandle{
				pool_id:    bp.pool_id
				frame_idx:  hit_idx
				pg_id:      id
				generation: tok
				valid:      true
			}
		}
		if bp.frames[hit_idx].pin_count > 0 {
			return errors.new_literal(err_pool_pinned, .unavailable, 'stale frame is still pinned')
		}
		bp.drop_slot(hit_idx)
	}
	victim_idx := bp.select_victim_slot()!
	was_occupied := bp.frames[victim_idx].occupied
	victim_dirty := was_occupied && bp.frames[victim_idx].dirty
	if victim_dirty && pager.is_page_allocated(bp.frames[victim_idx].pg_id)
		&& pager.alloc_gen(bp.frames[victim_idx].pg_id) == bp.frames[victim_idx].alloc_gen
		&& bp.frames[victim_idx].lsn > durable_wal_lsn {
		bp.cp.rollback_selection_tx()
		return errors.new_literal(err_wal_order_violation, .conflict, 'dirty frame lsn exceeds durable wal lsn')
	}
	mut pg := pager.read_page(id) or {
		bp.cp.rollback_selection_tx()
		return err
	}
	defer {
		pg.destroy()
	}
	if victim_dirty {
		bp.flush_slot(mut pager, victim_idx, durable_wal_lsn) or {
			bp.cp.rollback_selection_tx()
			return err
		}
	}
	victim_still_occupied := was_occupied && bp.frames[victim_idx].occupied
	if victim_still_occupied {
		bp.page_table.remove(bp.frames[victim_idx].pg_id.raw())
		bp.evictions++
	}
	bp.page_table.set_val(id.raw(), victim_idx)
	bp.commit_clock_pro_miss(victim_idx, victim_still_occupied, id.raw())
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
			if !pager.is_page_allocated(bp.frames[idx].pg_id)
				|| pager.alloc_gen(bp.frames[idx].pg_id) != bp.frames[idx].alloc_gen {
				return errors.new_literal(err_pool_pinned, .unavailable, 'stale dirty frame is pinned')
			}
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
	idx := bp.page_table.get_idx(id.raw())
	if idx >= 0 {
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
	bp.cp.destroy()
	bp.cap = 0
}
